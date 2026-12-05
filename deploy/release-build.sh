#!/bin/sh
# Build one release for ha-deploy's release mode (deploy/app.toml names this as `build`).
# Not deploy/build.sh: that one builds the one-file installer.
#
# ha-deploy runs it as the unprivileged deploy-build user, in a read-only export of the commit,
# with only PATH, HOME, HADEPLOY_OUT, and HADEPLOY_SHA set. Everything the app needs to run goes
# into $HADEPLOY_OUT, which ha-deploy then installs as /opt/dinner-log/releases/<sha> and stamps
# with COMMIT (what /healthz reports). This script must not write COMMIT itself.
#
# There is no venv: the service runs Alpine's gunicorn and py3-* packages (apk_packages in
# deploy/app.toml), so a release is the app's own files and nothing else. Which files is the
# installer's own list (APP_FILES in deploy/install-alpine.sh), read from there, so a release
# and a plain install cannot come to hold different sets.
set -eu
: "${HADEPLOY_OUT:?run by ha-deploy, or set HADEPLOY_OUT to an empty directory}"
cd "$(dirname "$0")/.."
APP_FILES=$(sed -n 's/^APP_FILES="\(.*\)"$/\1/p' deploy/install-alpine.sh)
[ -n "$APP_FILES" ] || { echo "No APP_FILES=\"...\" line in deploy/install-alpine.sh; nothing built." >&2; exit 1; }
# shellcheck disable=SC2086  # APP_FILES is a list of names without spaces
cp -R $APP_FILES "$HADEPLOY_OUT/"
find "$HADEPLOY_OUT" \( -name __pycache__ -o -name '*.pyc' \) -prune -exec rm -rf {} +
