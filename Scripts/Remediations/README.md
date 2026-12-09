# Deploy Quick Assist removal with Microsoft Graph

The deployment uses the original detection and remediation scripts. It creates or updates a custom Intune Remediations package, configures it to run as SYSTEM in 64-bit PowerShell, and assigns it to the Windows device groups in the customer configuration. The sample checks every hour.

## Configure a customer

1. Install PowerShell 7 and the Graph authentication module.

   ```powershell
   Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
   ```

2. Copy `customer.example.json` to a file for the customer, such as `customer-a.json`. Set `tenantId` to the customer's Entra tenant ID. Set `deviceGroupIds` to the object IDs of the existing Entra groups that contain the target Windows devices. For the first run, use a pilot group.
3. Set the package's display name and publisher. Keep the display name stable after deployment because the script uses it to identify the package in each tenant. Keep both endpoint scripts beside the deployment script.

## Preview and apply

The customer needs an active Intune subscription and must grant admin consent for the delegated Microsoft Graph permission `DeviceManagementScripts.ReadWrite.All`. The signed-in user needs Intune access to create, update, and assign the package in that tenant.

```powershell
$config = Get-Content ./customer-a.json -Raw | ConvertFrom-Json
Connect-MgGraph -TenantId $config.tenantId -ContextScope Process -Scopes 'DeviceManagementScripts.ReadWrite.All'

./Deploy-QuickAssist.ps1 -ConfigPath ./customer-a.json -WhatIf
./Deploy-QuickAssist.ps1 -ConfigPath ./customer-a.json
```

Check **Devices > Manage devices > Scripts and remediations** in Intune for the package and its device results. The script verifies the saved package and schedule through Graph. Intune reports endpoint execution separately. Graph can return `runRemediationScript: false` even when the uploaded remediation script runs, so verification checks the uploaded script bytes, assignment, and schedule. [Endpoint test evidence](https://github.com/fadwen/IntuneScriptLab/blob/main/Validation/Findings.md)

## Use in a pipeline

Commit the three scripts and one JSON configuration per customer. In each job, connect to the tenant in the configuration using an Entra app with the **application** permission `DeviceManagementScripts.ReadWrite.All` and admin consent in that customer tenant. For example, on a runner with the app's certificate available by thumbprint, connect as follows and call the deployment script shown above.

```powershell
Connect-MgGraph -TenantId $config.tenantId -ClientId $env:INTUNE_APP_ID `
    -CertificateThumbprint $env:INTUNE_CERT_THUMBPRINT -ContextScope Process
```

An existing customer-owned app or an approved multitenant app can supply this identity. Keep private keys in the runner's credential store. Run one apply at a time per tenant and package to avoid concurrent changes.

## Reconcile existing deployments

- A second run with matching settings, scripts, groups, and intervals makes no changes.
- The JSON file defines the full group assignment list. When an existing package includes a target outside that list, an exclusion, or an assignment filter, the script stops before writing. Use `-ReplaceAssignments` after reviewing the difference to apply the full list from the file. Run with `-WhatIf -ReplaceAssignments` first to preview the operation.
- If package creation succeeds and assignment fails, correct the error and rerun with the same name. The script reuses the package it already created.
- The deployment uses the Microsoft Graph Intune `/beta` endpoint. Test API compatibility and device results with a pilot before rolling out broadly.

See the [Remediations deployment guide](https://learn.microsoft.com/en-us/intune/device-management/tools/deploy-remediations), [Graph package API](https://learn.microsoft.com/en-us/graph/api/intune-devices-devicehealthscript-create?view=graph-rest-beta), [Graph assignment API](https://learn.microsoft.com/en-us/graph/api/intune-devices-devicehealthscript-assign?view=graph-rest-beta), and [Graph PowerShell authentication guide](https://learn.microsoft.com/en-us/powershell/microsoftgraph/authentication-commands).
