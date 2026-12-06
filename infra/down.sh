#!/usr/bin/env bash
# Deletes a non-production environment completely, then purges its Key Vault so the next
# 'infra/up.sh <env>' can reuse the name. It refuses production.
#   infra/down.sh drill
set -euo pipefail
ENV_NAME="${1:?Usage: infra/down.sh <env>}"
[[ "$ENV_NAME" != "prod" ]] || { echo "infra/down.sh never deletes production." >&2; exit 1; }
cd "$(dirname "$0")/.."
RG="unicloud-${ENV_NAME}-rg"
KV=$(az keyvault list -g "$RG" --query "[0].name" -o tsv 2> /dev/null || true)
read -r -p "Delete $RG and everything in it (and its Google Cloud and Atlas part)? Type the name to confirm: " answer
[[ "$answer" == "$RG" ]] || { echo "Nothing deleted."; exit 1; }
t=$SECONDS
if [[ -f "infra/terraform/envs/${ENV_NAME}.tfvars" ]]; then
  infra/terraform/apply.sh "$ENV_NAME" "" destroy
fi
az group delete -n "$RG" --yes
if [[ -n "$KV" ]]; then az keyvault purge -n "$KV" || true; fi
echo "Environment $ENV_NAME deleted in $((SECONDS - t)) s"