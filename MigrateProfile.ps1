<#
.SYNOPSIS
    Migrates user profile folders after the new target profile is created at logon.
.DESCRIPTION
    Triggered AtLogOn by profileMigrate. Reads OldUserName from the configured registry path, locates
    the old profile and the new profile under C:\Users, and copies Desktop, Documents, Downloads, 
    Pictures, and Favorites using robocopy
.EXAMPLE
    .\MigrateProfile.ps1
.NOTES
    This script is supposed to be called as a startup task defined by StartMigrate.ps1. Please,
    refrain from using it standalone.
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot\Utils.psm1" -Force
$ErrorActionPreference = "Stop"

$config = Read-ConfigFile
$LogFile = Join-Path $config.LogPath "$($config.LogFiles.Profile).log"

$FoldersToCopy    = @("Desktop", "Documents", "Downloads", "Pictures", "Favorites")

try {
    Write-Log -Level INFO -Path $LogFile -Message "Starting logon profile migration on $([System.Environment]::MachineName)"

    # Brief pause so the new user profile directory and shell folders finish initializing at logon
    Start-Sleep -Seconds 10

    # Load the username variable from registry
    $regState = Get-ItemProperty -Path $config.RegPath -ErrorAction SilentlyContinue
    $oldUser  = if ($regState -and $regState.PSObject.Properties["OldUserName"]) { $regState.OldUserName } else { $null }

    if ([string]::IsNullOrWhiteSpace($oldUser)) {
        Write-Log -Level WARN -Path $LogFile -Message "No OldUserName found in $($config.RegPath); skipping profile copy"
        Unregister-ScheduledTask -TaskName "EntraTenantProfileMigrate" -Confirm:$false -ErrorAction SilentlyContinue
        exit 0
    }

    # Migrate the targetted folders from the old profile to the new one
    if (Copy-UserProfileFolders -OldUserName $oldUser -TargetDomain $config.TargetTenant.TenantName -Folders $FoldersToCopy) {
        Write-Log -Level OK -Path $LogFile -Message "Successfully migrated profile folders for '$oldUser'"
        Unregister-ScheduledTask -TaskName "EntraTenantProfileMigrate" -Confirm:$false -ErrorAction SilentlyContinue
        Write-Log -Level OK -Path $LogFile -Message "Removed scheduled task EntraTenantProfileMigrate"
    }
    else {
        Write-Log -Level WARN -Path $LogFile -Message "Profile folders not copied yet for '$oldUser'; keeping scheduled task EntraTenantProfileMigrate for next logon"
    }
}
catch {
    Write-Log -Level ERROR -Path $LogFile -Message "Profile migration failed: $($_.Exception.Message)"
    exit 1
}