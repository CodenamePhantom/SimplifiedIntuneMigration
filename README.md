# Simplified Intune Migration

Simplified intune migration script bundle that aims to move target devices from a source tenant to a target tenant.
Removing all records of the device from the source and creating it on the target (Intune and Autopilot records).

## Bundle contents

- `StartMigrate.ps1`: Pre-migration preparation. Cleans up the source tenant, and leaves intune through `dsregcmd /leave`
- `PostMigrate.ps1`: Post-reboot join check. It register the device Autopilot and Intune records at the target
tenant, and confirms the existence of these records. It also transfer ownership to the current target user
on intune, and cleans up the pre-migration safety guards from the device
- `MigrateProfile.ps1`: Logon-triggered profile content migration. It copies all the specified folders from the
old profile to the new one.
- `Utils.psm1`: Function collection to be used across the scripts.
- `Config.json`: Constants source of truth. Source and target tenants credentials and critical device paths are
stored here.

## Provisioning package

The utilization of this migration bundle requires a Provisioning Package created with Windows Configuration Designer
to work properly. The package should contain a bulk enrollment token that points to your target tenant for the
enrollment to succeed.

For obvious reasons, the package is not shipped with this bundle and each user is required to create their own.

## Intune Win32 app deployment

The bundled scripts works seamlessly with Intune app deployment as a Win32 packaged application. The .intunewin file
can be created using the IntunePrepTool provided by microsoft, using StartMigrate.ps1 as the setup file. On Intune,
the app installation line must be define as:

```powershell
%windir%\sysnative\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\StartMigrate.ps1
```

This ensures that the script is called using the x64 version of powershell, avoiding missing Cmdlet errors that are
caused by using the x86 version.

### **Remember to add the provisioning package to the bundle folder before building the Win32 application**

## Execution Order & State

1. **Pre-migration (`StartMigrate.ps1`)**: Writes `OldUserName`, `HardwareHash`, and `BreakGlassUser` to 
`RegPath`, sets `AllowAddProvisioningPackage = 1`, copies package files to `LocalPath`, deletes source Intune/Autopilot 
records, runs `dsregcmd /leave`, installs `TargetTenantMigration.ppkg`, registers `EntraTenantPostMigrate` 
(`AtStartup`) and `EntraTenantProfileMigrate` (`AtLogOn`), creates `success.flag` in `LocalPath`, and reboots after 
15 seconds.
2. **Post-reboot (`PostMigrate.ps1`)**: Waits 45 seconds, checks `dsregcmd /status` for `AzureAdJoined : YES`, 
calls `Register-TargetAutopilot`, polls Intune via `Wait-TargetIntuneDevice`, assigns the primary user (`name.surname@<TargetDomain>`), 
backs up C: BitLocker recovery key to Entra ID, removes `EntraTenantPostMigrate`, and removes `MigrationAdmin` only 
when both Entra join and Intune enrollment succeed.
3. **First logon (`MigrateProfile.ps1`)**: Waits 10 seconds, reads `OldUserName` from `RegPath`, runs `Copy-UserProfileFolders`, 
and removes `EntraTenantProfileMigrate` once folders are copied.

## Logs

All scripts write timestamped entries to `<LogPath>`:
- `<LogFiles.Start>.log` (`customMigrate.log`)
- `<LogFiles.Post>.log` (`customPostMigrate.log`)
- `<LogFiles.Profile>.log` (`customProfileMigrate.log`)
Default log paths and file names can be changed at Config.json

## Disclaimer

This is not the kind of stuff I am used to share here. But i had to do this at work and thought it could be useful
for someone else. Seeing that the current scenario for Intune tenant-to-tenant migration is pure shit.