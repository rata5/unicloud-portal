#!/usr/bin/env bash
# Terraform part of infra/up.sh (and infra/down.sh): the Google Cloud document pipeline and the
# MongoDB Atlas cluster of one environment. State lives in gs://<project>-tfstate, one prefix
# per environment, with object versioning so every earlier state can be recovered.
#   infra/terraform/apply.sh <env> <portal url> [true = no question | destroy]
set -euo pipefail
ENV_NAME="${1:?Usage: apply.sh <env> <portal url> [true|destroy]}"
PORTAL_URL="${2:-}"
MODE="${3:-false}"
cd "$(dirname "$0")"
command -v terraform > /dev/null || { echo "terraform is not installed" >&2; exit 1; }
[[ -n "${MONGODB_ATLAS_CLIENT_ID:-}" ]] || grep -q 'create_atlas *= *false' "envs/$ENV_NAME.tfvars" \
  || { echo "Export MONGODB_ATLAS_CLIENT_ID and MONGODB_ATLAS_CLIENT_SECRET (Atlas service account)" >&2; exit 1; }

PROJECT=$(sed -nE 's/^project_id *= *"([^"]+)".*/\1/p' "envs/$ENV_NAME.tfvars")
STATE_BUCKET="${TF_STATE_BUCKET:-${PROJECT}-tfstate}"
if ! gcloud storage buckets describe "gs://$STATE_BUCKET" > /dev/null 2>&1; then
  gcloud storage buckets create "gs://$STATE_BUCKET" --project "$PROJECT" --location us-central1 \
    --uniform-bucket-level-access --public-access-prevention
  gcloud storage buckets update "gs://$STATE_BUCKET" --versioning > /dev/null
fi
terraform init -input=false -reconfigure \
  -backend-config="bucket=$STATE_BUCKET" -backend-config="prefix=unicloud/$ENV_NAME" > /dev/null

VARS=(-var-file="envs/$ENV_NAME.tfvars")
[[ -n "$PORTAL_URL" ]] && VARS+=(-var "portal_url=$PORTAL_URL")
if [[ "$MODE" == "destroy" ]]; then
  terraform destroy "${VARS[@]}"
  exit 0
fi
terraform plan -input=false "${VARS[@]}" -out=tfplan
if [[ "$MODE" != "true" ]]; then
  read -r -p "Apply this plan? [y/N] " answer
  [[ "$answer" == "y" || "$answer" == "Y" ]] || { echo "Nothing changed."; exit 0; }
fi
terraform apply -input=false tfplan
rm -f tfplan

# The MongoDB connection string goes into the environment's Key Vault, never into the repo
if [[ "$ENV_NAME" == "prod" ]]; then RG="unicloud-rg"; else RG="unicloud-${ENV_NAME}-rg"; fi
KV=$(az keyvault list -g "$RG" --query "[?tags.project=='unicloud'].name | [0]" -o tsv 2> /dev/null || true)
URI=$(terraform output -raw mongodb_uri)
if [[ -n "$KV" && -n "$URI" ]]; then
  az keyvault secret set --vault-name "$KV" -n mongodb-uri --value "$URI" -o none
  echo "mongodb-uri stored in Key Vault $KV"
fi