# Intune remediation. Run as SYSTEM in 64-bit Windows PowerShell.
$ErrorActionPreference = 'Stop'

$appName = 'MicrosoftCorporationII.QuickAssist'
$capabilityName = 'App.Support.QuickAssist~~~~0.0.1.0'
$activeCapabilityStates = 'Installed', 'InstallPending', 'UninstallPending'
$problems = [System.Collections.Generic.List[string]]::new()
$restartNeeded = $false

# Remove provisioning first so Windows does not register the app for new users.
try {
    $provisioned = Get-AppxProvisionedPackage -Online |
        Where-Object { $_.DisplayName -eq $appName }
    foreach ($package in $provisioned) {
        try {
            Remove-AppxProvisionedPackage -Online -PackageName $package.PackageName | Out-Null
        }
        catch {
            $problems.Add(('Deprovisioning failed: {0}' -f $_.Exception.Message))
        }
    }
}
catch {
    $problems.Add(('Provisioning inventory failed: {0}' -f $_.Exception.Message))
}

# Remove parent bundles first, then query again for remaining standalone packages.
foreach ($packageType in 'Bundle', 'Main') {
    try {
        $packages = Get-AppxPackage -AllUsers -Name $appName -PackageTypeFilter $packageType
        foreach ($package in $packages) {
            try {
                Remove-AppxPackage -AllUsers -Package $package.PackageFullName -Confirm:$false
            }
            catch {
                $problems.Add(('Store app {0} removal failed: {1}' -f $packageType, $_.Exception.Message))
            }
        }
    }
    catch {
        $problems.Add(('Store app {0} inventory failed: {1}' -f $packageType, $_.Exception.Message))
    }
}

try {
    $legacy = Get-WindowsCapability -Online | Where-Object {
        $_.Name -eq $capabilityName -and $_.State -eq 'Installed'
    }
    if ($legacy) {
        $result = Remove-WindowsCapability -Online -Name $capabilityName
        $restartNeeded = $result.RestartNeeded
    }
}
catch {
    $problems.Add(('Legacy capability removal failed: {0}' -f $_.Exception.Message))
}

try {
    $remaining = @()

    if (Get-AppxPackage -AllUsers -Name $appName -PackageTypeFilter Bundle,Main) {
        $remaining += 'Store app'
    }
    if (Get-AppxProvisionedPackage -Online | Where-Object { $_.DisplayName -eq $appName }) {
        $remaining += 'Provisioned Store app'
    }
    if (Get-WindowsCapability -Online | Where-Object {
        $_.Name -eq $capabilityName -and $_.State -in $activeCapabilityStates
    }) {
        $remaining += 'Legacy Windows capability'
    }

    if ($restartNeeded) {
        Write-Output 'Windows reports a restart is required to finish removing Quick Assist.'
    }

    if ($remaining.Count -eq 0 -and -not $restartNeeded) {
        Write-Output 'Verified Quick Assist is absent.'
        exit 0
    }

    if ($remaining.Count -gt 0) {
        Write-Output ('Quick Assist still detected: {0}.' -f ($remaining -join ', '))
    }
}
catch {
    Write-Output ('Quick Assist removal could not be verified: {0}' -f $_.Exception.Message)
}

$problems | Select-Object -First 3 | ForEach-Object {
    Write-Output $_.Substring(0, [Math]::Min($_.Length, 400))
}
exit 1
