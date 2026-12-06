// Everything UniCloud runs on Azure, for one environment: logs and traces, Key Vault, the MySQL
// server, the Container Apps environment and app, the identity GitHub Actions deploys with,
// alerts, a dashboard and a budget.
//
// Run it through infra/up.sh <env>, not by hand: up.sh reads the secrets, the live image and the
// live revision, and passes them in through environment variables (see prod.bicepparam).
targetScope = 'resourceGroup'

// ---------------------------------------------------------------- environment
@description('prod for production; drill for the rebuild, load and restore drills')
param envName string

param location string = resourceGroup().location

@description('Container app name. Production keeps unicloud-portal')
param appName string = 'unicloud-portal'

@description('Container Apps environment name. Production keeps unicloud-env')
param containerEnvName string = 'unicloud-env-${envName}'

@description('True if the Container Apps environment uses workload profiles (az containerapp env show ... --query properties.workloadProfiles)')
param useWorkloadProfiles bool = true

@description('Name of an existing Log Analytics workspace to keep (production); empty makes a new one')
param logWorkspaceName string = ''

// ---------------------------------------------------------------- database
@description('MySQL server name. Production keeps the name setup-azure.sh gave it')
param mysqlServerName string = 'unicloud-mysql-${envName}-${take(uniqueString(resourceGroup().id), 6)}'
@description('MySQL region when it differs from the resource group\'s (setup-azure.sh MYSQL_LOCATION); up.sh fills it in')
param mysqlLocation string = ''
param mysqlAdminLogin string = 'unicloudadmin'
@description('Needed only to create the server or to change its password; empty leaves both alone')
@secure()
param mysqlAdminPassword string = ''
param mysqlDatabaseName string = 'unicloud'
@minValue(1)
@maxValue(35)
param mysqlBackupRetentionDays int = 35

// ---------------------------------------------------------------- app
@description('False for production\'s first run: everything except the container app (Task 4)')
param deployApp bool = true

@description('Image to run, by digest (ghcr.io/...@sha256:...). up.sh passes the one live now')
param image string

@description('Revision that keeps 100% of the traffic while the new one starts; empty for a new app')
param trafficRevision string = ''

@description('Suffix of the revision this deployment creates; empty lets Azure pick one')
param revisionSuffix string = ''

param minReplicas int = 2
param maxReplicas int = 10

@description('CIDR ranges allowed to reach the app; empty allows everyone')
param allowedIpRanges array = []

@description('SPRING_PROFILES_ACTIVE. Empty in production; never staging there')
param springProfiles string = ''

@description('Path the readiness probe calls. /health today; /readyz once the engineers add Actuator')
param readinessPath string = '/health'

@description('Turn on only once an image that contains the Application Insights agent is live (Task 6)')
param enableAppInsightsAgent bool = false

@minValue(1)
@maxValue(100)
param aiSamplingPercent int = 20

@description('GHCR user when the package is private; empty when it is public')
param ghcrUsername string = ''

// Secrets go to Key Vault only when given (first run, rotation). Empty keeps what is there.
@secure()
param jwtPrivateKey string = ''
@secure()
param jwtPublicKey string = ''
@secure()
param ghcrPat string = ''

// ---------------------------------------------------------------- access
@description('Object ID of the person running up.sh; gets Key Vault Secrets Officer')
param operatorObjectId string

param githubRepo string = 'rata5/unicloud-portal'

@description('Create the identity GitHub Actions deploys with (production only)')
param createDeployer bool = false
param deployerIdentityName string = 'unicloud-github-deployer'
@description('GitHub environments whose jobs may log in as the deployer')
param githubEnvironments array = ['production']
@description('Give the deployer Contributor on this resource group. False while the role setup-azure.sh made still exists')
param manageDeployerRole bool = true
@description('Name of a credential that already trusts the production environment; up.sh looks it up')
param productionCredentialName string = ''

// ---------------------------------------------------------------- monitoring and money
param alertEmails array

@description('Log Analytics daily cap in GB, as text because Bicep has no decimals')
param logDailyCapGb string = '0.2'

param createBudget bool = true
@description('Monthly budget for this resource group, in the billing currency')
param budgetAmount int = 20
@description('First day of a month, yyyy-MM-dd; keep it fixed once the budget exists')
param budgetStartDate string

@description('Locks against deletion on the database and Key Vault; true in production')
param protect bool = false

// ================================================================ names and constants
var suffix = uniqueString(resourceGroup().id)
var laName = empty(logWorkspaceName) ? 'log-unicloud-${envName}' : logWorkspaceName
var mysqlRegion = empty(mysqlLocation) ? location : mysqlLocation
var kvName = take('kv-unicloud-${envName}-${suffix}', 24)
var roleContributor = 'b24988ac-6180-42a0-ab88-20f7382dd24c'
var roleKvSecretsUser = '4633458b-17de-408a-b874-0445c86b69e6'
var roleKvSecretsOfficer = 'b86a8fe4-44ce-4948-aee5-eccb2c155cd7'
var tags = {
  project: 'unicloud'
  env: envName
}

// ================================================================ logs, traces, action group
resource la 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: laName
  location: location
  tags: tags
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: 30
    // A real limit: ingestion stops for the rest of the day once the cap is reached
    workspaceCapping: {
      dailyQuotaGb: json(logDailyCapGb)
    }
  }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: 'appi-unicloud-${envName}'
  location: location
  tags: tags
  kind: 'web'
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: la.id
    IngestionMode: 'LogAnalytics'
  }
}

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = {
  name: 'ag-unicloud-${envName}'
  location: 'global'
  tags: tags
  properties: {
    groupShortName: take('uc-${envName}', 12)
    enabled: true
    emailReceivers: [for (email, i) in alertEmails: {
      name: 'email-${i}'
      emailAddress: email
      useCommonAlertSchema: true
    }]
  }
}

// ================================================================ Key Vault and secrets
resource kv 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: kvName
  location: location
  tags: tags
  properties: {
    tenantId: tenant().tenantId
    sku: {
      family: 'A'
      name: 'standard'
    }
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: protect ? 90 : 7
    // Purge protection can be turned on but never off, so only production gets it
    enablePurgeProtection: protect ? true : null
    publicNetworkAccess: 'Enabled'
  }
}

resource appIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-${appName}-${envName}'
  location: location
  tags: tags
}

resource appReadsSecrets 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(kv.id, appIdentity.id, roleKvSecretsUser)
  scope: kv
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleKvSecretsUser)
    principalId: appIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource operatorManagesSecrets 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(kv.id, operatorObjectId, roleKvSecretsOfficer)
  scope: kv
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleKvSecretsOfficer)
    principalId: operatorObjectId
    principalType: 'User'
  }
}

resource secretMysqlPassword 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = if (!empty(mysqlAdminPassword)) {
  parent: kv
  name: 'mysql-admin-password'
  properties: {
    value: mysqlAdminPassword
  }
}

resource secretDbUrl 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = if (!empty(mysqlAdminPassword)) {
  parent: kv
  name: 'db-url'
  properties: {
    value: 'jdbc:mysql://${mysql.properties.fullyQualifiedDomainName}:3306/${mysqlDatabaseName}?user=${mysqlAdminLogin}&password=${mysqlAdminPassword}&sslMode=REQUIRED'
  }
}

resource secretJwtPrivate 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = if (!empty(jwtPrivateKey)) {
  parent: kv
  name: 'jwt-private-key'
  properties: {
    value: jwtPrivateKey
    contentType: 'application/x-pem-file'
  }
}

resource secretJwtPublic 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = if (!empty(jwtPublicKey)) {
  parent: kv
  name: 'jwt-public-key'
  properties: {
    value: jwtPublicKey
    contentType: 'application/x-pem-file'
  }
}

resource secretGhcrPat 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = if (!empty(ghcrPat)) {
  parent: kv
  name: 'ghcr-pat'
  properties: {
    value: ghcrPat
  }
}

resource secretAppInsights 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: kv
  name: 'appinsights-connection-string'
  properties: {
    value: appInsights.properties.ConnectionString
  }
}

// ================================================================ MySQL
resource mysql 'Microsoft.DBforMySQL/flexibleServers@2024-12-30' = {
  name: mysqlServerName
  location: mysqlRegion
  tags: tags
  sku: {
    name: 'Standard_B1ms'
    tier: 'Burstable'
  }
  properties: {
    version: '8.4'
    administratorLogin: mysqlAdminLogin
    // Only for creating the server or changing the password; left out, the password stays as it is
    administratorLoginPassword: empty(mysqlAdminPassword) ? null : mysqlAdminPassword
    storage: {
      storageSizeGB: 32
    }
    backup: {
      // Point-in-time restore window. Backup storage up to the provisioned 32 GB is free
      backupRetentionDays: mysqlBackupRetentionDays
      geoRedundantBackup: 'Disabled'
    }
    highAvailability: {
      mode: 'Disabled'
    }
    network: {
      publicNetworkAccess: 'Enabled'
    }
  }
}

resource mysqlDb 'Microsoft.DBforMySQL/flexibleServers/databases@2023-12-30' = {
  parent: mysql
  name: mysqlDatabaseName
  properties: {
    charset: 'utf8mb4'
    collation: 'utf8mb4_0900_ai_ci'
  }
}

// 0.0.0.0 to 0.0.0.0 means "services running in Azure", as setup-azure.sh did. The password and
// TLS are still required. The security engineer reviews this rule (Task 4).
resource mysqlAllowAzure 'Microsoft.DBforMySQL/flexibleServers/firewallRules@2023-12-30' = {
  parent: mysql
  name: 'AllowAzureServices'
  properties: {
    startIpAddress: '0.0.0.0'
    endIpAddress: '0.0.0.0'
  }
}

resource mysqlLock 'Microsoft.Authorization/locks@2020-05-01' = if (protect) {
  name: 'do-not-delete'
  scope: mysql
  properties: {
    level: 'CanNotDelete'
    notes: 'Production data. Deleting the server also deletes its backups.'
  }
}

resource kvLock 'Microsoft.Authorization/locks@2020-05-01' = if (protect) {
  name: 'do-not-delete'
  scope: kv
  properties: {
    level: 'CanNotDelete'
    notes: 'Production secrets.'
  }
}

// ================================================================ Container Apps
resource containerEnv 'Microsoft.App/managedEnvironments@2025-01-01' = {
  name: containerEnvName
  location: location
  tags: tags
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: la.properties.customerId
        sharedKey: la.listKeys().primarySharedKey
      }
    }
    workloadProfiles: useWorkloadProfiles ? [
      {
        name: 'Consumption'
        workloadProfileType: 'Consumption'
      }
    ] : null
    zoneRedundant: false
  }
}

var appFqdn = '${appName}.${containerEnv.properties.defaultDomain}'

// Empty list: everyone may reach the app. A list: only those ranges (drills with real data)
var ipRules = [for (range, i) in allowedIpRanges: {
  name: 'allow-${i}'
  ipAddressRange: range
  action: 'Allow'
}]

var kvSecretUrl = '${kv.properties.vaultUri}secrets/'

var appSecrets = concat([
  {
    name: 'db-url'
    keyVaultUrl: '${kvSecretUrl}db-url'
    identity: appIdentity.id
  }
  {
    name: 'jwt-private-key'
    keyVaultUrl: '${kvSecretUrl}jwt-private-key'
    identity: appIdentity.id
  }
  {
    name: 'jwt-public-key'
    keyVaultUrl: '${kvSecretUrl}jwt-public-key'
    identity: appIdentity.id
  }
  {
    name: 'appinsights-connection-string'
    keyVaultUrl: '${kvSecretUrl}appinsights-connection-string'
    identity: appIdentity.id
  }
], empty(ghcrUsername) ? [] : [
  {
    name: 'ghcr-pat'
    keyVaultUrl: '${kvSecretUrl}ghcr-pat'
    identity: appIdentity.id
  }
])

// Application Insights agent settings: the role name on the application map, the sampling rate,
// and no telemetry at all for the probes' /health calls
var aiAgentConfig = {
  role: {
    name: appName
  }
  // The image runs as user 1000, who cannot write next to the agent jar: log to the console
  selfDiagnostics: {
    destination: 'console'
    level: 'WARN'
  }
  sampling: {
    percentage: aiSamplingPercent
    overrides: [
      {
        telemetryType: 'request'
        attributes: [
          {
            key: 'url.path'
            value: '/health'
            matchType: 'strict'
          }
        ]
        percentage: 0
      }
    ]
  }
}

var baseEnv = [
  {
    name: 'DATABASE_URL'
    secretRef: 'db-url'
  }
  {
    name: 'APP_JWT_PRIVATE_KEY'
    secretRef: 'jwt-private-key'
  }
  {
    name: 'APP_JWT_PUBLIC_KEY'
    secretRef: 'jwt-public-key'
  }
  {
    // Issuer of single sign-on tokens: the app's public address (docs/sso.md)
    name: 'APP_SSO_ISSUER'
    value: 'https://${appFqdn}'
  }
  {
    // One JSON object per log line: the request log docs/slo.md and the dashboard read
    name: 'LOGGING_STRUCTURED_FORMAT_CONSOLE'
    value: 'ecs'
  }
]

var profileEnv = empty(springProfiles) ? [] : [
  {
    name: 'SPRING_PROFILES_ACTIVE'
    value: springProfiles
  }
]

var agentEnv = enableAppInsightsAgent ? [
  {
    name: 'JAVA_TOOL_OPTIONS'
    value: '-javaagent:/app/applicationinsights-agent.jar'
  }
  {
    name: 'APPLICATIONINSIGHTS_CONNECTION_STRING'
    secretRef: 'appinsights-connection-string'
  }
  {
    name: 'APPLICATIONINSIGHTS_CONFIGURATION_CONTENT'
    value: string(aiAgentConfig)
  }
] : []

resource app 'Microsoft.App/containerApps@2025-01-01' = if (deployApp) {
  name: appName
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${appIdentity.id}': {}
    }
  }
  properties: {
    environmentId: containerEnv.id
    workloadProfileName: useWorkloadProfiles ? 'Consumption' : null
    configuration: {
      // Several revisions may run at once; deploy-revision.sh moves the traffic (Task 2)
      activeRevisionsMode: 'Multiple'
      maxInactiveRevisions: 20
      ingress: {
        external: true
        targetPort: 8080
        transport: 'auto'
        allowInsecure: false
        traffic: empty(trafficRevision) ? [
          {
            latestRevision: true
            weight: 100
          }
        ] : [
          {
            revisionName: trafficRevision
            weight: 100
          }
        ]
        ipSecurityRestrictions: ipRules
      }
      secrets: appSecrets
      registries: empty(ghcrUsername) ? [] : [
        {
          server: 'ghcr.io'
          username: ghcrUsername
          passwordSecretRef: 'ghcr-pat'
        }
      ]
    }
    template: {
      revisionSuffix: empty(revisionSuffix) ? null : revisionSuffix
      // Longer than spring.lifecycle.timeout-per-shutdown-phase (20 s), so requests in flight finish
      terminationGracePeriodSeconds: 30
      containers: [
        {
          name: appName
          image: image
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: concat(baseEnv, profileEnv, agentEnv)
          probes: [
            {
              // Gives a cold start up to 15 + 10 x 10 = 115 s before Azure gives up and restarts it
              type: 'Startup'
              httpGet: {
                path: '/health'
                port: 8080
              }
              initialDelaySeconds: 15
              periodSeconds: 10
              timeoutSeconds: 3
              failureThreshold: 10
            }
            {
              // Decides whether the replica gets traffic: out after 3 misses in a row (15 s)
              type: 'Readiness'
              httpGet: {
                path: readinessPath
                port: 8080
              }
              initialDelaySeconds: 1
              periodSeconds: 5
              timeoutSeconds: 3
              failureThreshold: 3
              successThreshold: 1
            }
            {
              // Finds a hung process: restart after 5 misses in a row (50 s). Lenient on purpose,
              // so a replica that is only busy during the 08:00 rush is not killed
              type: 'Liveness'
              httpGet: {
                path: '/health'
                port: 8080
              }
              initialDelaySeconds: 1
              periodSeconds: 10
              timeoutSeconds: 5
              failureThreshold: 5
            }
          ]
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: maxReplicas
        rules: [
          {
            name: 'http-rush'
            http: {
              metadata: {
                concurrentRequests: '20'
              }
            }
          }
        ]
      }
    }
  }
  dependsOn: [
    appReadsSecrets
    secretDbUrl
    secretJwtPrivate
    secretJwtPublic
    secretGhcrPat
    secretAppInsights
    mysqlDb
  ]
}

// CPU, memory, network and replicas into Log Analytics (AzureMetrics), so the cost per
// operation can be computed with a query (Task 6)
resource appMetricsToLogs 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = if (deployApp) {
  name: 'metrics-to-log-analytics'
  scope: app
  properties: {
    workspaceId: la.id
    metrics: [
      {
        category: 'AllMetrics'
        enabled: true
      }
    ]
  }
}

// ================================================================ the identity GitHub deploys with
resource deployer 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = if (createDeployer) {
  name: deployerIdentityName
  location: location
  tags: tags
}

// One at a time: Azure refuses parallel writes of federated credentials on one identity
@batchSize(1)
resource deployerCredentials 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2023-01-31' = [for ghEnv in (createDeployer ? githubEnvironments : []): {
  parent: deployer
  // An existing credential for the same environment keeps its name: Azure refuses a second one
  name: (ghEnv == 'production' && !empty(productionCredentialName)) ? productionCredentialName : 'github-${ghEnv}'
  properties: {
    issuer: 'https://token.actions.githubusercontent.com'
    // Only jobs that reference this GitHub environment
    subject: 'repo:${githubRepo}:environment:${ghEnv}'
    audiences: [
      'api://AzureADTokenExchange'
    ]
  }
}]

resource deployerRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (createDeployer && manageDeployerRole) {
  name: guid(resourceGroup().id, deployerIdentityName, roleContributor)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleContributor)
    principalId: createDeployer ? deployer.properties.principalId : ''
    principalType: 'ServicePrincipal'
  }
}

// ================================================================ alerts
resource alertReplicasAtMax 'Microsoft.Insights/metricAlerts@2018-03-01' = if (deployApp) {
  name: 'unicloud-${envName}-replicas-at-max'
  location: 'global'
  tags: tags
  properties: {
    description: 'The app has run at its maximum replica count for 15 minutes: requests queue up'
    severity: 2
    enabled: true
    scopes: [
      app.id
    ]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT15M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          name: 'replicas'
          criterionType: 'StaticThresholdCriterion'
          metricNamespace: 'Microsoft.App/containerApps'
          metricName: 'Replicas'
          operator: 'GreaterThanOrEqual'
          threshold: maxReplicas
          timeAggregation: 'Maximum'
        }
      ]
    }
    actions: [
      {
        actionGroupId: actionGroup.id
      }
    ]
  }
}

var mysqlAlerts = [
  {
    key: 'cpu'
    text: 'MySQL CPU above 80% for 15 minutes'
    metric: 'cpu_percent'
    operator: 'GreaterThan'
    threshold: 80
    aggregation: 'Average'
    window: 'PT15M'
    frequency: 'PT5M'
  }
  {
    key: 'connections'
    text: 'More than 150 of the 171 MySQL connections in use'
    metric: 'active_connections'
    operator: 'GreaterThan'
    threshold: 150
    aggregation: 'Maximum'
    window: 'PT5M'
    frequency: 'PT1M'
  }
  {
    key: 'cpu-credits'
    text: 'Burstable CPU credits almost gone: the server is about to be held to its base speed'
    metric: 'cpu_credits_remaining'
    operator: 'LessThan'
    threshold: 30
    aggregation: 'Minimum'
    window: 'PT1H'
    frequency: 'PT15M'
  }
  {
    key: 'storage'
    text: 'MySQL storage above 80%'
    metric: 'storage_percent'
    operator: 'GreaterThan'
    threshold: 80
    aggregation: 'Maximum'
    window: 'PT1H'
    frequency: 'PT15M'
  }
]

resource alertMysql 'Microsoft.Insights/metricAlerts@2018-03-01' = [for a in mysqlAlerts: {
  name: 'unicloud-${envName}-mysql-${a.key}'
  location: 'global'
  tags: tags
  properties: {
    description: a.text
    severity: 2
    enabled: true
    scopes: [
      mysql.id
    ]
    evaluationFrequency: a.frequency
    windowSize: a.window
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          name: a.key
          criterionType: 'StaticThresholdCriterion'
          metricNamespace: 'Microsoft.DBforMySQL/flexibleServers'
          metricName: a.metric
          operator: a.operator
          threshold: a.threshold
          timeAggregation: a.aggregation
        }
      ]
    }
    actions: [
      {
        actionGroupId: actionGroup.id
      }
    ]
  }
}]

// Log alerts read the request log (RequestLogFilter: route_group, status, duration_ms, replica)
var requestLog = '''
ContainerAppConsoleLogs_CL
| where ContainerAppName_s == "{app}"
| extend e = parse_json(Log_s)
| where isnotempty(e.route_group)
| extend route = tostring(e.route_group), status = toint(e.status), ms = todouble(e.duration_ms)
'''

var logAlerts = [
  {
    key: '5xx'
    text: 'More than 1% of requests failed with 5xx in 5 minutes (SLO: availability 99.5%)'
    severity: 1
    window: 'PT5M'
    query: '${requestLog}| summarize total = count(), failed = countif(status >= 500)\n| where total >= 20 and failed * 100.0 / total > 1'
  }
  {
    key: 'slow'
    text: 'Profile or catalogue p95 above 1 second for 10 minutes (SLO: speed)'
    severity: 2
    window: 'PT10M'
    query: '${requestLog}| where route in ("profile", "catalogue")\n| summarize p95 = percentile(ms, 95), total = count()\n| where total >= 20 and p95 > 1000'
  }
  {
    key: 'probe-failures'
    text: 'A replica failed a health probe (it was taken out of traffic or restarted)'
    severity: 2
    window: 'PT5M'
    query: 'ContainerAppSystemLogs_CL\n| where ContainerAppName_s == "{app}"\n| where Log_s has "probe" or Reason_s has "Probe"'
  }
  {
    key: 'log-cap'
    text: 'Log Analytics reached its daily cap: logs and traces stop until the reset hour'
    severity: 2
    window: 'PT15M'
    query: 'Operation\n| where OperationCategory == "Data Collection Status"\n| where OperationStatus == "Warning"'
  }
]

resource alertLogs 'Microsoft.Insights/scheduledQueryRules@2023-12-01' = [for a in logAlerts: {
  name: 'unicloud-${envName}-${a.key}'
  location: location
  tags: tags
  properties: {
    displayName: 'unicloud-${envName}-${a.key}'
    description: a.text
    severity: a.severity
    enabled: true
    evaluationFrequency: 'PT5M'
    windowSize: a.window
    scopes: [
      la.id
    ]
    // A new workspace has no ContainerApp tables until the app logs its first line
    skipQueryValidation: true
    criteria: {
      allOf: [
        {
          query: replace(a.query, '{app}', appName)
          timeAggregation: 'Count'
          operator: 'GreaterThan'
          threshold: 0
          failingPeriods: {
            numberOfEvaluationPeriods: 1
            minFailingPeriodsToAlert: 1
          }
        }
      ]
    }
    autoMitigate: true
    actions: {
      actionGroups: [
        actionGroup.id
      ]
    }
  }
  dependsOn: [
    app
  ]
}]

// ================================================================ budget (notifies, never stops)
resource budget 'Microsoft.Consumption/budgets@2023-05-01' = if (createBudget) {
  name: 'unicloud-${envName}'
  properties: {
    category: 'Cost'
    amount: budgetAmount
    timeGrain: 'Monthly'
    timePeriod: {
      startDate: budgetStartDate
    }
    notifications: {
      actual50: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 50
        thresholdType: 'Actual'
        contactEmails: alertEmails
        contactGroups: [
          actionGroup.id
        ]
      }
      actual80: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 80
        thresholdType: 'Actual'
        contactEmails: alertEmails
        contactGroups: [
          actionGroup.id
        ]
      }
      forecast100: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 100
        thresholdType: 'Forecasted'
        contactEmails: alertEmails
        contactGroups: [
          actionGroup.id
        ]
      }
    }
  }
}

// ================================================================ dashboard (workbook)
var wbQueries = {
  requests: '${requestLog}| summarize requests = count() by bin(TimeGenerated, 1m), route\n| render timechart'
  errors: '${requestLog}| summarize total = count(), failed = countif(status >= 500) by bin(TimeGenerated, 5m), route\n| extend error_pct = round(100.0 * failed / total, 2)\n| project TimeGenerated, route, error_pct\n| render timechart'
  latency: '${requestLog}| where route in ("sign-in", "enrollment", "profile", "catalogue")\n| summarize requests = count(), failed = countif(status >= 500), p50 = percentile(ms, 50), p95 = percentile(ms, 95), p99 = percentile(ms, 99) by route'
  replicas: '${requestLog}| summarize replicas = dcount(tostring(e.replica)) by bin(TimeGenerated, 5m), revision = RevisionName_s\n| render timechart'
  resources: 'AzureMetrics\n| where ResourceProvider == "MICROSOFT.APP" and Resource =~ "{app}"\n| where MetricName in ("UsageNanoCores", "WorkingSetBytes", "RxBytes", "TxBytes", "Replicas")\n| summarize value = avg(Average) by bin(TimeGenerated, 5m), MetricName\n| render timechart'
  probes: 'ContainerAppSystemLogs_CL\n| where ContainerAppName_s == "{app}"\n| where Log_s has "probe" or Reason_s has_any ("Probe", "Terminat", "BackOff")\n| project TimeGenerated, RevisionName_s, Reason_s, Log_s\n| order by TimeGenerated desc'
  traces: 'AppRequests\n| where AppRoleName == "{app}"\n| summarize requests = count(), failed = countif(Success == false), p95 = percentile(DurationMs, 95) by OperationName\n| order by requests desc'
  dependencies: 'AppDependencies\n| where AppRoleName == "{app}"\n| summarize calls = count(), failed = countif(Success == false), p95 = percentile(DurationMs, 95) by Type, Target\n| order by p95 desc'
}

var wbTiles = [
  {
    key: 'requests'
    title: 'Requests per minute, by route group'
    viz: 'timechart'
  }
  {
    key: 'errors'
    title: '5xx share (%), by route group'
    viz: 'timechart'
  }
  {
    key: 'latency'
    title: 'Sign-in, enrollment, profile, catalogue: count, failures, p50 / p95 / p99 (ms)'
    viz: 'table'
  }
  {
    key: 'replicas'
    title: 'Replicas that served requests, by revision (watch a canary here)'
    viz: 'timechart'
  }
  {
    key: 'resources'
    title: 'CPU (nanocores), memory (bytes), network in/out (bytes), replicas'
    viz: 'timechart'
  }
  {
    key: 'probes'
    title: 'Probe failures and restarts'
    viz: 'table'
  }
  {
    key: 'traces'
    title: 'Application Insights: operations (needs the agent, Task 6)'
    viz: 'table'
  }
  {
    key: 'dependencies'
    title: 'Application Insights: database and HTTP calls'
    viz: 'table'
  }
]

var workbookContent = {
  version: 'Notebook/1.0'
  items: concat([
    {
      type: 1
      name: 'intro'
      content: {
        json: '## UniCloud ${envName}\nSign-in and enrollment at a glance. Tiles read the request log (RequestLogFilter) and, once the agent runs, Application Insights.'
      }
    }
    {
      type: 9
      name: 'parameters'
      content: {
        version: 'KqlParameterItem/1.0'
        parameters: [
          {
            id: 'time-range'
            version: 'KqlParameterItem/1.0'
            name: 'TimeRange'
            label: 'Time range'
            type: 4
            isRequired: true
            value: {
              durationMs: 3600000
            }
            typeSettings: {
              selectableValues: [
                {
                  durationMs: 900000
                }
                {
                  durationMs: 3600000
                }
                {
                  durationMs: 14400000
                }
                {
                  durationMs: 86400000
                }
                {
                  durationMs: 604800000
                }
              ]
            }
          }
        ]
      }
    }
  ], map(wbTiles, t => {
    type: 3
    name: t.key
    content: {
      version: 'KqlItem/1.0'
      title: t.title
      query: replace(wbQueries[t.key], '{app}', appName)
      size: 0
      timeContextFromParameter: 'TimeRange'
      queryType: 0
      resourceType: 'microsoft.operationalinsights/workspaces'
      crossComponentResources: [
        la.id
      ]
      visualization: t.viz
    }
  }))
  fallbackResourceIds: [
    la.id
  ]
  '$schema': 'https://github.com/Microsoft/Application-Insights-Workbooks/blob/master/schema/workbook.json'
}

resource workbook 'Microsoft.Insights/workbooks@2023-06-01' = {
  name: guid(resourceGroup().id, 'unicloud-workbook', envName)
  location: location
  tags: tags
  kind: 'shared'
  properties: {
    displayName: 'UniCloud ${envName}: sign-in and enrollment'
    category: 'workbook'
    sourceId: la.id
    serializedData: string(workbookContent)
  }
}

// ================================================================ outputs
output appUrl string = 'https://${appFqdn}'
output containerAppName string = appName
output keyVaultName string = kv.name
output mysqlServerName string = mysql.name
output mysqlHost string = mysql.properties.fullyQualifiedDomainName
output logWorkspaceName string = la.name
output appInsightsName string = appInsights.name
output deployerClientId string = createDeployer ? deployer.properties.clientId : ''