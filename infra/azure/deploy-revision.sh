#!/usr/bin/env bash
# Blue-green release for the container app (Task 2). The live revision keeps 100% of the traffic
# while the new one starts; the new one gets traffic only after Azure's probes say it is healthy
# and the smoke tests pass on its own address; then a canary share, then everything. Any failure
# before the end of the bake time sends the traffic back to the previous revision, which is still
# running, so the way back takes seconds.
#
#   deploy-revision.sh --rg unicloud-rg --app unicloud-portal --image ghcr.io/...@sha256:... \
#       --suffix c1a2b3c4-1 [--expect-version <sha>] [--canary 20] [--canary-seconds 60] \
#       [--bake-seconds 300] [--set-env NAME=value ...] [--no-auto-rollback] [--keep-previous]
#   deploy-revision.sh --rg ... --app ... --promote <existing revision>      (used by infra/up.sh)
set -euo pipefail
# The Azure CLI installs any extension a command needs and then runs it, instead of stopping to ask
export AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt AZURE_EXTENSION_RUN_AFTER_DYNAMIC_INSTALL=true

RG=""; APP=""; IMAGE=""; PROMOTE=""; SUFFIX=""; EXPECT_VERSION=""
CANARY=20; CANARY_SECONDS=60; BAKE_SECONDS=300; AUTO_ROLLBACK=true; MAX_P95_MS=2000; KEEP_PREVIOUS=false
ENV_VARS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rg) RG="$2"; shift 2 ;;
    --app) APP="$2"; shift 2 ;;
    --image) IMAGE="$2"; shift 2 ;;
    --promote) PROMOTE="$2"; shift 2 ;;
    --suffix) SUFFIX="$2"; shift 2 ;;
    --expect-version) EXPECT_VERSION="$2"; shift 2 ;;
    --canary) CANARY="$2"; shift 2 ;;
    --canary-seconds) CANARY_SECONDS="$2"; shift 2 ;;
    --bake-seconds) BAKE_SECONDS="$2"; shift 2 ;;
    --max-p95-ms) MAX_P95_MS="$2"; shift 2 ;;
    --set-env) ENV_VARS+=("$2"); shift 2 ;;
    --no-auto-rollback) AUTO_ROLLBACK=false; shift ;;
    --keep-previous) KEEP_PREVIOUS=true; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$RG" && -n "$APP" ]] || { echo "--rg and --app are required" >&2; exit 2; }
[[ -n "$IMAGE" || -n "$PROMOTE" ]] || { echo "Give --image or --promote" >&2; exit 2; }

SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
T0=$SECONDS
log() { printf '[%4ds] %s\n' $((SECONDS - T0)) "$*"; }
ca() { az containerapp "$@" -n "$APP" -g "$RG"; }

# Blue-green with a canary needs Multiple revision mode. Express environments, where Microsoft
# moved production, only run Single mode, which can't split traffic: release-single.sh releases
# there with Azure's own switch, which moves the traffic once the new revision is ready.
mode=$(ca show --query properties.configuration.activeRevisionsMode -o tsv)
if [[ "${mode,,}" != "multiple" ]]; then
  [[ -z "$PROMOTE" ]] || { echo "--promote needs Multiple revision mode; $APP is in '$mode'" >&2; exit 2; }
  opts=(--rg "$RG" --app "$APP" --image "$IMAGE" --suffix "$SUFFIX" --expect-version "$EXPECT_VERSION" --bake-seconds "$BAKE_SECONDS")
  [[ "$AUTO_ROLLBACK" == "true" ]] || opts+=(--no-auto-rollback)
  for e in "${ENV_VARS[@]}"; do opts+=(--set-env "$e"); done
  exec bash "$(dirname "$0")/release-single.sh" "${opts[@]}"
fi

APP_URL="https://$(ca show --query properties.configuration.ingress.fqdn -o tsv)"

# ---------------------------------------------------------------- 1. pin the traffic to the live revision
LIVE=$(ca revision list --query "sort_by([?properties.trafficWeight > \`0\`], &properties.trafficWeight)[-1].name" -o tsv)
[[ -n "$LIVE" ]] || LIVE=$(ca show --query properties.latestReadyRevisionName -o tsv)
log "Live revision: $LIVE ($APP_URL)"
ca ingress traffic set --revision-weight "$LIVE=100" -o none

# ---------------------------------------------------------------- 2. start the new revision with no traffic
if [[ -n "$IMAGE" ]]; then
  [[ -n "$SUFFIX" ]] || SUFFIX="r$(date -u +%m%d%H%M%S)"
  NEW="${APP}--${SUFFIX}"
  log "Starting $NEW from $IMAGE"
  args=(--image "$IMAGE" --revision-suffix "$SUFFIX" -o none)
  [[ ${#ENV_VARS[@]} -gt 0 ]] && args+=(--set-env-vars "${ENV_VARS[@]}")
  ca update "${args[@]}"
else
  NEW="$PROMOTE"
  log "Promoting the existing revision $NEW"
fi
if [[ "$NEW" == "$LIVE" ]]; then
  log "$NEW already has the traffic. Nothing to do."
  exit 0
fi

rollback() {
  local reason="$1" t=$SECONDS
  log "ROLLBACK: $reason"
  ca ingress traffic set --revision-weight "$LIVE=100" -o none
  log "All traffic is back on $LIVE ($((SECONDS - t)) s to switch)"
  ca revision deactivate --revision "$NEW" -o none || true
  echo "### Rolled back: $reason" >> "$SUMMARY"
  echo "Traffic back on \`$LIVE\` in $((SECONDS - t)) s; \`$NEW\` deactivated." >> "$SUMMARY"
  exit 1
}

# ---------------------------------------------------------------- 3. wait for Azure's probes
T_CREATED=$SECONDS
for attempt in $(seq 1 60); do
  state=$(ca revision show --revision "$NEW" \
    --query "[properties.provisioningState, properties.healthState, properties.runningState, properties.replicas]" -o tsv | tr '\n\t' '  ')
  read -r prov health running replicas <<< "$state"
  log "  $NEW: provisioning=$prov health=$health running=$running replicas=$replicas"
  if [[ "$prov" == "Provisioned" && "$health" == "Healthy" ]]; then break; fi
  if [[ "$prov" == "Failed" ]]; then
    ca revision deactivate --revision "$NEW" -o none || true
    echo "$NEW failed to provision; the traffic never left $LIVE." >&2
    exit 1
  fi
  if [[ $attempt -eq 60 ]]; then
    ca revision deactivate --revision "$NEW" -o none || true
    echo "$NEW was not healthy within 10 minutes; the traffic never left $LIVE." >&2
    exit 1
  fi
  sleep 10
done
T_READY=$SECONDS
log "Healthy after $((T_READY - T_CREATED)) s"

# ---------------------------------------------------------------- 4. smoke tests on the new revision's own address
NEW_URL="https://$(ca revision show --revision "$NEW" --query properties.fqdn -o tsv)"
check() {   # name, path, accepted status regex, [body must contain]
  local code body
  for try in 1 2 3; do
    body=$(curl -sS --max-time 10 -w '\n%{http_code}' "$NEW_URL$2" || true)
    code=$(tail -n1 <<< "$body")
    if [[ "$code" =~ ^($3)$ ]] && { [[ -z "${4:-}" ]] || grep -q "$4" <<< "$body"; }; then
      log "  smoke ok   $1 ($2 -> $code)"; return 0
    fi
    sleep 3
  done
  log "  smoke FAIL $1 ($2 -> $code)"; return 1
}
smoke_ok=true
check "version"   "/health" "200" "${EXPECT_VERSION}" || smoke_ok=false
check "replica"   "/"       "200"                     || smoke_ok=false
check "sign-in"   "/login"  "200"                     || smoke_ok=false
check "sso"       "/.well-known/openid-configuration" "200" || smoke_ok=false
check "api guard" "/api/v1/portal/me" "401|403|302"   || smoke_ok=false
if [[ "$smoke_ok" != "true" ]]; then
  if [[ "$AUTO_ROLLBACK" == "true" ]]; then rollback "smoke tests failed on $NEW_URL"; fi
  log "Smoke tests failed, but --no-auto-rollback is set: continuing on purpose (demo)"
fi
# Warm every replica up (templates, JIT), so a cold first request does not look like a slow release
for i in $(seq 1 10); do curl -s -o /dev/null --max-time 10 "$NEW_URL/login" || true; done

# ---------------------------------------------------------------- 5. canary: a share of real traffic
probe_loop() {   # seconds -> prints "code seconds served-by" lines for the main address
  local until=$((SECONDS + $1)) out served
  while [[ $SECONDS -lt $until ]]; do
    rm -f "$WORK/headers"
    out=$(curl -s -o /dev/null -D "$WORK/headers" --max-time 10 -w '%{http_code} %{time_total}' "$APP_URL/login" || true)
    [[ -n "$out" ]] || out="000 10"
    served=""
    [[ -s "$WORK/headers" ]] &&
      served=$(tr -d '\r' < "$WORK/headers" | awk -F': ' 'tolower($1) == "x-served-by" {print $2}' | tail -n1)
    echo "$out ${served:-none}"
    sleep 0.5
  done
}
evaluate() {   # file -> HITS, FAILS and P95 for answers from the new revision; LOST: failures no replica answered
  HITS=$(awk -v r="$NEW" 'index($3, r) == 1' "$1" | wc -l)
  FAILS=$(awk -v r="$NEW" 'index($3, r) == 1 && ($1 >= 500 || $1 == "000")' "$1" | wc -l)
  LOST=$(awk '$3 == "none" && ($1 >= 500 || $1 == "000")' "$1" | wc -l)
  P95=$(awk -v r="$NEW" 'index($3, r) == 1 {print int($2 * 1000)}' "$1" | sort -n \
    | awk '{a[NR] = $1} END {if (NR == 0) print 0; else print a[int(NR * 0.95 + 0.999)]}')
}
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
if [[ "$CANARY" -gt 0 ]]; then
  log "Canary: $CANARY% to $NEW for $CANARY_SECONDS s"
  ca ingress traffic set --revision-weight "$LIVE=$((100 - CANARY))" "$NEW=$CANARY" -o none
  probe_loop "$CANARY_SECONDS" > "$WORK/canary.txt"
  evaluate "$WORK/canary.txt"
  log "Canary: $HITS answers from $NEW, $FAILS failed, p95 ${P95} ms; $LOST failed before reaching a replica"
  [[ "$HITS" -gt 0 ]] || log "WARNING: no answer came from $NEW, so the canary could not judge it (check X-Served-By)"
  if [[ "$AUTO_ROLLBACK" == "true" ]]; then
    [[ "$FAILS" -eq 0 ]] || rollback "$FAILS of $HITS canary answers from $NEW failed"
    [[ "$LOST" -eq 0 ]] || rollback "$LOST requests failed during the canary before reaching a replica"
    [[ "$P95" -le "$MAX_P95_MS" ]] || rollback "canary p95 ${P95} ms is above ${MAX_P95_MS} ms"
  fi
fi

# ---------------------------------------------------------------- 6. everything to the new revision
ca ingress traffic set --revision-weight "$NEW=100" -o none
T_PROMOTED=$SECONDS
log "100% on $NEW. $LIVE stays running for $BAKE_SECONDS s so a rollback is instant."

# ---------------------------------------------------------------- 7. bake, then retire the old revision
if [[ "$BAKE_SECONDS" -gt 0 ]]; then
  probe_loop "$BAKE_SECONDS" > "$WORK/bake.txt"
  evaluate "$WORK/bake.txt"
  log "Bake: $HITS answers, $FAILS failed, p95 ${P95} ms; $LOST failed before reaching a replica"
  # The new revision has all the traffic now, so every failure counts against it
  if [[ "$AUTO_ROLLBACK" == "true" && $((FAILS + LOST)) -gt 0 ]]; then
    rollback "$((FAILS + LOST)) requests failed during the bake"
  fi
fi
if [[ "$KEEP_PREVIOUS" == "true" ]]; then
  log "Keeping $LIVE running (--keep-previous): rollback.sh switches back in seconds"
else
  for old in $(ca revision list --query "[?properties.active && properties.trafficWeight == \`0\`].name" -o tsv); do
    [[ "$old" == "$NEW" ]] && continue
    log "Deactivating $old (it can be activated again for a rollback: rollback.sh)"
    ca revision deactivate --revision "$old" -o none || true
  done
fi

log "Released $NEW: healthy in $((T_READY - T_CREATED)) s, on traffic $((T_PROMOTED - T0)) s after the start"
{
  echo "### Released \`$NEW\`"
  echo "| Step | Seconds |"
  echo "| --- | --- |"
  echo "| New revision healthy | $((T_READY - T_CREATED)) |"
  echo "| Start to 100% traffic | $((T_PROMOTED - T0)) |"
  echo "| Whole release, bake included | $((SECONDS - T0)) |"
  echo "Previous revision: \`$LIVE\` (rollback: \`infra/azure/rollback.sh --rg $RG --app $APP --to $LIVE\`)"
} >> "$SUMMARY"