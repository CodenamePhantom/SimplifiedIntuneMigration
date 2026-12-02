<#
.SYNOPSIS
    Prepares a device for Intune tenant-to-tenant migration
.DESCRIPTION
    Reads all the migration settings defined at config.json file present in the script root as constant
    definitions of targets, persists sane variables from the target device for usage on post migration,
    and profile content migration, creates a temporary admin user in case re-enrollment fails after
    leaving the source tenant, remove all the device records from the source tenant, leaves the current
    tenant register on the device, installs the target tenant provisioning package, register the post
    start tasks on the system and reboots the device
.PARAMETER PpkgPath
    Path to the target tenant provisioning package. Defaults to "$PSScriptRoot\TargetTenantMigration.ppkg"
.EXAMPLE
    .\StartMigrate.ps1
    Runs the pre-migration using the default provisioning package path
.EXAMPLE
    .\StartMigrate.ps1 -PpkgPath "C:\Temp\MyProvisioningPackage.ppkg"
    Runs the pre-migration with a custom provisioning package path
.EXAMPLE
    %windir%\sysnative\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\StartMigrate.ps1
    Runs the pre-migration forcing the usage of the x64 version of Powershell. This command is the
    recommended evocation of the script for Intune Win32 app deployment
.NOTES
    Must run elevated (RunAsAdministrator) before dsregcmd /leave removes the tenant context. The
    temporary local account uses $config.MigrationUser and $config.MigrationPassword from config.json
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    [string]$PpkgPath = "$PSScriptRoot\TargetTenantMigration.ppkg"
)

# Environment configuration
Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot\Utils.psm1" -Force
$ErrorActionPreference = "Stop"

# Loads configs from the configuration file and define log path
$config = Read-ConfigFile
$LogFile = Join-Path $config.LogPath "$($config.LogFiles.Start).log"

# Creates the necessary directories and reg keys.
New-Item -ItemType Directory -Path $config.LocalPath, $config.LogPath -Force | Out-Null
New-Item -Path $config.RegPath -Force | Out-Null

try {
    Write-Log -Level INFO -Path $LogFile -Message "Starting pre-migration on $([System.Environment]::MachineName)"

    $serial = (Get-CimInstance -ClassName Win32_BIOS).SerialNumber.Trim()

    # Save sane variables for PostMigration/MigrateProfile tasks at registry.
    Write-Log -Level INFO -Path $LogFile -Message "Saving sane variables on registry"
    $currentUser = (Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName
    if ([string]::IsNullOrWhiteSpace($currentUser)) {
        $latestProfile = Get-CimInstance -ClassName Win32_UserProfile -ErrorAction SilentlyContinue |
            Where-Object { -not $_.Special -and $_.LocalPath -like "C:\Users\*" } |
            Sort-Object LastUseTime -Descending |
            Select-Object -First 1
        if ($latestProfile) {
            $currentUser = Split-Path $latestProfile.LocalPath -Leaf
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($currentUser)) {
        New-ItemProperty -Path $config.RegPath -Name "OldUserName" -Value $currentUser -PropertyType String -Force | Out-Null
        Write-Log -Level OK -Path $LogFile -Message "Saved OldUserName '$currentUser' to $($config.RegPath)"
    }
    else {
        Write-Log -Level WARN -Path $LogFile -Message "Could not determine active user prior to migration"
    }
    $hwHash = Get-HardwareHash
    if (-not [string]::IsNullOrWhiteSpace($hwHash)) {
        New-ItemProperty -Path $config.RegPath -Name "HardwareHash" -Value $hwHash -PropertyType String -Force | Out-Null
        Write-Log -Level OK -Path $LogFile -Message "Captured and saved Autopilot HardwareHash prior to tenant leave"
    }
    else {
        Write-Log -Level WARN -Path $LogFile -Message "Autopilot HardwareHash not available in WMI prior to migration"
    }

    # Validate if Registry already has the Provisioning key. If not, deploy it and set the allowance to 1
    Write-Log -Level INFO -Path $LogFile -Message "Editing Provisioning registry key to allow the installation of provisioning packages..."
    if (-not (Test-Path -Path "HKLM:\SOFTWARE\Microsoft\Provisioning")) {
        Write-Log -Level WARN -Path $LogFile -Message "Necessary registry path for Provisioning Packages not found on user device. Deployment was necessary"
        New-Item -Path "HKLM:\SOFTWARE\Microsoft\Provisioning" -Force | Out-Null
    }
    New-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Provisioning" -Name "AllowAddProvisioningPackage" -Value 1 -PropertyType DWord -Force | Out-Null
    Write-Log -Level OK -Path $LogFile -Message "Provisioning Package registry key edited successfully"

    # Copy migration files to local device
    Write-Log -Level INFO -Path $LogFile -Message "Copying migration files locally on target device..."
    Copy-Item -Path "$PSScriptRoot\*" -Destination $config.LocalPath -Recurse -Force
    Write-Log -Level OK -Path $LogFile -Message "Copied migration files to $($config.LocalPath)"

    # Generate BreakGlass admin account on the device
    $securePass = ConvertTo-SecureString -String $config.MigrationPassword -AsPlainText -Force
    New-BreakGlassAdmin -Username $config.MigrationUser -Password $securePass
    New-ItemProperty -Path $config.RegPath -Name "BreakGlassUser" -Value $config.MigrationUser -PropertyType String -Force | Out-Null
    Write-Log -Level OK -Path $LogFile -Message "Configured break-glass local admin '$($config.MigrationUser)' (Password: $($config.MigrationPassword))"

    # Get authentication bearer token from Graph API and remove the device from source tenant
    Write-Log -Level INFO -Path $LogFile -Message "Authenticating to source tenant $($config.SourceTenant.TenantName) and removing device from intune/autopilot"
    $srcToken = Get-GraphToken -TenantName $config.SourceTenant.TenantName -ClientId $config.SourceTenant.ClientId -ClientSecret $config.SourceTenant.ClientSecret
    Remove-SourceDeviceRecords -Token $srcToken -SerialNumber $serial
    Write-Log -Level OK -Path $LogFile -Message "Successfully removed device from source tenant $($config.SourceTenant.TenantName)"

    # Local removal of enrollment metadata with dsregcmd
    Write-Log -Level INFO -Path $LogFile -Message "Leaving current EntraID tenant..."
    Start-Process -FilePath "dsregcmd.exe" -ArgumentList "/leave" -Wait -NoNewWindow
    $azureJoined = $null
    for ($i = 0; $i -lt 6; $i++) {
        Start-Sleep -Seconds 10
        $intuneStats = Convert-IntuneStats

        if ($intuneStats.ContainsKey("Device State") -and $intuneStats["Device State"].ContainsKey("AzureAdJoined")) {
            $azureJoined = $intuneStats["Device State"]["AzureAdJoined"]

            if ($azureJoined -eq "NO") { break }
        }
    }
    if ($azureJoined -eq "NO") {
        Write-Log -Level OK -Path $LogFile -Message "Device is no longer AzureAdJoined."
    }
    else {
        Write-Log -Level WARN -Path $LogFile -Message "AzureAdJoined is '$azureJoined' after /leave; proceeding to provisioning package."
    }

    # Install provisioning package with target tenant Bulk Enrollment token
    $stagedPpkg = Join-Path $config.LocalPath (Split-Path $PpkgPath -Leaf)
    Write-Log -Level INFO -Path $LogFile -Message "Installing provisioning package: $stagedPpkg"
    Install-ProvisioningPackage -PackagePath $stagedPpkg -QuietInstall -ForceInstall | Out-Null
    Write-Log -Level OK -Path $LogFile -Message "Provisioning package installed successfully"

    # Register post migrate script as a startup task
    Write-Log -Level INFO -Path $LogFile -Message "Creating post-migrate sys task"
    $postScript = Join-Path $config.LocalPath "PostMigrate.ps1"
    if (Test-Path $postScript) {
        Register-PostMigrateTask -PostScriptPath $postScript
        Write-Log -Level OK -Path $LogFile -Message "Registered AtStartup task postMigrate for $profileScript"
    }
    else {
        Write-Log -Level WARN -Path $LogFile -Message "PostMigrate.ps1 not found in $($config.LocalPath)"
    }

    # Register user profile migration as an AtLogOn task
    Write-Log -Level INFO -Path $LogFile -Message "Creating profile content migration sys task"
    $profileScript = Join-Path $config.LocalPath "MigrateProfile.ps1"
    if (Test-Path $profileScript) {
        Register-ProfileMigrateTask -ProfileScriptPath $profileScript
        Write-Log -Level OK -Path $LogFile -Message "Registered AtLogOn task profileMigrate for $profileScript"
    }
    else {
        Write-Log -Level WARN -Path $LogFile -Message "MigrateProfile.ps1 not found in $($config.LocalPath); skipping AtLogOn task registration"
    }

    # Create pre-migration success flag. Intune uses this to define an installation as successful
    $successFlag = Join-Path $config.LocalPath, "success.flag"
    New-Item -Path $successFlag -Force | Out-Null
    Write-Log -Level OK -Path $LogFile -Message "Success flag registered for intune installation checkup"

    # Reboot
    Write-Log -Level INFO -Path $LogFile -Message "Rebooting system in 15 seconds..."
    Start-Process -FilePath "shutdown.exe" -ArgumentList "/r /t 15 /f" -NoNewWindow
}
catch {
    Write-Log -Level ERROR -Path $LogFile -Message "Pre-migration failed: $($_.Exception.Message)"
    exit 1
}