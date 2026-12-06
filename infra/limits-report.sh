#!/usr/bin/env bash
# Prints the limits that are in force right now, with today's usage, as a Markdown table for the
# finance report ("Zero budget"). Read-only: it changes nothing.
#   infra/limits-report.sh [prod|drill] > limits-$(date +%F).md
set -euo pipefail
# The Azure CLI installs any extension a command needs and then runs it, instead of stopping to ask
export AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt AZURE_EXTENSION_RUN_AFTER_DYNAMIC_INSTALL=true
ENV_NAME="${1:-prod}"
if [[ "$ENV_NAME" == "prod" ]]; then RG="unicloud-rg"; else RG="unicloud-${ENV_NAME}-rg"; fi
APP="unicloud-portal"
q() { "$@" 2> /dev/null || echo "?"; }

LIVE=$(az containerapp revision list -n "$APP" -g "$RG" \
  --query "sort_by([?properties.trafficWeight > \`0\`], &properties.trafficWeight)[-1].name" -o tsv)
SCALE=$(az containerapp show -n "$APP" -g "$RG" --query "properties.template.scale" -o json)
MIN=$(jq -r .minReplicas <<< "$SCALE"); MAX=$(jq -r .maxReplicas <<< "$SCALE")
RUNNING=$(q az containerapp replica list -n "$APP" -g "$RG" --revision "$LIVE" --query "length(@)" -o tsv)
CONC=$(jq -r '.rules[0].http.metadata.concurrentRequests // "?"' <<< "$SCALE")

# The original server sorts before any restored copy of it (<name>-rHHMMSS); MYSQL_SERVER overrides
SERVER="${MYSQL_SERVER:-$(az mysql flexible-server list -g "$RG" --query "sort_by(@, &name)[0].name" -o tsv)}"
SERVER_ID=$(az mysql flexible-server show -g "$RG" -n "$SERVER" --query id -o tsv)
SKU=$(az mysql flexible-server show -g "$RG" -n "$SERVER" --query "sku.name" -o tsv)
STORAGE=$(az mysql flexible-server show -g "$RG" -n "$SERVER" --query "storage.storageSizeGb" -o tsv)
RETENTION=$(az mysql flexible-server show -g "$RG" -n "$SERVER" --query "backup.backupRetentionDays" -o tsv)
MAXCONN=$(q az mysql flexible-server parameter show -g "$RG" -s "$SERVER" -n max_connections --query value -o tsv)
metric() {   # resource id, metric, aggregation -> latest value in the last hour
  q az monitor metrics list --resource "$1" --metric "$2" --interval PT5M --aggregation "$3" \
    --offset 1h --query "value[0].timeseries[0].data[?${3,,} != null] | [-1].${3,,}" -o tsv
}
CREDITS=$(metric "$SERVER_ID" cpu_credits_remaining Minimum)
CONNS=$(metric "$SERVER_ID" active_connections Maximum)
STORAGE_PCT=$(metric "$SERVER_ID" storage_percent Maximum)

LA=$(az monitor log-analytics workspace list -g "$RG" --query "[0]" -o json)
LA_ID=$(jq -r .customerId <<< "$LA"); CAP=$(jq -r '.workspaceCapping.dailyQuotaGb' <<< "$LA")
INGESTED=$(q az monitor log-analytics query -w "$LA_ID" \
  --analytics-query "Usage | where TimeGenerated > ago(1d) and IsBillable | summarize GB = round(sum(Quantity) / 1024, 3)" \
  --query "[0].GB" -o tsv)

BUDGET=$(az consumption budget list --resource-group "$RG" --query "[0]" -o json 2> /dev/null || echo '{}')
BUDGET_AMOUNT=$(jq -r '.amount // "none"' <<< "$BUDGET"); SPENT=$(jq -r '.currentSpend.amount // "?"' <<< "$BUDGET")

cat <<EOF
## Limits in force, $ENV_NAME, $(date -u '+%F %H:%M') UTC

| Platform | Limit | Value | Now | Caps or only notifies | At the limit |
| --- | --- | --- | --- | --- | --- |
| Azure Container Apps | Replicas per revision | $MIN to $MAX | $RUNNING running | Caps | Requests queue and slow down; no extra replica, no extra cost |
| Azure Container Apps | Scale trigger | $CONC requests in flight per replica | | Caps | A new replica starts |
| Azure MySQL | Size | $SKU, $STORAGE GB | ${STORAGE_PCT}% used | Caps | Storage auto-grow, if on, grows (and bills) instead |
| Azure MySQL | Connections | $MAXCONN | $CONNS in use | Caps | New connections are refused |
| Azure MySQL | Burstable CPU credits | | $CREDITS left | Caps | CPU held to the base share: slower, not dearer |
| Azure MySQL | Point-in-time restore window | $RETENTION days | | | Older points can't be restored |
| Log Analytics | Daily cap | $CAP GB/day | $INGESTED GB in the last 24 h | Caps | Logs and traces stop until the reset hour |
| Azure budget ($RG) | Monthly budget | $BUDGET_AMOUNT | $SPENT spent | Notifies only | E-mails at 50%, 80% and a 100% forecast; nothing stops |
| Azure for Students | Credit | \$100 for 12 months | see microsoftazuresponsorships.com/Balance | Caps | The whole subscription is disabled: production stops |
EOF

if command -v gcloud > /dev/null && [[ -n "${GCP_PROJECT:-}" ]]; then
  SVC="document-check-${ENV_NAME}"
  REGION="${GCP_REGION:-us-central1}"
  MAXI=$(q gcloud run services describe "$SVC" --project "$GCP_PROJECT" --region "$REGION" \
    --format='value(spec.template.metadata.annotations."autoscaling.knative.dev/maxScale")')
  echo "| Google Cloud Run | Instances of $SVC | 0 to $MAXI | | Caps | Events wait in Pub/Sub and are retried |"
fi
cat <<'EOF'
| Render (staging) | Free instance hours | 750 per workspace per month | Render dashboard, Usage | Caps | Free services are suspended until the next month |
| Render (staging) | Free PostgreSQL | 1 GB, expires 30 days after creation | | Caps | Inaccessible; deleted 14 days later |
| MongoDB Atlas | M0 cluster | 512 MB, 500 connections, 100 operations/s | Atlas metrics | Caps | Writes fail at the size limit; throughput is throttled |
| Cloudflare Pages | Free plan | 500 deploys per month, 20,000 files, 25 MiB per file | | Caps | Further deploys are refused |
| GitHub Actions | Public repository | Standard runners free | | | |
EOF