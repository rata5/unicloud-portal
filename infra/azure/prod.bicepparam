// Production. Names that already exist are kept as setup-azure.sh and the pipeline made them.
// Values that change on every run come from environment variables that infra/up.sh sets.
using './main.bicep'

param envName = 'prod'
param appName = 'unicloud-portal'
param containerEnvName = 'unicloud-env'
param useWorkloadProfiles = true                 // check: az containerapp env show -n unicloud-env -g unicloud-rg --query properties.workloadProfiles
param logWorkspaceName = 'workspace-REPLACE-ME'  // az monitor log-analytics workspace list -g unicloud-rg --query "[].name" -o tsv
param mysqlServerName = 'unicloud-mysql-REPLACE' // az mysql flexible-server list -g unicloud-rg --query "[].name" -o tsv

param minReplicas = 2
param maxReplicas = 10
param springProfiles = ''
param aiSamplingPercent = 20
param ghcrUsername = ''                          // 'rata5' only if the GHCR package stays private

param createDeployer = true
param githubEnvironments = ['production']
param manageDeployerRole = false                 // true once the role setup-azure.sh made is deleted (Task 4)

param alertEmails = ['devops@REPLACE.tu-sofia.bg']
param logDailyCapGb = '0.2'
param createBudget = true
param budgetAmount = 20
param budgetStartDate = '2026-12-01'
param protect = true

// ---- set by infra/up.sh
param deployApp = readEnvironmentVariable('DEPLOY_APP', 'true') == 'true'
param image = readEnvironmentVariable('IMAGE')
param trafficRevision = readEnvironmentVariable('TRAFFIC_REVISION', '')
param revisionSuffix = readEnvironmentVariable('REVISION_SUFFIX', '')
param operatorObjectId = readEnvironmentVariable('OPERATOR_OBJECT_ID')
param productionCredentialName = readEnvironmentVariable('PRODUCTION_CREDENTIAL_NAME', '')
param enableAppInsightsAgent = readEnvironmentVariable('ENABLE_AI_AGENT', 'false') == 'true'
param allowedIpRanges = empty(readEnvironmentVariable('ALLOWED_IPS', '')) ? [] : split(readEnvironmentVariable('ALLOWED_IPS', ''), ',')
param mysqlLocation = readEnvironmentVariable('MYSQL_LOCATION', '')
param mysqlAdminPassword = readEnvironmentVariable('MYSQL_ADMIN_PASSWORD', '')
param jwtPrivateKey = readEnvironmentVariable('JWT_PRIVATE_KEY', '')
param jwtPublicKey = readEnvironmentVariable('JWT_PUBLIC_KEY', '')
param ghcrPat = readEnvironmentVariable('GHCR_PAT', '')