<#
.SYNOPSIS
    Completes target tenant verification, Autopilot registration, and Intune assignment
.DESCRIPTION
    Runs after reboot via the postMigrate startup task. Checks entra join status via dsregcmd,
    registers the device hardware hash in the target tenant Autopilot service, polls Intune for the
    managed device, assigns the normalized name.surname@<TargetDomain> primary user, backs up the C:
    BitLocker recovery key to Entra ID, removes the migration tasks, and removes the temporary admin
    account only if both Entra Join and Intune enrollment are confirmed.
.EXAMPLE
    .\PostMigrate.ps1
    Executes post-migration steps using paths and credentials from config.json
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
$LogFile = Join-Path $config.LogPath "$($config.LogFiles.Post).log"

$MigrateBitLocker = $true

try {
    Write-Log -Level INFO -Path $LogFile -Message "Starting post-migration tasks on $([System.Environment]::MachineName)"

    # Pause 45 seconds after startup so network and Entra join state settle
    Start-Sleep -Seconds 45

    # Load sane variables from registry
    $serial   = (Get-CimInstance -ClassName Win32_BIOS).SerialNumber.Trim()
    $regState = Get-ItemProperty -Path $config.RegPath -ErrorAction SilentlyContinue
    $oldUser  = if ($regState -and $regState.PSObject.Properties["OldUserName"]) { $regState.OldUserName } else { $null }
    $hwHash   = if ($regState -and $regState.PSObject.Properties["HardwareHash"]) { $regState.HardwareHash } else { $null }

    if ([string]::IsNullOrWhiteSpace($hwHash)) {
        $hwHash = Get-HardwareHash
    }

    # Verify if the device got joined status from dsregcmd.exe
    $dsreg = dsregcmd /status
    $joined = $null -ne ($dsreg | Select-String -Pattern "AzureAdJoined\s*:\s*YES")
    $tenantLine = ($dsreg | Select-String -Pattern "TenantName\s*:").ToString().Trim()

    if ($joined) {
        Write-Log -Level OK -Path $LogFile -Message "Device Entra join active ($tenantLine)"
    }
    else {
        Write-Log -Level WARN -Path $LogFile -Message "Device not yet reporting AzureAdJoined : YES ($tenantLine)"
    }

    # Register device on target tenant autopilot records
    $tgtToken = Get-GraphToken -TenantName $config.TargetTenant.TenantName -ClientId $config.TargetTenant.ClientId -ClientSecret $config.TargetTenant.ClientSecret
    if (-not [string]::IsNullOrWhiteSpace($hwHash)) {
        Write-Log -Level INFO -Path $LogFile -Message "Registering device '$serial' in target Windows Autopilot..."
        $apId = Register-TargetAutopilot -Token $tgtToken -SerialNumber $serial -HardwareHash $hwHash
        Write-Log -Level OK -Path $LogFile -Message "Target Autopilot registration submitted/verified (ID: $apId)"
    }
    else {
        Write-Log -Level WARN -Path $LogFile -Message "HardwareHash unavailable; skipping target Autopilot registration"
    }

    # Wait for device to show up on intune and assign its primary use
    Write-Log -Level INFO -Path $LogFile -Message "Waiting for device $serial to appear in target tenant..."
    $intuneDevice = Wait-TargetIntuneDevice -Token $tgtToken -SerialNumber $serial -TimeoutSeconds 600 -IntervalSeconds 15

    $intuneConfirmed = $false
    if ($intuneDevice) {
        $intuneConfirmed = $true
        Write-Log -Level OK -Path $LogFile -Message "Device $serial found in target tenant"
        
        if (Set-TargetPrimaryUser -Token $tgtToken -SerialNumber $serial -OldUserName $oldUser -TargetDomain $config.TargetTenant.TenantName) {
            $normalizedUpn = "$(Get-NormalizedUserName -RawUserName $oldUser)@$($config.TargetTenant.TenantName)"
            Write-Log -Level OK -Path $LogFile -Message "Assigned Intune primary user '$normalizedUpn' to device '$serial'"
        }
        else {
            Write-Log -Level WARN -Path $LogFile -Message "Could not assign Intune primary user (device may still be finishing MDM sync or user '$oldUser' was not matched)"
        }
    }
    else {
        Write-Log -Level WARN -Path $LogFile -Message "Timed out waiting for device $serial to show up on target tenant"
    }
    
    # Move bitlocker keys to the target tenant
    if ($MigrateBitLocker) {
        $blv = Get-BitLockerVolume -MountPoint "C:" -ErrorAction SilentlyContinue
        if ($blv -and $blv.ProtectionStatus -eq "On") {
            $rp = $blv.KeyProtector | Where-Object { $_.KeyProtectorType -eq "RecoveryPassword" } | Select-Object -First 1
            if ($rp) {
                BackupToAAD-BitLockerKeyProtector -MountPoint "C:" -KeyProtectorId $rp.KeyProtectorId | Out-Null
                Write-Log -Level OK -Path $LogFile -Message "Backed up BitLocker recovery key to Entra ID"
            }
        }
        else {
            Write-Log -Level INFO -Path $LogFile -Message "BitLocker not active on C:, skipping backup"
        }
    }

    # Remove PostMigrate from scheduled tasks, so it doesn't execute on every startup
    Unregister-ScheduledTask -TaskName "EntraTenantPostMigrate" -Confirm:$false -ErrorAction SilentlyContinue
    Write-Log -Level OK -Path $LogFile -Message "Removed scheduled task EntraTenantPostMigrate"

    # Remove BreakGlass account from device
    $breakGlassUser = if ($regState -and $regState.PSObject.Properties["BreakGlassUser"]) { $regState.BreakGlassUser }
    if ($joined -and $intuneConfirmed) {
        if (Remove-BreakGlassAdmin -Username $breakGlassUser) {
            Write-Log -Level OK -Path $LogFile -Message "Removed temporary break-glass admin '$breakGlassUser' after verified enrollment"
        }
    }
    else {
        Write-Log -Level WARN -Path $LogFile -Message "Keeping break-glass admin '$breakGlassUser' enabled for recovery because Entra join or Intune enrollment did not complete"
    }

    Write-Log -Level OK -Path $LogFile -Message "Post-migration completed"
}
catch {
    Write-Log -Level ERROR -Path $LogFile -Message "Post-migration failed: $($_.Exception.Message)"
    exit 1
}