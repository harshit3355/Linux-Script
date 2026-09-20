# Azure Multi-Subscription VM Health Check

A single Bash script that sweeps **every VM across multiple Azure subscriptions**, collects CPU / memory / disk utilisation from inside each guest, and produces a CSV report plus an alert list for anything over a configurable threshold.

## Why this exists

Azure Monitor gives you per-VM metrics, but getting a flat "which machines are running hot right now, across all our subscriptions" answer usually means either a Log Analytics workspace on every VM or clicking through the portal one resource group at a time. This script skips both: it uses `az vm run-command` to execute a small probe inside each guest, so it works on any Linux VM with the Azure agent installed — no agent onboarding, no workspace, no extra cost.

Typical uses:

- Weekly capacity review — which VMs are over-provisioned, which are saturated
- Pre-migration sizing audit across subscriptions
- Quick triage when "something is slow" and you do not yet know which box

## What it reports

| Column | Meaning |
| --- | --- |
| `Subscription`, `ResourceGroup`, `VMName` | Where the VM lives |
| `CPU (%)`, `Memory (%)`, `Disk (%)` | Utilisation sampled inside the guest |
| `MaxUsage (%)` | Highest of the three — the number to sort on |
| `Alert` | Set when `MaxUsage` exceeds `THRESHOLD` |
| `Status` | Reachable / unreachable |

Every run is stamped with a run ID, so outputs never overwrite each other:

```
/tmp/vm_health_check_<RUN_TS>.log        # full execution log
/tmp/vm_usage_report_<RUN_TS>.csv        # the report
/tmp/vm_usage_result_<RUN_TS>.txt        # raw probe output
/tmp/vm_unreachable_report_<RUN_TS>.txt  # VMs that did not respond
```

## Requirements

- [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli) (`az`), logged in via `az login`
- Read access to the subscriptions you list, plus `Microsoft.Compute/virtualMachines/runCommand/action` on the VMs
- Bash 4+ (Linux, macOS, or WSL)
- Target VMs must be running Linux with the Azure VM agent

## Usage

**1. Edit the config block at the top of the script**

```bash
RUN_TIMEOUT=300   # seconds to wait per VM run-command
THRESHOLD=60      # % usage that triggers an alert

SUBSCRIPTIONS=("SUBSCRIPTION_ID_1" "SUBSCRIPTION_ID_2" "SUBSCRIPTION_ID_3")
```

Replace the placeholder IDs with your real subscription IDs — `az account list -o table` will list them.

**2. Run it**

```bash
chmod +x vm-usage-subscription.sh
./vm-usage-subscription.sh
```

**3. Read the CSV** — sorting by `MaxUsage` puts the worst offenders first:

```bash
column -s, -t < /tmp/vm_usage_report_*.csv | sort -k7 -rn | head -20
```

## Notes and limits

- **It is sequential.** One `run-command` at a time, each up to `RUN_TIMEOUT` seconds. On a large estate this takes a while — run it from a jump box under `nohup` or `tmux` rather than a laptop terminal.
- `az vm run-command` is throttled per subscription. If you hit the limit, split the subscription list across separate runs.
- Deallocated VMs and VMs without a working agent land in the unreachable report. That list is useful in its own right — it usually means a stale agent.
- Output paths are hardcoded to `/tmp`. Change `LOG_FILE` / `CSV_FILE` and friends if you want the reports archived somewhere durable.
