# Deploy Quick Assist removal with Microsoft Graph

The deployment creates or updates the **Remove Quick Assist** Intune Remediations package. It uses the included detection and remediation scripts and runs them hourly as SYSTEM in 64-bit PowerShell.

## Deploy interactively

Install PowerShell 7 and the Graph authentication module. Keep both endpoint scripts beside the deployment script.

```powershell
Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
./Deploy-QuickAssist.ps1
```

Enter the customer tenant ID, choose **User** or **Device**, and enter the rest of the group name. The script supplies `EID-User-` or `EID-Device-` automatically. For example, entering `QuickAssist-Pilot` for a Device deployment creates `EID-Device-QuickAssist-Pilot`.

Sign in to the customer tenant. The script creates an assigned-membership security group, adds the hourly Intune assignment, and prints the group and package IDs. The group starts empty. Add the intended users or Windows devices to begin rollout. The remediation runs as SYSTEM for either target type.

Run with `-WhatIf` to sign in and preview the deployment without writing to Entra or Intune. The signed-in user needs permission to create Entra security groups and manage Intune Remediations. The Graph PowerShell app needs admin consent in the customer tenant for delegated `Group.ReadWrite.All` and `DeviceManagementScripts.ReadWrite.All`. [Microsoft Graph group creation](https://learn.microsoft.com/en-us/graph/api/group-post-groups?view=graph-rest-1.0)

Repeat a deployment with the same group name to reuse the group created by the script. If another group already has that name, use a different name or explicitly target the existing group by object ID with the JSON workflow. Interactive runs retain the package's assignments to other groups.

## Deploy from a JSON configuration

Copy `customer.example.json` to a file for the customer, such as `customer-a.json`. Set the tenant ID, existing device group object IDs, and schedule. Keep the package display name stable because the script uses it to identify the package in each tenant.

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
