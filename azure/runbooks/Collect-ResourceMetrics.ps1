#Requires -Modules Az.Accounts, Az.Compute, Az.Monitor, Az.CostManagement, Az.Network
<#
.SYNOPSIS
    Azure Cost Optimization — Step 1: Collect Resource Metrics

.DESCRIPTION
    Collects utilization and cost data for all VMs, managed disks, and public IPs
    in the subscription using Azure Monitor Metrics API and Cost Management API.

    Triggered by: Azure Automation Schedule (monthly, 1st of month 08:00 UTC)
    Output:       Writes raw_metrics.json to Storage Account blob

.NOTES
    Run As: System-Assigned Managed Identity on the Automation Account
    Required RBAC: Reader + Cost Management Reader on subscription
#>

param (
    [int]    $LookbackDays   = 30,
    [string] $StorageAccount = $env:STORAGE_ACCOUNT_NAME,
    [string] $ContainerName  = "cost-reports",
    [double] $CpuLowThresh   = 5.0,
    [double] $CpuMedThresh   = 20.0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ── Authentication ────────────────────────────────────────────────────────────
Write-Output "Authenticating with Managed Identity..."
Connect-AzAccount -Identity | Out-Null

$subscriptionId = (Get-AzContext).Subscription.Id
$runDate        = (Get-Date -Format "yyyy-MM-dd")
$periodEnd      = (Get-Date).ToUniversalTime().Date
$periodStart    = $periodEnd.AddDays(-$LookbackDays)

Write-Output "Subscription : $subscriptionId"
Write-Output "Period       : $($periodStart.ToString('yyyy-MM-dd')) to $($periodEnd.ToString('yyyy-MM-dd'))"

# ── Helper: Get Azure Monitor metric average ──────────────────────────────────
function Get-MetricAverage {
    [CmdletBinding()]
    param (
        [string] $ResourceId,
        [string] $MetricName,
        [datetime] $StartTime,
        [datetime] $EndTime
    )
    try {
        $metrics = Get-AzMetric `
            -ResourceId    $ResourceId `
            -MetricName    $MetricName `
            -StartTime     $StartTime `
            -EndTime       $EndTime `
            -TimeGrain     ([TimeSpan]::FromDays(1)) `
            -AggregationType "Average" `
            -WarningAction SilentlyContinue

        $dataPoints = $metrics.Data | Where-Object { $null -ne $_.Average }
        if (-not $dataPoints) { return $null }

        $avg = ($dataPoints | Measure-Object -Property Average -Average).Average
        return [Math]::Round($avg, 2)
    }
    catch {
        Write-Warning "Metric '$MetricName' unavailable for $ResourceId : $_"
        return $null
    }
}

# ── Helper: Get Azure Monitor metric sum ──────────────────────────────────────
function Get-MetricSum {
    [CmdletBinding()]
    param (
        [string]   $ResourceId,
        [string]   $MetricName,
        [datetime] $StartTime,
        [datetime] $EndTime
    )
    try {
        $metrics = Get-AzMetric `
            -ResourceId    $ResourceId `
            -MetricName    $MetricName `
            -StartTime     $StartTime `
            -EndTime       $EndTime `
            -TimeGrain     ([TimeSpan]::FromDays($LookbackDays)) `
            -AggregationType "Total" `
            -WarningAction SilentlyContinue

        $total = ($metrics.Data | Measure-Object -Property Total -Sum).Sum
        return [Math]::Round(($total ?? 0) / 1MB, 2)   # Convert bytes → MB
    }
    catch {
        return 0
    }
}

# ── Helper: Get tag value safely ──────────────────────────────────────────────
function Get-TagValue {
    param ([hashtable] $Tags, [string] $Key)
    if ($Tags -and $Tags.ContainsKey($Key)) { return $Tags[$Key] }
    return ""
}

# ── Collect VMs ───────────────────────────────────────────────────────────────
Write-Output "Collecting Virtual Machines..."
$vmData = [System.Collections.Generic.List[hashtable]]::new()

$vms = Get-AzVM -Status
foreach ($vm in $vms) {
    $vmId       = $vm.Id
    $vmName     = $vm.Name
    $vmSize     = $vm.HardwareProfile.VmSize
    $powerState = ($vm.Statuses | Where-Object { $_.Code -like "PowerState/*" }).DisplayStatus
    $tags       = $vm.Tags ?? @{}
    $env        = Get-TagValue -Tags $tags -Key "Environment"

    $cpuAvg = $null
    $netInMb = 0
    $netOutMb = 0

    if ($powerState -eq "VM running") {
        $cpuAvg   = Get-MetricAverage -ResourceId $vmId -MetricName "Percentage CPU" `
                                      -StartTime $periodStart -EndTime $periodEnd
        $netInMb  = Get-MetricSum -ResourceId $vmId -MetricName "Network In Total" `
                                  -StartTime $periodStart -EndTime $periodEnd
        $netOutMb = Get-MetricSum -ResourceId $vmId -MetricName "Network Out Total" `
                                  -StartTime $periodStart -EndTime $periodEnd
    }

    $vmData.Add(@{
        resource_type  = "VM"
        resource_id    = $vmId
        name           = $vmName
        vm_size        = $vmSize
        power_state    = $powerState
        environment    = $env
        location       = $vm.Location
        resource_group = $vm.ResourceGroupName
        cpu_avg_pct    = $cpuAvg
        network_in_mb  = $netInMb
        network_out_mb = $netOutMb
        tags           = $tags
    })
}
Write-Output "VM: collected $($vmData.Count) machines"

# ── Collect Managed Disks ─────────────────────────────────────────────────────
Write-Output "Collecting Managed Disks..."
$diskData = [System.Collections.Generic.List[hashtable]]::new()

$disks = Get-AzDisk
foreach ($disk in $disks) {
    $attached   = ($null -ne $disk.ManagedBy)
    $sizeGb     = $disk.DiskSizeGB
    $diskType   = $disk.Sku.Name
    $tags       = $disk.Tags ?? @{}

    # Estimate cost: Premium_LRS ~$0.135/GB, Standard_LRS ~$0.045/GB
    $ratePerGb  = if ($diskType -like "Premium*") { 0.135 } else { 0.045 }
    $estCost    = [Math]::Round($sizeGb * $ratePerGb, 2)

    $readOps  = 0
    $writeOps = 0
    if ($attached) {
        $readOps  = Get-MetricSum -ResourceId $disk.Id -MetricName "Disk Read Operations/Sec" `
                                  -StartTime $periodStart -EndTime $periodEnd
        $writeOps = Get-MetricSum -ResourceId $disk.Id -MetricName "Disk Write Operations/Sec" `
                                  -StartTime $periodStart -EndTime $periodEnd
    }

    $diskData.Add(@{
        resource_type       = "ManagedDisk"
        resource_id         = $disk.Id
        name                = $disk.Name
        disk_type           = $diskType
        size_gb             = $sizeGb
        attached            = $attached
        attached_to         = $disk.ManagedBy
        resource_group      = $disk.ResourceGroupName
        location            = $disk.Location
        read_ops_30d        = $readOps
        write_ops_30d       = $writeOps
        monthly_cost_est    = $estCost
        tags                = $tags
    })
}
Write-Output "Managed Disks: collected $($diskData.Count)"

# ── Collect Public IPs ────────────────────────────────────────────────────────
Write-Output "Collecting Public IP Addresses..."
$pipData = [System.Collections.Generic.List[hashtable]]::new()

$pips = Get-AzPublicIpAddress
foreach ($pip in $pips) {
    $associated = ($null -ne $pip.IpConfiguration)
    $tags       = $pip.Tags ?? @{}

    $pipData.Add(@{
        resource_type     = "PublicIP"
        resource_id       = $pip.Id
        name              = $pip.Name
        ip_address        = $pip.IpAddress
        sku               = $pip.Sku.Name
        associated        = $associated
        associated_to     = $pip.IpConfiguration?.Id
        resource_group    = $pip.ResourceGroupName
        location          = $pip.Location
        monthly_cost_est  = if ($pip.Sku.Name -eq "Standard") { 4.38 } else { 2.19 }
        tags              = $tags
    })
}
Write-Output "Public IPs: collected $($pipData.Count)"

# ── Assemble payload ──────────────────────────────────────────────────────────
$allResources = @($vmData) + @($diskData) + @($pipData)

$payload = @{
    run_date      = $runDate
    lookback_days = $LookbackDays
    period_start  = $periodStart.ToString("o")
    period_end    = $periodEnd.ToString("o")
    subscription  = $subscriptionId
    resources     = $allResources
    summary       = @{
        vm_count   = $vmData.Count
        disk_count = $diskData.Count
        pip_count  = $pipData.Count
        total      = $allResources.Count
    }
}

$json = $payload | ConvertTo-Json -Depth 10 -Compress:$false

# ── Write to Storage Account blob ─────────────────────────────────────────────
Write-Output "Writing results to Storage Account..."
$storageContext = (Get-AzStorageAccount | Where-Object { $_.StorageAccountName -eq $StorageAccount }).Context

$blobName = "reports/$runDate/raw_metrics.json"

$tempFile = [System.IO.Path]::GetTempFileName()
$json | Set-Content -Path $tempFile -Encoding UTF8

Set-AzStorageBlobContent `
    -Container  $ContainerName `
    -Blob       $blobName `
    -File       $tempFile `
    -Context    $storageContext `
    -Force | Out-Null

Remove-Item $tempFile

Write-Output "SUCCESS: Metrics written to blob: $blobName"
Write-Output "Total resources collected: $($allResources.Count)"

# Return context for the next runbook in the chain
[PSCustomObject]@{
    Status    = "Success"
    BlobName  = $blobName
    RunDate   = $runDate
    Total     = $allResources.Count
}
