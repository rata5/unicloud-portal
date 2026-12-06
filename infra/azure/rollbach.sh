#!/usr/bin/env bash
# Puts the previous revision back on 100% of the traffic and prints how long it took (Task 2).
#
#   rollback.sh --rg unicloud-rg --app unicloud-portal              # to the previous revision, if still running
#   rollback.sh --rg unicloud-rg --app unicloud-portal --to <name>  # to a named revision
#
# Within the bake time (or after --keep-previous) the previous revision is still running and the
# switch takes seconds. Later it is inactive: name it with --to (the release summary and the
# list this script prints show it); the script activates it first, which takes about a start.
# The database is not rolled back; that is why migrations must keep the previous version working.
set -euo pipefail
# The Azure CLI installs any extension a command needs and then runs it, instead of stopping to ask
export AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt AZURE_EXTENSION_RUN_AFTER_DYNAMIC_INSTALL=true

RG=""; APP=""; TARGET=""; KEEP_BAD=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rg) RG="$2"; shift 2 ;;
    --app) APP="$2"; shift 2 ;;
    --to) TARGET="$2"; shift 2 ;;
    --keep-bad) KEEP_BAD=true; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$RG" && -n "$APP" ]] || { echo "--rg and --app are required" >&2; exit 2; }
ca() { az containerapp "$@" -n "$APP" -g "$RG"; }
T0=$SECONDS
log() { printf '[%4ds] %s\n' $((SECONDS - T0)) "$*"; }

APP_URL="https://$(ca show --query properties.configuration.ingress.fqdn -o tsv)"
BAD=$(ca revision list --query "sort_by([?properties.trafficWeight > \`0\`], &properties.trafficWeight)[-1].name" -o tsv)
log "Live now: $BAD, version $(curl -fsS --max-time 5 "$APP_URL/health" | jq -r .version 2> /dev/null || echo unknown)"

if [[ -z "$TARGET" ]]; then
  # The previous revision while it still runs: active, with no traffic
  TARGET=$(ca revision list --query "reverse(sort_by([?properties.active && properties.trafficWeight == \`0\`], &properties.createdTime))[0].name" -o tsv)
  if [[ -z "$TARGET" || "$TARGET" == "$BAD" ]]; then
    echo "No previous revision is still running. Pick one and run again with --to <revision>:" >&2
    ca revision list --all -o table \
      --query "reverse(sort_by(@, &properties.createdTime))[:8].{revision:name, created:properties.createdTime, active:properties.active, image:properties.template.containers[0].image}" >&2
    exit 1
  fi
fi
[[ "$TARGET" != "$BAD" ]] || { echo "$TARGET is already live" >&2; exit 1; }
log "Rolling back to $TARGET"

active=$(ca revision show --revision "$TARGET" --query properties.active -o tsv)
if [[ "$active" != "true" ]]; then
  log "$TARGET is inactive; activating it"
  ca revision activate --revision "$TARGET" -o none
  for attempt in $(seq 1 60); do
    health=$(ca revision show --revision "$TARGET" --query properties.healthState -o tsv)
    [[ "$health" == "Healthy" ]] && break
    [[ $attempt -eq 60 ]] && { echo "$TARGET did not become healthy in 10 minutes; traffic stays on $BAD" >&2; exit 1; }
    sleep 10
  done
  log "$TARGET is healthy"
fi

t=$SECONDS
ca ingress traffic set --revision-weight "$TARGET=100" -o none
SWITCH=$((SECONDS - t))
log "Traffic switched in $SWITCH s"

for attempt in $(seq 1 30); do
  served=$(curl -fsS --max-time 5 "$APP_URL/" | jq -r .replica 2> /dev/null || true)
  [[ "$served" == "$TARGET"* ]] && break
  sleep 2
done
log "Answers now come from ${served:-?}, version $(curl -fsS --max-time 5 "$APP_URL/health" | jq -r .version 2> /dev/null || echo unknown)"

if [[ "$KEEP_BAD" != "true" ]]; then
  ca revision deactivate --revision "$BAD" -o none || true
  log "Deactivated $BAD (activate it again to investigate: az containerapp revision activate)"
fi
log "Rollback done: $((SECONDS - T0)) s in total, of which $SWITCH s for the traffic switch"