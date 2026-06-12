// ----------------------------------------------------------------------------
// Backstop notification: fires when the target VM is successfully created,
// independent of the deploy script's own Teams call. This catches the success
// even if the script's notification line fails (network blip, bad webhook).
//
// Activity Log alerts evaluate the subscription Activity Log, so this lives at
// subscription scope and filters on the VM write operation completing.
// ----------------------------------------------------------------------------

targetScope = 'resourceGroup'

@description('Name for the Activity Log alert.')
param alertName string = 'gpu-vm-deploy-succeeded'

@description('Resource group that contains the VM (scopes the alert).')
param resourceGroupName string

@description('Email address(es) to notify on success.')
param notificationEmails array = [
  'owais.ahmed@microsoft.com'
]

@description('Optional Teams Incoming Webhook for the action group.')
param teamsWebhookUrl string = ''

var subscriptionScope = subscription().id
var rgScope = '${subscriptionScope}/resourceGroups/${resourceGroupName}'

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = {
  name: '${alertName}-ag'
  location: 'global'
  properties: {
    groupShortName: 'vmdeploy'
    enabled: true
    emailReceivers: [for (email, i) in notificationEmails: {
      name: 'email${i}'
      emailAddress: email
      useCommonAlertSchema: true
    }]
    webhookReceivers: empty(teamsWebhookUrl) ? [] : [
      {
        name: 'teamsWebhook'
        serviceUri: teamsWebhookUrl
        useCommonAlertSchema: true
      }
    ]
  }
}

resource alert 'Microsoft.Insights/activityLogAlerts@2020-10-01' = {
  name: alertName
  location: 'global'
  properties: {
    enabled: true
    scopes: [ rgScope ]
    condition: {
      allOf: [
        {
          field: 'category'
          equals: 'Administrative'
        }
        {
          field: 'operationName'
          equals: 'Microsoft.Compute/virtualMachines/write'
        }
        {
          field: 'status'
          equals: 'Succeeded'
        }
      ]
    }
    actions: {
      actionGroups: [
        {
          actionGroupId: actionGroup.id
        }
      ]
    }
  }
}

output actionGroupId string = actionGroup.id
output alertId string = alert.id
