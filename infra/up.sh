#!/usr/bin/env bash
# One command builds or updates a whole environment from code:
#
#   infra/up.sh drill            # a new copy of production in unicloud-drill-rg
#   infra/up.sh prod             # production (unicloud-rg): shows what changes, asks first
#   infra/up.sh prod --no-app    # production's first run: everything except the container app
#
# Azure comes from infra/azure/main.bicep with infra/azure/<env>.bicepparam. Google Cloud and
# MongoDB Atlas come from infra/terraform when infra/terraform/envs/<env>.tfvars exists.
# Secrets never come from the repo: see "Secrets" below. The script prints how long each part took.
set -euo pipefail
# The Azure CLI installs any extension a command needs and then runs it, instead of stopping to ask
export AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt AZURE_EXTENSION_RUN_AFTER_DYNAMIC_INSTALL=true

ENV_NAME="${1:?Usage: infra/up.sh <env> [--yes] [--no-app] [--skip-terraform]}"
shift
ASSUME_YES=false; DEPLOY_APP=true; RUN_TERRAFORM=true
for arg in "$@"; do
  case "$arg" in
    --yes) ASSUME_YES=true ;;
    --no-app) DEPLOY_APP=false ;;
    --skip-terraform) RUN_TERRAFORM=false ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

cd "$(dirname "$0")/.."
PARAMS="infra/azure/${ENV_NAME}.bicepparam"
[[ -f "$PARAMS" ]] || { echo "No $PARAMS. Copy drill.bicepparam and edit it." >&2; exit 1; }
for tool in az jq openssl; do
  command -v "$tool" > /dev/null || { echo "$tool is not installed" >&2; exit 1; }
done

if [[ "$ENV_NAME" == "prod" ]]; then RG="unicloud-rg"; else RG="unicloud-${ENV_NAME}-rg"; fi
# A new environment goes in production's region, which the subscription is known to allow
LOCATION="${LOCATION:-$(az group show -n unicloud-rg --query location -o tsv 2> /dev/null || echo germanywestcentral)}"
APP="unicloud-portal"
START=$SECONDS
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
TIMINGS="$WORK/timings"
phase() { printf '%-34s %4d s\n' "$1" $((SECONDS - $2)) | tee -a "$TIMINGS"; }

echo "Subscription: $(az account show --query name -o tsv)   environment: $ENV_NAME   resource group: $RG"

# ---------------------------------------------------------------- resource group
t=$SECONDS
az group show -n "$RG" > /dev/null 2>&1 || az group create -n "$RG" -l "$LOCATION" -o none
phase "Resource group" $t

export OPERATOR_OBJECT_ID="${OPERATOR_OBJECT_ID:-$(az ad signed-in-user show --query id -o tsv)}"

# The deployer may already trust production's GitHub environment under another credential name.
# Bicep then keeps that credential instead of failing on a second one with the same subject.
if [[ "$ENV_NAME" == "prod" ]]; then
  PRODUCTION_CREDENTIAL_NAME="${PRODUCTION_CREDENTIAL_NAME:-$(az identity federated-credential list \
    --identity-name unicloud-github-deployer -g "$RG" \
    --query "[?subject=='repo:rata5/unicloud-portal:environment:production'].name | [0]" -o tsv 2> /dev/null || true)}"
  export PRODUCTION_CREDENTIAL_NAME
  [[ -z "$PRODUCTION_CREDENTIAL_NAME" ]] || echo "Production's GitHub credential already exists: $PRODUCTION_CREDENTIAL_NAME"
fi

# ---------------------------------------------------------------- secrets
# Order: a value you export wins; then what Key Vault already holds; then, for a new
# environment only, a freshly generated one. Production never gets generated secrets.
KV=$(az keyvault list -g "$RG" --query "[?tags.project=='unicloud'].name | [0]" -o tsv 2>/dev/null || true)
kv_has() { [[ -n "$KV" ]] && az keyvault secret show --vault-name "$KV" -n "$1" --query id -o tsv > /dev/null 2>&1; }

# The MySQL password is passed only to create a server, or to change it on purpose (export
# MYSQL_ADMIN_PASSWORD). An existing server keeps its password, and Key Vault keeps db-url.
MYSQL_ADMIN_PASSWORD="${MYSQL_ADMIN_PASSWORD:-}"
SERVERS=$(az mysql flexible-server list -g "$RG" --query "length(@)" -o tsv 2> /dev/null || echo 0)
if [[ -z "$MYSQL_ADMIN_PASSWORD" && "${SERVERS:-0}" -eq 0 ]]; then
  if [[ "$ENV_NAME" == "prod" ]]; then
    echo "No MySQL server in $RG. Production's server must exist: check the resource group." >&2
    exit 1
  fi
  RAW=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9')
  MYSQL_ADMIN_PASSWORD="${RAW:0:24}Aa1"   # letters and digits only: safe inside the JDBC URL
fi
export MYSQL_ADMIN_PASSWORD

# MySQL can live in another region than the resource group (setup-azure.sh's MYSQL_LOCATION).
# An existing server stays where it is; a new one goes where production's is.
MYSQL_LOCATION="${MYSQL_LOCATION:-$(az mysql flexible-server list -g "$RG" --query "[0].location" -o tsv 2> /dev/null || true)}"
[[ -n "$MYSQL_LOCATION" ]] ||
  MYSQL_LOCATION=$(az mysql flexible-server list -g unicloud-rg --query "[0].location" -o tsv 2> /dev/null || true)
MYSQL_LOCATION=$(tr -d ' ' <<< "${MYSQL_LOCATION,,}")   # "Germany West Central" -> germanywestcentral
export MYSQL_LOCATION

export JWT_PRIVATE_KEY="" JWT_PUBLIC_KEY=""
if [[ -n "${JWT_PRIVATE_KEY_FILE:-}" && -n "${JWT_PUBLIC_KEY_FILE:-}" ]]; then
  JWT_PRIVATE_KEY=$(cat "$JWT_PRIVATE_KEY_FILE"); JWT_PUBLIC_KEY=$(cat "$JWT_PUBLIC_KEY_FILE")
elif kv_has jwt-private-key && kv_has jwt-public-key; then
  : # Key Vault keeps the pair it has
elif [[ "$ENV_NAME" == "prod" ]]; then
  if [[ "$DEPLOY_APP" == "true" ]]; then
    echo "Key Vault has no JWT key pair yet. Run 'infra/up.sh prod --no-app', then the" >&2
    echo "migrate-secrets workflow (Task 4), or export JWT_PRIVATE_KEY_FILE and JWT_PUBLIC_KEY_FILE." >&2
    exit 1
  fi
else
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$WORK/private.pem" 2> /dev/null
  openssl pkey -in "$WORK/private.pem" -pubout -out "$WORK/public.pem"
  JWT_PRIVATE_KEY=$(cat "$WORK/private.pem"); JWT_PUBLIC_KEY=$(cat "$WORK/public.pem")
fi
if [[ "$ENV_NAME" == "prod" && "$DEPLOY_APP" == "true" && -z "$MYSQL_ADMIN_PASSWORD" ]] && ! kv_has db-url; then
  echo "Key Vault has no db-url yet: run the migrate-secrets workflow first (Task 4)." >&2
  exit 1
fi
export GHCR_PAT="${GHCR_PAT:-}"

# ---------------------------------------------------------------- image and live revision
export TRAFFIC_REVISION=""
if az containerapp show -n "$APP" -g "$RG" -o none 2> /dev/null; then
  TRAFFIC_REVISION=$(az containerapp revision list -n "$APP" -g "$RG" \
    --query "sort_by([?properties.trafficWeight > \`0\`], &properties.trafficWeight)[-1].name" -o tsv)
  if [[ -z "${IMAGE:-}" ]]; then
    IMAGE=$(az containerapp revision show -n "$APP" -g "$RG" --revision "$TRAFFIC_REVISION" \
      --query "properties.template.containers[0].image" -o tsv)
  fi
fi
if [[ -z "${IMAGE:-}" ]]; then
  # A new environment runs what production runs now
  PROD_REV=$(az containerapp revision list -n "$APP" -g unicloud-rg \
    --query "sort_by([?properties.trafficWeight > \`0\`], &properties.trafficWeight)[-1].name" -o tsv 2> /dev/null || true)
  [[ -n "$PROD_REV" ]] && IMAGE=$(az containerapp revision show -n "$APP" -g unicloud-rg --revision "$PROD_REV" \
    --query "properties.template.containers[0].image" -o tsv)
fi
[[ -n "${IMAGE:-}" ]] || { echo "Export IMAGE=ghcr.io/rata5/unicloud-portal@sha256:..." >&2; exit 1; }
export IMAGE
export REVISION_SUFFIX="iac-$(date -u +%m%d-%H%M%S)"
echo "Image: $IMAGE"
[[ -n "$TRAFFIC_REVISION" ]] && echo "Live revision keeps the traffic until the new one passes its checks: $TRAFFIC_REVISION"

# ---------------------------------------------------------------- Bicep
export DEPLOY_APP
DEPLOY_ARGS=(-g "$RG" --parameters "$PARAMS")
if [[ "$ASSUME_YES" != "true" ]]; then
  t=$SECONDS
  az deployment group what-if "${DEPLOY_ARGS[@]}"
  phase "What-if" $t
  read -r -p "Apply these changes to $RG? [y/N] " answer
  [[ "$answer" == "y" || "$answer" == "Y" ]] || { echo "Nothing changed."; exit 0; }
fi

t=$SECONDS
deploy() {
  az deployment group create "${DEPLOY_ARGS[@]}" --name "unicloud-${ENV_NAME}-$(date -u +%Y%m%d%H%M%S)" \
    --query properties.outputs -o json > "$WORK/outputs.json" 2> "$WORK/deploy.err"
}
if ! deploy; then
  # A role given seconds ago can take a minute to reach Key Vault; one retry covers it
  if grep -qiE "keyvault|vault|forbidden|RoleAssignment|PrincipalNotFound" "$WORK/deploy.err"; then
    echo "Waiting 60 s for new role assignments to reach Key Vault, then retrying once..."
    sleep 60
    deploy || { cat "$WORK/deploy.err" >&2; exit 1; }
  else
    cat "$WORK/deploy.err" >&2; exit 1
  fi
fi
phase "Azure deployment (Bicep)" $t
APP_URL=$(jq -r '.appUrl.value' "$WORK/outputs.json")

# ---------------------------------------------------------------- traffic to the new revision
if [[ "$DEPLOY_APP" == "true" && -n "$TRAFFIC_REVISION" ]]; then
  t=$SECONDS
  NEW="${APP}--${REVISION_SUFFIX}"
  if az containerapp revision show -n "$APP" -g "$RG" --revision "$NEW" -o none 2> /dev/null; then
    infra/azure/deploy-revision.sh --rg "$RG" --app "$APP" --promote "$NEW" --canary 0 --bake-seconds 60
  fi
  phase "Promote the new revision" $t
elif [[ "$DEPLOY_APP" == "true" ]]; then
  t=$SECONDS
  for attempt in $(seq 1 60); do
    if curl -fsS --max-time 5 "$APP_URL/health" > /dev/null 2>&1; then break; fi
    [[ $attempt -eq 60 ]] && { echo "$APP_URL/health did not answer within 10 minutes" >&2; exit 1; }
    sleep 10
  done
  phase "First start of the app" $t
fi

# ---------------------------------------------------------------- Google Cloud and Atlas
if [[ "$RUN_TERRAFORM" == "true" && -f "infra/terraform/envs/${ENV_NAME}.tfvars" ]]; then
  t=$SECONDS
  infra/terraform/apply.sh "$ENV_NAME" "$APP_URL" "$ASSUME_YES"
  phase "Terraform (Google Cloud, Atlas)" $t
fi

echo
echo "Environment $ENV_NAME is up: $APP_URL"
jq -r 'to_entries[] | "  \(.key) = \(.value.value)"' "$WORK/outputs.json"
echo
phase "Total" $START
echo "Copy these timings into the reproducibility report (Task 4)."