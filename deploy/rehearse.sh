#!/bin/sh
# CI: rehearse ha-deploy's release mode against this repo, with the real deployer, in a
# throwaway Alpine container of the deploy host's release.
#
#   docker run --rm -v "$PWD":/src:ro alpine:3.24 sh /src/deploy/rehearse.sh
#
# It installs ha-deploy (pinned below), then:
#   0. builds the one-file installer and runs it (the plain install), puts a marker in the
#      settings and in the data, and stands in for DINNER_HEIC=1 with a module in
#      /opt/dinner-log/vendor; /healthz reports the commit under test (A). The init script is
#      then swapped for the one installers before this change wrote, as on an existing host
#   1. adopts the running install into release mode at A: the build runs unprivileged, the
#      service restarts from /opt/dinner-log/current, and the markers survive
#   2. deploys a second commit (B) and sees /healthz report B
#   3. deploys a commit that cannot start (C) and sees the deployer put B back by itself
#   4. removes what the plain install left in /opt/dinner-log (all but vendor) and checks that a
#      restart still serves B, and that the nightly backup job and the README's one-off commands
#      work with only /opt/dinner-log/current; then runs the installer again and checks it left
#      the releases, the settings, and the service alone
# After every step the root cron job the installer put in /etc/periodic/daily is still there,
# unchanged, and still takes a snapshot.
# Prints "ALL OK" last. It tests the commit that is checked out (HEAD), not uncommitted changes.
# What it cannot show: OpenRC as PID 1, the real network, the real settings and data, and a real
# pillow-heif (the "alpine 3.24, HEIC" CI job installs that one, on a plain install).
set -eu

# The ha-deploy commit this was written against (0.7.2: the first that removes only the cron
# files it generated, and leaves a hand-installed job such as the nightly backup alone). The
# same pin as the sibling apps' rehearsals. Bump it with the contract.
HA_DEPLOY_REPO=https://github.com/SDNick484/ha-deploy
HA_DEPLOY_SHA=97eff1b2e54ae70849af477508f13718a7f8090d

ID=dinner-log
SERVICE=dinner-log
SVC_USER=dinnerlog
DEST=/opt/dinner-log
CONF=/etc/conf.d/dinner-log
DATA=/var/lib/dinner-log
PORT=8000   # the installer's default (DINNER_PORT in $CONF)
HEALTH=http://127.0.0.1:$PORT/healthz
CHECKOUT=/srv/apps/dinner-log
ORIGIN=/srv/origin/dinner-log.git
WORK=/srv/origin/work
STATE=/var/lib/ha-deploy-status/$ID.json
BACKUP=/etc/periodic/daily/dinner-log-backup
BACKUP_DIR=/var/backups/dinner-log
BACKUP_LOG=/var/log/dinner-log-backup.log
PIDFILE=/run/dinner-log.pid
INIT=deploy/dinner-log.initd
SETUP=/tmp/app/dist/setup-dinner-log.sh

step() { printf '\n==== %s\n' "$*"; }
dump() {
	# shellcheck disable=SC2012  # the deployer names its own logs: no odd file names to mishandle
	for f in $(ls -t /var/log/ha-deploy/$ID/*.log 2>/dev/null | head -n 2); do
		printf '\n---- %s\n' "$f"; tail -n 60 "$f"
	done
	[ -f /var/log/dinner-log.log ] && { printf '\n---- service log\n'; tail -n 30 /var/log/dinner-log.log; }
	[ -f $BACKUP_LOG ] && { printf '\n---- backup log\n'; tail -n 10 $BACKUP_LOG; }
	[ -f "$STATE" ] && { printf '\n---- %s\n' "$STATE"; cat "$STATE"; }
	return 0
}
fail() {
	printf '\nFAIL: %s\n' "$*" >&2
	echo "::error title=Release rehearsal failed::$*"
	dump
	exit 1
}
ok() { printf 'ok: %s\n' "$*"; }
as_deploy() { su -s /bin/sh deploy -c "cd / && $*"; }
git_deploy() { as_deploy "git -c user.name=Rehearsal -c user.email=rehearsal@example.com $*"; }
health_commit() {
	curl -s -m 5 "$HEALTH" 2>/dev/null |
		python3 -c 'import json, sys; print(json.load(sys.stdin).get("commit") or "")' 2>/dev/null || true
}
wait_commit() {
	for _ in $(seq 100); do [ "$(health_commit)" = "$1" ] && return 0; sleep 0.2; done
	return 1
}
state() { python3 -c 'import json, sys; print(eval(sys.argv[2], {"s": json.load(open(sys.argv[1]))}))' "$STATE" "$1"; }
# The app runs on the system gunicorn and Python, with no venv, so the interpreter path is the
# same for the plain install and for every release. What tells them apart is where gunicorn
# runs: its --chdir argument, and the directory that resolved to when it started.
# The pid of gunicorn's master: the init script's pidfile, when it names a live gunicorn.
server_pid() {
	pid=$(cat $PIDFILE 2>/dev/null) || return 0
	if tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | grep -q 'gunicorn.* app:app'; then echo "$pid"; fi
	return 0
}
# The value of gunicorn's --chdir argument.
server_chdir() {
	pid=$(server_pid)
	[ -n "$pid" ] || return 0
	tr '\0' '\n' <"/proc/$pid/cmdline" | sed -n '/^--chdir$/{n;p;q;}'
}
# The directory gunicorn really runs in (current resolved to a release when it started). Read
# as the service user: without CAP_SYS_PTRACE, root may not read another user's /proc/<pid>/cwd.
server_cwd() {
	pid=$(server_pid)
	[ -n "$pid" ] || return 0
	su-exec $SVC_USER readlink "/proc/$pid/cwd" 2>/dev/null || true
}
runs_from() {   # runs_from CHDIR CWD
	[ "$(server_chdir)" = "$1" ] && [ "$(server_cwd)" = "$2" ]
}
where() { echo "--chdir '$(server_chdir)' in '$(server_cwd)'"; }
# DINNER_HEIC=1 puts pillow-heif in $DEST/vendor and `export PYTHONPATH=$DEST/vendor` in the
# settings. A one-line module stands in for it here: it must stay where it is, root's, and on
# the running service's path, whatever the deployer and the installer do. (The environment is
# read as the service user, for the same reason as the cwd above.)
vendor() {
	[ "$(cat $DEST/vendor/rehearsal_vendor.py 2>/dev/null)" = "MARK = 'vendor'" ] || fail "$1 lost $DEST/vendor"
	[ "$(stat -c '%U:%G' $DEST/vendor/rehearsal_vendor.py)" = root:root ] || fail "$1 changed the owner of $DEST/vendor"
	pid=$(server_pid)
	su-exec $SVC_USER cat "/proc/$pid/environ" 2>/dev/null | tr '\0' '\n' | grep -qx "PYTHONPATH=$DEST/vendor" ||
		fail "after $1 the service runs without PYTHONPATH=$DEST/vendor"
}
markers() {
	grep -q '^# rehearsal marker$' $CONF || fail "$1 lost the marker in $CONF"
	[ "$(cat $DATA/marker)" = marker ] || fail "$1 lost the marker in $DATA"
	vendor "$1"
}
# The nightly backup runs as root, so it is not in the manifest: it is the installer's copy,
# and nothing the deployer does may remove or change it. It must also still work: it names the
# app's directory, which moves under release mode.
backup_job() {
	cmp -s $BACKUP /src/deploy/dinner-log-backup || fail "$1 removed or changed $BACKUP"
	[ "$(stat -c '%U %a' $BACKUP)" = "root 755" ] || fail "$1 changed the owner or mode of $BACKUP"
	rm -rf "${BACKUP_DIR:?}"/*
	$BACKUP || { tail -n 5 $BACKUP_LOG; fail "after $1, $BACKUP exited $?"; }
	snap=$(find $BACKUP_DIR -name meals.db.gz)
	[ -n "$snap" ] || { tail -n 5 $BACKUP_LOG; fail "after $1, $BACKUP took no snapshot"; }
	[ "$(stat -c %U "$snap")" = $SVC_USER ] || fail "after $1 the snapshot is not $SVC_USER's"
	gunzip -c "$snap" | python3 -c '
import sqlite3, sys, tempfile
with tempfile.NamedTemporaryFile() as f:
    f.write(sys.stdin.buffer.read())
    f.flush()
    con = sqlite3.connect(f.name)
    assert con.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
    assert con.execute("SELECT count(*) FROM meals WHERE name = ?", ("Rehearsal dinner",)).fetchone()[0] == 1
' || fail "after $1 the snapshot is not the database with the rehearsal's dinner"
}
# The one-off commands, as the README gives them for the directory $1. backfill_uids needs the
# catalog; without COOKBOOK_API_URL it says so and exits 1, which still shows it was found and
# imported the app from that directory.
readme_commands() {
	# shellcheck source=/dev/null
	out=$( (. $CONF && cd "$1" && python3 -m backfill_thumbs --dry-run) 2>&1) || fail "backfill_thumbs in $1: $out"
	echo "$out" | grep -q 'photos checked' || fail "backfill_thumbs in $1 printed: $out"
	# shellcheck source=/dev/null
	out=$( (. $CONF && cd "$1" && python3 -m backfill_uids --dry-run) 2>&1) && fail "backfill_uids ran without a catalog: $out"
	echo "$out" | grep -q 'COOKBOOK_API_URL (or COOKBOOK_URL) is not set' || fail "backfill_uids in $1 printed: $out"
	[ -z "$(find $DATA $BACKUP_DIR ! -user $SVC_USER)" ] || fail "the one-off commands left root's files in $DATA"
}
# Everything about the releases that the installer must not change.
releases_print() {
	readlink $DEST/current
	find $DEST/releases -exec stat -c '%n %F %s %Y %a %U:%G' {} + | sort
}
holds() { find "$1" -mindepth 1 -maxdepth 1 -exec basename {} \; | sort | tr '\n' ' '; }
dest_holds() { holds $DEST; }

step "What the host already has: OpenRC, git, curl"
apk add --no-cache git curl su-exec python3 >/dev/null
# OpenRC in a container: the same three settings as the "alpine" CI job (it needs to believe it
# has booted, and that the network the service `need`s is provided by the host).
sh /src/.github/scripts/openrc-container.sh
mkdir -p /etc/logrotate.d

step "ha-deploy at ${HA_DEPLOY_SHA%"${HA_DEPLOY_SHA#???????}"}"
git clone -q "$HA_DEPLOY_REPO" /tmp/ha-deploy
git -C /tmp/ha-deploy -c advice.detachedHead=false checkout -q "$HA_DEPLOY_SHA"
sh /tmp/ha-deploy/install.sh >/tmp/ha-deploy-install.log 2>&1 || { cat /tmp/ha-deploy-install.log; fail "ha-deploy's install.sh failed"; }

step "The repo: A is the commit under test, B is a good change, C cannot start"
A=$(git -c safe.directory=/src -C /src rev-parse HEAD)
install -d -o deploy -g deploy /srv/origin /srv/apps
git -c safe.directory='*' clone -q --bare file:///src "$ORIGIN"
chown -R deploy:deploy "$ORIGIN"
git_deploy "clone -q $ORIGIN $WORK"
git_deploy "-C $WORK checkout -q -B main $A"
as_deploy "echo '# rehearsal: release B' >>$WORK/app.py"
git_deploy "-C $WORK commit -q -am B"
B=$(as_deploy "git -C $WORK rev-parse HEAD")
as_deploy "echo 'raise SystemExit(\"rehearsal: release C cannot start\")' >$WORK/app.py"
git_deploy "-C $WORK commit -q -am C"
C=$(as_deploy "git -C $WORK rev-parse HEAD")
git_deploy "-C $WORK push -q -f $ORIGIN $A:refs/heads/main"
git_deploy "clone -q -b main $ORIGIN $CHECKOUT"
echo "A=$A B=$B C=$C"

step "0. the plain install (dist/setup-dinner-log.sh), running, with markers in the settings, the data, and vendor"
cp -R /src /tmp/app   # the installer is built into dist/, and /src is read-only
sh /tmp/app/deploy/build.sh >/dev/null
DINNER_BIND=127.0.0.1 sh $SETUP >/tmp/setup-0.log 2>&1 || { cat /tmp/setup-0.log; fail "the installer failed"; }
wait_commit "$A" || fail "the plain install does not report A on $HEALTH ('$(health_commit)')"
cmp -s /etc/init.d/$SERVICE /src/$INIT || fail "/etc/init.d/$SERVICE is not $INIT"
[ "$(sed -n 2p $DEST/COMMIT)" = SDNick484/dinner-log ] || fail "$DEST/COMMIT has no owner/name line"
[ "$(stat -c '%U:%G %a' $DEST)" = "root:root 755" ] || fail "$DEST is $(stat -c '%U:%G %a' $DEST)"
code=$(curl -s -o /dev/null -w '%{http_code}' -F 'name=Rehearsal dinner' -F source_type=original "http://127.0.0.1:$PORT/new")
[ "$code" = 302 ] || fail "POST /new answered $code"
echo '# rehearsal marker' >>$CONF
su-exec $SVC_USER sh -c "echo marker >$DATA/marker"
mkdir $DEST/vendor
echo "MARK = 'vendor'" >$DEST/vendor/rehearsal_vendor.py
printf '# pillow-heif for HEIC photos (installed by DINNER_HEIC=1)\nexport PYTHONPATH=%s/vendor\n' $DEST >>$CONF
# A host that was installed before this change has the init script that installer wrote, not
# the tracked one, and no COMMIT. Adoption has to replace the script, over a service it started.
cat >/etc/init.d/$SERVICE <<OLD
#!/sbin/openrc-run
name="dinner-log"
description="Dinner Log (household meal tracker)"
command="/usr/bin/gunicorn"
command_args="-b \${DINNER_BIND:-0.0.0.0}:\${DINNER_PORT:-8000} -w 1 --threads 4 --chdir $DEST app:app"
command_user="dinnerlog:dinnerlog"
command_background=true
pidfile="/run/dinner-log.pid"
output_log="/var/log/dinner-log.log"
error_log="/var/log/dinner-log.log"

depend() {
    need net
}

start_pre() {
    checkpath -f -o dinnerlog:dinnerlog /var/log/dinner-log.log
}
OLD
rm $DEST/COMMIT
rc-service $SERVICE restart >/dev/null || fail "the restart under the older init script failed"
for _ in $(seq 100); do curl -s -m 5 "$HEALTH" 2>/dev/null | grep -q '"status":"ok"' && break; sleep 0.2; done
[ "$(curl -s -m 5 "$HEALTH")" = '{"commit":null,"status":"ok"}' ] || fail "without COMMIT, $HEALTH answers '$(curl -s -m 5 "$HEALTH")'"
runs_from $DEST $DEST || fail "the plain install runs gunicorn with $(where)"
markers "the installer"
backup_job "the installer"
readme_commands $DEST
ok "the installer's service runs from $DEST and reported A; the nightly backup works"

step "1. adopt at A, over the running plain install"
cat >/etc/ha-deploy/projects.conf <<REG
$ID name="Dinner Log" mode=release repo=SDNick484/dinner-log src=$CHECKOUT dest=$DEST service=$SERVICE user=$SVC_USER health=$HEALTH
REG
/opt/ha-deploy/bin/ha-deploy-root sync-doas
as_deploy "ha-deploy manifest-check $CHECKOUT/deploy/app.toml --project $ID" || fail "deploy/app.toml is outside the registry pins"
as_deploy "ha-deploy adopt $ID --sha $A" || fail "adopt failed"
wait_commit "$A" || fail "health reports '$(health_commit)' after adopt, expected A"
[ "$(readlink -f $DEST/current)" = "$DEST/releases/$A" ] || fail "current points at $(readlink -f $DEST/current)"
runs_from $DEST/current "$DEST/releases/$A" || fail "after adopt gunicorn runs with $(where)"
[ "$(state 's["result"]')" = adopted ] || fail "state file result is $(state 's["result"]')"
markers adopt
backup_job adopt
[ "$(sed -n 1p $DEST/current/COMMIT)" = "$A" ] || fail "COMMIT in the release is not A"
[ ! -e $DEST/current/venv ] || fail "the release has a venv"
[ "$(holds $DEST/current/)" = ".ha-deploy COMMIT app.py backfill_thumbs.py backfill_uids.py backup.py deploy static templates " ] ||
	fail "the release holds: $(holds $DEST/current/)"
cmp -s /etc/init.d/$SERVICE $DEST/current/$INIT || fail "adopt did not install the release's init script"
cmp -s /etc/init.d/$SERVICE /src/$INIT || fail "/etc/init.d/$SERVICE is not $INIT after adopt"
ok "adopted: the service runs releases/A, health reports A, and the markers survive"

step "2. deploy B"
git_deploy "-C $WORK push -q $ORIGIN $B:refs/heads/main"
as_deploy "ha-deploy run $ID deploy" >/dev/null || fail "deploy of B failed"
wait_commit "$B" || fail "health reports '$(health_commit)', expected B"
runs_from $DEST/current "$DEST/releases/$B" || fail "after B gunicorn runs with $(where)"
[ "$(state '(s["result"], s["running"], s["previous"])')" = "('deployed', '$B', '$A')" ] || fail "state file after B: $(state 's')"
loose=$(find $DEST/releases $DEST/current ! -type l \( ! -user root -o -perm -0020 -o -perm -0002 \) | head -n 5)
[ -z "$loose" ] || fail "not root-owned, or writable by others, in a release: $loose"
markers "the deploy of B"
backup_job "the deploy of B"
ok "deployed B: health reports B from releases/B"

step "3. deploy C, which cannot start: the deployer must put B back"
git_deploy "-C $WORK push -q $ORIGIN $C:refs/heads/main"
if as_deploy "ha-deploy run $ID deploy" >/dev/null; then fail "deploy of C reported success"; fi
wait_commit "$B" || fail "health reports '$(health_commit)' after the rollback, expected B"
runs_from $DEST/current "$DEST/releases/$B" || fail "after the rollback gunicorn runs with $(where)"
[ "$(state 's["result"]')" = rolled_back ] || fail "state file result is $(state 's["result"]')"
[ "$(state '"'"$C"'" in s["bad"]')" = True ] || fail "C is not on the state file's bad list"
markers "the rollback"
backup_job "the rollback"
ok "C was rolled back: health reports B, C is marked bad, and the markers survive"

step "4. without what the plain install left in $DEST: a restart, the cron job, and then the installer again"
find $DEST -mindepth 1 -maxdepth 1 ! -name releases ! -name current ! -name vendor -exec rm -rf {} +
[ "$(dest_holds)" = "current releases vendor " ] || fail "$DEST holds: $(dest_holds)"
rc-service $SERVICE restart >/dev/null
wait_commit "$B" || fail "after a restart health reports '$(health_commit)', expected B"
runs_from $DEST/current "$DEST/releases/$B" || fail "after a restart gunicorn runs with $(where)"
markers "the cleanup"
backup_job "the cleanup"
readme_commands $DEST/current
ok "the service, the nightly backup, and the one-off commands need only $DEST/current"

before=$(releases_print)
pid=$(server_pid)
cp $CONF /tmp/conf.before
sh $SETUP >/tmp/setup-4.log 2>&1 || { cat /tmp/setup-4.log; fail "the installer failed on an adopted host"; }
grep -q 'deployed by ha-deploy' /tmp/setup-4.log || { cat /tmp/setup-4.log; fail "the installer did not say the app is deployed by ha-deploy"; }
[ "$(releases_print)" = "$before" ] || fail "the installer changed $DEST/releases or $DEST/current"
[ "$(dest_holds)" = "current releases vendor " ] || fail "the installer unpacked into $DEST: $(dest_holds)"
[ "$(stat -c '%U:%G %a' $DEST)" = "root:root 755" ] || fail "the installer left $DEST as $(stat -c '%U:%G %a' $DEST)"
cmp -s /etc/init.d/$SERVICE $DEST/current/$INIT || fail "the installer replaced the init script"
[ -n "$pid" ] && [ "$(server_pid)" = "$pid" ] || fail "the installer restarted the service"
cmp -s $CONF /tmp/conf.before || fail "the installer changed $CONF"
wait_commit "$B" || fail "after the installer health reports '$(health_commit)', expected B"
markers "the installer, on an adopted host,"
backup_job "the installer, on an adopted host,"
readme_commands $DEST/current
ok "the installer left the releases, the settings, the init script, and the running service alone"

rc-service $SERVICE stop >/dev/null
printf '\nALL OK\n'
