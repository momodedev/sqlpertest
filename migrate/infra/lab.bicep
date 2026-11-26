targetScope = 'resourceGroup'

param location string
param imageVersion string
param adminUsername string = 'sqlmigadmin'
@secure()
param adminPassword string

var prefix = 'sqlmig'
var subnet = '10.243.53.0/28'
var tags = {
  Purpose: 'SQL Server migration rehearsal'
  Environment: 'Lab'
}
var nodes = [
  { role: 'src', size: 'Standard_E32bs_v5', ip: '10.243.53.4' }
  { role: 'dst', size: 'Standard_E32bds_v5', ip: '10.243.53.5' }
]

resource nsg 'Microsoft.Network/networkSecurityGroups@2025-01-01' = {
  name: '${prefix}-nsg'
  location: location
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'BackupCopy'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourcePortRange: '*'
          sourceAddressPrefix: nodes[1].ip
          destinationAddressPrefix: nodes[0].ip
          destinationPortRange: '445'
        }
      }
      {
        name: 'DenyOtherInbound'
        properties: {
          priority: 200
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourcePortRange: '*'
          sourceAddressPrefix: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
    ]
  }
}

resource network 'Microsoft.Network/virtualNetworks@2025-01-01' = {
  name: '${prefix}-vnet'
  location: location
  tags: tags
  properties: {
    addressSpace: { addressPrefixes: [subnet] }
    subnets: [
      {
        name: 'lab'
        properties: {
          addressPrefix: subnet
          defaultOutboundAccess: false
          networkSecurityGroup: { id: nsg.id }
        }
      }
    ]
  }
}

resource nic 'Microsoft.Network/networkInterfaces@2025-01-01' = [for node in nodes: {
  name: '${prefix}-${node.role}-nic'
  location: location
  tags: tags
  properties: {
    enableAcceleratedNetworking: true
    ipConfigurations: [
      {
        name: 'primary'
        properties: {
          privateIPAllocationMethod: 'Static'
          privateIPAddress: node.ip
          subnet: { id: '${network.id}/subnets/lab' }
        }
      }
    ]
  }
}]

resource vm 'Microsoft.Compute/virtualMachines@2025-04-01' = [for (node, i) in nodes: {
  name: '${prefix}-${node.role}'
  location: location
  tags: tags
  properties: {
    hardwareProfile: { vmSize: node.size }
    securityProfile: {
      securityType: 'TrustedLaunch'
      uefiSettings: { secureBootEnabled: true, vTpmEnabled: true }
    }
    osProfile: {
      computerName: '${prefix}-${node.role}'
      adminUsername: adminUsername
      adminPassword: adminPassword
    }
    storageProfile: {
      imageReference: {
        publisher: 'MicrosoftSQLServer'
        offer: 'sql2019-ws2022'
        sku: 'sqldev-gen2'
        version: imageVersion
      }
      osDisk: {
        createOption: 'FromImage'
        name: '${prefix}-${node.role}-os'
        managedDisk: { storageAccountType: 'Premium_LRS' }
        deleteOption: 'Delete'
      }
      dataDisks: [for (role, lun) in ['data', 'log', 'backup']: {
        name: '${prefix}-${node.role}-${role}'
        lun: lun
        diskSizeGB: 32
        createOption: 'Empty'
        caching: 'None'
        managedDisk: { storageAccountType: 'Premium_LRS' }
        deleteOption: 'Delete'
      }]
    }
    networkProfile: { networkInterfaces: [{ id: nic[i].id, properties: { deleteOption: 'Delete' } }] }
    diagnosticsProfile: { bootDiagnostics: { enabled: true } }
  }
}]

output vmIds array = [for (node, i) in nodes: vm[i].id]
