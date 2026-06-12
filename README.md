# GPU VM Capacity-Retry Deployment

Deploys an **NVads A10 v5** GPU VM into a capacity-constrained region (default
**UAE North**) by retrying on a schedule until capacity appears, sweeping
availability zones each cycle, and notifying you the moment it succeeds.

> **Scenario:** Quota is approved but there is no capacity for the SKU in the
> region. Capacity may free up when other customers deallocate/delete VMs. This
> solution polls and grabs it the instant it's available.

---

## What's in the box

| File | Purpose |
|------|---------|
| `deploy-vm.bicep` | Atomic VM + NIC + NSG (+ optional public IP), zone-parameterized. Windows is the default OS; Linux is optional. |
| `deploy-vm.parameters.json` | Edit this: VM name, size, admin user, **Windows password** (or SSH key for Linux). |
| `deploy-with-retry.sh` | Bash retry wrapper (Azure CLI). For cron / Cloud Shell / Container Instances. |
| `deploy-with-retry.ps1` | **All-in-one** PowerShell runbook (embedded VM template + retry logic). Recommended for Azure Automation. |
| `logic-app-recurrence.json` | No-code scheduler: a Logic App that runs every 5 min and posts to Teams on success. |
| `activity-log-alert.bicep` | Backstop alert that emails/Teams you when the VM is created, even if the script's own notification fails. |

---

## Why this design (not just a blind retry)

- **Atomic + idempotent.** Everything deploys as one Bicep template in
  `Incremental` mode. A failed VM allocation doesn't accumulate orphaned NICs,
  disks, or IPs — reusing the same names on the next run reuses the same
  dependencies.
- **Zone sweep.** GPU capacity surfaces *per availability zone*. Each cycle
  tries zones 1, 2, 3, then regional, so you catch capacity wherever it lands.
- **Error classification.** The wrapper distinguishes three outcomes instead of
  retrying blindly:
  - *Capacity* errors (`AllocationFailed`, `ZonalAllocationFailed`,
    `SkuNotAvailable`, …) → try next zone / next cycle.
  - *Throttling* (`429`, `TooManyRequests`) → exponential backoff.
  - *Terminal* errors (quota, auth, bad template) → **stop and alert a human**,
    because retrying will never fix them.
- **Two notification paths.** The script fires a Teams webhook on success; the
  Activity Log alert is an independent backstop.

---

## Prerequisites

1. **Quota confirmed.** GPU families often default to **0 cores** until approved.
   Verify the NVadsA10v5 family quota in UAE North is genuinely > 0:
   ```bash
   az vm list-usage --location uaenorth -o table | grep -i "NVADSA10v5"
   ```
2. Azure CLI (`az`) **or** PowerShell `Az.Resources`, plus `jq` + `curl` for the bash script.
3. A target **resource group** (create it once; the template fills it):
   ```bash
   az group create -n rg-gpu-uaenorth -l uaenorth
   ```
4. For the default Windows VM, a strong **administrator password**. If you switch
   `osType` to `linux`, use an **SSH key pair** (`ssh-keygen -t rsa -b 4096`) and
   pass the public key to `-AdminSshPublicKey`.
5. (Optional) A **Teams Incoming Webhook** URL for success notifications.

---

## Quick start

### 1. Configure
Edit `deploy-vm.parameters.json` — keep `osType` on `windows` for the default
image, set `adminPassword`, and adjust `vmName` / `vmSize` if needed. Switch
`osType` to `linux` only if you also want to use `adminSshPublicKey`.

### 2. Test a single attempt (foreground)
```bash
chmod +x deploy-with-retry.sh
./deploy-with-retry.sh \
  --resource-group rg-gpu-uaenorth \
  --location uaenorth \
  --vm-size Standard_NV36ads_A10_v5 \
  --teams-webhook "https://outlook.office.com/webhook/XXXX"
```
Exit codes: `0` = deployed, `75` = no capacity this cycle (re-invoke later),
`1` = terminal error (stop, check log).

### 2b. Azure Automation / PowerShell (single script, no external template files)
Import `deploy-with-retry.ps1` as a runbook and schedule it every 5 minutes.
Use managed identity with Contributor on the target resource group:

```powershell
.\deploy-with-retry.ps1 `
  -ResourceGroup rg-gpu-uaenorth `
  -Location uaenorth `
  -VmName gpu-nv36-a10 `
  -VmSize Standard_NV36ads_A10_v5 `
  -OsType windows `
  -AdminUsername azureuser `
  -AdminPassword '<STRONG_PASSWORD>' `
  -UseManagedIdentity $true
```

In runbook mode, "no capacity yet" exits `0` by default (`-TreatNoCapacityAsSuccess $true`)
so jobs stay healthy while retrying on schedule.
The runbook is single-cycle per job (no internal infinite loop) and only does
short bounded backoff retries for throttling.

### 3. Schedule it — pick one

**Option A — cron (simplest).** Runs every 5 minutes; the script does one cycle
per run and exits.
```cron
*/5 * * * * TEAMS_WEBHOOK_URL="https://..." /path/deploy-with-retry.sh --resource-group rg-gpu-uaenorth >> /var/log/gpu-retry.log 2>&1
```

**Option B — standalone loop.** One long-running process (e.g. in tmux or an
Azure Container Instance):
```bash
./deploy-with-retry.sh --resource-group rg-gpu-uaenorth --loop --interval 300 --teams-webhook "https://..."
```

**Option C — Azure Automation runbook.** Import `deploy-with-retry.ps1` and run
it on a 5-minute schedule using the account's **Managed Identity** (grant it
Contributor on the RG). No external Bicep/parameter files are required.

**Option D — Logic App (no code).** Deploy `logic-app-recurrence.json`, grant
its managed identity Contributor on the RG, wire the Teams connection. Inline
the compiled ARM JSON of the template (`az bicep build -f deploy-vm.bicep`) or
host it as a `templateLink` blob. Keep `osType=windows` for the default image
and set `adminPassword`; for Linux set `osType=linux` and provide
`adminSshPublicKey`.

### 4. Deploy the backstop alert (recommended, once)
```bash
az deployment sub create \
  --location uaenorth \
  --template-file activity-log-alert.bicep \
  --parameters resourceGroupName=rg-gpu-uaenorth \
               notificationEmails='["owais.ahmed@microsoft.com"]' \
               teamsWebhookUrl="https://..."
```

### 5. Turn it off after success
Once you're notified, **disable the schedule** (remove the cron line / disable
the runbook schedule / turn off the Logic App) so it stops attempting.

---

## Interval & throttling guidance

A single VM deployment is only a handful of **write** operations. Azure's
current per-subscription write budget is a token bucket of **200** with a refill
of **10 tokens/second** (≈600 writes/minute), scoped per subscription, per
service principal, per region. Even attempting **every minute** sits at low
single-digit percent of that.

- **Recommended interval: every 5 minutes.** More attempts than a 30-min poll,
  zero throttling risk, and no overlap with the time each attempt takes to fail.
- Going below ~5 min gives little benefit — capacity churns over minutes-to-hours,
  not seconds — and risks **background-job throttling** (a separate limit that
  trips on high-frequency deployment activity).
- Use a **dedicated service principal / managed identity** so this gets its own
  token budget.
- The wrapper already backs off on `429` and honors the retry signal.

---

## A stronger alternative: On-Demand Capacity Reservation (ODCR)

If you want a *guarantee* once capacity is caught (instead of racing other
customers each cycle), retry the **capacity reservation** rather than the VM.
A successful reservation holds the capacity for you until you deploy:

```bash
az capacity reservation group create -g rg-gpu-uaenorth -n crg-uaenorth -l uaenorth --zones 1 2 3
az capacity reservation create -g rg-gpu-uaenorth \
  --capacity-reservation-group crg-uaenorth \
  -n cr-nv36 --sku Standard_NV36ads_A10_v5 --capacity 1 --zone 1
```
Swap the template-deploy line in the wrapper for the reservation-create call.
The reservation request itself still needs capacity to exist, so you keep
retrying — but success is durable. For a constrained GPU SKU in a single region,
also open a **capacity request** through support / your account team for the
durable fix.

---

## Cleanup behavior

Because deployments run in `Incremental` mode with stable resource names,
repeated failures **do not** create duplicate or orphaned resources. If you
abandon the effort, delete the resource group to remove everything:
```bash
az group delete -n rg-gpu-uaenorth --yes --no-wait
```
