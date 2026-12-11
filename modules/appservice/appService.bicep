// Pike naming:
//   App Service plan:     asp-pike-<purpose>-<env>                  e.g. asp-pike-app-dev
//   Web app:              app-pike-<purpose>-<env>-<suffix>         e.g. app-pike-app-dev + 6-char suffix
//   Integration subnet:   snet-<purpose>-app inside vnet-pike-<env> (delegated to Microsoft.Web/serverFarms)
//
// Microsoft rules:
//   Plan (Microsoft.Web/serverfarms): resource group scope, 1-60 characters, letters, digits and hyphens.
//   Web app (Microsoft.Web/sites): globally unique (it is the host name <name>.azurewebsites.net),
//   2-60 characters, letters, digits and hyphens, cannot start or end with a hyphen.
//
// Globally defined GUID: resourceGuid = guid(resource group ID, resource type), declared here in the
// module (not in the workflow). The resource group ID already contains the subscription ID, so the GUID
// is unique across Azure. <suffix> = uniqueString(resourceGuid), so the name is derived from that GUID.
// It is deterministic, so a re-run in the same resource group gets the same name (idempotent), while another
// subscription / resource group gets a different one.
// Length: app-pike-(9) + purpose(2-11) + -(1) + env(2-4) + -(1) + suffix(6) = 21-32 characters.
//
// Linux plan and web app. Fixed security baseline (not configurable): HTTPS only, FTP and basic-auth
// (publishing profile) deployments off, remote debugging off, the SCM (deployment) site uses the same
// access restrictions as the app. Every other value comes from the GitHub Environment.

@description('Environment token.')
@allowed(['dev', 'qa', 'uat', 'prod'])
param environmentName string

@description('Workload token (used for the workload tag).')
@minLength(3)
@maxLength(60)
param workload string

@description('Deployment purpose token (input.json target.purpose), lowercase letters/digits.')
@minLength(2)
@maxLength(11)
param purpose string

@description('Azure region. Must match the VNet region for VNet integration.')
param location string

@description('App Service plan SKU, for example B1, S1, P0v3 or P1v3.')
param skuName string

@description('Number of plan instances (at least 2 when zone-redundant).')
@minValue(1)
@maxValue(30)
param capacity int

@description('Spread the plan instances across availability zones (Premium v2/v3, 2 or more instances). Fixed at creation.')
param zoneRedundant bool

@description('Linux runtime stack (linuxFxVersion), for example DOTNETCORE|8.0, NODE|20-lts, PYTHON|3.12 or JAVA|17-java17.')
param linuxFxVersion string

@description('Keep the app loaded when idle. Not supported on the Free (F1) and Shared (D1) SKUs.')
param alwaysOn bool

@description('Minimum TLS version for the app and its SCM site.')
@allowed([
  '1.2'
  '1.3'
])
param minTlsVersion string

@description('Public network access to the app.')
@allowed([
  'Enabled'
  'Disabled'
])
param publicNetworkAccess string

@description('IP ranges allowed to reach the app while public, for example ["203.0.113.10","198.51.100.0/24"]. Everything else is denied. [] = no public source allowed.')
param allowedIpRanges array

@description('Send all outbound traffic through the integration subnet (true) or only private (RFC 1918) traffic (false).')
param routeAllTraffic bool

@description('CIDR of the integration subnet snet-<purpose>-app (/28 or larger; /26 recommended).')
param subnetAddressPrefix string

@description('App settings as a JSON object of name/value pairs. A deployment replaces all app settings with this list.')
param appSettings object

@description('Tags. Must contain owner, cost-center and data-class; env and workload are added here.')
param tags object

var resourceTags = union(tags, { env: environmentName, workload: workload })
var resourceGuid = guid(resourceGroup().id, 'Microsoft.Web/sites')
var planName = 'asp-pike-${purpose}-${environmentName}'
var webAppName = toLower('app-pike-${purpose}-${environmentName}-${take(uniqueString(resourceGuid), 6)}')
var vnetName = 'vnet-pike-${environmentName}'
var subnetName = 'snet-${purpose}-app'

// App Service admits every source while a site has no rules, so the app denies by default and allows only
// these ranges. App Service takes CIDR notation, so a bare address becomes /32.
var accessRules = [
  for (range, i) in allowedIpRanges: {
    name: 'allow-ip-${i}'
    priority: 100 + i
    action: 'Allow'
    ipAddress: contains(range, '/') ? range : '${range}/32'
  }
]

var appSettingsList = [
  for setting in items(appSettings): {
    name: setting.key
    value: string(setting.value)
  }
]

resource existingVnet 'Microsoft.Network/virtualNetworks@2023-09-01' existing = {
  name: vnetName
}

resource integrationSubnet 'Microsoft.Network/virtualNetworks/subnets@2023-09-01' = {
  parent: existingVnet
  name: subnetName
  properties: {
    addressPrefix: subnetAddressPrefix
    delegations: [
      {
        name: 'app-service-delegation'
        properties: {
          serviceName: 'Microsoft.Web/serverFarms'
        }
      }
    ]
  }
}

resource plan 'Microsoft.Web/serverfarms@2023-12-01' = {
  name: planName
  location: location
  tags: resourceTags
  kind: 'linux'
  sku: {
    name: skuName
    capacity: capacity
  }
  properties: {
    reserved: true
    zoneRedundant: zoneRedundant
  }
}

resource webApp 'Microsoft.Web/sites@2023-12-01' = {
  name: webAppName
  location: location
  tags: resourceTags
  kind: 'app,linux'
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    serverFarmId: plan.id
    reserved: true
    httpsOnly: true
    clientAffinityEnabled: false
    publicNetworkAccess: publicNetworkAccess
    virtualNetworkSubnetId: integrationSubnet.id
    vnetRouteAllEnabled: routeAllTraffic
    siteConfig: {
      linuxFxVersion: linuxFxVersion
      alwaysOn: alwaysOn
      minTlsVersion: minTlsVersion
      scmMinTlsVersion: minTlsVersion
      ftpsState: 'Disabled'
      remoteDebuggingEnabled: false
      http20Enabled: true
      ipSecurityRestrictions: accessRules
      ipSecurityRestrictionsDefaultAction: 'Deny'
      scmIpSecurityRestrictionsUseMain: true
      scmIpSecurityRestrictionsDefaultAction: 'Deny'
      appSettings: appSettingsList
    }
  }
}

// No FTP and no basic-auth (publishing profile) deployments: teams deploy with Entra ID.
resource ftpPolicy 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2023-12-01' = {
  parent: webApp
  name: 'ftp'
  properties: {
    allow: false
  }
}

// App Service applies one change to a site at a time, so the site's own writes run one after another.
resource scmPolicy 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2023-12-01' = {
  parent: webApp
  name: 'scm'
  properties: {
    allow: false
  }
  dependsOn: [
    ftpPolicy
  ]
}

output deployedResourceId string = webApp.id
output deployedResourceName string = webApp.name
output resourceGuid string = resourceGuid
output appServicePlanId string = plan.id
output appServicePlanName string = plan.name
output defaultHostName string = webApp.properties.defaultHostName
output principalId string = webApp.identity.principalId
output integrationSubnetId string = integrationSubnet.id
