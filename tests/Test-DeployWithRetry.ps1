[CmdletBinding()]
param(
    [string]$RunbookPath = (Join-Path (Split-Path $PSScriptRoot -Parent) 'deploy-with-retry.ps1'),
    [string]$TemplatePath = (Join-Path (Split-Path $PSScriptRoot -Parent) 'azuredeploy.json')
)

$ErrorActionPreference = 'Stop'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    $RunbookPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw ($parseErrors | Out-String) }

# Load parameters and functions only. Never invoke the runbook's entry point.
$parameterBlock = [scriptblock]::Create($ast.ParamBlock.Extent.Text)
. $parameterBlock -ResourceGroup 'test-rg' -AdminPassword 'offline-test-password' -UseManagedIdentity $false
foreach ($definition in $ast.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
}, $false)) {
    . ([scriptblock]::Create($definition.Extent.Text))
}

$script:passed = 0
$testContext = [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = 'offline-subscription' } }

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function New-TestError {
    param([string]$Json = '', [int]$HttpStatus = 0, $Body = $null)
    $exception = [Exception]::new('Synthetic deployment failure; tracking ID a7854291-e6a0.')
    if ($HttpStatus -ne 0) {
        $exception | Add-Member NoteProperty Response ([pscustomobject]@{ StatusCode = $HttpStatus; Content = '' })
    }
    if ($null -ne $Body) { $exception | Add-Member NoteProperty Body $Body }
    $errorRecord = [System.Management.Automation.ErrorRecord]::new(
        $exception, 'OfflineDeploymentFailure', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
    if ($Json) {
        $errorRecord.ErrorDetails = [System.Management.Automation.ErrorDetails]::new($Json)
    }
    return $errorRecord
}

function Reset-Mocks {
    $script:outcomes = [System.Collections.Generic.Queue[string]]::new()
    $script:attempts = 0
    $script:delays = [System.Collections.Generic.List[int]]::new()
    $script:diagnosticJson = '{"properties":{}}'
    $script:operations = @()
    $script:diagnosticUnavailable = $false
    $script:diagnosticStatusCode = 200
    $script:diagnosticCalls = 0
    $script:notifyFails = $false
    $script:notifications = 0
    $script:lastTemplatePath = $null
    $script:lastParameters = $null
    $script:lastProfile = $null
    $script:authCalls = 0
    $script:assetCredential = [System.Management.Automation.PSCredential]::new(
        'asset-user', (ConvertTo-SecureString 'asset-test-password' -AsPlainText -Force))
}

function Invoke-Test {
    param([string]$Name, [scriptblock]$Body)
    Reset-Mocks
    try {
        & $Body 3>$null 4>$null
        $script:passed++
        Write-Output "PASS $Name"
    } catch {
        throw "FAIL ${Name}: $($_.Exception.Message)"
    }
}

function Invoke-AzRestMethod {
    [CmdletBinding()]
    param($Path, $Method, $DefaultProfile)
    $script:diagnosticCalls++
    if ($script:diagnosticUnavailable) { throw 'Synthetic missing deployment record.' }
    return [pscustomobject]@{ StatusCode = $script:diagnosticStatusCode; Content = $script:diagnosticJson }
}

function Get-AzResourceGroupDeploymentOperation {
    [CmdletBinding()]
    param($ResourceGroupName, $DeploymentName, $DefaultProfile)
    $script:diagnosticCalls++
    if ($script:diagnosticUnavailable) { throw 'Synthetic missing operations.' }
    return $script:operations
}

function New-AzResourceGroupDeployment {
    [CmdletBinding()]
    param($ResourceGroupName, $Name, $TemplateFile, $TemplateParameterObject, $Mode, $DefaultProfile)
    $script:attempts++
    $script:lastTemplatePath = $TemplateFile
    $script:lastParameters = $TemplateParameterObject
    $script:lastProfile = $DefaultProfile
    $outcome = if ($script:outcomes.Count -gt 0) { $script:outcomes.Dequeue() } else { 'Succeeded' }
    switch ($outcome) {
        'Throttled' { throw (New-TestError '{"error":{"code":"TooManyRequests","message":"Slow down."}}' 429) }
        'NoCapacity' {
            throw (New-TestError '{"error":{"code":"InvalidTemplateDeployment","details":[{"code":"AllocationFailed","message":"No capacity."}]}}')
        }
        'Terminal' { throw (New-TestError '{"error":{"code":"QuotaExceeded","message":"Quota exceeded."}}') }
        'PreflightCapacity' {
            Write-Error 'Code=InvalidTemplateDeployment; Message=Compute reported preflight validation errors. See inner errors for details.'
            Write-Error 'Code=AllocationFailed; Message=No capacity for this SKU.'
            throw 'The deployment validation failed.'
        }
        'PreflightMixed' {
            Write-Error 'Code=InvalidTemplateDeployment; Message=Compute reported preflight validation errors.'
            Write-Error 'Code=AllocationFailed; Message=No capacity for this SKU.'
            Write-Error 'Code=OperationNotAllowed; Message=Regional vCPU quota exceeded.'
            throw 'The deployment validation failed.'
        }
        'PreflightSecret' {
            Write-Error 'Code=InvalidTemplateDeployment; Message=See inner errors for details.'
            Write-Error "Code=InvalidParameter; Message=Rejected supplied value $($script:assetCredential.GetNetworkCredential().Password)."
            throw 'The deployment validation failed.'
        }
        'NonTerminatingErrors' {
            Write-Error 'Code=InvalidParameter; Message=An error was reported despite the returned state.'
            return [pscustomobject]@{ ProvisioningState = 'Succeeded' }
        }
        default { return [pscustomobject]@{ ProvisioningState = $outcome } }
    }
}

function Start-Sleep {
    param([int]$Seconds)
    $script:delays.Add($Seconds)
}

function Get-Random {
    param([int]$Minimum, [int]$Maximum)
    return ($Maximum - 1)
}

function Disable-AzContextAutosave {
    [CmdletBinding()]
    param($Scope)
}

function Connect-AzAccount {
    [CmdletBinding()]
    param([switch]$Identity)
    $script:authCalls++
    return [pscustomobject]@{ Context = $testContext }
}

function Get-AzContext {
    [CmdletBinding()]
    param()
    $script:authCalls++
    return $testContext
}

function Set-AzContext {
    [CmdletBinding()]
    param($SubscriptionId, $DefaultProfile)
    return [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $SubscriptionId } }
}

function Get-AutomationPSCredential {
    [CmdletBinding()]
    param($Name)
    return $script:assetCredential
}

function Invoke-RestMethod {
    [CmdletBinding()]
    param($Uri, $Method, $ContentType, $Body, $TimeoutSec)
    $script:notifications++
    if ($script:notifyFails) { throw 'Synthetic webhook failure.' }
}

function Test-ArmExpressionBalance {
    param($Node)
    if ($Node -is [string]) {
        if (-not $Node.StartsWith('[')) { return }
        $stack = [System.Collections.Generic.Stack[char]]::new()
        $quoted = $false
        for ($i = 0; $i -lt $Node.Length; $i++) {
            $character = $Node[$i]
            if ($character -eq "'") {
                if ($quoted -and $i + 1 -lt $Node.Length -and $Node[$i + 1] -eq "'") {
                    $i++
                } else {
                    $quoted = -not $quoted
                }
                continue
            }
            if ($quoted) { continue }
            if ($character -in @('[', '(')) { $stack.Push($character) }
            if ($character -in @(']', ')')) {
                Assert-True ($stack.Count -gt 0) "Unmatched closing character: $Node"
                $opening = $stack.Pop()
                Assert-True (($opening -eq '[' -and $character -eq ']') -or
                    ($opening -eq '(' -and $character -eq ')')) "Mismatched expression delimiters: $Node"
            }
        }
        Assert-True (-not $quoted -and $stack.Count -eq 0) "Unbalanced expression: $Node"
    } elseif ($Node -is [System.Collections.IEnumerable]) {
        foreach ($item in $Node) { Test-ArmExpressionBalance $item }
    } elseif ($null -ne $Node -and $Node -is [pscustomobject]) {
        foreach ($property in $Node.PSObject.Properties) { Test-ArmExpressionBalance $property.Value }
    }
}

Invoke-Test 'Logs do not contaminate function results' {
    $output = @(Write-Log 'A diagnostic'; Write-Log 'A warning' -Warning)
    Assert-True ($output.Count -eq 0) 'Logging emitted success-stream data.'
}

Invoke-Test 'Template parses and ARM expression delimiters balance' {
    $template = Get-DeploymentTemplateJson | ConvertFrom-Json
    Test-ArmExpressionBalance $template
    Assert-True ($template.parameters.createPublicIp.defaultValue -eq $false) 'Template public access is enabled by default.'
}

Invoke-Test 'Nested preflight capacity error is retryable' {
    $failure = New-TestError '{"error":{"code":"InvalidTemplateDeployment","details":[{"code":"AllocationFailed","message":"No capacity."}]}}'
    $result = Get-DeploymentFailure $failure 'offline-deployment' $testContext
    Assert-True ($result.Status -eq 'NoCapacity') 'Capacity error was hidden by its wrapper.'
}

Invoke-Test 'Quota wins over a capacity failure' {
    $failure = New-TestError '{"code":"InvalidTemplateDeployment","details":[{"code":"AllocationFailed"},{"code":"QuotaExceeded"}]}'
    Assert-True ((Get-DeploymentFailure $failure 'offline' $testContext).Status -eq 'Terminal') 'Quota was treated as retryable.'
}

Invoke-Test 'Unknown inner code wins over a retryable failure' {
    $failure = New-TestError '{"code":"DeploymentFailed","details":[{"code":"AllocationFailed"},{"code":"UnrecognizedProviderFailure"}]}'
    Assert-True ((Get-DeploymentFailure $failure 'offline' $testContext).Status -eq 'Terminal') 'Unknown cause was hidden.'
}

Invoke-Test 'Wrapper without inner details remains terminal' {
    $failure = New-TestError 'Code=InvalidTemplateDeployment; Message=See inner errors.'
    Assert-True ((Get-DeploymentFailure $failure 'offline' $testContext).Status -eq 'Terminal') 'Missing cause was guessed.'
}

Invoke-Test 'Tracking ID containing 429 is not throttling' {
    $failure = New-TestError
    Assert-True ((Get-DeploymentFailure $failure 'offline' $testContext).Status -eq 'Terminal') 'Tracking ID caused a false retry.'
}

Invoke-Test 'Actual HTTP 429 is throttling' {
    $failure = New-TestError -HttpStatus 429
    Assert-True ((Get-DeploymentFailure $failure 'offline' $testContext).Status -eq 'Throttled') 'HTTP status was ignored.'
    Assert-True ($script:diagnosticCalls -eq 0) 'Throttling triggered extra Azure diagnostic requests.'
}

Invoke-Test 'Structured exception body is inspected' {
    $body = [pscustomobject]@{ Code = 'DeploymentFailed'; Details = @([pscustomobject]@{ Code = 'SkuNotAvailable' }) }
    $failure = New-TestError -Body $body
    Assert-True ((Get-DeploymentFailure $failure 'offline' $testContext).Status -eq 'NoCapacity') 'Exception body was ignored.'
}

Invoke-Test 'Subscription restriction is terminal' {
    $failure = New-TestError '{"code":"NotAvailableForSubscription","message":"SKU restricted."}'
    Assert-True ((Get-DeploymentFailure $failure 'offline' $testContext).Status -eq 'Terminal') 'Subscription restriction was retried.'
}

Invoke-Test 'All failed resource operations are considered' {
    $script:operations = @(
        [pscustomobject]@{ Properties = [pscustomobject]@{
            ProvisioningState = 'Failed'
            StatusMessage = '{"error":{"code":"AllocationFailed"}}'
        } },
        [pscustomobject]@{ Properties = [pscustomobject]@{
            ProvisioningState = 'Failed'
            StatusMessage = [pscustomobject]@{ Error = [pscustomobject]@{ Code = 'RequestDisallowedByPolicy' } }
        } }
    )
    $failure = New-TestError '{"code":"DeploymentFailed"}'
    $result = Get-DeploymentFailure $failure 'offline' $testContext
    Assert-True ($result.Status -eq 'Terminal' -and $result.Detail.Contains('RequestDisallowedByPolicy')) 'Later operation failure was ignored.'
}

Invoke-Test 'Deployment record supplies missing inner errors' {
    $script:diagnosticJson = '{"properties":{"error":{"code":"InvalidTemplateDeployment","details":[{"code":"AllocationFailed"}]}}}'
    $failure = New-TestError 'Code=InvalidTemplateDeployment; Message=See inner errors.'
    Assert-True ((Get-DeploymentFailure $failure 'offline' $testContext).Status -eq 'NoCapacity') 'Deployment error was not inspected.'
}

Invoke-Test 'Diagnostic lookup failures preserve original cause' {
    $script:diagnosticUnavailable = $true
    $failure = New-TestError '{"code":"AuthorizationFailed","message":"Original authorization failure."}'
    $result = Get-DeploymentFailure $failure 'offline' $testContext
    Assert-True ($result.Status -eq 'Terminal' -and $result.Detail.Contains('Original authorization failure.')) 'Lookup replaced the original failure.'
}

Invoke-Test 'Malformed JSON retains the original diagnostic text' {
    $failure = New-TestError '{not-json Code=AllocationFailed; original diagnostic'
    $result = Get-DeploymentFailure $failure 'offline' $testContext
    Assert-True ($result.Status -eq 'NoCapacity' -and $result.Detail.Contains('original diagnostic')) 'Text fallback lost the error.'
}

Invoke-Test 'Throttle then success returns one success object' {
    $script:outcomes.Enqueue('Throttled')
    $script:outcomes.Enqueue('Succeeded')
    $MaxBackoffSeconds = 1
    $output = @(Invoke-Cycle 'offline.json' @{} $testContext)
    Assert-True ($output.Count -eq 1 -and $output[0].Status -eq 'Succeeded') 'Logs contaminated the success result.'
    Assert-True ($script:attempts -eq 2 -and $script:delays.Count -eq 1 -and $script:delays[0] -eq 1) 'Initial backoff exceeded its cap.'
}

Invoke-Test 'Throttle retries are bounded and retain final details' {
    1..3 | ForEach-Object { $script:outcomes.Enqueue('Throttled') }
    $result = Invoke-Cycle 'offline.json' @{} $testContext
    Assert-True ($result.Status -eq 'Terminal' -and $result.Detail.Contains('TooManyRequests')) 'Final throttle error was lost.'
    Assert-True ($script:attempts -eq 3 -and $script:delays.Count -eq 2) 'Retry limit was not enforced.'
}

Invoke-Test 'Zero retries means exactly one deployment attempt' {
    $MaxThrottleRetries = 0
    $script:outcomes.Enqueue('Throttled')
    $result = Invoke-Cycle 'offline.json' @{} $testContext
    Assert-True ($result.Status -eq 'Terminal' -and $script:attempts -eq 1 -and $script:delays.Count -eq 0) 'Zero retry limit was ignored.'
}

Invoke-Test 'Capacity misses wait for another job instead of looping' {
    $script:outcomes.Enqueue('NoCapacity')
    $result = Invoke-Cycle 'offline.json' @{} $testContext
    Assert-True ($result.Status -eq 'NoCapacity' -and $script:attempts -eq 1 -and $script:delays.Count -eq 0) 'Capacity miss retried inside the job.'
}

Invoke-Test 'Unexpected provisioning state is not success' {
    $script:outcomes.Enqueue('Failed')
    $result = Invoke-Cycle 'offline.json' @{} $testContext
    Assert-True ($result.Status -eq 'Terminal') 'Failed deployment was reported as success.'
}

Invoke-Test 'Wrapper-first Az preflight stream preserves the later capacity code' {
    $script:outcomes.Enqueue('PreflightCapacity')
    $script:diagnosticStatusCode = 404
    $result = Invoke-RegionalAttempt 'offline.json' @{} $testContext
    Assert-True ($result.Status -eq 'NoCapacity' -and
        $result.Detail.Contains('AllocationFailed')) 'ErrorAction Stop lost the separate inner validation error.'
}

Invoke-Test 'All separate preflight errors are inspected and quota wins over capacity' {
    $script:outcomes.Enqueue('PreflightMixed')
    $script:diagnosticStatusCode = 404
    $result = Invoke-RegionalAttempt 'offline.json' @{} $testContext
    Assert-True ($result.Status -eq 'Terminal' -and
        $result.Detail.Contains('OperationNotAllowed') -and
        $result.Detail.Contains('Regional vCPU quota exceeded')) 'A later terminal validation error was lost.'
}

Invoke-Test 'Captured nonterminating errors cannot produce a successful result' {
    $script:outcomes.Enqueue('NonTerminatingErrors')
    $result = Invoke-RegionalAttempt 'offline.json' @{} $testContext
    Assert-True ($result.Status -eq 'Terminal' -and
        $result.Detail.Contains('InvalidParameter')) 'A reported deployment error was ignored.'
}

Invoke-Test 'Absent preflight deployment skips the impossible operation lookup' {
    $script:diagnosticStatusCode = 404
    $failure = New-TestError 'Code=InvalidTemplateDeployment; Message=Compute rejected preflight.'
    $result = Get-DeploymentFailure $failure 'offline' $testContext
    Assert-True ($result.Status -eq 'Terminal' -and
        $result.Detail.Contains('Compute rejected preflight')) 'Missing preflight details were guessed or overwritten.'
    Assert-True ($script:diagnosticCalls -eq 1) 'Operations were queried for a deployment known not to exist.'
}

Invoke-Test 'Preflight inner errors are redacted before reaching any output stream' {
    $script:outcomes.Enqueue('PreflightSecret')
    $AdminPassword = ''
    $AdminCredentialAssetName = 'offline-credential'
    $records = @(try { Invoke-CapacityRetryRunbook 2>&1 3>&1 4>&1 } catch { $_.Exception.Message })
    $text = $records | Out-String
    Assert-True ($text.Contains('InvalidParameter') -and $text.Contains('[REDACTED]')) 'Redacted inner error was not surfaced.'
    Assert-True (-not $text.Contains('asset-test-password')) 'The raw Az error stream exposed the credential.'
}

Invoke-Test 'Private access remains the default' {
    Assert-RunbookParameters
    $parameters = New-TemplateParameterObject
    Assert-True (-not $parameters.createPublicIp -and $parameters.adminSourceAddressPrefix -eq '') 'Networking defaults changed unexpectedly.'
}

Invoke-Test 'Managed VNet remains the default when no existing subnet is selected' {
    $parameters = New-TemplateParameterObject
    Assert-True ($parameters.existingSubnetResourceId -eq '' -and
        $parameters.vnetName -eq "$VmName-vnet") 'Default managed-network parameters changed.'
    $template = Get-DeploymentTemplateJson | ConvertFrom-Json
    $vnet = @($template.resources | Where-Object { $_.type -eq 'Microsoft.Network/virtualNetworks' })
    Assert-True ($vnet.Count -eq 1 -and $vnet[0].condition -eq "[empty(parameters('existingSubnetResourceId'))]") 'VNet deployment is not limited to managed-network mode.'
}

Invoke-Test 'Existing subnet mode references the exact subnet and excludes shared network writes' {
    $ExistingSubnetResourceId = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/NETWORK-RG/providers/Microsoft.Network/virtualNetworks/PROD-VNET/subnets/gpu'
    Assert-RunbookParameters
    $parameters = New-TemplateParameterObject
    Assert-True ($parameters.existingSubnetResourceId -ceq $ExistingSubnetResourceId) 'The selected existing subnet ID was changed or lost.'
    $template = Get-DeploymentTemplateJson | ConvertFrom-Json
    $networkWrites = @($template.resources | Where-Object {
        $_.type -in @('Microsoft.Network/virtualNetworks', 'Microsoft.Network/virtualNetworks/subnets')
    })
    Assert-True ($networkWrites.Count -eq 1 -and
        $networkWrites[0].condition -eq "[empty(parameters('existingSubnetResourceId'))]") 'A shared VNet or subnet can be redeployed.'
    $nic = $template.resources | Where-Object { $_.type -eq 'Microsoft.Network/networkInterfaces' }
    Assert-True ($nic.properties.ipConfigurations[0].properties.subnet.id -eq "[variables('subnetId')]" -and
        $template.variables.subnetId -eq "[if(empty(parameters('existingSubnetResourceId')), format('{0}/subnets/{1}', resourceId('Microsoft.Network/virtualNetworks', parameters('vnetName')), variables('subnetName')), parameters('existingSubnetResourceId'))]") 'NIC does not use the supplied subnet directly.'
}

Invoke-Test 'Existing subnet keeps admin filtering on the NIC without changing subnet NSGs' {
    $template = Get-DeploymentTemplateJson | ConvertFrom-Json
    $nic = $template.resources | Where-Object { $_.type -eq 'Microsoft.Network/networkInterfaces' }
    Assert-True ($nic.properties.networkSecurityGroup -eq "[if(empty(parameters('existingSubnetResourceId')), null(), createObject('id', resourceId('Microsoft.Network/networkSecurityGroups', variables('nsgName'))))]") 'Existing-subnet mode lost its NIC-level NSG or changed managed-mode attachment.'
    Assert-True (($nic.dependsOn -join ' ').Contains('networkSecurityGroups')) 'NIC creation can race its NSG when VNet deployment is skipped.'
    Assert-True ($template.variables.nsgName -eq "[if(empty(parameters('existingSubnetResourceId')), format('{0}-nsg', parameters('vmName')), format('{0}-nic-nsg', parameters('vmName')))]") 'Existing mode can overwrite the NSG from a previously managed subnet.'
    $nsg = $template.resources | Where-Object { $_.type -eq 'Microsoft.Network/networkSecurityGroups' }
    Assert-True ($nsg.properties.securityRules -eq "[if(empty(parameters('adminSourceAddressPrefix')), json('[]'), createArray(variables('adminRule')))]") 'Admin-source filtering changed.'
}

Invoke-Test 'Invalid existing subnet IDs fail before any Azure authentication or deployment' {
    foreach ($id in @(
        ' ', 'prod-vnet/default',
        '/subscriptions/not-a-guid/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/prod/subnets/default',
        '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/prod',
        '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/prod/subnets/',
        '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/prod/subnets/default?unexpected=true',
        "/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/prod/subnets/default`n"
    )) {
        $ExistingSubnetResourceId = $id
        $failed = $false
        try { Invoke-CapacityRetryRunbook | Out-Null } catch { $failed = $_.Exception.Message.Contains('ExistingSubnetResourceId') }
        Assert-True $failed "Invalid subnet ID was accepted: $id"
    }
    Assert-True ($script:authCalls -eq 0 -and $script:attempts -eq 0) 'Invalid subnet input reached Azure.'
}

Invoke-Test 'Existing subnet cannot be combined with a managed VNet name' {
    $ExistingSubnetResourceId = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/prod/subnets/default'
    $VnetName = 'another-vnet'
    $failed = $false
    try { Invoke-CapacityRetryRunbook | Out-Null } catch { $failed = $_.Exception.Message.Contains('cannot be combined') }
    Assert-True ($failed -and $script:attempts -eq 0 -and $script:authCalls -eq 0) 'Conflicting network selections were silently ignored.'
}

Invoke-Test 'An existing subnet in another resource group reaches the deployment unchanged' {
    $SubscriptionId = '11111111-1111-1111-1111-111111111111'
    $ExistingSubnetResourceId = "/subscriptions/$SubscriptionId/resourceGroups/network-rg/providers/Microsoft.Network/virtualNetworks/prod/subnets/gpu"
    $result = Invoke-CapacityRetryRunbook
    Assert-True ($result.Status -eq 'Succeeded' -and
        $script:lastParameters.existingSubnetResourceId -ceq $ExistingSubnetResourceId) 'Cross-resource-group subnet selection was not forwarded.'
}

Invoke-Test 'An existing subnet in a different subscription is rejected before deployment' {
    $SubscriptionId = '22222222-2222-2222-2222-222222222222'
    $ExistingSubnetResourceId = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/prod/subnets/gpu'
    $failed = $false
    try { Invoke-CapacityRetryRunbook | Out-Null } catch { $failed = $_.Exception.Message.Contains('selected VM subscription') }
    Assert-True ($failed -and $script:attempts -eq 0) 'Cross-subscription network selection reached deployment.'
}

Invoke-Test 'Public IP requires an explicit source address' {
    $CreatePublicIp = $true
    $rejected = $false
    try { Assert-RunbookParameters } catch { $rejected = $true }
    Assert-True $rejected 'Unrestricted public access was accepted.'
}

Invoke-Test 'Wildcard, service tags, and zero-length CIDRs are rejected' {
    foreach ($source in @('*', 'Internet', '0.0.0.0/0', '::/0', '203.0.113.1/33', 'invalid')) {
        $AdminSourceAddressPrefix = $source
        $rejected = $false
        try { Assert-RunbookParameters } catch { $rejected = $true }
        Assert-True $rejected "Unsafe or invalid source accepted: $source"
    }
}

Invoke-Test 'Explicit trusted sources are accepted' {
    $CreatePublicIp = $true
    foreach ($source in @('203.0.113.8', '203.0.113.8/32', '10.20.0.0/24', '2001:db8::1/128')) {
        $AdminSourceAddressPrefix = $source
        Assert-RunbookParameters
    }
}

Invoke-Test 'Negative retry limits and zero backoff fail at binding' {
    foreach ($arguments in @(@{ MaxThrottleRetries = -1 }, @{ MaxBackoffSeconds = 0 })) {
        $rejected = $false
        try { & $parameterBlock -ResourceGroup 'offline' @arguments } catch { $rejected = $true }
        Assert-True $rejected 'Invalid retry parameters were accepted.'
    }
}

Invoke-Test 'Linux OS selection is normalized for the ARM template' {
    $OsType = 'Linux'
    $AdminSshPublicKey = 'ssh-rsa offline-public-key'
    Assert-RunbookParameters
    $parameters = New-TemplateParameterObject
    Assert-True ($parameters.osType -ceq 'linux' -and -not $parameters.ContainsKey('adminPassword')) 'Linux parameter normalization failed.'
}

Invoke-Test 'Known credential and webhook values are redacted' {
    $TeamsWebhookUrl = 'https://example.invalid/sensitive-webhook'
    $resolvedPassword = 'asset-secret-value'
    $text = Protect-LogText "$AdminPassword $TeamsWebhookUrl $resolvedPassword"
    Assert-True ($text -eq '[REDACTED] [REDACTED] [REDACTED]') 'A known secret was exposed.'
}

Invoke-Test 'Successful job returns one result and removes temporary template' {
    $UseManagedIdentity = $true
    $result = @(Invoke-CapacityRetryRunbook)
    Assert-True ($result.Count -eq 1 -and $result[0].Status -eq 'Succeeded') 'Job did not return one success result.'
    Assert-True (-not (Test-Path -LiteralPath $script:lastTemplatePath)) 'Temporary template was not removed.'
    Assert-True ($script:lastParameters.adminPassword -is [Security.SecureString]) 'ARM password was not passed as SecureString.'
    Assert-True ($script:lastProfile.Subscription.Id -eq 'offline-subscription') 'Explicit Azure context was not used.'
}

Invoke-Test 'Credential asset supplies username and secure password' {
    $AdminPassword = ''
    $AdminCredentialAssetName = 'offline-credential'
    $result = Invoke-CapacityRetryRunbook
    Assert-True ($result.Status -eq 'Succeeded' -and $script:lastParameters.adminUsername -eq 'asset-user') 'Credential asset username was not used.'
    Assert-True ($script:lastParameters.adminPassword -is [Security.SecureString]) 'Asset password was not secure.'
}

Invoke-Test 'Missing credential asset fails before Azure access' {
    $AdminPassword = ''
    $AdminCredentialAssetName = 'missing-credential'
    $script:assetCredential = $null
    $failed = $false
    try { Invoke-CapacityRetryRunbook | Out-Null } catch { $failed = $true }
    Assert-True ($failed -and $script:authCalls -eq 0 -and $script:attempts -eq 0) 'Missing asset did not fail before deployment.'
}

Invoke-Test 'Expected capacity miss completes with an explicit NoCapacity result' {
    $script:outcomes.Enqueue('NoCapacity')
    $result = Invoke-CapacityRetryRunbook
    Assert-True ($result.Status -eq 'NoCapacity') 'Capacity miss was labeled success or failure.'
    Assert-True (-not (Test-Path -LiteralPath $script:lastTemplatePath)) 'Template leaked on capacity miss.'
}

Invoke-Test 'Capacity miss can explicitly fail the job' {
    $script:outcomes.Enqueue('NoCapacity')
    $TreatNoCapacityAsSuccess = $false
    $failed = $false
    try { Invoke-CapacityRetryRunbook | Out-Null } catch { $failed = $_.Exception.Message.Contains('No capacity') }
    Assert-True $failed 'Configured capacity failure did not throw.'
    Assert-True (-not (Test-Path -LiteralPath $script:lastTemplatePath)) 'Template leaked on job failure.'
}

Invoke-Test 'Terminal deployment errors fail the job and clean up' {
    $script:outcomes.Enqueue('Terminal')
    $failed = $false
    try { Invoke-CapacityRetryRunbook | Out-Null } catch { $failed = $_.Exception.Message.Contains('QuotaExceeded') }
    Assert-True $failed 'Terminal error did not escape the runbook.'
    Assert-True (-not (Test-Path -LiteralPath $script:lastTemplatePath)) 'Template leaked on terminal failure.'
}

Invoke-Test 'Notification failure does not change successful deployment outcome' {
    $TeamsWebhookUrl = 'https://example.invalid/offline-webhook'
    $script:notifyFails = $true
    $result = Invoke-CapacityRetryRunbook
    Assert-True ($result.Status -eq 'Succeeded' -and $script:notifications -eq 1) 'Notification failure changed deployment outcome.'
}

$setup = Get-Content -LiteralPath $TemplatePath -Raw | ConvertFrom-Json

function Get-SetupResource {
    param([string]$Type)
    $resources = @($setup.resources | Where-Object { $_.type -eq $Type })
    Assert-True ($resources.Count -eq 1) "Expected exactly one $Type resource."
    return $resources[0]
}

Invoke-Test 'Setup template is balanced and cannot immediately start a job or VM' {
    Test-ArmExpressionBalance $setup
    Assert-True (-not $setup.parameters.enableSchedule.defaultValue) 'Scheduling is enabled by default.'
    $allowedTypes = @(
        'Microsoft.Automation/automationAccounts',
        'Microsoft.Automation/automationAccounts/runtimeEnvironments',
        'Microsoft.Automation/automationAccounts/credentials',
        'Microsoft.Automation/automationAccounts/runbooks',
        'Microsoft.Automation/automationAccounts/schedules',
        'Microsoft.Automation/automationAccounts/jobSchedules',
        'Microsoft.Authorization/roleAssignments',
        'Microsoft.Resources/deployments'
    )
    foreach ($resource in $setup.resources) {
        Assert-True ($resource.type -in $allowedTypes) "Unexpected resource or execution side effect: $($resource.type)"
        if ($resource.type -eq 'Microsoft.Resources/deployments') {
            foreach ($child in $resource.properties.template.resources) {
                Assert-True ($child.type -eq 'Microsoft.Authorization/roleAssignments') 'Nested setup can create workload resources or execute jobs.'
            }
        }
    }
    foreach ($type in @('schedules', 'jobSchedules')) {
        $resource = Get-SetupResource "Microsoft.Automation/automationAccounts/$type"
        Assert-True ($resource.condition -eq "[parameters('enableSchedule')]") 'An execution path is not opt-in.'
    }
}

Invoke-Test 'Setup publishes the runbook against an explicitly provisioned Az runtime' {
    $runtime = Get-SetupResource 'Microsoft.Automation/automationAccounts/runtimeEnvironments'
    $runbook = Get-SetupResource 'Microsoft.Automation/automationAccounts/runbooks'
    Assert-True ($runtime.properties.runtime.language -eq 'PowerShell' -and
        $runtime.properties.runtime.version -eq '7.4' -and
        $null -ne $runtime.properties.defaultPackages.Az) 'Required runtime or Az package is missing.'
    Assert-True ($runbook.properties.runtimeEnvironment -eq "[variables('runtimeName')]" -and
        $runbook.properties.publishContentLink.uri -eq "[if(empty(parameters('privateRunbookContentUri')), parameters('runbookContentUri'), parameters('privateRunbookContentUri'))]") 'Runbook publication/runtime linkage is missing.'
    Assert-True (($runbook.dependsOn -join ' ').Contains('runtimeEnvironments')) 'Publication can race runtime provisioning.'
}

Invoke-Test 'Managed identity permission is scoped to the selected target group' {
    $account = Get-SetupResource 'Microsoft.Automation/automationAccounts'
    $role = Get-SetupResource 'Microsoft.Authorization/roleAssignments'
    Assert-True ($account.identity.type -eq 'SystemAssigned') 'System identity is not enabled.'
    Assert-True ($setup.'$schema'.EndsWith('/2019-04-01/deploymentTemplate.json#') -and
        $null -eq $role.scope -and $null -eq $role.subscriptionId) 'Role assignment escapes resource-group deployment scope.'
    Assert-True ($role.properties.principalId.Contains('.identity.principalId') -and
        $role.properties.principalType -eq 'ServicePrincipal' -and
        ($role.dependsOn -join ' ').Contains('automationAccounts')) 'Identity assignment can race account creation.'
    Assert-True ($setup.variables.contributorRoleId.Contains('b24988ac-6180-42a0-ab88-20f7382dd24c')) 'Unexpected role granted.'
}

Invoke-Test 'Windows secret is confined to the conditional encrypted credential' {
    $credential = Get-SetupResource 'Microsoft.Automation/automationAccounts/credentials'
    Assert-True ($setup.parameters.adminPassword.type -eq 'securestring') 'Password is not a secure template parameter.'
    Assert-True ($credential.condition -eq "[equals(parameters('osType'), 'windows')]" -and
        $credential.properties.password -eq "[parameters('adminPassword')]") 'Windows credential wiring is incorrect.'
    $nonSecretData = @($setup.outputs, $setup.variables.runbookParameters) | ConvertTo-Json -Depth 30
    Assert-True (-not $nonSecretData.Contains("parameters('adminPassword')") -and
        -not $nonSecretData.Contains('privateRunbookContentUri') -and
        $null -eq $setup.variables.runbookParameters.AdminPassword) 'A secret can leak through outputs or schedule inputs.'
    Assert-True ($setup.parameters.privateRunbookContentUri.type -eq 'securestring' -and
        $setup.parameters.privateRunbookContentUri.defaultValue -eq '') 'A private content SAS URL is not protected as input.'
}

Invoke-Test 'Existing subnet permission is optional and limited to that subnet' {
    $grant = Get-SetupResource 'Microsoft.Resources/deployments'
    Assert-True ($grant.condition -eq "[and(not(empty(parameters('existingSubnetResourceId'))), parameters('grantExistingSubnetAccess'))]") 'Network access can be granted without selecting an existing subnet or despite opting out.'
    Assert-True ($grant.resourceGroup -eq "[variables('existingSubnetResourceGroup')]" -and
        $grant.properties.expressionEvaluationOptions.scope -eq 'inner' -and
        $grant.properties.parameters.subnetResourceId.value -eq "[parameters('existingSubnetResourceId')]") 'Cross-resource-group grant has incorrect scope or inputs.'
    $roles = @($grant.properties.template.resources)
    Assert-True ($roles.Count -eq 1 -and
        $roles[0].scope -eq "[parameters('subnetResourceId')]" -and
        $roles[0].properties.roleDefinitionId.Contains('4d97b98b-1d4f-4787-a291-c67834d212e7')) 'Network permissions extend beyond the selected subnet.'
    $schedule = Get-SetupResource 'Microsoft.Automation/automationAccounts/schedules'
    Assert-True (($schedule.dependsOn -join ' ').Contains("variables('subnetAccessDeploymentName')")) 'Schedule can be created before the optional subnet grant.'
    Assert-True ($setup.variables.runbookParameters.ExistingSubnetResourceId.Contains("parameters('existingSubnetResourceId')") -and
        $setup.outputs.runbookParametersForManualStart.value.ExistingSubnetResourceId -eq "[parameters('existingSubnetResourceId')]") 'Existing subnet option is missing from manual or scheduled jobs.'
}

Invoke-Test 'Schedule waits for publication, credentials and target RBAC' {
    $schedule = Get-SetupResource 'Microsoft.Automation/automationAccounts/schedules'
    $binding = Get-SetupResource 'Microsoft.Automation/automationAccounts/jobSchedules'
    foreach ($dependency in @('runbooks', 'credentials', 'roleAssignments')) {
        Assert-True (($schedule.dependsOn -join ' ').Contains($dependency)) "Missing schedule prerequisite: $dependency"
    }
    $scheduleId = "[resourceId('Microsoft.Automation/automationAccounts/schedules', parameters('automationAccountName'), variables('scheduleNames')[copyIndex()])]"
    Assert-True ($binding.dependsOn -contains $scheduleId) 'Binding can precede its matching schedule.'
}

Invoke-Test 'Four linked hourly schedules are staggered in Gulf Standard Time' {
    $schedule = Get-SetupResource 'Microsoft.Automation/automationAccounts/schedules'
    $binding = Get-SetupResource 'Microsoft.Automation/automationAccounts/jobSchedules'
    $names = @($setup.variables.scheduleNames)
    $offsets = @($setup.variables.scheduleOffsets | ForEach-Object { [System.Xml.XmlConvert]::ToTimeSpan($_).TotalMinutes })
    Assert-True ($names.Count -eq 4 -and @($names | Sort-Object -Unique).Count -eq 4 -and
        ($offsets -join ',') -eq '0,15,30,45') 'Expected four distinct quarter-hour slots.'
    $count = "[length(variables('scheduleNames'))]"
    Assert-True ($schedule.copy.count -eq $count -and $binding.copy.count -eq $count) 'Schedules and bindings must cover the same four slots.'
    $slot = "variables('scheduleNames')[copyIndex()]"
    Assert-True ($schedule.name.Contains($slot) -and $binding.properties.schedule.name -eq "[$slot]" -and
        $binding.properties.runbook.name -eq "[variables('runbookName')]" -and
        $binding.properties.parameters -eq "[variables('runbookParameters')]") 'Each slot must link to the runbook with the same inputs.'
    Assert-True ($schedule.properties.frequency -eq 'Hour' -and $schedule.properties.interval -eq 1 -and
        $schedule.properties.timeZone -ceq 'Asia/Dubai' -and
        $schedule.properties.startTime.Contains("dateTimeAdd(parameters('scheduleStartUtc'), variables('scheduleOffsets')[copyIndex()]") -and
        $setup.parameters.scheduleStartUtc.defaultValue.Contains("dateTimeAdd(utcNow('u'), 'PT2H'")) 'Invalid cadence, zone, or initial timing.'
    Assert-True ($binding.name.Contains("guid(parameters('jobScheduleId'), $slot)")) 'Bindings must have distinct GUIDs derived from the fresh seed.'
    Assert-True ($setup.parameters.jobScheduleId.defaultValue -eq '[newGuid()]') 'Binding can reuse a deleted job-schedule GUID.'
}

Invoke-Test 'Scheduled arguments match real runbook parameters and manual-start values' {
    $names = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
    $manual = $setup.outputs.runbookParametersForManualStart.value
    foreach ($argument in $setup.variables.runbookParameters.PSObject.Properties) {
        Assert-True ($argument.Name -cin $names) "Unknown runbook argument: $($argument.Name)"
        $expression = $manual.PSObject.Properties[$argument.Name].Value
        Assert-True (-not [string]::IsNullOrEmpty($expression)) "Missing manual argument: $($argument.Name)"
        $expected = '[runbook.serializeArgument(createArray({0}))]' -f $expression.Substring(1, $expression.Length - 2)
        Assert-True ($argument.Value -ceq $expected) "Schedule serialization differs from manual input: $($argument.Name)"
    }
    Assert-True ($setup.variables.runbookParameters.ResourceGroup.Contains('resourceGroup().name') -and
        $setup.variables.runbookParameters.SubscriptionId.Contains('subscription().subscriptionId')) 'Target group or subscription is not passed explicitly.'
}

Invoke-Test 'REST argument serialization preserves booleans and escaped strings' {
    # Automation's REST dictionary contains JSON-serialized argument values, not
    # PowerShell casts of bare strings ("false" would cast to true).
    $serializer = $setup.functions[0].members.serializeArgument
    Assert-True ($serializer.parameters[0].type -eq 'array' -and
        $serializer.output.value -eq "[substring(string(parameters('singleValue')), 1, sub(length(string(parameters('singleValue'))), 2))]") 'Serialization no longer extracts one JSON value.'
    $arguments = @{
        ResourceGroup = 'test-rg'
        OsType = 'linux'
        AdminSshPublicKey = "ssh-rsa public-key comment `"quoted`"`nsecond line"
        ExistingSubnetResourceId = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/network-rg/providers/Microsoft.Network/virtualNetworks/prod/subnets/gpu'
        CreatePublicIp = $false
    }
    $decoded = @{}
    foreach ($entry in $arguments.GetEnumerator()) {
        $jsonArray = ConvertTo-Json -InputObject @($entry.Value) -Compress
        $wireValue = $jsonArray.Substring(1, $jsonArray.Length - 2)
        $decoded[$entry.Key] = ConvertFrom-Json -InputObject $wireValue
    }
    & {
        . $parameterBlock @decoded
        Assert-True ($CreatePublicIp -is [bool] -and -not $CreatePublicIp) 'False public-access argument became true.'
        Assert-True ($AdminSshPublicKey -ceq $arguments.AdminSshPublicKey) 'Quotes or newlines in the public key were corrupted.'
        Assert-True ($ExistingSubnetResourceId -ceq $arguments.ExistingSubnetResourceId) 'Existing subnet ID was corrupted during schedule serialization.'
        Assert-RunbookParameters
    }
    $decoded.CreatePublicIp = $true
    $decoded.AdminSourceAddressPrefix = '203.0.113.8/32'
    & {
        . $parameterBlock @decoded
        Assert-True ($CreatePublicIp -is [bool] -and $CreatePublicIp) 'True public-access argument was corrupted.'
        Assert-RunbookParameters
    }
}

Invoke-Test 'Deploy to Azure button points at the committed main template path' {
    $readme = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'README.md') -Raw
    $matches = [regex]::Matches($readme, 'https://portal\.azure\.com/#create/Microsoft\.Template/uri/([^) \r\n]+)')
    Assert-True ($matches.Count -eq 1) 'Expected one standard Deploy to Azure button.'
    $uri = [Uri]::UnescapeDataString($matches[0].Groups[1].Value)
    Assert-True ($uri -eq 'https://raw.githubusercontent.com/Laith-RF/azure-gpu-vm-capacity-retry/main/azuredeploy.json') 'Button references a non-raw URL or a different template.'
}

Write-Output "$script:passed offline checks passed. No Azure operations were performed."
