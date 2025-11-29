#!/bin/bash

###########################
# CONFIG
###########################
RUN_TIMEOUT=300   # seconds per VM run-command (adjust as needed)
THRESHOLD=60      # % usage threshold for alert

# One run-id (timestamp) for all files in this execution
RUN_TS=$(date +"%Y%m%d_%H%M%S")

###########################
# LOGGING SETUP
###########################
LOG_FILE="/tmp/vm_health_check_${RUN_TS}.log"
exec > >(tee -a "$LOG_FILE") 2>&1

timestamp() { date +"%Y-%m-%d %H:%M:%S"; }

echo "=================================================================="
echo "$(timestamp)  STARTING MULTI-SUBSCRIPTION VM HEALTH CHECK"
echo "Run ID: ${RUN_TS}"
echo "=================================================================="

###########################
# SUBSCRIPTIONS LIST
###########################
SUBSCRIPTIONS=("SUBSCRIPTION_ID_1" "SUBSCRIPTION_ID_2" "SUBSCRIPTION_ID_3")

###########################
# OUTPUT FILES (timestamped)
###########################
TEMP_FILE="/tmp/vm_usage_result_${RUN_TS}.txt"
> "$TEMP_FILE"

CSV_FILE="/tmp/vm_usage_report_${RUN_TS}.csv"
echo "Subscription,ResourceGroup,VMName,CPU (%),Memory (%),Disk (%),MaxUsage (%),Alert,Status" > "$CSV_FILE"

UNREACHABLE_FILE="/tmp/vm_unreachable_report_${RUN_TS}.txt"
> "$UNREACHABLE_FILE"

###########################
# MAIN LOOP
###########################
for SUB in "${SUBSCRIPTIONS[@]}"; do

    echo ""
    echo "##################################################################"
    echo "$(timestamp)  Switching to Subscription: $SUB"
    echo "##################################################################"

    az account set --subscription "$SUB"
    if [[ $? -ne 0 ]]; then
        echo "$(timestamp)  ERROR: Failed to switch to subscription $SUB"
        continue
    fi

    echo "$(timestamp)  Subscription switched successfully."

    echo "------------------------------------------------------------"
    echo "  Fetching VM list from subscription: $SUB"
    echo "------------------------------------------------------------"

    vms=$(az vm list --query "[].{name:name, rg:resourceGroup, os:storageProfile.osDisk.osType}" -o tsv)
    vm_count=$(echo "$vms" | wc -l)

    echo "$(timestamp)  Found $vm_count VMs."

    current=0

    ###########################
    # VM LOOP
    ###########################
    while IFS=$'\t' read -r vm rg os
    do
        # skip empty lines (in case no VMs)
        [[ -z "$vm" ]] && continue

        current=$((current+1))

        echo ""
        echo "------------------------------------------------------------------"
        echo "$(timestamp)  [$current/$vm_count] Subscription: $SUB | VM: $vm | RG: $rg | OS: $os"
        echo "------------------------------------------------------------------"

        CPU="" ; MEM="" ; DISK="" ; MAX_USAGE=""
        ALERT="FALSE"
        STATUS="ACTIVE"
        result=""

        ###########################
        # LINUX
        ###########################
        if [[ "$os" == "Linux" ]]; then
            result=$(timeout "$RUN_TIMEOUT" az vm run-command invoke \
                --resource-group "$rg" --name "$vm" \
                --command-id RunShellScript --scripts "
                    CPU=\$(top -bn1 | grep 'Cpu(s)' | awk '{print 100-\$8}')
                    MEM=\$(free | awk '/Mem:/ {printf(\"%d\", (\$3/\$2*100))}')
                    DISK=\$(df -h / | awk 'NR==2 {gsub(\"%\", \"\",\$5); print \$5}')
                    echo \"CPU:\$CPU\"
                    echo \"MEM:\$MEM\"
                    echo \"DISK:\$DISK\"
                " --query "value[0].message" -o tsv 2>&1)

        ###########################
        # WINDOWS
        ###########################
        elif [[ "$os" == "Windows" ]]; then
            result=$(timeout "$RUN_TIMEOUT" az vm run-command invoke \
                --resource-group "$rg" --name "$vm" \
                --command-id RunPowerShellScript --scripts "
                    \$cpu = (Get-Counter '\Processor(_Total)\% Processor Time').CounterSamples.CookedValue
                    \$mem = Get-CimInstance Win32_OperatingSystem
                    \$total = \$mem.TotalVisibleMemorySize/1024
                    \$free = \$mem.FreePhysicalMemory/1024
                    \$used = ((\$total - \$free) / \$total) * 100
                    \$disk = (Get-WmiObject Win32_LogicalDisk -Filter 'DriveType=3' |
                                ForEach-Object { [int](100 - (\$.FreeSpace / \$.Size * 100)) } |
                                Measure-Object -Maximum).Maximum

                    Write-Output \"CPU:\$([int]\$cpu)\"
                    Write-Output \"MEM:\$([int]\$used)\"
                    Write-Output \"DISK:\$disk\"
                " --query "value[0].message" -o tsv 2>&1)
        else
            echo "$(timestamp)  Unknown OS type for VM $vm → $os"
            STATUS="UNKNOWN_OS"
            ALERT="FALSE"
            echo "$SUB,$rg,$vm,UNKNOWN_OS" >> "$UNREACHABLE_FILE"
            echo "$SUB,$rg,$vm,,,,$MAX_USAGE,$ALERT,$STATUS" >> "$CSV_FILE"
            continue
        fi

        exit_code=$?

        ###########################
        # COMMAND FAILURE / TIMEOUT
        ###########################
        if [[ $exit_code -eq 124 ]]; then
            STATUS="TIMEOUT"
            ALERT="FALSE"
            echo "$(timestamp)  TIMEOUT executing command on VM $vm (>${RUN_TIMEOUT}s)"
            echo "$result"
            echo "$SUB,$rg,$vm,TIMEOUT" >> "$UNREACHABLE_FILE"
            echo "$SUB,$rg,$vm,,,,$MAX_USAGE,$ALERT,$STATUS" >> "$CSV_FILE"
            continue

        elif [[ $exit_code -ne 0 ]]; then
            STATUS="UNREACHABLE"
            ALERT="FALSE"
            echo "$(timestamp)  ERROR executing command on VM $vm (exit code $exit_code)"
            echo "$result"
            echo "$SUB,$rg,$vm,UNREACHABLE" >> "$UNREACHABLE_FILE"
            echo "$SUB,$rg,$vm,,,,$MAX_USAGE,$ALERT,$STATUS" >> "$CSV_FILE"
            continue
        fi

        echo "$(timestamp)  Command executed successfully."

        ###########################
        # PARSE VALUES
        ###########################
        CPU=$(echo "$result" | grep CPU | cut -d':' -f2 | xargs)
        MEM=$(echo "$result" | grep MEM | cut -d':' -f2 | xargs)
        DISK=$(echo "$result" | grep DISK | cut -d':' -f2 | xargs)

        CPU_INT=${CPU%.*}
        MEM_INT=${MEM%.*}
        DISK_INT=${DISK%.*}

        MAX_USAGE=$CPU_INT
        [[ -n "$MEM_INT"  && $MEM_INT  -gt $MAX_USAGE ]] && MAX_USAGE=$MEM_INT
        [[ -n "$DISK_INT" && $DISK_INT -gt $MAX_USAGE ]] && MAX_USAGE=$DISK_INT

        echo "$(timestamp)  Usage → CPU: ${CPU_INT:-N/A}%, MEM: ${MEM_INT:-N/A}%, DISK: ${DISK_INT:-N/A}% | MAX: ${MAX_USAGE:-N/A}%"

        ###########################
        # HIGH USAGE CHECK (ALERT)
        ###########################
        if [[ -n "$MAX_USAGE" && $MAX_USAGE -gt $THRESHOLD ]]; then
            ALERT="TRUE"
            echo "$(timestamp)  HIGH USAGE DETECTED → $vm ($MAX_USAGE%)"

            echo "$MAX_USAGE | SUB: $SUB | VM: $vm | CPU: $CPU_INT% | MEM: $MEM_INT% | DISK: $DISK_INT% | RG: $rg" \
                >> "$TEMP_FILE"
        else
            ALERT="FALSE"
            echo "$(timestamp)  Usage OK (<=${THRESHOLD}%)"
        fi

        ###########################
        # WRITE ROW FOR THIS VM
        ###########################
        echo "$SUB,$rg,$vm,$CPU_INT,$MEM_INT,$DISK_INT,$MAX_USAGE,$ALERT,$STATUS" >> "$CSV_FILE"

        echo "$(timestamp)  Completed VM: $vm"
        echo "------------------------------------------------------------------"

    done <<< "$vms"

done

###########################
# FINAL SUMMARY
###########################
echo ""
echo "================= SORTED HIGH USAGE VMs (ALL SUBSCRIPTIONS) ================="
if [[ -s "$TEMP_FILE" ]]; then
    sort -nr "$TEMP_FILE"
else
    echo "No VMs crossed the threshold."
fi
echo "=============================================================================="

echo ""
echo "================= UNREACHABLE / TIMEOUT VMs ================="
if [[ -s "$UNREACHABLE_FILE" ]]; then
    cat "$UNREACHABLE_FILE"
else
    echo "All VMs responded successfully."
fi
echo "===================================================="

echo ""
echo "$(timestamp)  CSV Export Saved to:  $CSV_FILE"
echo "Run ID: ${RUN_TS}"
echo "You can open this directly in Excel."

echo ""
echo "$(timestamp)  SCRIPT COMPLETED ✔"
echo "Logs saved to: $LOG_FILE"
echo "Temporary high-usage list: $TEMP_FILE"
echo "Unreachable/Timeout list:  $UNREACHABLE_FILE"