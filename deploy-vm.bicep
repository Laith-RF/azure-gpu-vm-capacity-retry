// ----------------------------------------------------------------------------
// Atomic deployment for a VM in a capacity-constrained region.
//
// Why a single template: NIC / NSG / public IP are created before the VM. If the
// VM allocation fails (no capacity), redeploying this template with the SAME
// resource names is idempotent (Incremental mode) — existing dependencies are
// reused, so retries never accumulate orphaned NICs / disks / IPs.
//
// The 'zone' parameter lets the retry wrapper sweep zones 1/2/3 (and zone-less)
// on each cycle, since capacity surfaces per zone.
// ----------------------------------------------------------------------------

targetScope = 'resourceGroup'

@description('VM name. Keep stable across retries so deployments stay idempotent.')
param vmName string = 'gpu-nv36-a10'

@description('Azure region. Default UAE North.')
param location string = 'uaenorth'

@description('VM size.')
param vmSize string = 'Standard_NV36ads_A10_v5'

@description('Operating system for the VM.')
@allowed([
  'windows'
  'linux'
])
param osType string = 'windows'

@description('Availability zone: "1", "2", "3", or "" for no zone (regional).')
@allowed([
  ''
  '1'
  '2'
  '3'
])
param zone string = ''

@description('Admin username.')
param adminUsername string = 'azureuser'

@description('Admin password for Windows. Leave blank only if deploying Linux.')
@secure()
param adminPassword string = ''

@description('SSH public key for the admin user (Linux only).')
@secure()
param adminSshPublicKey string = ''

@description('Existing VNet name. Leave default to create one.')
param vnetName string = '${vmName}-vnet'

@description('Address space for the VNet (only used if created here).')
param vnetAddressPrefix string = '10.10.0.0/16'

@description('Subnet prefix.')
param subnetPrefix string = '10.10.1.0/24'

@description('Create a public IP. Set false for private-only workloads.')
param createPublicIp bool = true

@description('OS disk type. PremiumV2_LRS / Premium_LRS recommended for GPU.')
param osDiskType string = 'Premium_LRS'

@description('Tags applied to all resources.')
param tags object = {
  workload: 'gpu-capacity-retry'
  managedBy: 'deploy-with-retry'
}

var adminPort = osType == 'windows' ? '3389' : '22'
var adminRuleName = osType == 'windows' ? 'Allow-RDP-Inbound' : 'Allow-SSH-Inbound'
var imageReference = osType == 'windows'
  ? {
      publisher: 'MicrosoftWindowsServer'
      offer: 'WindowsServer'
      sku: '2022-datacenter-azure-edition'
      version: 'latest'
    }
  : {
      publisher: 'Canonical'
      offer: 'ubuntu-24_04-lts'
      sku: 'server'
      version: 'latest'
    }

var subnetName = 'default'
var nicName = '${vmName}-nic'
var nsgName = '${vmName}-nsg'
var pipName = '${vmName}-pip'

resource nsg 'Microsoft.Network/networkSecurityGroups@2023-11-01' = {
  name: nsgName
  location: location
  tags: tags
  properties: {
    securityRules: [
      {
        name: adminRuleName
        properties: {
          priority: 1000
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: adminPort
        }
      }
    ]
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2023-11-01' = {
  name: vnetName
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [ vnetAddressPrefix ]
    }
    subnets: [
      {
        name: subnetName
        properties: {
          addressPrefix: subnetPrefix
          networkSecurityGroup: {
            id: nsg.id
          }
        }
      }
    ]
  }
}

resource pip 'Microsoft.Network/publicIPAddresses@2023-11-01' = if (createPublicIp) {
  name: pipName
  location: location
  tags: tags
  sku: {
    name: 'Standard'
  }
  zones: empty(zone) ? null : [ zone ]
  properties: {
    publicIPAllocationMethod: 'Static'
  }
}

resource nic 'Microsoft.Network/networkInterfaces@2023-11-01' = {
  name: nicName
  location: location
  tags: tags
  properties: {
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          subnet: {
            id: '${vnet.id}/subnets/${subnetName}'
          }
          privateIPAllocationMethod: 'Dynamic'
          publicIPAddress: createPublicIp ? {
            id: pip.id
          } : null
        }
      }
    ]
  }
}

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: vmName
  location: location
  tags: tags
  // The zone array is the load-bearing line for capacity sweeping.
  zones: empty(zone) ? null : [ zone ]
  properties: {
    hardwareProfile: {
      vmSize: vmSize
    }
    storageProfile: {
      imageReference: imageReference
      osDisk: {
        createOption: 'FromImage'
        managedDisk: {
          storageAccountType: osDiskType
        }
      }
    }
    osProfile: osType == 'windows' ? {
      computerName: vmName
      adminUsername: adminUsername
      adminPassword: adminPassword
      windowsConfiguration: {
        provisionVMAgent: true
        enableAutomaticUpdates: true
      }
    } : {
      computerName: vmName
      adminUsername: adminUsername
      linuxConfiguration: {
        disablePasswordAuthentication: true
        ssh: {
          publicKeys: [
            {
              path: '/home/${adminUsername}/.ssh/authorized_keys'
              keyData: adminSshPublicKey
            }
          ]
        }
      }
    }
    networkProfile: {
      networkInterfaces: [
        {
          id: nic.id
        }
      ]
    }
  }
}

output vmId string = vm.id
output vmName string = vm.name
output zoneUsed string = empty(zone) ? 'regional (no zone)' : zone
output privateIp string = nic.properties.ipConfigurations[0].properties.privateIPAddress
output publicIpId string = createPublicIp ? pip.id : ''
