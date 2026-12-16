# Regional GPU VM Capacity-Retry Runbook

Deploy a regional GPU VM when Azure capacity becomes available using the
self-contained [`deploy-with-retry.ps1`](deploy-with-retry.ps1) Azure Automation
runbook. [`azuredeploy.json`](azuredeploy.json) provisions and wires the Automation
prerequisites without starting a VM deployment.

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FLaith-RF%2Fazure-gpu-vm-capacity-retry%2Fmain%2Fazuredeploy.json)

It opens the standard Azure portal custom-deployment form; nothing deploys until
you review and create the deployment.

The runbook attempts to deploy one regional (non-zonal) Azure VM and its network
resources. It is intended for VM sizes whose quota is approved but whose regional
capacity is temporarily unavailable. Run it on a schedule until Azure can allocate
the VM, then disable the schedule.

The default deployment is:

| Setting | Default |
|---|---|
| Region | UAE North (`uaenorth`) |
| VM size | `Standard_NC40ads_H100_v5` |
| Operating system | Windows Server 2022 Azure Edition |
| Placement | Regional, with no availability zone |
| Network | New VNet, subnet, NSG, NIC, and optional public IP |
| Authentication | Azure Automation system-assigned managed identity |
| Deployment mode | ARM incremental deployment |

## Deploy the Automation setup

The template automates the setup described in the
[upstream guide](https://github.com/owaz/azure-vm-capacity-retry):

| Step | What the template/portal does |
|---|---|
| Target resource group | Select or create a **dedicated** resource group in the deployment form. The same group hosts Automation and the eventual VM/owned network resources/disks. An existing subnet may be in another group. |
| Automation identity | Creates a Basic Automation account with system-assigned managed identity and local/key authentication disabled. |
| Target access | Grants that identity Contributor on the selected group only, not the subscription. Because the account is in this group, this includes its Automation resources too. |
| Existing network access | When `existingSubnetResourceId` is supplied, optionally grants Network Contributor on that subnet only. It does not redeploy the existing VNet, subnet or subnet NSG. |
| Runtime/modules | Creates and links a PowerShell **7.4** Runtime Environment with the supported default **Az 12.3.0** package (includes `Az.Accounts` and `Az.Resources`). No manual module import is required. |
| Publication | Imports the script from `runbookContentUri` directly as the **published** `deploy-with-retry` runbook and enables verbose logging. |
| Credentials | For Windows, creates encrypted Automation credential **`vm-admin`** from secure `adminPassword` and `adminUsername` inputs; only its asset name reaches schedule/job parameters. Linux uses your SSH **public** key instead. |
| Recurrence | Optionally creates and links one hourly cloud-job schedule, with the selected VM parameters serialized to the types the runbook accepts. It waits for publication, the credential (Windows), and RBAC creation. |

This focused template uses one group for Automation and the VM; it does not create cross-subscription
deployments, a separate management group, storage accounts, Key Vaults, deployment
scripts, or immediate Automation jobs. For separate target and Automation resource
groups, follow the manual setup below instead.

### Prerequisites that cannot be automated here

Use **Azure public cloud**, in a region supporting Automation Runtime Environments
and PowerShell 7.4 (not Brazil Southeast or government clouds). `automationLocation`
can differ from `vmLocation`; the default Automation location is the selected
group's location. Subscription/region feature availability still applies.

The deploying user needs resource-write/deployment permissions plus
`Microsoft.Authorization/roleAssignments/write` on the selected group, for example
**Owner**, or **Contributor plus User Access Administrator**. Contributor alone
cannot grant the managed identity its role. Creating a group also requires the
corresponding subscription permission. RBAC conditions may further restrict grants.
For an existing subnet in another group, automatic access grants additionally
require deployment-write permission on its group and role-assignment permission
on the subnet. Use `grantExistingSubnetAccess=false` when access is already
granted or must be managed separately by the networking team.

Before any VM attempt, obtain VM-family **and regional total vCPU quota**, confirm
SKU/image availability for your subscription, and satisfy Azure Policy, spending
and subscription restrictions. Register `Microsoft.Automation`, `Microsoft.Compute`,
and `Microsoft.Network` if not already registered (commands below); registration
requires subscription-level permission. The template does not register providers,
request quota, approve policy exemptions, install GPU drivers, or guarantee capacity.

### Portal steps

1. Select **Deploy to Azure** and choose your subscription and a new dedicated
   resource group. Keep its name stable across retries and updates.
2. Choose `automationLocation` and `vmLocation` deliberately. Keep `vmName` and
   `vmSize` stable. The turnkey template limits both Windows and Linux names to
   15 characters; use letters, digits and interior hyphens, not digits alone.
3. For Windows, supply a strong, unique Azure-compliant `adminPassword` (12-123
   characters) and a valid `adminUsername`. For Linux, select `osType=linux`,
   leave the password empty, and supply the complete `adminSshPublicKey`.
   Do not supply a private key. The generic ARM form cannot conditionally require
   these OS-specific fields: do not leave the required one blank.
4. Leave `createPublicIp=false` unless needed. Public access additionally requires
   `adminSourceAddressPrefix`, a trusted IP or CIDR such as `203.0.113.8/32`
   (**replace this documentation address**). Wildcards, service tags and `/0`
   are rejected by the runbook before contacting Azure. Private access requires
   your own controlled network path; the template does not provision Bastion,
   peering, VPN, or an outbound gateway. To use an existing VNet, also set
   `existingSubnetResourceId` to the desired subnet's full resource ID (see below).
5. Keep **`enableSchedule=false`** for the first deployment, then **Review + create**.
   The template provisions Automation only: no VM, network resources or jobs are
   started. Wait for successful deployment and runtime/package provisioning.
6. Open deployment **Outputs** and use **all** values in
   `runbookParametersForManualStart` when starting the published runbook. Leave
   `AdminPassword` empty and use `AdminCredentialAssetName=vm-admin` for Windows.
   Template VM inputs do **not** rewrite the script's parameter defaults.
   Allow several minutes for identity/RBAC propagation first.
7. **Starting the runbook or its Test pane performs a real, billable deployment.**
   Review its structured Output and Warning/Verbose logs. Only `Status=Succeeded`
   means the VM was deployed; `NoCapacity` is an expected miss.
8. To automate subsequent attempts, redeploy the setup with the same account and
   VM settings and `enableSchedule=true`. Choose a fresh `scheduleStartUtc`, at
   least five minutes in the future **when the schedule is created**; allow ample
   provisioning/RBAC time (the default is deployment time plus two hours).
   `scheduleIntervalHours` is 1-24, default 1. This explicitly opts into later
   billable attempts; no immediate job is submitted.

**Stop `capacity-retry-hourly` and every other linked schedule after success or a
terminal failure.** Open **Automation account > Schedules > schedule > Enabled >
No**. A terminal error stops that job, **not future jobs**. There is no automatic
schedule shutdown or cross-job lock. Ensure an attempt has finished before
starting another; increase the interval or disable the schedule if deployments
take longer than an hour. This template intentionally does not create four
15-minute-offset schedules because they can overlap long-running deployments.
Partial attempts can leave billable public IPs/disks and other dependencies;
successful VMs continue incurring charges until stopped/deallocated or removed.

### Use an existing VNet and subnet

Set **`ExistingSubnetResourceId`** on the runbook, or
**`existingSubnetResourceId`** in the Deploy to Azure form. A VNet contains
multiple subnets, so the option takes the exact subnet resource ID rather than
guessing a subnet from a VNet name:

```text
/subscriptions/<subscription-id>/resourceGroups/<network-resource-group>/providers/Microsoft.Network/virtualNetworks/<vnet-name>/subnets/<subnet-name>
```

Find it with this read-only Azure CLI command:

```bash
az network vnet subnet show --resource-group <network-resource-group> --vnet-name <vnet-name> --name <subnet-name> --query id --output tsv
```

| Selection | Runbook behavior |
|---|---|
| Empty existing-subnet ID (default) | Deploys its managed VNet and `default` subnet, using `VnetName` or `<VmName>-vnet`, and attaches its NSG to that subnet. Use this only for networks owned by this deployment. |
| Existing-subnet ID supplied | Does **not** create or redeploy a VNet/subnet or change its subnet NSG, route table, address space or delegation. Creates/updates the VM's NIC in the selected subnet and attaches its own `<VmName>-nic-nsg` to that NIC. |

Leave `VnetName` **empty** in existing-subnet mode; combining both options is
rejected. `VnetAddressPrefix` and `SubnetPrefix` are unused in this mode.
Without an existing-subnet ID, setting `VnetName` still **manages** that VNet:
it is not a read-only way to adopt a shared production network.

The existing subnet must be in the **same subscription and region as the VM**.
Another resource group is supported. It must allow ordinary VM NICs and have
free addresses; existing delegation, Azure Policy and subnet security still
apply. The identity needs subnet read and `Microsoft.Network/virtualNetworks/subnets/join/action`
permission in addition to its VM-group Contributor role.

The setup template's `grantExistingSubnetAccess=true` default creates a nested
**RBAC-only deployment** in the subnet's resource group and grants **Network
Contributor at that subnet's scope**. This changes IAM, not network configuration.
The networking team can instead supply an existing inherited grant or a narrower
custom role with the necessary read/join actions and set that option to `false`.
For an existing Automation account, an authorized administrator can grant access
without redeploying the setup:

```bash
az role assignment create --assignee-object-id "<automation-account-principal-id>" --assignee-principal-type ServicePrincipal --role "Network Contributor" --scope "<full-subnet-resource-id>"
```

Allow RBAC propagation before starting jobs. The runbook's NIC-level NSG still
requires an explicit trusted `AdminSourceAddressPrefix` for public access.
**Both NIC and existing subnet NSG rules apply**; adding a NIC rule does not
override a deny rule on the shared subnet. No shared NSG is modified.

For an existing installation, disable schedules, wait for active jobs, then
replace the script and **Save > Publish**. Update **every linked schedule's
parameters** to include `ExistingSubnetResourceId`, and remove any saved
`VnetName` value. Relink a schedule with the new parameters if necessary. Updating
the published script alone leaves old schedule inputs unchanged and therefore
does not opt existing jobs into the new mode. Test one controlled real attempt
with the intended parameters before re-enabling recurrence.

This option does **not** migrate an existing VM/NIC between VNets or change
availability-set membership. If `VmName`/`<VmName>-nic` already belong to a workload,
confirm their existing VNet/availability-set constraints before reuse. An ID in a
different VNet is not a workaround for `SubnetsNotInSameVnet`; use the correct
existing subnet, or plan a separate migration. No resources are deleted when
switching modes, and an older managed VNet is not removed automatically.
Use deployment-owned VM/NIC/NSG names, not names belonging to unrelated production
resources: the runbook still manages its own NIC and per-VM NSG.

### Updates and schedule lifecycle

Before updating a running installation, disable the schedule and wait for active
jobs to finish. Keep the same account, VM, network and OS settings; this is not a
VM migration tool. Redeploying republishes the script and updates the Windows
credential. Test before changing `azPackageVersion` to another version supported
by Automation.

Azure Automation job-schedule bindings require a **new GUID** when recreated.
Before redeploying with `enableSchedule=true`, **unlink the existing schedule from
the runbook** in **Runbook > Schedules**, keep it disabled, and supply a fresh
future start time. Leave `jobScheduleId` at its new `newGuid()` default; do not
reuse even a deleted binding's GUID. Check the schedule's enabled state and start
time afterward before re-enabling it. Native scheduling is not fully idempotent.

ARM incremental mode does not delete resources omitted by a condition:
**redeploying `enableSchedule=false` does not stop or remove an old schedule**,
and changing OS type does not remove a previous credential. Disable/unlink old
schedules explicitly. The setup creates no schedule when false on a fresh install.

### Public/raw content and private repositories

The default template and runbook URLs point to this repository's public `main`
branch. Azure portal and the Automation service must be able to fetch the
respective raw HTTPS URLs **without your GitHub browser session**. A GitHub
`blob/...` page is not script content. Do not use a private-repository raw link or
embed a GitHub access token. For reproducible deployments, override
`runbookContentUri` with the raw URL containing the reviewed **commit SHA**.
For feature-branch testing, load that branch's template in **Deploy a custom
template > Build your own template in the editor > Load file**, and set
`runbookContentUri` to the **same branch/commit's** script URL.

If you make this repository private, the public button will no longer work.
Download `azuredeploy.json` with authorized GitHub access and load it using that
portal editor, or host the template at an authorized HTTPS blob URL and
URL-encode that **entire** URL (including a read-only SAS, if needed) into a
Deploy to Azure link. Host the reviewed script separately in Azure Blob Storage
and pass its read-only, time-limited HTTPS SAS as **`privateRunbookContentUri`**
(which overrides the public `runbookContentUri`). It must be
reachable by Automation, including storage firewall/network rules, for the whole
import. This is a content-hosting prerequisite, not a resource this template
silently creates. After import the published copy runs without fetching that URL
again; provide a new valid URL when republishing.

`privateRunbookContentUri` is a secure template input to avoid recording a SAS in
deployment parameters/outputs, but the Automation resource's content-link metadata
may still be visible to authorized account readers. Treat the SAS as a secret:
short lifetime, read-only, no committed parameter files or shared deployment links.
Never put passwords in schedule inputs. Restrict Automation author/operator access:
runbooks in an account can retrieve its credential assets.

## How it works

Each job performs one regional deployment attempt:

1. Azure Automation authenticates with its system-assigned managed identity.
2. The runbook writes its embedded ARM template to a temporary file.
3. It deploys the VM and owned network resources into the target resource group;
   an optional existing subnet is referenced without redeploying its network.
4. Capacity failures are treated as retryable and left for the next scheduled job.
5. Azure throttling receives bounded exponential-backoff retries with jitter in
   the same job (default: two retries, maximum delay 120 seconds).
6. Quota, authorization, policy, template, and unknown errors stop the runbook.
7. A successful deployment optionally sends a Teams webhook notification.
8. The temporary ARM template is removed whether the job succeeds or fails.

Logs use Verbose/Warning streams rather than polluting the success stream.
Completed jobs emit one structured result including status, deployment name,
target and diagnostic detail. Nested exception codes, deployment-record errors
and **all** failed resource operations inform classification. Unknown or
subscription-restriction codes remain terminal even beside a capacity error.
`InvalidTemplateDeployment` is only a wrapper: its original preflight cause is
not known unless Azure provides inner details; this script does not assume it
means capacity.

Resource names remain stable between attempts, and the VM template uses incremental
mode. Repeated jobs therefore reuse previously created dependencies instead of
creating a new VNet, NIC, NSG, or public IP each time.

## Before you start

You need:

- An Azure subscription where you can create resource groups and Automation
  accounts.
- `Owner`, or resource-write access plus `User Access Administrator`, at the
  target resource-group scope to create resources and grant the identity a role.
- Approved quota for the selected VM family and region. The default VM requires
  40 NCads H100 v5 family vCPUs and enough regional total vCPU quota.
- Permission under your organization's Azure Policy to create the VM and network
  resources used by the template.
- A strong Windows administrator password, or an SSH public key for Linux.

Check **Subscriptions > Usage + quotas** in the Azure portal before scheduling the
runbook. Also review policy assignments because a policy denial is a terminal
configuration error, not a capacity shortage.

**If a manual deployment is preferred, follow the steps below:**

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
| `VmSize` | No | `Standard_NC40ads_H100_v5` | Requested Azure VM SKU. |
| `OsType` | No | `windows` | `windows` or `linux`. |
| `AdminUsername` | No | `azureuser` | Guest OS administrator username. |
| `AdminPassword` | Windows alternative | Empty | Legacy plaintext job input; prefer the encrypted credential asset instead. |
| `AdminCredentialAssetName` | Windows alternative | Empty | Encrypted Automation credential name; supplies username and password. Do not combine with `AdminPassword`. |
| `AdminSshPublicKey` | Linux | Empty | Required for Linux deployments. |
| `ExistingSubnetResourceId` | No | Empty | Full existing subnet resource ID; skips shared VNet/subnet deployment. Same VM subscription/region; another group is supported. |
| `VnetName` | No | `<VmName>-vnet` | Managed VNet to deploy. Leave empty when using `ExistingSubnetResourceId`. |
| `VnetAddressPrefix` | No | `10.10.0.0/16` | Managed VNet address space; unused with an existing subnet. |
| `SubnetPrefix` | No | `10.10.1.0/24` | Managed `default` subnet prefix; unused with an existing subnet. |
| `CreatePublicIp` | No | `false` | Creates and attaches a Standard public IP. |
| `AdminSourceAddressPrefix` | Public IP | Empty | Trusted single IP/CIDR for RDP/SSH. No wildcard, service tag or `/0`. Empty adds no explicit admin allow rule. |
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
VmSize                     Standard_NC40ads_H100_v5
OsType                     windows
AdminUsername              azureuser
AdminCredentialAssetName   vm-admin
CreatePublicIp             false
UseManagedIdentity         true
TreatNoCapacityAsSuccess   true
```

For Windows manual setup, first create an encrypted credential under
**Automation account > Shared Resources > Credentials > Add a credential**,
using your guest administrator username and password; set
`AdminCredentialAssetName` to that asset name. The turnkey template creates
`vm-admin` automatically. Do not put that password in schedule parameters.

For Linux, set `OsType` to `linux`, leave both `AdminPassword` and
`AdminCredentialAssetName` empty, and provide the full SSH public key in
`AdminSshPublicKey`. The Linux image is Ubuntu Server 24.04 LTS.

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
| VM deployed (`Status=Succeeded`) | Completed |
| No regional capacity and `TreatNoCapacityAsSuccess=true` (`Status=NoCapacity`) | Completed |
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

There is no overlap protection; four offset schedules are not created by the
turnkey template. Only use them if you can guarantee attempts do not overlap.

After the VM deploys successfully **or a terminal failure requires intervention**,
disable every linked schedule immediately:

1. Open **Automation account > Schedules**.
2. Select each schedule.
3. Set **Enabled** to **No**.

## Security considerations

- Prefer `CreatePublicIp=false` and connect through an existing private network,
  Azure Bastion, or another controlled access path.
- When `CreatePublicIp=true`, explicitly provide the trusted source IP/CIDR in
  `AdminSourceAddressPrefix`. Without a source, no explicit RDP/SSH NSG rule is
  added. Standard NSG default rules still apply. If retrying an older public-IP
  deployment, explicitly preserve `CreatePublicIp=true` to avoid detaching its
  IP; an omitted source removes its former explicit admin rule.
- `AdminPassword` and `TeamsWebhookUrl` are compatibility string parameters;
  never save them in job/schedule inputs. Use `AdminCredentialAssetName` for
  Windows. SSH public keys are not secrets; never supply an SSH private key.
  Logs redact known password/webhook values, but Azure diagnostics can contain
  other sensitive metadata: restrict access to job and deployment records.
- Teams notification is optional for manually configured jobs, not provisioned
  by the setup template. The endpoint must accept MessageCard JSON; workflow
  webhooks may require different payloads. Notification failure does not alter
  the deployment result.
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

### Compute preflight error followed by deployment lookup `404`

`Microsoft.Compute/virtualMachines ... reported preflight validation errors`
means Compute rejected the request before deployment began. A deployment record
may never have been created, so the subsequent `404` is a diagnostic lookup
result, **not the original VM failure**. Inspect the target group's **Activity
log**, including the failed event's JSON/error details, rather than expecting an
entry under **Deployments**. Use the job's UTC timestamp and tracking ID to
correlate events.

Earlier runbook versions used `New-AzResourceGroupDeployment -ErrorAction Stop`.
Az writes the outer `InvalidTemplateDeployment` error **before** its separate
inner errors, so that setting interrupted diagnostics at the wrapper. The updated
runbook captures all those records privately, redacts known secrets, then
classifies them together. A known missing deployment record skips the redundant
operation lookup. This is a diagnostic-capture fix, not a bypass of Compute
validation or proof of a capacity shortage.

To update an existing Automation account, disable linked schedules and wait for
active jobs to finish. Replace the runbook content with the latest
[`deploy-with-retry.ps1`](deploy-with-retry.ps1), keep the PowerShell 7.4 runtime,
then **Save** and **Publish**. Updating GitHub alone does not refresh an already
published Automation runbook. No new account or credential is needed. When ready
for a real VM attempt, start the published runbook with the same tested parameters
and inspect the inner error codes in its Warning output. Only re-enable schedules
after resolving terminal errors. If Azure still supplies only the wrapper, use
the Activity log or provide Microsoft support with the tracking ID and UTC time;
the underlying rejection cannot be inferred safely from that wrapper alone.

### `SubnetsNotInSameVnet`

This is a terminal configuration conflict, not a capacity shortage. Disable
schedules and check the existing VM's NICs, their subnet resource IDs and any
availability-set constraints. The runbook does not configure an availability
set. Resource-group-name capitalization alone does not identify a different VNet.

To use the required production VNet, supply its correct subnet's full
`ExistingSubnetResourceId` and leave `VnetName` empty. Do not repoint an attached
NIC or an existing VM across VNets, or delete production resources to force a
retry. Explicit existing-subnet mode prevents VNet/subnet redeployment but cannot
override Azure's VM/network placement constraints. Update saved schedule inputs
as well as the published runbook before another controlled attempt.

### `QuotaExceeded`

Open **Subscriptions > Usage + quotas**, filter by the VM region and the selected
VM family (NCads H100 v5 by default), then request enough quota for the selected
SKU. Quota approval does not guarantee physical capacity.

### `SkuNotAvailable` or `AllocationFailed`

The requested SKU currently cannot be allocated regionally. Leave the schedule
enabled, try another supported VM size or region, or work with Microsoft support
on a capacity request. This runbook intentionally does not sweep availability
zones.

`NotAvailableForSubscription`, quota and policy codes are terminal. Do not
assume a subscription SKU restriction can be fixed by retrying. A terminal or
unknown code wins over a capacity code in mixed failure details.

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

For the turnkey setup, the dedicated target group **also contains Automation and
its credential/runbook/schedule**; deleting the group removes all of them. Disable
schedules and wait for jobs first. Keep a group's unrelated resources intact.

## Offline validation

Run the dependency-free mocked checks from the repository root:

```powershell
powershell -NoProfile -File .\tests\Test-DeployWithRetry.ps1
```

They exercise the runbook without loading Az or calling Azure, parse both ARM
templates, check expression delimiters, setup dependencies, secret boundaries,
schedule opt-in behavior, parameter names/serialization, the wrapper-first Az
preflight error stream, existing-subnet isolation/validation/NSG attachment,
subnet-scoped RBAC wiring, and the portal link.
Windows PowerShell 5.1 is sufficient for these offline checks; **the deployed
runtime is PowerShell 7.4**. These checks do not prove Azure deployment success,
SKU capacity, credentials, RBAC propagation or policy compliance. No live Azure
deployment validation is claimed. ARM JSON is the maintained deployable source;
there is no Bicep compilation step.

## Microsoft documentation

- [Find validation/preflight errors in Activity log](https://learn.microsoft.com/azure/azure-resource-manager/troubleshooting/find-error-code)
- [Deploy to Azure button and private template hosting](https://learn.microsoft.com/azure/azure-resource-manager/templates/deploy-to-azure-button)
- [Runtime Environment creation and published-runbook REST examples](https://learn.microsoft.com/azure/automation/manage-runtime-environment)
- [Automation ARM resource reference (2024-10-23)](https://learn.microsoft.com/azure/templates/microsoft.automation/2024-10-23/automationaccounts)
- [Runbook publication/runtime resource properties](https://learn.microsoft.com/azure/templates/microsoft.automation/2024-10-23/automationaccounts/runbooks)
- [Credential resource properties](https://learn.microsoft.com/azure/templates/microsoft.automation/2024-10-23/automationaccounts/credentials)
- [Create an Azure Automation account](https://learn.microsoft.com/azure/automation/quickstarts/create-azure-automation-account-portal)
- [Use a system-assigned managed identity](https://learn.microsoft.com/azure/automation/enable-managed-identity-for-automation)
- [Manage Runtime Environments and linked runbooks](https://learn.microsoft.com/azure/automation/manage-runtime-environment)
- [Manage Azure Automation runbooks](https://learn.microsoft.com/azure/automation/manage-runbooks)
- [Manage Azure Automation schedules](https://learn.microsoft.com/azure/automation/shared-resources/schedules)
- [Azure RBAC role assignments](https://learn.microsoft.com/azure/role-based-access-control/role-assignments-portal-managed-identity)
