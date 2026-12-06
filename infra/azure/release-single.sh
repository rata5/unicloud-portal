#!/usr/bin/env bash
# Release for a container app in Single revision mode (Task 2). Express environments only run
# Single mode, and Microsoft moved production's environment to express, so production releases
# here. deploy-revision.sh hands over to this script when it finds Single mode.
#
# Azure starts the new revision next to the live one and moves all the traffic only when the new
# one passes its readiness probe, so a version that never gets ready never gets any traffic. The
# script sees the switch when the main address serves the new version, then runs the smoke tests
# there and watches every answer during the bake. Any failure starts the previous image again,
# and Azure switches back the same way once it is ready (about one start). There is no canary:
# Single mode can't send a share of the traffic. Revision names are left to Azure (express may
# not keep its own), so --suffix is ignored here. A rollback restores the image only, not
# environment variables that the release changed.
#
#   release-single.sh --rg unicloud-rg --app unicloud-portal --image ghcr.io/...@sha256:... \
#       --expect-version <sha> [--bake-seconds 300] [--set-env NAME=value ...] [--no-auto-rollback]
set -euo pipefail
# The Azure CLI installs any extension a command needs and then runs it, instead of stopping to ask
export AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt AZURE_EXTENSION_RUN_AFTER_DYNAMIC_INSTALL=true

RG=""; APP=""; IMAGE=""; EXPECT_VERSION=""; BAKE_SECONDS=300; AUTO_ROLLBACK=true
ENV_VARS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rg) RG="$2"; shift 2 ;;
    --app) APP="$2"; shift 2 ;;
    --image) IMAGE="$2"; shift 2 ;;
    --suffix) shift 2 ;;
    --expect-version) EXPECT_VERSION="$2"; shift 2 ;;
    --bake-seconds) BAKE_SECONDS="$2"; shift 2 ;;
    --set-env) ENV_VARS+=("$2"); shift 2 ;;
    --no-auto-rollback) AUTO_ROLLBACK=false; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$RG" && -n "$APP" && -n "$IMAGE" ]] || { echo "--rg, --app and --image are required" >&2; exit 2; }
[[ -n "$EXPECT_VERSION" ]] || { echo "--expect-version is required: the new version on /health is how this script sees the switch" >&2; exit 2; }

SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
T0=$SECONDS
log() { printf '[%4ds] %s\n' $((SECONDS - T0)) "$*"; }
ca() { az containerapp "$@" -n "$APP" -g "$RG"; }
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

APP_URL="https://$(ca show --query properties.configuration.ingress.fqdn -o tsv)"
served_version() { curl -fsS --max-time 5 "$APP_URL/health" 2> /dev/null | sed -n 's/.*"version" *: *"\([^"]*\)".*/\1/p'; }
LIVE=$(ca show --query properties.latestReadyRevisionName -o tsv)
LIVE_IMAGE=$(ca revision show --revision "$LIVE" --query "properties.template.containers[0].image" -o tsv)
LIVE_VERSION=$(served_version)
[[ -n "$LIVE_VERSION" ]] || { echo "Can't read the live version from $APP_URL/health, so the switch could not be seen; nothing was changed" >&2; exit 1; }
log "Live: $LIVE, version ${LIVE_VERSION:0:7}, image $LIVE_IMAGE"
log "Single revision mode: no canary; the new revision gets all the traffic once it is ready"
if [[ "$LIVE_VERSION" == "$EXPECT_VERSION" ]]; then
  log "Version ${EXPECT_VERSION:0:7} is already live. Nothing to do."
  exit 0
fi

# Starts a revision from IMAGE and waits until the main address serves VERSION (3 answers in a row)
switch_to() {   # image, version, [with-env]
  local rev prov health seen args=(--image "$1" -o none)
  [[ "${3:-}" == "with-env" && ${#ENV_VARS[@]} -gt 0 ]] && args+=(--set-env-vars "${ENV_VARS[@]}")
  ca update "${args[@]}" || return 1
  for attempt in $(seq 1 60); do
    rev=$(ca show --query properties.latestRevisionName -o tsv)
    read -r prov health <<< "$(ca revision show --revision "$rev" \
      --query "[properties.provisioningState, properties.healthState]" -o tsv | tr '\n\t' '  ')"
    seen=$(served_version)
    log "  newest revision $rev: provisioning=$prov health=$health; the main address serves ${seen:0:7}"
    if [[ "$seen" == "$2" && "$(served_version)" == "$2" && "$(served_version)" == "$2" ]]; then return 0; fi
    [[ "$prov" != "Failed" ]] || return 1
    sleep 10
  done
  return 1
}

rollback() {
  local reason="$1" t=$SECONDS
  log "ROLLBACK: $reason"
  log "Starting the previous image again; version ${EXPECT_VERSION:0:7} keeps the traffic until it is ready"
  if switch_to "$LIVE_IMAGE" "$LIVE_VERSION"; then
    log "Version ${LIVE_VERSION:0:7} has all the traffic again ($((SECONDS - t)) s to switch back)"
    echo "### Rolled back: $reason" >> "$SUMMARY"
    echo "Version \`${LIVE_VERSION:0:7}\` (\`$LIVE_IMAGE\`) back on all traffic in $((SECONDS - t)) s." >> "$SUMMARY"
  else
    echo "The previous image did not take the traffic back within 10 minutes." >&2
    echo "Run: infra/azure/rollback.sh --rg $RG --app $APP --to $LIVE_IMAGE" >&2
  fi
  exit 1
}

# ---------------------------------------------------------------- 1. start the new revision; Azure switches when it is ready
log "Starting $IMAGE; version ${LIVE_VERSION:0:7} keeps the traffic until the new revision passes its readiness probe"
T_START=$SECONDS
if ! switch_to "$IMAGE" "$EXPECT_VERSION" with-env; then
  echo "Version ${EXPECT_VERSION:0:7} did not take the traffic within 10 minutes (or its revision failed);" \
    "Azure keeps version ${LIVE_VERSION:0:7} on the traffic until a new revision is ready" >&2
  echo "### Not released: version \`${EXPECT_VERSION:0:7}\` never took the traffic; \`${LIVE_VERSION:0:7}\` stayed live" >> "$SUMMARY"
  exit 1
fi
T_LIVE=$SECONDS
NEW=$(ca show --query properties.latestReadyRevisionName -o tsv)
log "Version ${EXPECT_VERSION:0:7} ($NEW) has all the traffic, $((T_LIVE - T_START)) s after the start"

# ---------------------------------------------------------------- 2. smoke tests on the main address
check() {   # name, path, accepted status regex, [body must contain]
  local code body
  for try in 1 2 3; do
    body=$(curl -sS --max-time 10 -w '\n%{http_code}' "$APP_URL$2" || true)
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
  if [[ "$AUTO_ROLLBACK" == "true" ]]; then rollback "smoke tests failed on $APP_URL"; fi
  log "Smoke tests failed, but --no-auto-rollback is set: continuing on purpose (demo)"
fi

# ---------------------------------------------------------------- 3. bake: every answer counts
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
if [[ "$BAKE_SECONDS" -gt 0 ]]; then
  log "Bake: watching every answer on $APP_URL for $BAKE_SECONDS s"
  probe_loop "$BAKE_SECONDS" > "$WORK/bake.txt"
  evaluate "$WORK/bake.txt"
  log "Bake: $HITS answers from $NEW, $FAILS failed, p95 ${P95} ms; $LOST failed before reaching a replica"
  [[ "$HITS" -gt 0 ]] || log "WARNING: no answer came from $NEW, so the bake could not judge it (check X-Served-By)"
  if [[ "$AUTO_ROLLBACK" == "true" && $((FAILS + LOST)) -gt 0 ]]; then
    rollback "$((FAILS + LOST)) requests failed during the bake"
  fi
fi

log "Released version ${EXPECT_VERSION:0:7} ($NEW): on all traffic $((T_LIVE - T_START)) s after the start"
{
  echo "### Released version \`${EXPECT_VERSION:0:7}\` (Single revision mode: Azure's readiness-gated switch, no canary)"
  echo "| Step | Seconds |"
  echo "| --- | --- |"
  echo "| Start to all traffic on the new version | $((T_LIVE - T_START)) |"
  echo "| Whole release, bake included | $((SECONDS - T0)) |"
  echo "Previous image: \`$LIVE_IMAGE\` (rollback: \`infra/azure/rollback.sh --rg $RG --app $APP --to $LIVE_IMAGE\`)"
} >> "$SUMMARY"
