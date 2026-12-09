#Requires -Version 7.0
#Requires -Modules Microsoft.Graph.Authentication

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$ConfigPath,

    [switch]$ReplaceAssignments
)

$ErrorActionPreference = 'Stop'

function Get-GraphCollection {
    param([string]$Uri)

    do {
        $page = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType Hashtable
        $page.value
        $Uri = $page.'@odata.nextLink'
    } while ($Uri)
}

function Get-ChangedSettings {
    param([System.Collections.IDictionary]$Current)

    foreach ($key in $settings.Keys) {
        # Compare Base64 values case-sensitively to preserve the exact script bytes.
        if (-not $Current.Contains($key) -or $Current[$key] -cne $settings[$key]) {
            $key
        }
    }
}

function Test-UnfilteredGroupTarget {
    param($Target)

    return (
        $Target.'@odata.type' -eq '#microsoft.graph.groupAssignmentTarget' -and
        $Target.groupId -in $groupIds -and
        (-not $Target.deviceAndAppManagementAssignmentFilterType -or
            $Target.deviceAndAppManagementAssignmentFilterType -eq 'none')
    )
}

function Test-Assignments {
    param([array]$Current)

    # Intune can return runRemediationScript=false even when the package runs
    # remediation. Get-ChangedSettings verifies the remediation script bytes.
    if ($Current.Count -ne $groupIds.Count) { return $false }
    foreach ($groupId in $groupIds) {
        $matching = @($Current | Where-Object {
            $_.target.groupId -eq $groupId -and (Test-UnfilteredGroupTarget $_.target) -and
            $_.runSchedule.'@odata.type' -eq $scheduleType -and
            $_.runSchedule.interval -eq $interval
        })
        if ($matching.Count -ne 1) { return $false }
    }
    return $true
}

$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json -AsHashtable
$tenantId = [guid]::Parse($config.tenantId)
if ($tenantId -eq [guid]::Empty) { throw 'Set tenantId to the customer tenant ID.' }
if ([string]::IsNullOrWhiteSpace($config.displayName) -or [string]::IsNullOrWhiteSpace($config.publisher)) {
    throw 'Set displayName and publisher in the configuration.'
}

$interval = $config.intervalHours
if (($interval -isnot [int] -and $interval -isnot [long]) -or $interval -lt 1 -or $interval -gt 23) {
    throw 'Set intervalHours to an integer between 1 and 23.'
}

$groupIds = @(foreach ($entry in $config.deviceGroupIds) {
    $groupId = [guid]::Parse($entry)
    if ($groupId -eq [guid]::Empty) { throw 'Replace the sample device group ID with a real group ID.' }
    $groupId.ToString()
})
if ($groupIds.Count -eq 0 -or @($groupIds | Sort-Object -Unique).Count -ne $groupIds.Count) {
    throw 'Supply one or more unique Entra device group object IDs.'
}

$context = Get-MgContext
if (-not $context -or $context.TenantId -ne $tenantId.ToString()) {
    throw "Connect-MgGraph to tenant $tenantId before running this script."
}
$environment = Get-MgEnvironment -Name $context.Environment
$collection = "$($environment.GraphEndpoint.TrimEnd('/'))/beta/deviceManagement/deviceHealthScripts"

$settings = @{
    displayName = $config.displayName
    description = 'Removes Quick Assist and removes it again if it returns.'
    publisher = $config.publisher
    runAsAccount = 'system'
    enforceSignatureCheck = $false
    runAs32Bit = $false
    detectionScriptContent = [Convert]::ToBase64String([IO.File]::ReadAllBytes(
        (Join-Path $PSScriptRoot 'Detect-QuickAssist.ps1')))
    remediationScriptContent = [Convert]::ToBase64String([IO.File]::ReadAllBytes(
        (Join-Path $PSScriptRoot 'Remediate-QuickAssist.ps1')))
}
$scheduleType = '#microsoft.graph.deviceHealthScriptHourlySchedule'
$desiredAssignments = @(foreach ($groupId in $groupIds) {
    @{
        '@odata.type' = '#microsoft.graph.deviceHealthScriptAssignment'
        target = @{
            '@odata.type' = '#microsoft.graph.groupAssignmentTarget'
            groupId = $groupId
        }
        runRemediationScript = $true
        runSchedule = @{
            '@odata.type' = $scheduleType
            interval = $interval
        }
    }
})

$packages = @(Get-GraphCollection $collection | Where-Object { $_.displayName -eq $config.displayName })
if ($packages.Count -gt 1) {
    throw "More than one remediation is named '$($config.displayName)'. Resolve the duplicate names in Intune."
}

$change = 'Create package'
$changedSettings = @()
$updateAssignments = $true
if ($packages.Count -eq 1) {
    $packageUri = "$collection/$($packages[0].id)"
    $current = Invoke-MgGraphRequest -Method GET -Uri $packageUri -OutputType Hashtable
    if ($current.isGlobalScript -or ($current.deviceHealthScriptType -and $current.deviceHealthScriptType -ne 'deviceHealthScript')) {
        throw "The existing package '$($config.displayName)' is not a custom remediation."
    }

    $changedSettings = @(Get-ChangedSettings $current)
    $assignments = @(Get-GraphCollection "$packageUri/assignments")
    $updateAssignments = -not (Test-Assignments $assignments)
    if ($updateAssignments -and -not $ReplaceAssignments -and
        @($assignments | Where-Object { -not (Test-UnfilteredGroupTarget $_.target) }).Count -gt 0) {
        throw 'The package has targets outside the configuration or uses assignment filters. Review them in Intune. Use -ReplaceAssignments to set the full assignment list from the configuration.'
    }
    $change = 'Update package'
}

if ($packages.Count -eq 1 -and $changedSettings.Count -eq 0 -and -not $updateAssignments) {
    [pscustomobject]@{ TenantId = $tenantId; PackageId = $current.id; Result = 'Already configured' }
    return
}

$actions = @()
if ($packages.Count -eq 0 -or $changedSettings.Count -gt 0) { $actions += $change }
if ($updateAssignments) {
    $actions += "Set $interval-hour schedule for device groups $($groupIds -join ', ')"
}
if (-not $PSCmdlet.ShouldProcess("$($config.displayName) in tenant $tenantId", ($actions -join ' and '))) {
    return
}

if ($packages.Count -eq 0) {
    $payload = $settings.Clone()
    $payload['@odata.type'] = '#microsoft.graph.deviceHealthScript'
    $payload['deviceHealthScriptType'] = 'deviceHealthScript'
    $created = Invoke-MgGraphRequest -Method POST -Uri $collection -ContentType 'application/json' `
        -Body ($payload | ConvertTo-Json -Depth 6 -Compress) -OutputType Hashtable
    if (-not $created.id) { throw 'Graph returned no package ID. Check Intune before retrying.' }
    $packageUri = "$collection/$($created.id)"
}
elseif ($changedSettings.Count -gt 0) {
    $patch = @{}
    foreach ($key in $changedSettings) { $patch[$key] = $settings[$key] }
    Invoke-MgGraphRequest -Method PATCH -Uri $packageUri -ContentType 'application/json' `
        -Body ($patch | ConvertTo-Json -Depth 6 -Compress) | Out-Null
}

if ($updateAssignments) {
    $body = @{ deviceHealthScriptAssignments = $desiredAssignments }
    Invoke-MgGraphRequest -Method POST -Uri "$packageUri/assign" -ContentType 'application/json' `
        -Body ($body | ConvertTo-Json -Depth 6 -Compress) | Out-Null
}

# Read back the saved configuration. Intune can take a moment to return an updated assignment.
for ($attempt = 1; $attempt -le 4; $attempt++) {
    $current = Invoke-MgGraphRequest -Method GET -Uri $packageUri -OutputType Hashtable
    $assignments = @(Get-GraphCollection "$packageUri/assignments")
    if (@(Get-ChangedSettings $current).Count -eq 0 -and (Test-Assignments $assignments)) {
        [pscustomobject]@{ TenantId = $tenantId; PackageId = $current.id; Result = 'Applied and verified' }
        return
    }
    if ($attempt -lt 4) { Start-Sleep -Seconds 2 }
}

throw "Intune has not returned the intended configuration for $packageUri. Inspect the package and rerun to reconcile."
