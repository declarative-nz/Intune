# Intune detection. Run as SYSTEM in 64-bit Windows PowerShell.
$ErrorActionPreference = 'Stop'

$appName = 'MicrosoftCorporationII.QuickAssist'
$capabilityName = 'App.Support.QuickAssist~~~~0.0.1.0'
$activeCapabilityStates = 'Installed', 'InstallPending', 'UninstallPending'

try {
    $found = @()

    if (Get-AppxPackage -AllUsers -Name $appName -PackageTypeFilter Bundle,Main) {
        $found += 'Store app'
    }
    if (Get-AppxProvisionedPackage -Online | Where-Object { $_.DisplayName -eq $appName }) {
        $found += 'Provisioned Store app'
    }
    if (Get-WindowsCapability -Online | Where-Object {
        $_.Name -eq $capabilityName -and $_.State -in $activeCapabilityStates
    }) {
        $found += 'Legacy Windows capability'
    }

    if ($found.Count -gt 0) {
        Write-Output ('Quick Assist detected: {0}.' -f ($found -join ', '))
        exit 1
    }

    Write-Output 'Quick Assist is absent.'
    exit 0
}
catch {
    # An incomplete inventory must not be reported as clean.
    Write-Output ('Quick Assist inventory failed: {0}' -f $_.Exception.Message)
    exit 1
}
