#!/bin/bash
# Activates a Clip release uploaded to /var/www/clip/ci-incoming/<release-id> (by CI as `clip-deploy`, or by
# infra/deploy.sh release). Installed as root at /usr/local/sbin/clip-activate-incoming; `clip-deploy` may run only
# this command through sudo (infra/setup-deploy-user.sh).
#   clip-activate-incoming <release-id>
# One activation at a time (flock). The upload moves to a root-owned directory, is rejected if it holds links or
# special files or misses a bundle, gets `pnpm install --prod` for the server and worker (run as the app user, never
# as root), then replaces app/ (the previous one kept as app.prev). clip-server restarts and must answer /healthz
# within 20 s, otherwise app.prev comes back and the script exits 1 (the worker keeps running the previous code).
# Then clip-worker restarts.
# The release never changes the host: systemd units, the nginx site and this script itself are installed only by
# `infra/deploy.sh setup` from an admin machine. A release whose units or nginx site differ from the installed ones
# gets a warning, and its code is activated anyway.
set -euo pipefail
ROOT=/var/www/clip
PORT=4840
PNPM="npx --yes pnpm@11.9.0"
ID="${1:?usage: clip-activate-incoming <release-id>}"
[[ "$ID" =~ ^[0-9]{8}-[0-9]{6}-[0-9a-f]{12}$ ]] || { echo "bad release id" >&2; exit 2; }
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }

# One activation at a time: a CI deploy and a manual release from a dev machine may meet.
exec 9>/run/clip-activate.lock
flock -w 600 9 || { echo "another activation still holds /run/clip-activate.lock" >&2; exit 1; }

[ -s /etc/clip/production.env ] || { echo "no /etc/clip/production.env: run setup and write it first" >&2; exit 1; }
SRC="$ROOT/ci-incoming/$ID"
NEW="$ROOT/incoming"
[ -d "$SRC" ] && [ ! -L "$SRC" ] || { echo "incoming release $ID missing" >&2; exit 2; }

rm -rf "$NEW"
mv "$SRC" "$NEW"
chown -R root:root "$NEW"
reject() {
	rm -rf "$NEW"
	echo "incoming release $ID $1" >&2
	exit 2
}
[ -z "$(find "$NEW" ! -type f ! -type d -print -quit)" ] || reject "has links or special files"
for f in pnpm-lock.yaml apps/server/dist/server.mjs apps/worker/dist/main.mjs apps/worker/dist/cleanup.mjs apps/web/dist/index.html; do
	[ -f "$NEW/$f" ] || reject "has no $f"
done
printf '%s\n' "$ID" >"$NEW/apps/web/dist/RELEASE"

export PATH=/opt/node22/bin:$PATH
# Install scripts of the dependencies run as the app user, which runs this code anyway, in a throwaway home.
chown -R clip:clip "$NEW"
INSTALL_HOME="$(mktemp -d)"
chown clip:clip "$INSTALL_HOME"
runuser -u clip -- env HOME="$INSTALL_HOME" npm_config_cache="$INSTALL_HOME/npm" PATH="$PATH" \
	sh -c "cd '$NEW' && $PNPM install --prod --frozen-lockfile --filter '@clip/server...' --filter '@clip/worker...' --reporter=silent"
rm -rf "$INSTALL_HOME"
chown -R root:clip "$NEW" && chmod -R g+rX,o-rwx "$NEW"
cd "$ROOT"
rm -rf app.prev
if [ -d app ]; then mv app app.prev; fi
mv incoming app

# Host files come only from `infra/deploy.sh setup`: here they are compared, never installed.
host_drift=0
for unit in app/infra/systemd/*; do
	cmp -s "$unit" "/etc/systemd/system/$(basename "$unit")" || { echo "warning: $(basename "$unit") differs from the installed unit" >&2; host_drift=1; }
done
cmp -s app/infra/nginx/clip.hoandat.com.conf /etc/nginx/conf.d/clip.hoandat.com.conf ||
	{ echo "warning: the nginx site differs from the installed one" >&2; host_drift=1; }
if [ "$host_drift" = 1 ]; then echo "warning: run infra/deploy.sh setup from an admin machine to install them" >&2; fi

healthy() {
	for _ in $(seq 1 20); do
		curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null && return 0
		sleep 1
	done
	return 1
}
systemctl enable clip-server clip-worker >/dev/null
systemctl restart clip-server
if ! healthy; then
	journalctl -u clip-server -n 40 --no-pager || true
	if [ -d app.prev ]; then
		echo "healthz failed: switching back to the previous release" >&2
		rm -rf app.failed && mv app app.failed && mv app.prev app
		systemctl restart clip-server
		if healthy; then echo "previous release is back and healthy" >&2; else echo "previous release is not healthy either" >&2; fi
	fi
	# The worker was not restarted: it still runs the previous code.
	exit 1
fi
# The worker puts the job in hand back in the queue and restarts (KillMode=mixed, TimeoutStopSec).
systemctl restart clip-worker
systemctl is-active clip-worker >/dev/null
echo "healthz ok: clip.hoandat.com now serves $ID"
