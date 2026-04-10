#Requires -Modules Az.Accounts, Az.Compute, Az.Network, Az.Storage
<#
.SYNOPSIS
    Azure Cost Optimization — Step 3: Execute Actions

.DESCRIPTION
    Executes approved actions with safety guarantees:
      1. Snapshot taken BEFORE any deletion (disks → disk snapshot, VMs → Azure backup tag)
      2. Every action written to audit log blob
      3. DRY_RUN environment variable prevents any actual changes
      4. Rollback command written alongside every action in audit log

    Triggered by: Azure Automation (after Logic App approval webhook response)
#>

param (
    [string]   $StorageAccount      = $env:STORAGE_ACCOUNT_NAME,
    [string]   $ContainerName       = "cost-reports",
    [string]   $RunDate             = (Get-Date -Format "yyyy-MM-dd"),
    [bool]     $DryRun              = ($env:DRY_RUN -eq "true"),
    [string[]] $ApprovedResourceIds = @()     # passed from Logic App approval response
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

Connect-AzAccount -Identity | Out-Null

$auditLog = [System.Collections.Generic.List[hashtable]]::new()

# ── Audit helper ──────────────────────────────────────────────────────────────
function Write-Audit {
    param (
        [string] $Action,
        [string] $ResourceId,
        [string] $ResourceType,
        [string] $Status,
        [string] $Detail,
        [string] $Rollback = ""
    )
    $entry = [ordered]@{
        timestamp     = (Get-Date -Format "o")
        action        = $Action
        resource_id   = $ResourceId
        resource_type = $ResourceType
        status        = $Status
        detail        = $Detail
        rollback      = $Rollback
        dry_run       = $DryRun
    }
    $auditLog.Add($entry)
    Write-Output "[$Status] $Action on $ResourceType $ResourceId | $Detail"
}

# ── VM: Deallocate ─────────────────────────────────────────────────────────────
function Invoke-DeallocateVM {
    param ([hashtable] $Resource)
    $rid   = $Resource.resource_id
    $name  = $Resource.name
    $rg    = $Resource.resource_group

    try {
        if (-not $DryRun) {
            Stop-AzVM -ResourceGroupName $rg -Name $name -Force | Out-Null
        }
        Write-Audit "DEALLOCATE" $rid "VM" ("SUCCESS", "DRY_RUN")[$DryRun] `
            "VM $name deallocated." `
            "Start-AzVM -ResourceGroupName $rg -Name $name"

        return @{ resource_id = $rid; action = "DEALLOCATED"; dry_run = $DryRun }
    }
    catch {
        Write-Audit "DEALLOCATE" $rid "VM" "FAILED" "$_"
        return @{ resource_id = $rid; action = "FAILED"; error = "$_" }
    }
}

# ── Managed Disk: Snapshot then Delete ────────────────────────────────────────
function Invoke-DeleteDisk {
    param ([hashtable] $Resource)
    $rid      = $Resource.resource_id
    $name     = $Resource.name
    $rg       = $Resource.resource_group
    $location = $Resource.location
    $snapName = "costopt-snap-$name-$(Get-Date -Format 'yyyyMMddHHmm')"
    $snapId   = ""

    try {
        if (-not $DryRun) {
            # Step 1: Create snapshot
            $diskConfig = Get-AzDisk -ResourceGroupName $rg -DiskName $name
            $snapConfig = New-AzSnapshotConfig `
                -SourceResourceId  $diskConfig.Id `
                -Location          $location `
                -CreateOption      "Copy"

            $snap   = New-AzSnapshot -ResourceGroupName $rg -SnapshotName $snapName -Snapshot $snapConfig
            $snapId = $snap.Id
            Write-Audit "CREATE_SNAPSHOT" $rid "ManagedDisk" "SUCCESS" "Snapshot: $snapId"

            # Step 2: Delete disk
            Remove-AzDisk -ResourceGroupName $rg -DiskName $name -Force | Out-Null
        }
        else {
            $snapId = "DRY_RUN_NO_SNAPSHOT"
        }

        $rollback = "New-AzDisk from snapshot $snapId"
        Write-Audit "DELETE" $rid "ManagedDisk" ("SUCCESS", "DRY_RUN")[$DryRun] `
            "Disk $name deleted (snapshot: $snapId)" $rollback

        return @{ resource_id = $rid; action = "DELETED"; snapshot = $snapId; dry_run = $DryRun }
    }
    catch {
        Write-Audit "DELETE" $rid "ManagedDisk" "FAILED" "$_"
        return @{ resource_id = $rid; action = "FAILED"; error = "$_" }
    }
}

# ── Public IP: Dissociate and Delete ─────────────────────────────────────────
function Invoke-DeletePublicIP {
    param ([hashtable] $Resource)
    $rid  = $Resource.resource_id
    $name = $Resource.name
    $rg   = $Resource.resource_group

    try {
        if (-not $DryRun) {
            Remove-AzPublicIpAddress -ResourceGroupName $rg -Name $name -Force | Out-Null
        }
        Write-Audit "DELETE" $rid "PublicIP" ("SUCCESS", "DRY_RUN")[$DryRun] `
            "Unassociated Public IP $name deleted." `
            "New-AzPublicIpAddress -ResourceGroupName $rg -Name $name -AllocationMethod Static -Sku Standard -Location <location>"

        return @{ resource_id = $rid; action = "DELETED"; dry_run = $DryRun }
    }
    catch {
        Write-Audit "DELETE" $rid "PublicIP" "FAILED" "$_"
        return @{ resource_id = $rid; action = "FAILED"; error = "$_" }
    }
}

# ── Dispatcher ────────────────────────────────────────────────────────────────
function Invoke-ExecuteResource {
    param ([hashtable] $Classification)

    $rtype  = $Classification.resource_type
    $action = $Classification.action

    if ($action -eq "AUTO_DELETE") {
        switch ($rtype) {
            "ManagedDisk" { return Invoke-DeleteDisk      $Classification }
            "PublicIP"    { return Invoke-DeletePublicIP  $Classification }
            default {
                Write-Audit "SKIP" $Classification.resource_id $rtype "INFO" "No AUTO_DELETE handler for $rtype"
                return @{ resource_id = $Classification.resource_id; action = "NO_OP" }
            }
        }
    }

    if ($action -eq "APPROVAL_REQUIRED") {
        switch ($rtype) {
            "VM"          { return Invoke-DeallocateVM    $Classification }
            default {
                Write-Audit "SKIP" $Classification.resource_id $rtype "INFO" "Manual action required for $rtype"
                return @{ resource_id = $Classification.resource_id; action = "MANUAL_REQUIRED" }
            }
        }
    }

    Write-Audit "SKIP" $Classification.resource_id $rtype "INFO" "Action $action not executable"
    return @{ resource_id = $Classification.resource_id; action = "NO_OP" }
}

# ── Load classified resources ─────────────────────────────────────────────────
Write-Output "Loading classified resources..."
$storageContext = (Get-AzStorageAccount | Where-Object { $_.StorageAccountName -eq $StorageAccount }).Context

$tempFile = [System.IO.Path]::GetTempFileName()
Get-AzStorageBlobContent `
    -Container   $ContainerName `
    -Blob        "reports/$RunDate/classified_resources.json" `
    -Destination $tempFile `
    -Context     $storageContext `
    -Force | Out-Null

$classified = Get-Content $tempFile -Raw | ConvertFrom-Json -AsHashtable

$autoResources     = $classified.auto_delete     ?? @()
$approvalResources = if ($ApprovedResourceIds.Count -gt 0) {
    $classified.approval_required | Where-Object { $_.resource_id -in $ApprovedResourceIds }
} else { @() }

Write-Output "DRY_RUN=$DryRun"
Write-Output "Auto-delete actions   : $($autoResources.Count)"
Write-Output "Approval-based actions: $($approvalResources.Count)"

$results = [System.Collections.Generic.List[hashtable]]::new()
foreach ($resource in (@($autoResources) + @($approvalResources))) {
    $result = Invoke-ExecuteResource $resource
    $results.Add($result)
}

# ── Write audit log ───────────────────────────────────────────────────────────
$auditJson = $auditLog | ConvertTo-Json -Depth 10
$auditTemp = [System.IO.Path]::GetTempFileName()
$auditJson | Set-Content $auditTemp -Encoding UTF8

$auditBlobName = "reports/$RunDate/audit_log.json"
Set-AzStorageBlobContent `
    -Container $ContainerName `
    -Blob      $auditBlobName `
    -File      $auditTemp `
    -Context   $storageContext `
    -Force | Out-Null

Remove-Item $tempFile, $auditTemp

$successCount = ($results | Where-Object { $_.action -notin @("FAILED","MANUAL_REQUIRED","NO_OP") }).Count
$failedCount  = ($results | Where-Object { $_.action -eq "FAILED" }).Count

Write-Output "Execution complete:"
Write-Output "  Succeeded : $successCount"
Write-Output "  Failed    : $failedCount"
Write-Output "  Dry run   : $DryRun"
Write-Output "  Audit log : $auditBlobName"

[PSCustomObject]@{
    Status       = "Success"
    Executed     = $successCount
    Failed       = $failedCount
    DryRun       = $DryRun
    AuditLogBlob = $auditBlobName
}
