#Requires -Modules Az.Accounts, Az.Storage
<#
.SYNOPSIS
    Azure Cost Optimization — Step 2: Classify Resources

.DESCRIPTION
    Reads raw_metrics.json from blob storage, scores each resource,
    and outputs classified_resources.json with action recommendations.

    Actions:
      AUTO_DELETE       — Safe to remove (snapshot first, no human gate)
      APPROVAL_REQUIRED — High-confidence idle/orphan (email approval needed)
      REPORT_ONLY       — Production/critical — surfaced in report, never touched
      KEEP              — Healthy utilization
#>

param (
    [string] $StorageAccount = $env:STORAGE_ACCOUNT_NAME,
    [string] $ContainerName  = "cost-reports",
    [string] $RunDate        = (Get-Date -Format "yyyy-MM-dd"),
    [double] $CpuLowThresh   = 5.0,
    [double] $CpuMedThresh   = 20.0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

Connect-AzAccount -Identity | Out-Null

# Protected tag values — any resource with these is REPORT_ONLY
$ProtectedTagValues = @("prod","production","prd","critical","do-not-delete","protected","dnd")
$ProtectedEnvs      = @("prod","production","prd")

# ── Helper: Is this resource protected? ───────────────────────────────────────
function Test-Protected {
    param ([hashtable] $Resource)

    $env  = ($Resource.environment ?? "").ToLower()
    if ($env -in $ProtectedEnvs) { return $true }

    $tags = $Resource.tags ?? @{}
    foreach ($val in $tags.Values) {
        if ($val.ToLower() -in $ProtectedTagValues) { return $true }
    }
    foreach ($key in $tags.Keys) {
        if ($key.ToLower() -in $ProtectedTagValues) { return $true }
    }
    return $false
}

# ── Classification functions ───────────────────────────────────────────────────
function Invoke-ClassifyVM {
    param ([hashtable] $Resource)

    $rid        = $Resource.resource_id
    $name       = $Resource.name
    $powerState = $Resource.power_state
    $cpu        = $Resource.cpu_avg_pct
    $netMb      = ($Resource.network_in_mb + $Resource.network_out_mb)
    $cost       = $Resource.monthly_cost_est ?? 0

    if (Test-Protected $Resource) {
        return [ordered]@{
            resource_type      = "VM"
            resource_id        = $rid
            name               = $name
            action             = "REPORT_ONLY"
            reason             = "Tagged as production/critical. Manual review only."
            estimated_savings  = $cost
            confidence         = "N/A"
            metadata           = $Resource
        }
    }

    if ($powerState -eq "VM deallocated") {
        return [ordered]@{
            resource_type      = "VM"
            resource_id        = $rid
            name               = $name
            action             = "APPROVAL_REQUIRED"
            reason             = "VM is deallocated. Confirm safe to delete."
            estimated_savings  = $cost
            confidence         = "MEDIUM"
            metadata           = $Resource
        }
    }

    if ($null -eq $cpu) {
        return [ordered]@{
            resource_type      = "VM"
            resource_id        = $rid
            name               = $name
            action             = "REPORT_ONLY"
            reason             = "No CPU metrics available. Check Azure Monitor agent."
            estimated_savings  = 0
            confidence         = "LOW"
            metadata           = $Resource
        }
    }

    if ($cpu -lt $CpuLowThresh -and $netMb -lt 1.0) {
        return [ordered]@{
            resource_type      = "VM"
            resource_id        = $rid
            name               = $name
            action             = "APPROVAL_REQUIRED"
            reason             = "CPU avg $cpu% and network $netMb MB over 30 days. Likely idle."
            estimated_savings  = $cost
            confidence         = "HIGH"
            metadata           = $Resource
        }
    }

    if ($cpu -lt $CpuMedThresh) {
        return [ordered]@{
            resource_type      = "VM"
            resource_id        = $rid
            name               = $name
            action             = "APPROVAL_REQUIRED"
            reason             = "CPU avg $cpu%. Evaluate right-sizing to smaller SKU."
            estimated_savings  = [Math]::Round($cost * 0.4, 2)
            confidence         = "MEDIUM"
            metadata           = $Resource
        }
    }

    return [ordered]@{
        resource_type      = "VM"
        resource_id        = $rid
        name               = $name
        action             = "KEEP"
        reason             = "CPU avg $cpu% — healthy utilization."
        estimated_savings  = 0
        confidence         = "HIGH"
        metadata           = $Resource
    }
}

function Invoke-ClassifyDisk {
    param ([hashtable] $Resource)

    $rid      = $Resource.resource_id
    $name     = $Resource.name
    $attached = $Resource.attached
    $readOps  = $Resource.read_ops_30d
    $writeOps = $Resource.write_ops_30d
    $cost     = $Resource.monthly_cost_est ?? 0

    if (-not $attached) {
        return [ordered]@{
            resource_type      = "ManagedDisk"
            resource_id        = $rid
            name               = $name
            action             = "AUTO_DELETE"
            reason             = "Disk has no VM attachment. Snapshot will be taken before deletion."
            estimated_savings  = $cost
            confidence         = "HIGH"
            metadata           = $Resource
        }
    }

    if ($attached -and $readOps -eq 0 -and $writeOps -eq 0) {
        return [ordered]@{
            resource_type      = "ManagedDisk"
            resource_id        = $rid
            name               = $name
            action             = "APPROVAL_REQUIRED"
            reason             = "Disk attached but zero I/O in 30 days. May be unused data disk."
            estimated_savings  = $cost
            confidence         = "MEDIUM"
            metadata           = $Resource
        }
    }

    return [ordered]@{
        resource_type      = "ManagedDisk"
        resource_id        = $rid
        name               = $name
        action             = "KEEP"
        reason             = "Disk is attached and has active I/O."
        estimated_savings  = 0
        confidence         = "HIGH"
        metadata           = $Resource
    }
}

function Invoke-ClassifyPublicIP {
    param ([hashtable] $Resource)

    $rid        = $Resource.resource_id
    $name       = $Resource.name
    $associated = $Resource.associated
    $cost       = $Resource.monthly_cost_est ?? 2.19

    if (-not $associated) {
        return [ordered]@{
            resource_type      = "PublicIP"
            resource_id        = $rid
            name               = $name
            action             = "AUTO_DELETE"
            reason             = "Public IP is not associated with any resource. Azure charges even when idle."
            estimated_savings  = $cost
            confidence         = "HIGH"
            metadata           = $Resource
        }
    }

    return [ordered]@{
        resource_type      = "PublicIP"
        resource_id        = $rid
        name               = $name
        action             = "KEEP"
        reason             = "Public IP is in use."
        estimated_savings  = 0
        confidence         = "HIGH"
        metadata           = $Resource
    }
}

# ── Router ────────────────────────────────────────────────────────────────────
function Invoke-ClassifyResource {
    param ([hashtable] $Resource)
    switch ($Resource.resource_type) {
        "VM"          { return Invoke-ClassifyVM        $Resource }
        "ManagedDisk" { return Invoke-ClassifyDisk      $Resource }
        "PublicIP"    { return Invoke-ClassifyPublicIP  $Resource }
        default {
            return [ordered]@{
                resource_type     = $Resource.resource_type
                resource_id       = $Resource.resource_id
                name              = $Resource.name ?? ""
                action            = "REPORT_ONLY"
                reason            = "No classifier for resource type: $($Resource.resource_type)"
                estimated_savings = 0
                confidence        = "N/A"
                metadata          = $Resource
            }
        }
    }
}

# ── Load raw metrics from blob ─────────────────────────────────────────────────
Write-Output "Loading raw metrics from blob storage..."
$storageContext = (Get-AzStorageAccount | Where-Object { $_.StorageAccountName -eq $StorageAccount }).Context

$tempIn = [System.IO.Path]::GetTempFileName()
Get-AzStorageBlobContent `
    -Container $ContainerName `
    -Blob      "reports/$RunDate/raw_metrics.json" `
    -Destination $tempIn `
    -Context   $storageContext `
    -Force | Out-Null

$rawData  = Get-Content $tempIn -Raw | ConvertFrom-Json -AsHashtable
$resources = $rawData.resources

Write-Output "Classifying $($resources.Count) resources..."

# ── Classify all resources ────────────────────────────────────────────────────
$classified       = $resources | ForEach-Object { Invoke-ClassifyResource $_ }
$autoDelete       = $classified | Where-Object { $_.action -eq "AUTO_DELETE" }
$approvalRequired = $classified | Where-Object { $_.action -eq "APPROVAL_REQUIRED" }
$reportOnly       = $classified | Where-Object { $_.action -eq "REPORT_ONLY" }
$keep             = $classified | Where-Object { $_.action -eq "KEEP" }

$totalSavings = ($classified | Where-Object { $_.action -ne "KEEP" } |
                 Measure-Object -Property estimated_savings -Sum).Sum ?? 0

$output = [ordered]@{
    run_date       = $RunDate
    summary        = [ordered]@{
        total                       = $classified.Count
        auto_delete                 = @($autoDelete).Count
        approval_required           = @($approvalRequired).Count
        report_only                 = @($reportOnly).Count
        keep                        = @($keep).Count
        estimated_monthly_savings   = [Math]::Round($totalSavings, 2)
    }
    auto_delete       = @($autoDelete)
    approval_required = @($approvalRequired)
    report_only       = @($reportOnly)
}

$json     = $output | ConvertTo-Json -Depth 10
$tempOut  = [System.IO.Path]::GetTempFileName()
$json | Set-Content $tempOut -Encoding UTF8

$blobName = "reports/$RunDate/classified_resources.json"
Set-AzStorageBlobContent `
    -Container $ContainerName `
    -Blob      $blobName `
    -File      $tempOut `
    -Context   $storageContext `
    -Force | Out-Null

Remove-Item $tempIn, $tempOut

Write-Output "Classification complete:"
Write-Output "  AUTO_DELETE       : $(@($autoDelete).Count)"
Write-Output "  APPROVAL_REQUIRED : $(@($approvalRequired).Count)"
Write-Output "  REPORT_ONLY       : $(@($reportOnly).Count)"
Write-Output "  KEEP              : $(@($keep).Count)"
Write-Output "  Est. savings/mo   : `$$([Math]::Round($totalSavings, 2))"

[PSCustomObject]@{
    Status          = "Success"
    BlobName        = $blobName
    RunDate         = $RunDate
    AutoDelete      = @($autoDelete).Count
    ApprovalNeeded  = @($approvalRequired).Count
    EstSavings      = [Math]::Round($totalSavings, 2)
}
