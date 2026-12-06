#!/usr/bin/env bash
# Timed restore drill on the drill environment (Task 5). It writes test records, causes an
# incident (someone drops the enrollments table), restores the database to the second before it,
# points the portal at the copy and measures:
#   RTO = incident -> portal working again on the restored data
#   RPO = newest record before the incident - newest record in the restored copy
#
#   restore-drill.sh [--write-seconds 120]
#
# Needs: infra/up.sh drill run with DRILL_PROFILES=staging (the writer creates users through the
# staging tools), Docker (for the mysql client), az, jq, curl. Never point it at production.
set -euo pipefail
# The Azure CLI installs any extension a command needs and then runs it, instead of stopping to ask
export AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt AZURE_EXTENSION_RUN_AFTER_DYNAMIC_INSTALL=true

RG="unicloud-drill-rg"; APP="unicloud-portal"; WRITE_SECONDS=120
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rg) RG="$2"; shift 2 ;;
    --write-seconds) WRITE_SECONDS="$2"; shift 2 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
[[ "$RG" != "unicloud-rg" ]] || { echo "This drill destroys data. It never runs on production." >&2; exit 1; }

cd "$(dirname "$0")/../.."
WORK=$(mktemp -d)
now() { date -u +%Y-%m-%dT%H:%M:%S+00:00; }
T0=$SECONDS
log() { printf '[%5ds] %s\n' $((SECONDS - T0)) "$*"; }

KV=$(az keyvault list -g "$RG" --query "[?tags.project=='unicloud'].name | [0]" -o tsv)
PASS=$(az keyvault secret show --vault-name "$KV" -n mysql-admin-password --query value -o tsv)
DB_URL=$(az keyvault secret show --vault-name "$KV" -n db-url --query value -o tsv)
HOST=$(sed -E 's#jdbc:mysql://([^:/]+).*#\1#' <<< "$DB_URL")
SERVER="${HOST%%.*}"
ADMIN=$(sed -E 's#.*[?&]user=([^&]+).*#\1#' <<< "$DB_URL")
APP_URL="https://$(az containerapp show -n "$APP" -g "$RG" --query properties.configuration.ingress.fqdn -o tsv)"
IMAGE=$(az containerapp show -n "$APP" -g "$RG" --query "properties.template.containers[0].image" -o tsv)
MYIP=$(curl -fsS https://api.ipify.org)
log "Drill on $RG: server $SERVER, app $APP_URL"
docker image inspect mysql:8.4 > /dev/null 2>&1 || docker pull -q mysql:8.4 > /dev/null   # the mysql client

RULED=()
allow_me() {   # server: lets this machine reach it for the checks
  az mysql flexible-server firewall-rule create -g "$RG" -n "$1" --rule-name drill-operator \
    --start-ip-address "$MYIP" --end-ip-address "$MYIP" -o none
  RULED+=("$1")
}
cleanup() {
  for s in "${RULED[@]}"; do
    az mysql flexible-server firewall-rule delete -g "$RG" -n "$s" --rule-name drill-operator --yes -o none 2> /dev/null || true
  done
  rm -rf "$WORK"
}
trap cleanup EXIT
sql() {   # host, statement -> tab-separated rows
  docker run --rm -e MYSQL_PWD="$PASS" mysql:8.4 mysql --host "$1" --user "$ADMIN" \
    --ssl-mode=REQUIRED -N -B -e "$2" unicloud
}
state() {   # host -> "users max_id newest_created_at enrollments"
  sql "$1" "SELECT (SELECT COUNT(*) FROM users), (SELECT MAX(id) FROM users),
                   (SELECT DATE_FORMAT(MAX(created_at), '%Y-%m-%dT%H:%i:%s.%f') FROM users),
                   (SELECT COUNT(*) FROM enrollments)"
}
allow_me "$SERVER"

# ---------------------------------------------------------------- 1. a writer creates records
log "Writer: one new user every 2 s for $WRITE_SECONDS s (POST /api/v1/staging/users)"
TAG="w$(date +%s)"
writer() {   # stops when $WORK/stop appears, after the request in flight has finished
  local n=0 code
  while [[ ! -f "$WORK/stop" ]]; do
    n=$((n + 1))
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H 'Content-Type: application/json' \
      -d "{\"email\":\"drill-${TAG}-${n}@drill.example.org\",\"password\":\"Drill-pass-123\",\"firstName\":\"Drill\",\"lastName\":\"Writer${n}\",\"role\":\"ADMIN\"}" \
      "$APP_URL/api/v1/staging/users" || true)
    echo "$(date -u +%FT%T.%3N) $n ${code:-000}" >> "$WORK/written.txt"
    sleep 2
  done
}
writer & WRITER=$!
sleep "$WRITE_SECONDS"
written_ok=$(awk '$3 ~ /^2/' "$WORK/written.txt" | wc -l)
[[ "$written_ok" -gt 0 ]] || { kill "$WRITER"; echo "The writer created nothing: is DRILL_PROFILES=staging set on the drill?" >&2; exit 1; }

# ---------------------------------------------------------------- 2. the incident
# The writer finishes its last request first, so the state read next is the last one before the incident
touch "$WORK/stop"; wait "$WRITER" 2> /dev/null || true
read -r EXP_USERS EXP_MAX EXP_NEWEST EXP_ENR <<< "$(state "$HOST")"
RESTORE_POINT=$(now); sleep 2
T_INCIDENT=$SECONDS
log "INCIDENT at $(now): DROP TABLE enrollments (restore point: $RESTORE_POINT)"
sql "$HOST" "DROP TABLE enrollments"
log "Expected (last state before the incident): users=$EXP_USERS max_id=$EXP_MAX newest=$EXP_NEWEST enrollments=$EXP_ENR"
curl -s -o /dev/null -w "Portal right after the incident: /login answers %{http_code}\n" --max-time 10 "$APP_URL/login" || true

# ---------------------------------------------------------------- 3. point-in-time restore to a new server
NEW_SERVER="${SERVER:0:50}-r$(date -u +%H%M%S)"
T_RESTORE=$SECONDS
args=(-g "$RG" -n "$NEW_SERVER" --source-server "$SERVER" --restore-time "$RESTORE_POINT" -o none)
for attempt in $(seq 1 10); do
  log "Restoring $SERVER -> $NEW_SERVER to $RESTORE_POINT (attempt $attempt)"
  if az mysql flexible-server restore "${args[@]}" 2> "$WORK/restore.err"; then break; fi
  # A point newer than the last 5-minute log backup is not restorable yet: wait and retry
  cat "$WORK/restore.err" >&2
  [[ $attempt -eq 10 ]] && exit 1
  sleep 60
done
T_RESTORED=$SECONDS
log "Restore finished in $((T_RESTORED - T_RESTORE)) s"
NEW_HOST=$(az mysql flexible-server show -g "$RG" -n "$NEW_SERVER" --query fullyQualifiedDomainName -o tsv)
az mysql flexible-server firewall-rule create -g "$RG" -n "$NEW_SERVER" --rule-name AllowAzureServices \
  --start-ip-address 0.0.0.0 --end-ip-address 0.0.0.0 -o none 2> /dev/null || true
allow_me "$NEW_SERVER"

# ---------------------------------------------------------------- 4. point the portal at the copy
az keyvault secret set --vault-name "$KV" -n db-url -o none \
  --value "jdbc:mysql://${NEW_HOST}:3306/unicloud?user=${ADMIN}&password=${PASS}&sslMode=REQUIRED"
log "db-url now points at $NEW_HOST; starting a revision that reads it"
infra/azure/deploy-revision.sh --rg "$RG" --app "$APP" --image "$IMAGE" \
  --suffix "restore-$(date -u +%H%M%S)" --canary 0 --bake-seconds 0
T_REPOINTED=$SECONDS

# ---------------------------------------------------------------- 5. portal working on restored data?
EMAIL=$(sql "$NEW_HOST" "SELECT email FROM users WHERE email LIKE 'drill-${TAG}-%' ORDER BY id DESC LIMIT 1")
for attempt in $(seq 1 30); do
  jar="$WORK/cookies"; rm -f "$jar"
  csrf=$(curl -fsS -c "$jar" -b "$jar" "$APP_URL/login" | sed -n 's/.*name="csrf" value="\([^"]*\)".*/\1/p' | head -1 || true)
  signin=$(curl -s -o /dev/null -w '%{http_code}' -c "$jar" -b "$jar" -X POST "$APP_URL/login" \
    --data-urlencode "csrf=$csrf" --data-urlencode "email=$EMAIL" --data-urlencode "password=Drill-pass-123" || true)
  me=$(curl -s -o /dev/null -w '%{http_code}' -b "$jar" "$APP_URL/api/v1/portal/me" || true)
  # 302 = signed in with a user that exists only in the restored data; 403 = it must change its password first
  [[ "$signin" == "302" && ( "$me" == "200" || "$me" == "403" ) ]] && break
  [[ $attempt -eq 30 ]] && { echo "The portal did not work on the restored data within 5 minutes" >&2; exit 1; }
  sleep 10
done
T_WORKING=$SECONDS
read -r GOT_USERS GOT_MAX GOT_NEWEST GOT_ENR <<< "$(state "$NEW_HOST")"
log "Portal works on the copy: $EMAIL signed in, /api/v1/portal/me answered $me"

# ---------------------------------------------------------------- 6. report
to_epoch() { date -u -d "$1" +%s.%N 2> /dev/null || echo 0; }
RPO=$(awk -v a="$(to_epoch "$EXP_NEWEST")" -v b="$(to_epoch "$GOT_NEWEST")" 'BEGIN {printf "%.1f", a - b}')
cat <<EOF | tee "drill-report-$(date -u +%Y%m%d-%H%M).md"

## Restore drill (dropped table), $(date -u +%F)

| Step | Seconds |
| --- | --- |
| Incident to restore start | $((T_RESTORE - T_INCIDENT)) |
| Point-in-time restore (new server) | $((T_RESTORED - T_RESTORE)) |
| Point the portal at the copy (new revision) | $((T_REPOINTED - T_RESTORED)) |
| Check sign-in and data | $((T_WORKING - T_REPOINTED)) |
| **RTO: incident to working portal** | **$((T_WORKING - T_INCIDENT))** |

| Data | Before the incident (expected) | Restored copy |
| --- | --- | --- |
| Users | $EXP_USERS | $GOT_USERS |
| Highest user id | $EXP_MAX | $GOT_MAX |
| Newest record (UTC) | $EXP_NEWEST | $GOT_NEWEST |
| Enrollments | $EXP_ENR | $GOT_ENR |

**RPO measured: ${RPO} s** of records lost (newest expected minus newest restored); $((EXP_USERS - GOT_USERS)) users missing.
Writer requests that succeeded: $written_ok. Restored server: $NEW_SERVER (delete it with infra/down.sh drill).
EOF