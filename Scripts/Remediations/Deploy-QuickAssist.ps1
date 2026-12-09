#Requires -Version 7.0
#Requires -Modules Microsoft.Graph.Authentication

[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Interactive')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Config')]
    [string]$ConfigPath,

    [Parameter(ParameterSetName = 'Config')]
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
    if ($interactive) {
        $Current = @($Current | Where-Object { $_.target.groupId -in $groupIds })
    }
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

$interactive = $PSCmdlet.ParameterSetName -eq 'Interactive'
$groupIds = @()
$createGroup = $false

if ($interactive) {
    $config = @{
        tenantId = (Read-Host 'Customer tenant ID').Trim()
        displayName = 'Remove Quick Assist'
        publisher = 'Declarative Ltd.'
        intervalHours = 1
    }
    $groupPrefix = switch ((Read-Host 'Deployment type (User or Device)').Trim()) {
        'User' { 'EID-User-' }
        'Device' { 'EID-Device-' }
        default { throw 'Enter User or Device as the deployment type.' }
    }
    $groupSuffix = (Read-Host "Group name after $groupPrefix").Trim()
    $groupName = "$groupPrefix$groupSuffix"
    if (-not $groupSuffix -or $groupName.Length -gt 256) {
        throw 'Enter a group name suffix. The full group name must be 256 characters or fewer.'
    }
}
else {
    $config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json -AsHashtable
}
$tenantId = [guid]::Parse($config.tenantId)
if ($tenantId -eq [guid]::Empty) { throw 'Set tenantId to the customer tenant ID.' }
if ([string]::IsNullOrWhiteSpace($config.displayName) -or [string]::IsNullOrWhiteSpace($config.publisher)) {
    throw 'Set displayName and publisher in the configuration.'
}

$interval = $config.intervalHours
if (($interval -isnot [int] -and $interval -isnot [long]) -or $interval -lt 1 -or $interval -gt 23) {
    throw 'Set intervalHours to an integer between 1 and 23.'
}

if ($interactive) {
    $scopes = 'DeviceManagementScripts.ReadWrite.All', 'Group.ReadWrite.All'
    Connect-MgGraph -TenantId $tenantId.ToString() -Scopes $scopes -ContextScope Process -NoWelcome
}
else {
    $groupIds = @(foreach ($entry in $config.deviceGroupIds) {
        $groupId = [guid]::Parse($entry)
        if ($groupId -eq [guid]::Empty) { throw 'Replace the sample device group ID with a real group ID.' }
        $groupId.ToString()
    })
    if ($groupIds.Count -eq 0 -or @($groupIds | Sort-Object -Unique).Count -ne $groupIds.Count) {
        throw 'Supply one or more unique Entra device group object IDs.'
    }
}

$context = Get-MgContext
if (-not $context -or $context.TenantId -ne $tenantId.ToString()) {
    throw "Connect-MgGraph to tenant $tenantId before running this script."
}
$environment = Get-MgEnvironment -Name $context.Environment
$graphEndpoint = $environment.GraphEndpoint.TrimEnd('/')
$collection = "$graphEndpoint/beta/deviceManagement/deviceHealthScripts"

if ($interactive) {
    $groupCollection = "$graphEndpoint/v1.0/groups"
    $groupDescription = 'Quick Assist remediation group created by Deploy-QuickAssist.ps1.'
    $previousGroupDescription = 'Quick Assist remediation device group created by Deploy-QuickAssist.ps1.'
    $filter = [Uri]::EscapeDataString("displayName eq '$($groupName.Replace("'", "''"))'")
    $groups = @(Get-GraphCollection "${groupCollection}?`$filter=$filter")
    if ($groups.Count -gt 1) {
        throw "More than one Entra group is named '$groupName'. Choose a unique name."
    }

    $createGroup = $groups.Count -eq 0
    if (-not $createGroup) {
        $group = $groups[0]
        if ($group.description -cnotin ($groupDescription, $previousGroupDescription) -or
            -not $group.securityEnabled -or
            $group.mailEnabled -or $group.groupTypes.Count -gt 0) {
            throw "An unrelated group named '$groupName' already exists. Choose a different name, or target it deliberately by object ID with -ConfigPath."
        }
        $groupIds = @($group.id)
    }
}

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
$packages = @(Get-GraphCollection $collection | Where-Object { $_.displayName -eq $config.displayName })
if ($packages.Count -gt 1) {
    throw "More than one remediation is named '$($config.displayName)'. Resolve the duplicate names in Intune."
}

$change = 'Create package'
$changedSettings = @()
$updateAssignments = $true
$retainedAssignments = @()
if ($packages.Count -eq 1) {
    $packageUri = "$collection/$($packages[0].id)"
    $current = Invoke-MgGraphRequest -Method GET -Uri $packageUri -OutputType Hashtable
    if ($current.isGlobalScript -or ($current.deviceHealthScriptType -and $current.deviceHealthScriptType -ne 'deviceHealthScript')) {
        throw "The existing package '$($config.displayName)' is not a custom remediation."
    }

    $changedSettings = @(Get-ChangedSettings $current)
    $assignments = @(Get-GraphCollection "$packageUri/assignments")
    $updateAssignments = $createGroup -or -not (Test-Assignments $assignments)
    if ($interactive) {
        $conflicting = @($assignments | Where-Object {
            $_.target.groupId -in $groupIds -and -not (Test-UnfilteredGroupTarget $_.target)
        })
        if ($conflicting.Count -gt 0) {
            throw "The package already has an exclusion or filter for '$groupName'. Review the existing target before applying."
        }
        $retainedAssignments = @($assignments | Where-Object { $_.target.groupId -notin $groupIds })
    }
    elseif ($updateAssignments -and -not $ReplaceAssignments -and
        @($assignments | Where-Object { -not (Test-UnfilteredGroupTarget $_.target) }).Count -gt 0) {
        throw 'The package has targets outside the configuration or uses assignment filters. Review them in Intune. Use -ReplaceAssignments to set the full assignment list from the configuration.'
    }
    $change = 'Update package'
}

if ($packages.Count -eq 1 -and $changedSettings.Count -eq 0 -and -not $updateAssignments) {
    [pscustomobject]@{
        TenantId = $tenantId
        PackageId = $current.id
        DeviceGroupIds = $groupIds -join ', '
        Result = 'Already configured'
    }
    return
}

$actions = @()
if ($createGroup) { $actions += "Create Entra security group '$groupName'" }
if ($packages.Count -eq 0 -or $changedSettings.Count -gt 0) { $actions += $change }
if ($updateAssignments) {
    $targetName = if ($interactive) { "'$groupName'" } else { $groupIds -join ', ' }
    $actions += "Set $interval-hour schedule for $targetName"
}
if (-not $PSCmdlet.ShouldProcess("$($config.displayName) in tenant $tenantId", ($actions -join ' and '))) {
    return
}

if ($createGroup) {
    $groupPayload = @{
        displayName = $groupName
        description = $groupDescription
        groupTypes = @()
        mailEnabled = $false
        mailNickname = "quickassist-$([guid]::NewGuid().ToString('N'))"
        securityEnabled = $true
    }
    $group = Invoke-MgGraphRequest -Method POST -Uri $groupCollection -ContentType 'application/json' `
        -Body ($groupPayload | ConvertTo-Json -Depth 6 -Compress) -OutputType Hashtable
    if (-not $group.id) { throw 'Graph returned no group ID. Check Entra before retrying.' }
    $groupIds = @($group.id)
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
    $body = @{ deviceHealthScriptAssignments = $retainedAssignments + $desiredAssignments }
    Invoke-MgGraphRequest -Method POST -Uri "$packageUri/assign" -ContentType 'application/json' `
        -Body ($body | ConvertTo-Json -Depth 6 -Compress) | Out-Null
}

# Read back the saved configuration. Intune can take a moment to return an updated assignment.
for ($attempt = 1; $attempt -le 4; $attempt++) {
    $current = Invoke-MgGraphRequest -Method GET -Uri $packageUri -OutputType Hashtable
    $assignments = @(Get-GraphCollection "$packageUri/assignments")
    if (@(Get-ChangedSettings $current).Count -eq 0 -and (Test-Assignments $assignments)) {
        [pscustomobject]@{
            TenantId = $tenantId
            PackageId = $current.id
            DeviceGroupIds = $groupIds -join ', '
            Result = 'Applied and verified'
        }
        return
    }
    if ($attempt -lt 4) { Start-Sleep -Seconds 2 }
}

throw "Intune has not returned the intended configuration for $packageUri. Inspect the package and rerun to reconcile."
