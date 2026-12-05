#!/bin/sh
# Install or upgrade Dinner Log on Alpine Linux (OpenRC) from this checkout.
#
#   DINNER_PORT=8000 DINNER_BIND=127.0.0.1 DINNER_TZ=America/Chicago sh deploy/install-alpine.sh
#
# - installs python3, flask, pillow and gunicorn from Alpine packages
# - with DINNER_HEIC=1, also installs pillow-heif (HEIC photos) from its musl wheel into $APP_DIR/vendor
# - copies the app to /opt/dinner-log
# - keeps the database and photos in /var/lib/dinner-log (never touched on upgrade)
# - runs as an unprivileged "dinnerlog" user via an OpenRC service
# - backs up the database nightly (/etc/periodic/daily/dinner-log-backup), unless Cookbook
#   Collection's app-backup job on the same host already does
# Safe to re-run.
#
# On a host where ha-deploy's release mode deploys the app (/opt/dinner-log/current exists) it leaves
# the app, the init script, and the running service alone, and only adds missing settings and the
# nightly backup job (and, with DINNER_HEIC=1, pillow-heif in /opt/dinner-log/vendor).
set -eu

[ "$(id -u)" = 0 ] || { echo "Run as root." >&2; exit 1; }
command -v apk >/dev/null || { echo "This installer is for Alpine (apk)." >&2; exit 1; }

SRC="$(cd "$(dirname "$0")/.." && pwd)"
[ -f "$SRC/app.py" ] || { echo "app.py not found in $SRC; run from a repository checkout." >&2; exit 1; }

APP_DIR=/opt/dinner-log
DATA_DIR=/var/lib/dinner-log
CONF=/etc/conf.d/dinner-log
# What the app is at run time. One line, in this form: deploy/release-build.sh reads it, so a release
# built for ha-deploy holds the same files as this install.
APP_FILES="app.py backfill_uids.py backfill_thumbs.py backup.py templates static"

# Under ha-deploy's release mode (deploy/app.toml) the code is $APP_DIR/releases/<sha>, with
# $APP_DIR/current pointing at the running one. This installer then leaves the app, the init script, and
# the running service alone: it only adds missing settings and the backup job.
RELEASE=0
if [ -e "$APP_DIR/current" ] || [ -L "$APP_DIR/current" ]; then RELEASE=1; fi

echo "==> Installing packages"
# The same list as apk_packages in deploy/app.toml (tests/test_release.py compares them).
apk add --no-cache python3 py3-flask py3-pillow py3-gunicorn py3-jwt py3-cryptography tzdata su-exec >/dev/null

echo "==> Creating user and directories"
addgroup -S dinnerlog 2>/dev/null || true
adduser -S -D -H -G dinnerlog -h "$DATA_DIR" -s /sbin/nologin dinnerlog 2>/dev/null || true
mkdir -p "$APP_DIR" "$DATA_DIR"

if [ "$RELEASE" = 1 ]; then
    echo "==> $APP_DIR/current exists: the app is deployed by ha-deploy, so it is left as it is"
else
    echo "==> Copying app to $APP_DIR"
    # COMMIT is what /healthz reports: deploy/build.sh puts it in the payload when it builds from a clean
    # checkout. Without one (a run straight from a checkout) an older install's COMMIT must not stay.
    for f in $APP_FILES; do
        rm -rf "${APP_DIR:?}/$f"
        cp -r "$SRC/$f" "$APP_DIR/"
    done
    rm -f "$APP_DIR/COMMIT"
    [ ! -f "$SRC/COMMIT" ] || cp "$SRC/COMMIT" "$APP_DIR/COMMIT"
fi

if [ "${DINNER_HEIC:-}" = 1 ]; then
    # Optional: pillow-heif bundles libheif, so it isn't patched through apk; re-run with DINNER_HEIC=1 to
    # update it. Installed next to the app (not into the system Python) and without dependencies, so Alpine's
    # py3-pillow stays the only Pillow. Without DINNER_HEIC an existing vendor/ is kept as it is.
    echo "==> Installing HEIC support (pillow-heif)"
    if apk add --no-cache py3-pip >/dev/null 2>&1 \
        && pip install --quiet --no-cache-dir --break-system-packages --no-deps --only-binary=:all: \
            --target "$APP_DIR/vendor.new" -r "$SRC/deploy/requirements-heic.txt" \
        && PYTHONPATH="$APP_DIR/vendor.new" python3 -c "
import io, pillow_heif
from PIL import Image
pillow_heif.register_heif_opener()
b = io.BytesIO()
Image.new('RGB', (16, 16)).save(b, 'HEIF')
b.seek(0)
Image.open(b).load()
"; then
        rm -rf "$APP_DIR/vendor"
        mv "$APP_DIR/vendor.new" "$APP_DIR/vendor"
    else
        rm -rf "$APP_DIR/vendor.new"
        echo "Couldn't install a working pillow-heif (needs a musl wheel and Alpine's Pillow 11.1 or newer);" >&2
        echo "continuing without HEIC support." >&2
    fi
fi

# Root's, and not writable by anyone else: the service only reads its code, and ha-deploy refuses a
# directory that is not. Under release mode the releases are ha-deploy's and are not touched.
if [ "$RELEASE" = 1 ]; then
    chown root:root "$APP_DIR"
    [ ! -d "$APP_DIR/vendor" ] || chown -R root:root "$APP_DIR/vendor"
else
    chown -R root:root "$APP_DIR"
fi
chmod 755 "$APP_DIR"
chown -R dinnerlog:dinnerlog "$DATA_DIR"
chmod 750 "$DATA_DIR"

if [ -n "${DINNER_TZ:-}" ] && [ ! -f "/usr/share/zoneinfo/$DINNER_TZ" ]; then
    echo "Unknown time zone '$DINNER_TZ' (expected an IANA name like America/Chicago)." >&2
    exit 1
fi

echo "==> Installing OpenRC service"
# Settings live in $CONF. On upgrade, existing values are kept; a variable
# given on the command line (DINNER_PORT, DINNER_BIND, DINNER_TZ) updates
# just that setting.
[ -f "$CONF" ] || : > "$CONF"
set_conf() {  # set_conf KEY VALUE COMMENT -- add KEY if missing, or replace its value
    if grep -q "^\(export \)\{0,1\}$1=" "$CONF"; then
        [ -n "$2" ] && sed -i "s|^\(export \)\{0,1\}$1=.*|\1$1=$2|" "$CONF"
    else
        printf '# %s\n%s=%s\n' "$3" "$1" "${2:-$4}" >> "$CONF"
    fi
    return 0
}
set_conf DINNER_PORT "${DINNER_PORT:-}" "Port Dinner Log listens on" 8000
set_conf DINNER_BIND "${DINNER_BIND:-}" \
    "Address to bind; use 127.0.0.1 when the reverse proxy/tunnel runs on this host" 0.0.0.0
set_conf "export DATA_DIR" "" "Database and photos" "$DATA_DIR"
if [ -d "$APP_DIR/vendor" ]; then
    set_conf "export PYTHONPATH" "$APP_DIR/vendor" "pillow-heif for HEIC photos (installed by DINNER_HEIC=1)" ""
fi
set_conf "export APP_TZ" "${DINNER_TZ:-}" "IANA time zone used for \"today\" (e.g. America/Chicago)" UTC
set_conf "export COOKBOOK_URL" "" "Cookbook Collection's public address, for links (optional)" ""
set_conf "export COOKBOOK_API_URL" "" "Cookbook Collection's private address, e.g. http://127.0.0.1:8767 (optional)" ""
set_conf "export COOKBOOK_TOKEN" "" "Cookbook Collection's READ_TOKEN, for Pick for tonight (optional)" ""
set_conf "export BACKUP_DIR" "" "Where nightly database snapshots go" /var/backups/dinner-log
set_conf "export BACKUP_KEEP_DAYS" "" "Days of nightly snapshots to keep" 14
set_conf "export BACKUP_TARGET" "" "Optional folder on other storage (e.g. an NFS mount) that also gets snapshots and photos" ""
set_conf "export CF_TEAM_DOMAIN" "" "Cloudflare Access team domain, e.g. yourteam.cloudflareaccess.com (with CF_AUD: verify sign-ins)" ""
set_conf "export CF_AUD" "" "AUD tag of the Access application in front of Dinner Log (set both or neither)" ""
set_conf "export LAN_ACCESS" "" "1 = with Access verification on, also let in direct requests from the local network" 0
set_conf "export LAN_CIDRS" "" "Networks LAN_ACCESS allows (empty = loopback + private ranges)" ""
set_conf "export LAN_HOSTS" "" "Host names LAN_ACCESS accepts besides IP addresses, e.g. dinners.lan" ""
sh "$SRC/deploy/history-token.sh" "$CONF"  # made once if missing or empty; never replaced
sh "$SRC/deploy/history-token.sh" "$CONF" VISITS_TOKEN "# Token Hometown Table uses to read restaurant visits (optional)"  # same rules
chmod 600 "$CONF"  # holds COOKBOOK_TOKEN, HISTORY_TOKEN and VISITS_TOKEN; OpenRC reads it as root

echo "==> Installing nightly backup"
# Always installed: on a host where Cookbook Collection's app-backup runs, the job skips itself each night,
# so either install order works and nothing is backed up twice (or not at all if app-backup goes away).
# $CONF is the service's settings file on this host, not a script in the repo, so shellcheck can't follow it.
# shellcheck source=/dev/null
CONF_DATA_DIR=$(. "$CONF"; echo "$DATA_DIR")
# shellcheck source=/dev/null
BACKUP_DIR=$(. "$CONF"; echo "${BACKUP_DIR:-/var/backups/dinner-log}")
mkdir -p "$BACKUP_DIR"
chown dinnerlog:dinnerlog "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"
mkdir -p /etc/periodic/daily
install -m 755 "$SRC/deploy/dinner-log-backup" /etc/periodic/daily/dinner-log-backup
rc-update add crond default >/dev/null 2>&1 || true
rc-service crond start >/dev/null 2>&1 || true
if [ -e /etc/periodic/daily/app-backup ]; then
    BACKUP_NOTE="Backups: Cookbook Collection's app-backup covers this host (Dinner Log's job skips itself)"
elif [ -f "$CONF_DATA_DIR/meals.db" ]; then
    if [ "$RELEASE" = 1 ]; then
        echo "==> Backing up the database"
    else
        echo "==> Backing up the database before restarting"
    fi
    /etc/periodic/daily/dinner-log-backup \
        || echo "    (backup reported a problem; see /var/log/dinner-log-backup.log)" >&2
    BACKUP_NOTE="Backups: nightly to $BACKUP_DIR (log: /var/log/dinner-log-backup.log)"
else
    BACKUP_NOTE="Backups: nightly to $BACKUP_DIR (log: /var/log/dinner-log-backup.log)"
fi

rc-update add dinner-log default >/dev/null 2>&1 || true
if [ "$RELEASE" = 1 ]; then
    # ha-deploy installs the init script from the release, and restarts the service when it deploys.
    echo "==> Not restarting: the service keeps running the release ha-deploy put in $APP_DIR/current"
else
    # The tracked init script, the one ha-deploy's release mode installs too.
    install -m 755 "$SRC/deploy/dinner-log.initd" /etc/init.d/dinner-log
    rc-service dinner-log restart >/dev/null 2>&1 || rc-service dinner-log start
fi

# shellcheck disable=SC1090
. "$CONF"
PORT="${DINNER_PORT:-8000}"

echo "==> Checking that it came up"
i=0
until wget -q -O /dev/null "http://127.0.0.1:$PORT/healthz" 2>/dev/null; do
    i=$((i+1))
    if [ "$i" -ge 15 ]; then
        echo "Service did not respond. Last log lines:" >&2
        tail -n 20 /var/log/dinner-log.log >&2 || true
        exit 1
    fi
    sleep 1
done

IP="$(ip -4 -o addr show 2>/dev/null | awk '$2 != "lo" {print $4}' | cut -d/ -f1 | head -n1)"
echo
if [ "$RELEASE" = 1 ]; then
    echo "Dinner Log is deployed by ha-deploy ($APP_DIR/current -> $(readlink "$APP_DIR/current")): this run only added"
    echo "missing settings and the backup job. Upgrades come from merges to main. Settings that changed, and a"
    echo "pillow-heif installed just now, take effect at the next restart: rc-service dinner-log restart"
fi
echo "Dinner Log is running: http://${IP:-<host-ip>}:$PORT"
echo "Data: $CONF_DATA_DIR (database + photos)"
echo "$BACKUP_NOTE"
[ -n "${BACKUP_TARGET:-}" ] || echo "  Photos are only backed up when BACKUP_TARGET is set (see README > Backups)"
echo "Logs: /var/log/dinner-log.log"
echo "Cookbook Collection reads cooking history with HISTORY_TOKEN: set its DINNERLOG_TOKEN to the same value"
echo "  (grep HISTORY_TOKEN $CONF)"
echo "Hometown Table reads restaurant dinners with VISITS_TOKEN: set its DINNER_LOG_TOKEN to the same value"
echo "  (grep VISITS_TOKEN $CONF)"
