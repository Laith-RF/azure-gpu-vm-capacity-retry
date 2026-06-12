<#
.SYNOPSIS
    All-in-one capacity-retry VM deployment script for Azure Automation.

.DESCRIPTION
    Self-contained runbook script: embeds the ARM template, sweeps zones for
    capacity, classifies retryable vs terminal failures, and optionally sends
    Teams notifications.

    Default OS is Windows Server 2022 Azure Edition. Linux is optional via -OsType linux.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string]$ResourceGroup,
    [string]$SubscriptionId = '',
    [string]$Location = 'uaenorth',
    [string]$VmName = 'gpu-nv36-a10',
    [string]$VmSize = 'Standard_NV36ads_A10_v5',
    [ValidateSet('windows', 'linux')] [string]$OsType = 'windows',
    [string]$AdminUsername = 'azureuser',
    [string]$AdminPassword = '',
    [string]$AdminSshPublicKey = '',
    [string]$VnetName = '',
    [string]$VnetAddressPrefix = '10.10.0.0/16',
    [string]$SubnetPrefix = '10.10.1.0/24',
    [bool]$CreatePublicIp = $true,
    [string]$OsDiskType = 'Premium_LRS',
    [hashtable]$Tags = @{ workload = 'gpu-capacity-retry'; managedBy = 'deploy-with-retry' },
    [string]$TeamsWebhookUrl = '',
    [string[]]$ZonesToTry = @('1', '2', '3', ''),
    [int]$MaxBackoffSeconds = 120,
    [int]$MaxThrottleRetriesPerZone = 2,
    [bool]$UseManagedIdentity = $true,
    [bool]$TreatNoCapacityAsSuccess = $true
)

$ErrorActionPreference = 'Stop'

$AllocationErrors = 'AllocationFailed|ZonalAllocationFailed|OverconstrainedAllocationRequest|SkuNotAvailable|NotAvailableForSubscription'
$TerminalErrors   = 'QuotaExceeded|OperationNotAllowed.*[Qq]uota|AuthorizationFailed|InvalidTemplate|InvalidParameter|ImageNotFound|SubscriptionNotRegistered'
$ThrottleErrors   = '429|TooManyRequests|excessive volume of traffic'

function Write-Log {
    param([string]$Message)
    Write-Output ("[{0}] {1}" -f (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'), $Message)
}

function Send-TeamsNotification {
    param([string]$Title, [string]$Text, [string]$Color)
    if ([string]::IsNullOrWhiteSpace($TeamsWebhookUrl)) {
        Write-Log 'No Teams webhook configured; skipping notification.'
        return
    }
    $payload = @{
        '@type'    = 'MessageCard'
        '@context' = 'http://schema.org/extensions'
        themeColor = $Color
        summary    = $Title
        sections   = @(@{ activityTitle = $Title; text = $Text })
    } | ConvertTo-Json -Depth 6
    try {
        Invoke-RestMethod -Uri $TeamsWebhookUrl -Method Post -ContentType 'application/json' -Body $payload | Out-Null
        Write-Log "Teams notification sent: $Title"
    } catch {
        Write-Log "WARN: Teams notification failed: $($_.Exception.Message)"
    }
}

function Get-DeploymentTemplateJson {
@'
{
  "$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#",
  "contentVersion": "1.0.0.0",
  "metadata": {
    "_generator": {
      "name": "bicep",
      "version": "0.39.26.7824",
      "templateHash": "16963713278711955587"
    }
  },
  "parameters": {
    "vmName": { "type": "string", "defaultValue": "gpu-nv36-a10" },
    "location": { "type": "string", "defaultValue": "uaenorth" },
    "vmSize": { "type": "string", "defaultValue": "Standard_NV36ads_A10_v5" },
    "osType": { "type": "string", "defaultValue": "windows", "allowedValues": ["windows", "linux"] },
    "zone": { "type": "string", "defaultValue": "", "allowedValues": ["", "1", "2", "3"] },
    "adminUsername": { "type": "string", "defaultValue": "azureuser" },
    "adminPassword": { "type": "securestring", "defaultValue": "" },
    "adminSshPublicKey": { "type": "securestring", "defaultValue": "" },
    "vnetName": { "type": "string", "defaultValue": "[format('{0}-vnet', parameters('vmName'))]" },
    "vnetAddressPrefix": { "type": "string", "defaultValue": "10.10.0.0/16" },
    "subnetPrefix": { "type": "string", "defaultValue": "10.10.1.0/24" },
    "createPublicIp": { "type": "bool", "defaultValue": true },
    "osDiskType": { "type": "string", "defaultValue": "Premium_LRS" },
    "tags": {
      "type": "object",
      "defaultValue": { "workload": "gpu-capacity-retry", "managedBy": "deploy-with-retry" }
    }
  },
  "variables": {
    "adminPort": "[if(equals(parameters('osType'), 'windows'), '3389', '22')]",
    "adminRuleName": "[if(equals(parameters('osType'), 'windows'), 'Allow-RDP-Inbound', 'Allow-SSH-Inbound')]",
    "imageReference": "[if(equals(parameters('osType'), 'windows'), createObject('publisher', 'MicrosoftWindowsServer', 'offer', 'WindowsServer', 'sku', '2022-datacenter-azure-edition', 'version', 'latest'), createObject('publisher', 'Canonical', 'offer', 'ubuntu-24_04-lts', 'sku', 'server', 'version', 'latest'))]",
    "subnetName": "default",
    "nicName": "[format('{0}-nic', parameters('vmName'))]",
    "nsgName": "[format('{0}-nsg', parameters('vmName'))]",
    "pipName": "[format('{0}-pip', parameters('vmName'))]"
  },
  "resources": [
    {
      "type": "Microsoft.Network/networkSecurityGroups",
      "apiVersion": "2023-11-01",
      "name": "[variables('nsgName')]",
      "location": "[parameters('location')]",
      "tags": "[parameters('tags')]",
      "properties": {
        "securityRules": [
          {
            "name": "[variables('adminRuleName')]",
            "properties": {
              "priority": 1000,
              "direction": "Inbound",
              "access": "Allow",
              "protocol": "Tcp",
              "sourceAddressPrefix": "*",
              "sourcePortRange": "*",
              "destinationAddressPrefix": "*",
              "destinationPortRange": "[variables('adminPort')]"
            }
          }
        ]
      }
    },
    {
      "type": "Microsoft.Network/virtualNetworks",
      "apiVersion": "2023-11-01",
      "name": "[parameters('vnetName')]",
      "location": "[parameters('location')]",
      "tags": "[parameters('tags')]",
      "properties": {
        "addressSpace": { "addressPrefixes": ["[parameters('vnetAddressPrefix')]"] },
        "subnets": [
          {
            "name": "[variables('subnetName')]",
            "properties": {
              "addressPrefix": "[parameters('subnetPrefix')]",
              "networkSecurityGroup": {
                "id": "[resourceId('Microsoft.Network/networkSecurityGroups', variables('nsgName'))]"
              }
            }
          }
        ]
      },
      "dependsOn": ["[resourceId('Microsoft.Network/networkSecurityGroups', variables('nsgName'))]"]
    },
    {
      "condition": "[parameters('createPublicIp')]",
      "type": "Microsoft.Network/publicIPAddresses",
      "apiVersion": "2023-11-01",
      "name": "[variables('pipName')]",
      "location": "[parameters('location')]",
      "tags": "[parameters('tags')]",
      "sku": { "name": "Standard" },
      "zones": "[if(empty(parameters('zone')), null(), createArray(parameters('zone')))]",
      "properties": { "publicIPAllocationMethod": "Static" }
    },
    {
      "type": "Microsoft.Network/networkInterfaces",
      "apiVersion": "2023-11-01",
      "name": "[variables('nicName')]",
      "location": "[parameters('location')]",
      "tags": "[parameters('tags')]",
      "properties": {
        "ipConfigurations": [
          {
            "name": "ipconfig1",
            "properties": {
              "subnet": { "id": "[format('{0}/subnets/{1}', resourceId('Microsoft.Network/virtualNetworks', parameters('vnetName')), variables('subnetName'))]" },
              "privateIPAllocationMethod": "Dynamic",
              "publicIPAddress": "[if(parameters('createPublicIp'), createObject('id', resourceId('Microsoft.Network/publicIPAddresses', variables('pipName'))), null())]"
            }
          }
        ]
      },
      "dependsOn": [
        "[resourceId('Microsoft.Network/publicIPAddresses', variables('pipName'))]",
        "[resourceId('Microsoft.Network/virtualNetworks', parameters('vnetName'))]"
      ]
    },
    {
      "type": "Microsoft.Compute/virtualMachines",
      "apiVersion": "2024-07-01",
      "name": "[parameters('vmName')]",
      "location": "[parameters('location')]",
      "tags": "[parameters('tags')]",
      "zones": "[if(empty(parameters('zone')), null(), createArray(parameters('zone')))]",
      "properties": {
        "hardwareProfile": { "vmSize": "[parameters('vmSize')]" },
        "storageProfile": {
          "imageReference": "[variables('imageReference')]",
          "osDisk": {
            "createOption": "FromImage",
            "managedDisk": { "storageAccountType": "[parameters('osDiskType')]" }
          }
        },
        "osProfile": "[if(equals(parameters('osType'), 'windows'), createObject('computerName', parameters('vmName'), 'adminUsername', parameters('adminUsername'), 'adminPassword', parameters('adminPassword'), 'windowsConfiguration', createObject('provisionVMAgent', true(), 'enableAutomaticUpdates', true())), createObject('computerName', parameters('vmName'), 'adminUsername', parameters('adminUsername'), 'linuxConfiguration', createObject('disablePasswordAuthentication', true(), 'ssh', createObject('publicKeys', createArray(createObject('path', format('/home/{0}/.ssh/authorized_keys', parameters('adminUsername')), 'keyData', parameters('adminSshPublicKey')))))))]",
        "networkProfile": {
          "networkInterfaces": [
            { "id": "[resourceId('Microsoft.Network/networkInterfaces', variables('nicName'))]" }
          ]
        }
      },
      "dependsOn": ["[resourceId('Microsoft.Network/networkInterfaces', variables('nicName'))]"]
    }
  ]
}
'@
}

function New-TemplateParameterObject {
    param([string]$Zone)
    $effectiveVnetName = if ([string]::IsNullOrWhiteSpace($VnetName)) { "$VmName-vnet" } else { $VnetName }
    @{
        vmName = $VmName
        location = $Location
        vmSize = $VmSize
        osType = $OsType
        zone = $Zone
        adminUsername = $AdminUsername
        adminPassword = $AdminPassword
        adminSshPublicKey = $AdminSshPublicKey
        vnetName = $effectiveVnetName
        vnetAddressPrefix = $VnetAddressPrefix
        subnetPrefix = $SubnetPrefix
        createPublicIp = $CreatePublicIp
        osDiskType = $OsDiskType
        tags = $Tags
    }
}

if ($OsType -eq 'windows' -and [string]::IsNullOrWhiteSpace($AdminPassword)) {
    throw 'AdminPassword is required when OsType is windows.'
}

if ($OsType -eq 'linux' -and [string]::IsNullOrWhiteSpace($AdminSshPublicKey)) {
    throw 'AdminSshPublicKey is required when OsType is linux.'
}

if ($UseManagedIdentity) {
    Write-Log 'Authenticating with managed identity.'
    Connect-AzAccount -Identity | Out-Null
}

if (-not [string]::IsNullOrWhiteSpace($SubscriptionId)) {
    Set-AzContext -SubscriptionId $SubscriptionId | Out-Null
}

$script:LastFailureDetail = ''

function Invoke-ZoneAttempt {
    param([string]$Zone, [string]$TemplateFile)
    $zoneLabel = if ([string]::IsNullOrEmpty($Zone)) { 'regional' } else { $Zone }
    $depName = "capacity-retry-$VmName-z$zoneLabel-$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"
    Write-Log "Attempting deploy: vm=$VmName size=$VmSize os=$OsType zone=$zoneLabel rg=$ResourceGroup"
    try {
        New-AzResourceGroupDeployment `
            -ResourceGroupName $ResourceGroup `
            -Name $depName `
            -TemplateFile $TemplateFile `
            -TemplateParameterObject (New-TemplateParameterObject -Zone $Zone) `
            -Mode Incremental `
            -ErrorAction Stop | Out-Null
        Write-Log "SUCCESS in zone=$zoneLabel."
        return 0
    } catch {
        $errorMessages = @()
        if (-not [string]::IsNullOrWhiteSpace($_.ErrorDetails.Message)) {
            $errorMessages += $_.ErrorDetails.Message
        }
        if (-not [string]::IsNullOrWhiteSpace($_.Exception.Message)) {
            $errorMessages += $_.Exception.Message
        }

        try {
            $failedOperation = Get-AzResourceGroupDeploymentOperation `
                -ResourceGroupName $ResourceGroup `
                -DeploymentName $depName `
                -ErrorAction Stop |
                Where-Object { $_.Properties.ProvisioningState -eq 'Failed' } |
                Select-Object -First 1

            if ($null -ne $failedOperation -and $null -ne $failedOperation.Properties.StatusMessage) {
                $statusMessage = $failedOperation.Properties.StatusMessage | ConvertTo-Json -Depth 20 -Compress
                if (-not [string]::IsNullOrWhiteSpace($statusMessage)) {
                    $errorMessages += "DeploymentOperationStatusMessage=$statusMessage"
                }
            }
        } catch {
            # Keep original deployment error if operation lookup is unavailable.
        }

        $msg = ($errorMessages | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique) -join ' | '
        if ([string]::IsNullOrWhiteSpace($msg)) {
            $msg = 'Unknown deployment failure. No error details were returned.'
        }

        if ($msg -match $ThrottleErrors)   { Write-Log "THROTTLED in zone=$zoneLabel. Details: $msg"; return 100 }
        if ($msg -match $TerminalErrors)   { $script:LastFailureDetail = "zone=$zoneLabel | $msg"; Write-Log "TERMINAL error in zone=${zoneLabel}: $msg"; return 1 }
        if ($msg -match $AllocationErrors) { Write-Log "No capacity in zone=$zoneLabel (retryable)."; return 75 }
        $script:LastFailureDetail = "zone=$zoneLabel | $msg"
        Write-Log "UNKNOWN error in zone=$zoneLabel (treating as terminal): $msg"
        return 1
    }
}

function Invoke-Cycle {
    param([string]$TemplateFile)

    foreach ($zone in $ZonesToTry) {
        $backoff = 30
        $throttleRetries = 0
        while ($true) {
            $r = Invoke-ZoneAttempt -Zone $zone -TemplateFile $TemplateFile
            switch ($r) {
                0   { return 0 }
                100 {
                    $throttleRetries++
                    if ($throttleRetries -gt $MaxThrottleRetriesPerZone) {
                        $script:LastFailureDetail = "zone=$zone | Throttling exceeded retry limit ($MaxThrottleRetriesPerZone)."
                        Write-Log "THROTTLED in zone=$zone and exceeded retry limit ($MaxThrottleRetriesPerZone)."
                        return 1
                    }
                    Write-Log "Backing off ${backoff}s due to throttling."
                    Start-Sleep -Seconds $backoff
                    $backoff = [Math]::Min($backoff * 2, $MaxBackoffSeconds)
                    continue
                }
                1   { return 1 }
                75  { break }
            }
            break
        }
    }
    return 75
}

$templatePath = Join-Path $env:TEMP "capacity-retry-template-$([Guid]::NewGuid().ToString('N')).json"
Set-Content -Path $templatePath -Value (Get-DeploymentTemplateJson) -Encoding UTF8

Write-Log "Starting capacity-retry deploy. Single-cycle mode. Zones='$($ZonesToTry -join ',')'"

try {
    $result = Invoke-Cycle -TemplateFile $templatePath
    if ($result -eq 0) {
        $text = "VM **$VmName** ($VmSize, $OsType) deployed successfully in $Location at $((Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm')) UTC. Resource group: $ResourceGroup."
        Write-Log $text
        Send-TeamsNotification -Title 'VM deployment SUCCEEDED' -Text $text -Color '2EB886'
        exit 0
    }

    if ($result -eq 1) {
        $text = "Capacity-retry for **$VmName** stopped on a terminal error (quota, auth, template, or unknown). Manual review needed."
        Write-Log $text
        if (-not [string]::IsNullOrWhiteSpace($script:LastFailureDetail)) {
            Write-Log "Failure detail: $($script:LastFailureDetail)"
        }
        Send-TeamsNotification -Title 'VM deployment STOPPED (needs attention)' -Text $text -Color 'D7263D'
        exit 1
    }

    if ($TreatNoCapacityAsSuccess) {
        Write-Log 'No capacity this cycle. Exiting 0 so scheduled runbooks stay healthy.'
        exit 0
    }

    Write-Log 'No capacity this cycle. Exiting 75 for the scheduler to re-invoke.'
    exit 75
} finally {
    if (Test-Path -Path $templatePath) {
        Remove-Item -Path $templatePath -Force
    }
}
