# Regional GPU VM Capacity-Retry Runbook

This repository contains one self-contained Azure Automation PowerShell runbook:
[`deploy-with-retry.ps1`](deploy-with-retry.ps1).

The runbook attempts to deploy one regional (non-zonal) Azure VM and its network
resources. It is intended for VM sizes whose quota is approved but whose regional
capacity is temporarily unavailable. Run it on a schedule until Azure can allocate
the VM, then disable the schedule.

The default deployment is:

| Setting | Default |
|---|---|
| Region | UAE North (`uaenorth`) |
| VM size | `Standard_NV36ads_A10_v5` |
| Operating system | Windows Server 2022 Azure Edition |
| Placement | Regional, with no availability zone |
| Network | New VNet, subnet, NSG, NIC, and optional public IP |
| Authentication | Azure Automation system-assigned managed identity |
| Deployment mode | ARM incremental deployment |

## How it works

Each job performs one regional deployment attempt:

1. Azure Automation authenticates with its system-assigned managed identity.
2. The runbook writes its embedded ARM template to a temporary file.
3. It deploys the VM and network resources into the target resource group.
4. Capacity failures are treated as retryable and left for the next scheduled job.
5. Azure throttling receives bounded exponential-backoff retries in the same job.
6. Quota, authorization, policy, template, and unknown errors stop the runbook.
7. A successful deployment optionally sends a Teams webhook notification.
8. The temporary ARM template is removed whether the job succeeds or fails.

Resource names remain stable between attempts, and the template uses incremental
mode. Repeated jobs therefore reuse previously created dependencies instead of
creating a new VNet, NIC, NSG, or public IP each time.

## Before you start

You need:

- An Azure subscription where you can create resource groups and Automation
  accounts.
- `Owner` or `User Access Administrator` at the target resource-group scope to
  grant the Automation account identity a role.
- Approved quota for the selected VM family and region. The default VM requires
  36 NVads A10 v5 family vCPUs.
- Permission under your organization's Azure Policy to create the VM and network
  resources used by the template.
- A strong Windows administrator password, or an SSH public key for Linux.

Check **Subscriptions > Usage + quotas** in the Azure portal before scheduling the
runbook. Also review policy assignments because a policy denial is a terminal
configuration error, not a capacity shortage.

## 1. Create the target resource group

The target resource group receives the VM, VNet, NSG, NIC, disk, and optional
public IP. It may be separate from the resource group that contains the Automation
account.

### Azure portal

1. Open [Azure portal](https://portal.azure.com).
2. Search for **Resource groups** and select **Create**.
3. Select the subscription.
4. Enter a name, for example `rg-gpu-uaenorth`.
5. Select **UAE North** or the region where the VM will be deployed.
6. Select **Review + create**, then **Create**.

### Azure CLI

```bash
az group create \
  --name rg-gpu-uaenorth \
  --location uaenorth
```

If required, register the resource providers once per subscription:

```bash
az provider register --namespace Microsoft.Compute
az provider register --namespace Microsoft.Network
az provider register --namespace Microsoft.Automation
```

## 2. Create the Azure Automation account

1. In Azure portal, search for **Automation Accounts** and select **Create**.
2. Select the subscription and an existing management resource group, or create
   one such as `rg-automation-uaenorth`.
3. Enter a globally unique account name, for example `aa-gpu-capacity-retry`.
4. Select a supported Automation account region. This does not have to match the
   VM region, although using a nearby region keeps the setup easy to understand.
5. On the identity settings, enable **System assigned managed identity** when the
   option is available.
6. Select **Review + create**, then **Create**.

If the identity was not enabled during creation:

1. Open the Automation account.
2. Under **Account Settings**, select **Identity**.
3. Set **System assigned** to **On** and select **Save**.
4. Record the displayed **Object (principal) ID** for troubleshooting.

The system-assigned managed identity is the Automation account's service principal.
It is sometimes mistakenly called the "manager entity." The runbook uses this
identity so no Azure login password or service-principal secret is required.

## 3. Grant access to the target resource group

The embedded template creates compute and networking resources, so the simplest
resource-group-scoped role is **Contributor**. Do not grant it at subscription
scope unless this runbook must deploy into multiple resource groups.

### Azure portal

1. Open the target resource group, for example `rg-gpu-uaenorth`.
2. Select **Access control (IAM)**.
3. Select **Add > Add role assignment**.
4. Choose **Contributor**, then select **Next**.
5. For **Assign access to**, choose **Managed identity**.
6. Select **Select members**.
7. Choose the subscription and **Automation account** as the managed identity
   type, then select `aa-gpu-capacity-retry`.
8. Select **Review + assign** twice.

Role-assignment propagation can take several minutes.

### Azure CLI

Copy the principal ID from **Automation account > Identity**, then run:

```bash
subscriptionId="<SUBSCRIPTION_ID>"
principalId="<AUTOMATION_ACCOUNT_PRINCIPAL_ID>"
targetResourceGroup="rg-gpu-uaenorth"
scope="/subscriptions/${subscriptionId}/resourceGroups/${targetResourceGroup}"

az role assignment create \
  --assignee-object-id "$principalId" \
  --assignee-principal-type ServicePrincipal \
  --role Contributor \
  --scope "$scope"
```

Verify the assignment under **Automation account > Identity > Azure role
assignments**, or under the target resource group's **Access control (IAM)** page.

## 4. Create the PowerShell runtime environment

Use the current Runtime Environment experience rather than the legacy shared
module experience.

1. Open the Automation account.
2. On **Overview**, select **Try Runtime Environment experience** if it is shown.
3. Under **Process Automation**, select **Runtime Environments > Create**.
4. Use a name such as `PowerShell-7.4-Az`.
5. Set **Language** to **PowerShell**.
6. Set **Runtime version** to **7.4**.
7. On **Packages**, confirm the default **Az** PowerShell package is present.
8. Select **Review + create**, then **Create**.

The default Az package contains the two modules required by this runbook:

- `Az.Accounts` for `Connect-AzAccount` and `Set-AzContext`.
- `Az.Resources` for ARM deployments and deployment-operation details.

Do not mix legacy AzureRM modules with Az modules. If the runtime was customized,
confirm both modules are available by temporarily running:

```powershell
Get-Module -ListAvailable Az.Accounts, Az.Resources |
    Select-Object Name, Version
```

## 5. Create and publish the runbook

Azure Automation calls these **runbooks**, not workbooks. Azure Workbooks are a
different Azure Monitor dashboard feature and are not required.

1. In the Automation account, select **Runbooks** under **Process Automation**.
2. Select **Create**.
3. Choose the option to upload a local file and select
   `deploy-with-retry.ps1`.
4. Name it `deploy-with-retry`.
5. Set **Runbook type** to **PowerShell**.
6. Select the `PowerShell-7.4-Az` runtime environment.
7. Select **Create**.
8. Open the runbook and select **Edit in portal**.
9. Confirm the script is present, then select **Save**.
10. Select **Publish** and confirm. Only the published version runs as a normal
    job or schedule.

Whenever the local script changes, replace the draft content and publish it again.
Testing a draft in the Test pane performs real Azure operations, so use the same
caution as a production job.

## 6. Configure runbook parameters

The runbook exposes these parameters:

| Parameter | Required | Default | Purpose |
|---|---:|---|---|
| `ResourceGroup` | Yes | None | Target resource group for all deployed resources. |
| `SubscriptionId` | No | Current identity context | Set this when the identity can access multiple subscriptions. |
| `Location` | No | `uaenorth` | Azure region for the VM and network resources. |
| `VmName` | No | `gpu-nv36-a10` | Stable VM name used across retries. |
| `VmSize` | No | `Standard_NV36ads_A10_v5` | Requested Azure VM SKU. |
| `OsType` | No | `windows` | `windows` or `linux`. |
| `AdminUsername` | No | `azureuser` | Guest OS administrator username. |
| `AdminPassword` | Windows | Empty | Required for Windows deployments. |
| `AdminSshPublicKey` | Linux | Empty | Required for Linux deployments. |
| `VnetName` | No | `<VmName>-vnet` | VNet created or reused by the template. |
| `VnetAddressPrefix` | No | `10.10.0.0/16` | VNet address space. |
| `SubnetPrefix` | No | `10.10.1.0/24` | Default subnet address prefix. |
| `CreatePublicIp` | No | `true` | Creates and attaches a Standard public IP. |
| `OsDiskType` | No | `Premium_LRS` | Managed OS disk storage type. |
| `Tags` | No | Script defaults | Tags applied to all deployed resources. |
| `TeamsWebhookUrl` | No | Empty | Sends success or terminal-failure notifications. |
| `MaxBackoffSeconds` | No | `120` | Maximum throttling backoff in one job. |
| `MaxThrottleRetries` | No | `2` | Maximum same-job throttling retries. |
| `UseManagedIdentity` | No | `true` | Uses the Automation account managed identity. |
| `TreatNoCapacityAsSuccess` | No | `true` | Keeps expected capacity misses from marking jobs Failed. |

Leave `Tags` at its script default unless you know how to supply a PowerShell
hashtable through the selected start method.

Example Windows values:

```text
ResourceGroup              rg-gpu-uaenorth
SubscriptionId             <SUBSCRIPTION_ID>
Location                   uaenorth
VmName                     gpu-nv36-a10
VmSize                     Standard_NV36ads_A10_v5
OsType                     windows
AdminUsername              azureuser
AdminPassword              <STRONG_UNIQUE_PASSWORD>
CreatePublicIp             false
UseManagedIdentity         true
TreatNoCapacityAsSuccess   true
```

For Linux, set `OsType` to `linux`, leave `AdminPassword` empty, and provide the
full SSH public key in `AdminSshPublicKey`.

## 7. Test the runbook

1. Open the published runbook and select **Start**.
2. Enter `ResourceGroup` and the OS credential parameter.
3. Set other parameters as required and select **OK**.
4. Open the resulting job and review **Output**, **Errors**, and **All logs**.
5. Confirm that the first job can authenticate and create resources in the target
   resource group before adding a recurring schedule.

Expected job states:

| Outcome | Job state |
|---|---|
| VM deployed | Completed |
| No regional capacity and `TreatNoCapacityAsSuccess=true` | Completed |
| No regional capacity and `TreatNoCapacityAsSuccess=false` | Failed |
| Quota, authorization, policy, template, or unknown error | Failed |

Azure Automation marks a job Failed only when a terminating error escapes the
runbook. This script throws terminal errors rather than relying on process exit
codes.

## 8. Create and link a schedule

1. Open the published runbook.
2. Select **Schedules > Add a schedule**.
3. Select **Link a schedule to your runbook**.
4. Select **Create a new schedule**.
5. Choose **Recurring**, configure the start time and time zone, and set the
   recurrence to every hour.
6. Select **Configure parameters and run settings**.
7. Enter the same tested parameter values, then select **OK**.
8. Confirm the schedule is linked and enabled.

The smallest native Azure Automation schedule interval is one hour. To attempt
every 15 minutes, create four hourly schedules with start times offset by 15
minutes, for example `00`, `15`, `30`, and `45` minutes past the hour. Avoid a
shorter interval unless you add overlap protection or use an external scheduler
such as Logic Apps.

After the VM deploys successfully, disable every linked schedule immediately:

1. Open **Automation account > Schedules**.
2. Select each schedule.
3. Set **Enabled** to **No**.

## Security considerations

- Prefer `CreatePublicIp=false` and connect through an existing private network,
  Azure Bastion, or another controlled access path.
- When `CreatePublicIp=true`, the embedded NSG permits RDP or SSH from `*`. This
  is convenient for testing but too broad for production. Restrict the source
  address in the script before production use.
- `AdminPassword`, `AdminSshPublicKey`, and `TeamsWebhookUrl` are string runbook
  parameters. Treat job-start and schedule parameter access as sensitive. Limit
  Automation account access, never place real secrets in source control, and
  prefer Key Vault or encrypted Automation assets for a hardened deployment.
- Grant the managed identity Contributor only on the target resource group.
- Rotate a Windows administrator password if it may have appeared in job input,
  screenshots, shell history, or support logs.
- Keep the runtime's Az package current, but test package upgrades before changing
  the production runtime environment.

## Troubleshooting

### Job says Completed after no capacity

This is expected when `TreatNoCapacityAsSuccess=true`. A capacity miss is the
normal retry condition, and the next schedule starts another attempt. Set it to
`false` if every capacity miss must appear as a Failed job.

### `AuthorizationFailed`

Confirm that:

- The Automation account's system-assigned identity is enabled.
- The correct identity has Contributor on the target resource group.
- Role-assignment propagation has completed.
- `SubscriptionId` points to the subscription containing the target group.

### `InvalidTemplateDeployment` with policy violation

This is not a capacity error. Open:

1. **Target resource group > Deployments**.
2. Select the failed `capacity-retry-...` deployment.
3. Open **Deployment details** and **Operation details**.
4. Identify the denied resource, policy assignment, and policy definition.

Common denials include disallowed regions or SKUs, mandatory tags, public IP
restrictions, approved image requirements, and NSG rules open to the internet.
Change the runbook parameters or template to comply, or request a policy exemption.

### `QuotaExceeded`

Open **Subscriptions > Usage + quotas**, filter by the VM region and NVads A10 v5
family, then request enough quota for the selected SKU. Quota approval does not
guarantee physical capacity.

### `SkuNotAvailable` or `AllocationFailed`

The requested SKU currently cannot be allocated regionally. Leave the schedule
enabled, try another supported VM size or region, or work with Microsoft support
on a capacity request. This runbook intentionally does not sweep availability
zones.

### Missing Az cmdlet

Open the linked Runtime Environment and verify that its Az package is installed.
At minimum, `Az.Accounts` and `Az.Resources` must be available. Re-publish the
runbook after changing its linked runtime environment.

### The latest code does not run

Azure Automation executes the Published version, not the Draft version. Save and
publish after every edit, then start a new job.

## Cleanup

When the VM is no longer needed, disable the schedules first. If the target
resource group is dedicated to this deployment, deleting it removes all resources:

```bash
az group delete \
  --name rg-gpu-uaenorth \
  --yes \
  --no-wait
```

Do not delete a shared resource group. Remove only the resources owned by this
deployment when other workloads use the same group.

## Microsoft documentation

- [Create an Azure Automation account](https://learn.microsoft.com/azure/automation/quickstarts/create-azure-automation-account-portal)
- [Use a system-assigned managed identity](https://learn.microsoft.com/azure/automation/enable-managed-identity-for-automation)
- [Manage Runtime Environments and linked runbooks](https://learn.microsoft.com/azure/automation/manage-runtime-environment)
- [Manage Azure Automation runbooks](https://learn.microsoft.com/azure/automation/manage-runbooks)
- [Manage Azure Automation schedules](https://learn.microsoft.com/azure/automation/shared-resources/schedules)
- [Azure RBAC role assignments](https://learn.microsoft.com/azure/role-based-access-control/role-assignments-portal-managed-identity)