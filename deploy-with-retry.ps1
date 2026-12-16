<#
.SYNOPSIS
    Deploys one regional Azure VM, leaving capacity retries to an external schedule.
.DESCRIPTION
    Use an Azure Automation PowerShell 7.4 runtime with Az.Accounts and Az.Resources.
    Each job attempts one deployment, with bounded retries for throttling only.
    Logs use Verbose and Warning streams; enable verbose logging on the runbook.
    Successful jobs emit one structured result. Terminal errors fail the job.

    Networking defaults to private access. Public access requires an explicit,
    restricted AdminSourceAddressPrefix. For an existing public-IP deployment,
    explicitly set CreatePublicIp=true to avoid detaching its public IP on retry.
    An omitted admin source removes the previous explicit RDP/SSH NSG rule.
    Existing schedules are NOT disabled automatically: disable them after success.
    Do not overlap jobs targeting the same VM or network.

    ExistingSubnetResourceId uses an existing subnet without redeploying its
    VNet, subnet or subnet NSG. Otherwise this runbook manages its own VNet.
    Existing-subnet mode attaches the runbook's NSG to its NIC instead.
    The subnet must be in the VM's subscription and region; the identity needs
    subnet read/join permission. This does not migrate an existing VM between VNets.

    AdminPassword and TeamsWebhookUrl remain string parameters for compatibility.
    Do not save secrets in source control or expose job/schedule inputs. Prefer
    AdminCredentialAssetName for Windows credentials in Azure Automation; the
    asset supplies both username and password. Teams endpoints must accept
    MessageCard JSON; workflow-specific webhook payloads may need adaptation.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$ResourceGroup,
    [string]$SubscriptionId = '',
    [ValidateNotNullOrEmpty()]
    [string]$Location = 'uaenorth',
    [ValidateLength(1, 64)]
    [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9-]*$')]
    [string]$VmName = 'gpu-nv36-a10',
    [ValidateNotNullOrEmpty()]
    [string]$VmSize = 'Standard_NC40ads_H100_v5',
    [ValidateSet('windows', 'linux')]
    [string]$OsType = 'windows',
    [string]$AdminUsername = 'azureuser',
    [string]$AdminPassword = '',
    [string]$AdminCredentialAssetName = '',
    [string]$AdminSshPublicKey = '',
    [string]$VnetName = '',
    [string]$VnetAddressPrefix = '10.10.0.0/16',
    [string]$SubnetPrefix = '10.10.1.0/24',
    [bool]$CreatePublicIp = $false,
    [string]$AdminSourceAddressPrefix = '',
    [ValidateSet('Standard_LRS', 'StandardSSD_LRS', 'Premium_LRS')]
    [string]$OsDiskType = 'Premium_LRS',
    [hashtable]$Tags = @{ workload = 'gpu-capacity-retry'; managedBy = 'deploy-with-retry' },
    [string]$TeamsWebhookUrl = '',
    [ValidateRange(1, 3600)]
    [int]$MaxBackoffSeconds = 120,
    [ValidateRange(0, 10)]
    [int]$MaxThrottleRetries = 2,
    [bool]$UseManagedIdentity = $true,
    [bool]$TreatNoCapacityAsSuccess = $true,
    [string]$ExistingSubnetResourceId = ''
)

$ErrorActionPreference = 'Stop'

function Protect-LogText {
    param([AllowEmptyString()][string]$Text)

    foreach ($secret in @($AdminPassword, $TeamsWebhookUrl, $resolvedPassword)) {
        if (-not [string]::IsNullOrEmpty($secret)) {
            $Text = $Text.Replace($secret, '[REDACTED]')
        }
    }
    return $Text
}

function Write-Log {
    param(
        [string]$Message,
        [switch]$Warning
    )

    $line = '[{0}] {1}' -f [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'),
        (Protect-LogText $Message)
    if ($Warning) {
        Write-Warning $line -WarningAction Continue
    } else {
        Write-Verbose $line -Verbose
    }
}

function Get-ObjectProperty {
    param($Object, [string]$Name)

    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        return $Object[$Name]
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function Add-ErrorEvidence {
    param(
        $Node,
        [System.Collections.Generic.HashSet[string]]$Codes,
        [System.Collections.Generic.List[string]]$Messages,
        [int]$Depth = 0
    )

    if ($null -eq $Node) { return }
    if ($Depth -gt 20) {
        [void]$Codes.Add('DiagnosticDepthExceeded')
        $Messages.Add('Nested Azure error exceeded the diagnostic depth limit.')
        return
    }

    if ($Node -is [string]) {
        if ([string]::IsNullOrWhiteSpace($Node)) { return }
        $text = $Node.Trim()
        if ($text.StartsWith('{') -or $text.StartsWith('[')) {
            try {
                $parsed = ConvertFrom-Json -InputObject $text -ErrorAction Stop
                Add-ErrorEvidence -Node $parsed -Codes $Codes -Messages $Messages -Depth ($Depth + 1)
                return
            } catch {
                Write-Log 'An error payload was not valid JSON; retaining its text.'
            }
        }
        $Messages.Add($text)
        # Az sometimes returns "Code=...; Message=..." instead of JSON.
        foreach ($match in [regex]::Matches($text, '(?i)\b(?:ErrorCode|Code)\s*[:=]\s*([A-Za-z][A-Za-z0-9_.]*)')) {
            [void]$Codes.Add($match.Groups[1].Value)
        }
        return
    }

    if ($Node -is [System.Collections.IEnumerable] -and
        $Node -isnot [System.Collections.IDictionary]) {
        foreach ($item in $Node) {
            Add-ErrorEvidence -Node $item -Codes $Codes -Messages $Messages -Depth ($Depth + 1)
        }
        return
    }

    $code = [string](Get-ObjectProperty $Node 'code')
    if (-not [string]::IsNullOrWhiteSpace($code)) {
        [void]$Codes.Add($code)
    }
    $message = Get-ObjectProperty $Node 'message'
    if ($null -ne $message) {
        Add-ErrorEvidence -Node ([string]$message) -Codes $Codes -Messages $Messages -Depth ($Depth + 1)
    }
    foreach ($name in @('error', 'details', 'innererror', 'innererrors')) {
        $child = Get-ObjectProperty $Node $name
        if ($null -ne $child) {
            Add-ErrorEvidence -Node $child -Codes $Codes -Messages $Messages -Depth ($Depth + 1)
        }
    }
}

function Get-DeploymentFailure {
    param(
        [System.Management.Automation.ErrorRecord]$Failure,
        [string]$DeploymentName,
        $Context,
        [System.Management.Automation.ErrorRecord[]]$AdditionalErrors = @()
    )

    $codes = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $messages = [System.Collections.Generic.List[string]]::new()
    $httpStatuses = [System.Collections.Generic.List[int]]::new()
    $capacityCodes = @('AllocationFailed', 'OverconstrainedAllocationRequest', 'SkuNotAvailable')
    $throttleCodes = @('TooManyRequests', 'Throttled', 'Throttling')
    $wrapperCodes = @('InvalidTemplateDeployment', 'DeploymentFailed', 'ResourceDeploymentFailure', 'ResourceOperationFailure')

    foreach ($record in (@($Failure) + @($AdditionalErrors))) {
        if ($null -eq $record) { continue }
        Add-ErrorEvidence -Node $record.ErrorDetails.Message -Codes $codes -Messages $messages
        $exception = $record.Exception
        for ($i = 0; $null -ne $exception -and $i -lt 10; $i++) {
            Add-ErrorEvidence -Node $exception.Message -Codes $codes -Messages $messages
            Add-ErrorEvidence -Node (Get-ObjectProperty $exception 'Body') -Codes $codes -Messages $messages
            $response = Get-ObjectProperty $exception 'Response'
            $status = Get-ObjectProperty $response 'StatusCode'
            if ($null -ne $status) { $httpStatuses.Add([int]$status) }
            $content = Get-ObjectProperty $response 'Content'
            if ($content -is [string]) {
                Add-ErrorEvidence -Node $content -Codes $codes -Messages $messages
            } elseif ($null -ne $content -and $null -ne $content.PSObject.Methods['ReadAsStringAsync']) {
                try {
                    $body = $content.ReadAsStringAsync().GetAwaiter().GetResult()
                    Add-ErrorEvidence -Node $body -Codes $codes -Messages $messages
                } catch {
                    Write-Log "Could not read the error response body: $($_.Exception.Message)" -Warning
                }
            }
            $exception = $exception.InnerException
        }
    }

    $initialCauses = @($codes | Where-Object { $_ -notin $wrapperCodes })
    $onlyThrottle = @($initialCauses | Where-Object { $_ -notin $throttleCodes }).Count -eq 0 -and
        ($initialCauses.Count -gt 0 -or $httpStatuses.Contains(429))

    # Avoid extra ARM requests when the original error is already pure throttling.
    if (-not $onlyThrottle) {
        $lookupOperations = $true
        # Preflight failures may have no deployment record or resource operations.
        try {
            $group = [Uri]::EscapeDataString($ResourceGroup)
            $subscription = [Uri]::EscapeDataString($Context.Subscription.Id)
            $path = "/subscriptions/$subscription/resourceGroups/$group/providers/Microsoft.Resources/deployments/${DeploymentName}?api-version=2022-09-01"
            $response = Invoke-AzRestMethod -Path $path -Method GET -DefaultProfile $Context -ErrorAction Stop
            if ([int]$response.StatusCode -eq 404) {
                $lookupOperations = $false
                Write-Log 'No deployment record exists (HTTP 404); preflight can reject a request before a record is created. Using captured cmdlet errors.'
            } elseif ([int]$response.StatusCode -ne 200) {
                throw "Deployment diagnostic lookup returned HTTP $($response.StatusCode)."
            } else {
                $deployment = ConvertFrom-Json -InputObject $response.Content -ErrorAction Stop
                Add-ErrorEvidence -Node $deployment.properties.error -Codes $codes -Messages $messages
            }
        } catch {
            Write-Log "Deployment error lookup unavailable: $($_.Exception.Message)" -Warning
        }

        if ($lookupOperations) {
            try {
                $operations = @(Get-AzResourceGroupDeploymentOperation `
                    -ResourceGroupName $ResourceGroup -DeploymentName $DeploymentName `
                    -DefaultProfile $Context -ErrorAction Stop)
                foreach ($operation in $operations) {
                    if ($operation.Properties.ProvisioningState -eq 'Failed') {
                        Add-ErrorEvidence -Node $operation.Properties.StatusMessage -Codes $codes -Messages $messages
                    }
                }
            } catch {
                Write-Log "Deployment operation lookup unavailable: $($_.Exception.Message)" -Warning
            }
        }
    }

    $causes = @($codes | Where-Object { $_ -notin $wrapperCodes })
    $unclassified = @($causes | Where-Object { $_ -notin $capacityCodes -and $_ -notin $throttleCodes })

    # A terminal or unknown cause must never be hidden by another retryable cause.
    $status = 'Terminal'
    if ($unclassified.Count -eq 0) {
        if ($causes.Count -gt 0 -and @($causes | Where-Object { $_ -notin $throttleCodes }).Count -eq 0) {
            $status = 'Throttled'
        } elseif (@($causes | Where-Object { $_ -in $capacityCodes }).Count -gt 0) {
            $status = 'NoCapacity'
        } elseif ($causes.Count -eq 0 -and $httpStatuses.Contains(429)) {
            $status = 'Throttled'
        }
    }

    $detail = (@($messages | Select-Object -Unique) -join ' | ')
    if ([string]::IsNullOrWhiteSpace($detail)) { $detail = 'Azure returned no error message.' }
    $codeText = (@($codes | Sort-Object) -join ', ')
    if ([string]::IsNullOrEmpty($codeText)) { $codeText = 'unavailable' }
    return [pscustomobject]@{
        Status = $status
        DeploymentName = $DeploymentName
        Detail = Protect-LogText "Codes: $codeText. $detail"
    }
}

function Send-TeamsNotification {
    param([string]$Title, [string]$Text, [string]$Color)

    if ([string]::IsNullOrWhiteSpace($TeamsWebhookUrl)) { return }
    $payload = @{
        '@type' = 'MessageCard'
        '@context' = 'http://schema.org/extensions'
        themeColor = $Color
        summary = $Title
        sections = @(@{ activityTitle = $Title; text = (Protect-LogText $Text) })
    } | ConvertTo-Json -Depth 6
    try {
        Invoke-RestMethod -Uri $TeamsWebhookUrl -Method Post `
            -ContentType 'application/json' -Body $payload -TimeoutSec 30 -ErrorAction Stop | Out-Null
        Write-Log "Teams notification sent: $Title"
    } catch {
        Write-Log "Teams notification failed; deployment outcome is unchanged: $($_.Exception.Message)" -Warning
    }
}

function Get-DeploymentTemplateJson {
@'
{
  "$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#",
  "contentVersion": "1.0.0.0",
  "parameters": {
    "vmName": { "type": "string" },
    "location": { "type": "string" },
    "vmSize": { "type": "string" },
    "osType": { "type": "string", "allowedValues": ["windows", "linux"] },
    "adminUsername": { "type": "string" },
    "adminPassword": { "type": "securestring", "defaultValue": "" },
    "adminSshPublicKey": { "type": "securestring", "defaultValue": "" },
    "vnetName": { "type": "string" },
    "vnetAddressPrefix": { "type": "string" },
    "subnetPrefix": { "type": "string" },
    "existingSubnetResourceId": { "type": "string", "defaultValue": "" },
    "createPublicIp": { "type": "bool", "defaultValue": false },
    "adminSourceAddressPrefix": { "type": "string", "defaultValue": "" },
    "osDiskType": { "type": "string" },
    "tags": { "type": "object" }
  },
  "variables": {
    "adminPort": "[if(equals(parameters('osType'), 'windows'), '3389', '22')]",
    "adminRuleName": "[if(equals(parameters('osType'), 'windows'), 'Allow-RDP-Inbound', 'Allow-SSH-Inbound')]",
    "imageReference": "[if(equals(parameters('osType'), 'windows'), createObject('publisher', 'MicrosoftWindowsServer', 'offer', 'WindowsServer', 'sku', '2022-datacenter-azure-edition', 'version', 'latest'), createObject('publisher', 'Canonical', 'offer', 'ubuntu-24_04-lts', 'sku', 'server', 'version', 'latest'))]",
    "subnetName": "default",
    "subnetId": "[if(empty(parameters('existingSubnetResourceId')), format('{0}/subnets/{1}', resourceId('Microsoft.Network/virtualNetworks', parameters('vnetName')), variables('subnetName')), parameters('existingSubnetResourceId'))]",
    "nicName": "[format('{0}-nic', parameters('vmName'))]",
    "nsgName": "[if(empty(parameters('existingSubnetResourceId')), format('{0}-nsg', parameters('vmName')), format('{0}-nic-nsg', parameters('vmName')))]",
    "pipName": "[format('{0}-pip', parameters('vmName'))]",
    "adminRule": {
      "name": "[variables('adminRuleName')]",
      "properties": {
        "priority": 1000,
        "direction": "Inbound",
        "access": "Allow",
        "protocol": "Tcp",
        "sourceAddressPrefix": "[parameters('adminSourceAddressPrefix')]",
        "sourcePortRange": "*",
        "destinationAddressPrefix": "*",
        "destinationPortRange": "[variables('adminPort')]"
      }
    }
  },
  "resources": [
    {
      "type": "Microsoft.Network/networkSecurityGroups",
      "apiVersion": "2023-11-01",
      "name": "[variables('nsgName')]",
      "location": "[parameters('location')]",
      "tags": "[parameters('tags')]",
      "properties": {
        "securityRules": "[if(empty(parameters('adminSourceAddressPrefix')), json('[]'), createArray(variables('adminRule')))]"
      }
    },
    {
      "condition": "[empty(parameters('existingSubnetResourceId'))]",
      "type": "Microsoft.Network/virtualNetworks",
      "apiVersion": "2023-11-01",
      "name": "[parameters('vnetName')]",
      "location": "[parameters('location')]",
      "tags": "[parameters('tags')]",
      "properties": {
        "addressSpace": { "addressPrefixes": ["[parameters('vnetAddressPrefix')]"] },
        "subnets": [{
          "name": "[variables('subnetName')]",
          "properties": {
            "addressPrefix": "[parameters('subnetPrefix')]",
            "networkSecurityGroup": {
              "id": "[resourceId('Microsoft.Network/networkSecurityGroups', variables('nsgName'))]"
            }
          }
        }]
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
      "properties": { "publicIPAllocationMethod": "Static" }
    },
    {
      "type": "Microsoft.Network/networkInterfaces",
      "apiVersion": "2023-11-01",
      "name": "[variables('nicName')]",
      "location": "[parameters('location')]",
      "tags": "[parameters('tags')]",
      "properties": {
        "networkSecurityGroup": "[if(empty(parameters('existingSubnetResourceId')), null(), createObject('id', resourceId('Microsoft.Network/networkSecurityGroups', variables('nsgName'))))]",
        "ipConfigurations": [{
          "name": "ipconfig1",
          "properties": {
            "subnet": {
              "id": "[variables('subnetId')]"
            },
            "privateIPAllocationMethod": "Dynamic",
            "publicIPAddress": "[if(parameters('createPublicIp'), createObject('id', resourceId('Microsoft.Network/publicIPAddresses', variables('pipName'))), null())]"
          }
        }]
      },
      "dependsOn": [
        "[resourceId('Microsoft.Network/networkSecurityGroups', variables('nsgName'))]",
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
          "networkInterfaces": [{ "id": "[resourceId('Microsoft.Network/networkInterfaces', variables('nicName'))]" }]
        }
      },
      "dependsOn": ["[resourceId('Microsoft.Network/networkInterfaces', variables('nicName'))]"]
    }
  ]
}
'@
}

function New-TemplateParameterObject {
    param([System.Management.Automation.PSCredential]$Credential)

    $parameters = @{
        vmName = $VmName
        location = $Location
        vmSize = $VmSize
        osType = $OsType.ToLowerInvariant()
        adminUsername = $AdminUsername
        adminSshPublicKey = $AdminSshPublicKey
        vnetName = $(if ([string]::IsNullOrWhiteSpace($VnetName)) { "$VmName-vnet" } else { $VnetName })
        vnetAddressPrefix = $VnetAddressPrefix
        subnetPrefix = $SubnetPrefix
        existingSubnetResourceId = $ExistingSubnetResourceId
        createPublicIp = $CreatePublicIp
        adminSourceAddressPrefix = $AdminSourceAddressPrefix
        osDiskType = $OsDiskType
        tags = $Tags
    }
    if ($null -ne $Credential) {
        $parameters.adminUsername = $Credential.UserName
        $parameters.adminPassword = $Credential.Password
    }
    return $parameters
}

function Invoke-RegionalAttempt {
    param([string]$TemplateFile, [hashtable]$TemplateParameters, $Context)

    $namePart = $VmName.Substring(0, [Math]::Min(32, $VmName.Length))
    $deploymentName = "capacity-retry-$namePart-$([Guid]::NewGuid().ToString('N').Substring(0, 8))"
    Write-Log "Deploying: name=$deploymentName vm=$VmName size=$VmSize os=$OsType region=$Location rg=$ResourceGroup"
    $deploymentErrors = @()
    try {
        # Az emits a preflight wrapper before its inner errors. Stop would discard
        # the later details; capture the full stream and surface only redacted text.
        $deployment = New-AzResourceGroupDeployment `
            -ResourceGroupName $ResourceGroup -Name $deploymentName `
            -TemplateFile $TemplateFile -TemplateParameterObject $TemplateParameters `
            -Mode Incremental -DefaultProfile $Context `
            -ErrorAction Continue -ErrorVariable deploymentErrors 2>$null
        if ($deploymentErrors.Count -gt 0) {
            throw 'Azure deployment reported errors; inspecting captured error records.'
        }
        if ($deployment.ProvisioningState -ne 'Succeeded') {
            throw "Deployment returned unexpected provisioning state '$($deployment.ProvisioningState)'."
        }
        Write-Log "Deployment $deploymentName succeeded."
        return [pscustomobject]@{
            Status = 'Succeeded'
            DeploymentName = $deploymentName
            Detail = "VM $VmName deployed successfully in $Location."
        }
    } catch {
        $failure = Get-DeploymentFailure -Failure $_ -DeploymentName $deploymentName `
            -Context $Context -AdditionalErrors $deploymentErrors
        Write-Log "$($failure.Status): deployment=$deploymentName. $($failure.Detail)" -Warning
        return $failure
    }
}

function Invoke-Cycle {
    param([string]$TemplateFile, [hashtable]$TemplateParameters, $Context)

    $backoff = [Math]::Min(30, $MaxBackoffSeconds)
    for ($retry = 0; $retry -le $MaxThrottleRetries; $retry++) {
        $result = Invoke-RegionalAttempt -TemplateFile $TemplateFile `
            -TemplateParameters $TemplateParameters -Context $Context
        if ($result.Status -notin @('Succeeded', 'NoCapacity', 'Throttled', 'Terminal')) {
            throw 'Deployment attempt returned an invalid result.'
        }
        if ($result.Status -ne 'Throttled') { return $result }
        if ($retry -eq $MaxThrottleRetries) {
            return [pscustomobject]@{
                Status = 'Terminal'
                DeploymentName = $result.DeploymentName
                Detail = "Throttling retry limit ($MaxThrottleRetries) reached. $($result.Detail)"
            }
        }

        $jitter = Get-Random -Minimum 0 -Maximum ([Math]::Max(2, [int]($backoff / 4) + 1))
        $delay = [Math]::Min($MaxBackoffSeconds, $backoff + $jitter)
        Write-Log "Throttled. Retry $($retry + 1)/$MaxThrottleRetries in ${delay}s."
        Start-Sleep -Seconds $delay
        $backoff = [Math]::Min($MaxBackoffSeconds, $backoff * 2)
    }
}

function Assert-RunbookParameters {
    if (-not [string]::IsNullOrEmpty($ExistingSubnetResourceId)) {
        if ($ExistingSubnetResourceId -notmatch '\A/subscriptions/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/resourceGroups/[^/?#\s]+/providers/Microsoft\.Network/virtualNetworks/[^/?#\s]+/subnets/[^/?#\s]+\z') {
            throw 'ExistingSubnetResourceId must be a full Azure subnet resource ID: /subscriptions/<guid>/resourceGroups/<group>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<subnet>.'
        }
        if (-not [string]::IsNullOrWhiteSpace($VnetName)) {
            throw 'ExistingSubnetResourceId cannot be combined with VnetName. Leave VnetName empty to avoid ambiguity.'
        }
    }
    if ($OsType -eq 'windows' -and $VmName.Length -gt 15) {
        throw 'Windows VM computer names must not exceed 15 characters.'
    }
    if ($VmName.EndsWith('-') -or $VmName -match '^\d+$') {
        throw 'VmName must not end in a hyphen or consist only of digits.'
    }
    if ($OsType -eq 'linux' -and -not [string]::IsNullOrWhiteSpace($AdminCredentialAssetName)) {
        throw 'AdminCredentialAssetName is only used for Windows. Supply AdminSshPublicKey for Linux.'
    }
    if (-not [string]::IsNullOrWhiteSpace($AdminCredentialAssetName) -and
        -not [string]::IsNullOrEmpty($AdminPassword)) {
        throw 'Supply either AdminPassword or AdminCredentialAssetName, not both.'
    }
    if ($OsType -eq 'windows' -and [string]::IsNullOrWhiteSpace($AdminPassword) -and
        [string]::IsNullOrWhiteSpace($AdminCredentialAssetName)) {
        throw 'Windows requires AdminPassword or AdminCredentialAssetName.'
    }
    if ($OsType -eq 'linux' -and [string]::IsNullOrWhiteSpace($AdminSshPublicKey)) {
        throw 'Linux requires AdminSshPublicKey.'
    }
    if ($CreatePublicIp -and [string]::IsNullOrWhiteSpace($AdminSourceAddressPrefix)) {
        throw 'Public access requires AdminSourceAddressPrefix (an explicit trusted IP or CIDR).'
    }
    if (-not [string]::IsNullOrWhiteSpace($AdminSourceAddressPrefix)) {
        $parts = $AdminSourceAddressPrefix.Split('/')
        $address = $null
        if ($parts.Length -gt 2 -or -not [Net.IPAddress]::TryParse($parts[0], [ref]$address)) {
            throw 'AdminSourceAddressPrefix must be a single trusted IP address or CIDR, not a wildcard or service tag.'
        }
        $maxPrefix = if ($address.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork) { 32 } else { 128 }
        if ($parts.Length -eq 2) {
            $prefix = 0
            if (-not [int]::TryParse($parts[1], [ref]$prefix) -or $prefix -lt 1 -or $prefix -gt $maxPrefix) {
                throw "AdminSourceAddressPrefix must have a prefix length between 1 and $maxPrefix; /0 is prohibited."
            }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($TeamsWebhookUrl)) {
        $uri = $null
        if (-not [Uri]::TryCreate($TeamsWebhookUrl, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -ne 'https') {
            throw 'TeamsWebhookUrl must be an absolute HTTPS URL.'
        }
    }
}

function Invoke-CapacityRetryRunbook {
    $templatePath = $null
    $resolvedPassword = ''
    try {
        Assert-RunbookParameters
        $credential = $null
        if ($OsType -eq 'windows') {
            if (-not [string]::IsNullOrWhiteSpace($AdminCredentialAssetName)) {
                $credential = Get-AutomationPSCredential -Name $AdminCredentialAssetName -ErrorAction Stop
                if ($null -eq $credential -or $credential.Password.Length -eq 0) {
                    throw "Automation credential asset '$AdminCredentialAssetName' is missing or empty."
                }
                $resolvedPassword = $credential.GetNetworkCredential().Password
            } else {
                $credential = [System.Management.Automation.PSCredential]::new(
                    $AdminUsername, (ConvertTo-SecureString $AdminPassword -AsPlainText -Force))
            }
        }

        Disable-AzContextAutosave -Scope Process -ErrorAction Stop | Out-Null
        if ($UseManagedIdentity) {
            Write-Log 'Authenticating with the Automation account managed identity.'
            $context = (Connect-AzAccount -Identity -ErrorAction Stop).Context
        } else {
            $context = Get-AzContext -ErrorAction Stop
        }
        if ($null -eq $context) { throw 'No Azure context is available.' }
        if (-not [string]::IsNullOrWhiteSpace($SubscriptionId)) {
            $context = Set-AzContext -SubscriptionId $SubscriptionId -DefaultProfile $context -ErrorAction Stop
        }
        if ([string]::IsNullOrWhiteSpace($context.Subscription.Id)) {
            throw 'No Azure subscription is selected. Supply SubscriptionId.'
        }
        if (-not [string]::IsNullOrEmpty($ExistingSubnetResourceId) -and
            $ExistingSubnetResourceId.Split('/')[2] -ine $context.Subscription.Id) {
            throw 'ExistingSubnetResourceId must belong to the selected VM subscription. Cross-subscription networking is not supported by this runbook.'
        }
        if (-not [string]::IsNullOrEmpty($ExistingSubnetResourceId)) {
            Write-Log "Using existing subnet $ExistingSubnetResourceId; its VNet/subnet configuration will not be redeployed."
        } else {
            Write-Log 'Using managed-network mode; the runbook will deploy its VNet and subnet.'
        }

        $templatePath = Join-Path ([IO.Path]::GetTempPath()) "capacity-retry-$([Guid]::NewGuid().ToString('N')).json"
        Set-Content -LiteralPath $templatePath -Value (Get-DeploymentTemplateJson) -Encoding UTF8 -ErrorAction Stop
        $parameters = New-TemplateParameterObject -Credential $credential
        $result = Invoke-Cycle -TemplateFile $templatePath -TemplateParameters $parameters -Context $context

        switch ($result.Status) {
            'Succeeded' {
                Send-TeamsNotification -Title 'VM deployment SUCCEEDED' -Text $result.Detail -Color '2EB886'
            }
            'NoCapacity' {
                if (-not $TreatNoCapacityAsSuccess) {
                    throw "No capacity for $VmName in $Location. $($result.Detail)"
                }
                Write-Log 'No capacity this cycle. A later scheduled job must retry.'
            }
            'Terminal' {
                throw "Deployment stopped; manual review required. $($result.Detail)"
            }
            default { throw "Unexpected cycle outcome '$($result.Status)'." }
        }

        return [pscustomobject]@{
            Status = $result.Status
            VM = $VmName
            Region = $Location
            ResourceGroup = $ResourceGroup
            SubscriptionId = $context.Subscription.Id
            DeploymentName = $result.DeploymentName
            Detail = $result.Detail
        }
    } catch {
        $message = Protect-LogText $_.Exception.Message
        Write-Log $message -Warning
        Send-TeamsNotification -Title 'VM deployment STOPPED' -Text $message -Color 'D7263D'
        throw $message
    } finally {
        $resolvedPassword = ''
        if ($null -ne $templatePath -and (Test-Path -LiteralPath $templatePath)) {
            try {
                Remove-Item -LiteralPath $templatePath -Force -ErrorAction Stop
            } catch {
                Write-Log "Could not remove temporary template '$templatePath': $($_.Exception.Message)" -Warning
            }
        }
    }
}

Invoke-CapacityRetryRunbook
