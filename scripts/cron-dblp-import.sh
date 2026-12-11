#!/usr/bin/env bash
# Bumps mongo/api memory, triggers a DBLP reimport, and shrinks both back
# down. Meant to run ON THE SERVER ITSELF via cron (no ssh/scp, unlike
# scripts/deploy-dblp-dump.sh's one-off manually-provided-dump flow) --
# api/src/admin.js's extractVenues now fetches the current month's dump
# directly from Dagstuhl's DROPS mirror on its own (see that file's
# dagstuhlDumpUrls; dblp.org itself is still blocked by Anubis anti-bot
# protection for a server-side fetch), so this script only has to trigger
# it and wait, the same way deploy-dblp-dump.sh's own tail half does.
#
# INSTALL (as root, so the `sudo docker` calls below never hit an
# interactive password prompt under cron):
#   sudo crontab -e
#   0 2 2,5,10 * * /home/ubuntu/rankme/scripts/cron-dblp-import.sh /home/ubuntu/rankme >> /var/log/rankme-dblp-cron.log 2>&1
# Check it is installed with `sudo crontab -l`: without that line nothing
# ever triggers the monthly update (the api has no scheduler of its own).
# Several days, not just the 2nd: Dagstuhl's "1st of the month" file is
# really put online a day or two later, mid-morning (Sept 2 11:48, Nov 3
# 09:01, Dec 2 08:40 UTC in 2026), so a single 02:00 run on the 2nd missed
# it every time. The pre-check below makes a run with nothing new to import
# exit without restarting anything; 02:00 keeps the import off-peak.
#
# USAGE:
#   ./scripts/cron-dblp-import.sh [remote-app-dir] [api-container-name]

set -euo pipefail

# Defaults to the checkout this script lives in: under root's crontab
# $HOME is /root, so the old "$HOME/rankme" default pointed nowhere.
REMOTE_DIR="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
API_CONTAINER="${2:-rankme-api-1}"
MONGO_CONTAINER="rankme-mongo-1"  # same project-name-based convention as API_CONTAINER's default

POLL_INTERVAL_S=15
POLL_TIMEOUT_S=2700  # 45 minutes -- a two-month incremental update took ~25 min (2026-11-13)

# See scripts/deploy-dblp-dump.sh's RESOURCE BUMP comment for why these
# bumps exist and how these specific values were chosen.
MONGO_IMPORT_CACHE_GB=1
# 3G, not the old 1536M: docker-compose.prod.yml's own default limit has
# since been raised to 3G, so 1536M here *halved* mongo for the import, and
# mongod got OOM-killed scanning ~530k touched articles in venueLookup
# (2026-11-13). Never set this below the compose default.
MONGO_IMPORT_MEMORY_LIMIT=3G
API_IMPORT_MEMORY_LIMIT=2G

log() { echo "[$(date -Is)] $*"; }
STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# Pre-check, before restarting anything: is this month's Dagstuhl dump
# online, and is it not already the one being served? Same URL as
# api/src/admin.js's dagstuhlDumpUrls.
SNAPSHOT_ID="$(date -u +%Y-%m)"
MD5_URL="https://drops.dagstuhl.de/storage/artifacts/dblp/xml/$(date -u +%Y)/dblp-${SNAPSHOT_ID}-01.xml.gz.md5"
REMOTE_MD5="$(curl -sf --max-time 60 "$MD5_URL" | awk '{print tolower($1)}' || true)"
if ! [[ "$REMOTE_MD5" =~ ^[0-9a-f]{32}$ ]]; then
  if [ "$(date -u +%-d)" -lt 10 ]; then
    log "==> Dagstuhl has not published the ${SNAPSHOT_ID} dump yet ($MD5_URL); nothing to do, the next scheduled run will retry."
    exit 0
  fi
  log "==> Dagstuhl still has no ${SNAPSHOT_ID} dump on the last scheduled day ($MD5_URL): the site keeps last month's data." >&2
  exit 1
fi
SERVED_MD5="$(curl -sk --max-time 30 --resolve rankme.fr:443:127.0.0.1 https://rankme.fr/api/dblp/status | grep -o '"version":"[0-9a-f]*"' | cut -d'"' -f4 || true)"
if [ "$REMOTE_MD5" = "$SERVED_MD5" ]; then
  log "==> The ${SNAPSHOT_ID} dump ($REMOTE_MD5) is already imported; nothing to do."
  exit 0
fi
log "==> New ${SNAPSHOT_ID} dump on Dagstuhl ($REMOTE_MD5, serving ${SERVED_MD5:-none}): importing."

log "==> Bumping mongo to ${MONGO_IMPORT_CACHE_GB}GB cache / ${MONGO_IMPORT_MEMORY_LIMIT} limit, and api to ${API_IMPORT_MEMORY_LIMIT}, for the import"
(cd "$REMOTE_DIR" && sudo env MONGO_CACHE_GB=$MONGO_IMPORT_CACHE_GB MONGO_MEMORY_LIMIT=$MONGO_IMPORT_MEMORY_LIMIT API_MEMORY_LIMIT=$API_IMPORT_MEMORY_LIMIT docker compose -f docker-compose.prod.yml up -d mongo api)

shrink_back() {
  # The restart below recreates the api container, which throws away its
  # logs -- keep the import's own output (and any error) in this log first.
  log "==> api logs for this run (before the container is recreated)"
  sudo docker logs --since "$STARTED_AT" "$API_CONTAINER" 2>&1 | grep -vE 'Download: |Progression|: [0-9]+%$' | tail -60 || true
  log "==> Shrinking mongo and api back to docker-compose.prod.yml's own defaults"
  (cd "$REMOTE_DIR" && sudo docker compose -f docker-compose.prod.yml up -d mongo api) \
    || echo "WARNING: failed to shrink mongo/api back down -- check them manually" >&2
}
# Runs on every exit path (success, timeout, or an earlier command failing
# under set -e) so the bump never lingers as a standing reservation.
trap shrink_back EXIT

log "==> Waiting for mongo and api to report healthy after the restart"
for container in "$MONGO_CONTAINER" "$API_CONTAINER"; do
  health=""
  for _ in $(seq 1 20); do
    health="$(sudo docker inspect --format '{{.State.Health.Status}}' "$container" 2>/dev/null || true)"
    [ "$health" = "healthy" ] && break
    sleep 3
  done
  if [ "$health" != "healthy" ]; then
    echo "$container did not report healthy in time (last status: ${health:-unknown})" >&2
    exit 1
  fi
done

ADMIN_TOKEN="$(grep -m1 '^ADMIN_TOKEN=' "$REMOTE_DIR/.env" | cut -d= -f2-)"
if [ -z "$ADMIN_TOKEN" ]; then
  echo "Could not read ADMIN_TOKEN from $REMOTE_DIR/.env" >&2
  exit 1
fi

# https://rankme.fr pinned to 127.0.0.1 with --resolve, not plain
# http://localhost: the edge proxy (Caddy, repository reveillere/vps-edge) owns 443 and
# routes by host name, so the request must carry rankme.fr as Host/SNI to
# reach rankme at all, and plain http would only get Caddy's redirect to
# https back (curl treats that as success, silently). --resolve keeps the
# traffic on the loopback instead of going out through public DNS. -k is
# a safety net only: the certificate does match rankme.fr.
log "==> Triggering the import (POST /api/admin/venues -- extractVenues fetches this month's Dagstuhl dump itself)"
curl -sk --resolve rankme.fr:443:127.0.0.1 'https://rankme.fr/api/admin/venues' -H "X-Admin-Token: $ADMIN_TOKEN"
echo

log "==> Polling /api/dblp/status (every ${POLL_INTERVAL_S}s, up to ${POLL_TIMEOUT_S}s)"
elapsed=0
while [ "$elapsed" -lt "$POLL_TIMEOUT_S" ]; do
  body="$(curl -sk --resolve rankme.fr:443:127.0.0.1 https://rankme.fr/api/dblp/status)"
  log "  $body"
  case "$body" in
    *'"ready":true'*)
      # ready:true only says the api is serving *a* dump again -- possibly
      # still the old one. lastAttempt (written before ready flips back to
      # true, see admin.js extractVenues) says what this run actually did.
      case "$body" in
        *'"outcome":"updated"'*)    log "==> Import finished: new dump imported."; exit 0 ;;
        *'"outcome":"up-to-date"'*) log "==> Nothing to do: this month's dump is already imported."; exit 0 ;;
        *)
          log "==> The update did NOT happen (see lastAttempt above)." >&2
          echo "    sudo docker logs --tail 100 $API_CONTAINER" >&2
          exit 1
          ;;
      esac
      ;;
  esac
  sleep "$POLL_INTERVAL_S"
  elapsed=$((elapsed + POLL_INTERVAL_S))
done

log "==> Timed out after ${POLL_TIMEOUT_S}s waiting for readiness." >&2
echo "    Check the api container's own logs for the actual error:" >&2
echo "    sudo docker logs --tail 100 $API_CONTAINER" >&2
exit 1
