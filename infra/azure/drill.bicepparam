// A full copy of production in its own resource group (unicloud-drill-rg), for the rebuild,
// load, deploy and restore drills. Same image, same sizes, same scale rules; new names.
// Delete it with infra/down.sh drill when the drill is over.
using './main.bicep'

param envName = 'drill'
param appName = 'unicloud-portal'
param useWorkloadProfiles = true

param minReplicas = 2
param maxReplicas = 10
// The staging profile opens /staging, where seed-users.sh creates test students for the load
// tests. Leave it empty for the restore drill, which runs on a copy of production's data.
param springProfiles = readEnvironmentVariable('DRILL_PROFILES', '')
param aiSamplingPercent = 100
param ghcrUsername = ''

param createDeployer = false

param alertEmails = ['devops@REPLACE.tu-sofia.bg']
param logDailyCapGb = '0.3'
param createBudget = true
param budgetAmount = 5
param budgetStartDate = '2026-12-01'
param protect = false

// ---- set by infra/up.sh
param deployApp = readEnvironmentVariable('DEPLOY_APP', 'true') == 'true'
param image = readEnvironmentVariable('IMAGE')
param trafficRevision = readEnvironmentVariable('TRAFFIC_REVISION', '')
param revisionSuffix = readEnvironmentVariable('REVISION_SUFFIX', '')
param operatorObjectId = readEnvironmentVariable('OPERATOR_OBJECT_ID')
param enableAppInsightsAgent = readEnvironmentVariable('ENABLE_AI_AGENT', 'false') == 'true'
param allowedIpRanges = empty(readEnvironmentVariable('ALLOWED_IPS', '')) ? [] : split(readEnvironmentVariable('ALLOWED_IPS', ''), ',')
param mysqlLocation = readEnvironmentVariable('MYSQL_LOCATION', '')
param mysqlAdminPassword = readEnvironmentVariable('MYSQL_ADMIN_PASSWORD', '')
param jwtPrivateKey = readEnvironmentVariable('JWT_PRIVATE_KEY', '')
param jwtPublicKey = readEnvironmentVariable('JWT_PUBLIC_KEY', '')
param ghcrPat = readEnvironmentVariable('GHCR_PAT', '')