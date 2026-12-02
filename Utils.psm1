<#
.SYNOPSIS
    Shared helper module for Entra ID and Intune tenant-to-tenant device migration.
.DESCRIPTION
    Provides logging, Microsoft Graph authentication and device lifecycle operations,
    user UPN normalization, scheduled task registration, dsregcmd parsing, Autopilot
    hardware hash retrieval, user profile folder migration, localized break-glass
    administrator management, and JSON configuration loading.
.NOTES
    Import with: Import-Module "$PSScriptRoot\Utils.psm1" -Force
#>

<#
.SYNOPSIS
    Appends a timestamped log entry to a file and writes it to the output stream.
.DESCRIPTION
    Formats a log line with the current timestamp, severity level, and message,
    appends it to the specified log file, and emits the line to standard output.
.PARAMETER Level
    Log severity tag. Valid values are INFO, WARN, ERROR, and OK. Defaults to INFO.
.PARAMETER Path
    Full path to the target log file.
.PARAMETER Message
    Text content of the log entry.
.EXAMPLE
    Write-Log -Level OK -Path "C:\Logs\customMigrate.log" -Message "Migration started"
#>
function Write-Log {
    param(
        [ValidateSet("INFO", "WARN", "ERROR", "OK")]
        [string]$Level = "INFO",
        [string]$Path,
        [string]$Message
    )
    $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    Add-Content -Path $Path -Value $line
    Write-Output $line
}

<#
.SYNOPSIS
    Acquires an app-only OAuth 2.0 bearer token for Microsoft Graph.
.DESCRIPTION
    Authenticates against the Entra ID v2.0 token endpoint using client credentials
    and returns the access token string for subsequent Graph API calls.
.PARAMETER TenantName
    Entra ID tenant domain or tenant GUID (for example, "mychery.com").
.PARAMETER ClientId
    Application (client) ID of the Entra ID app registration.
.PARAMETER ClientSecret
    Client secret associated with the Entra ID app registration.
.EXAMPLE
    $token = Get-GraphToken -TenantName "CheryAutomobileBR.onmicrosoft.com" -ClientId $id -ClientSecret $secret
.NOTES
    Returns the raw access_token string.
#>
function Get-GraphToken{
    param(
        [string]$TenantName,
        [string]$ClientId,
        [string]$ClientSecret
    )

    $body = @{
        client_id       = $ClientId
        client_secret   = $ClientSecret
        scope           = "https://graph.microsoft.com/.default"
        grant_type      = "client_credentials"
    }
    $uri = "https://login.microsoftonline.com/$TenantName/oauth2/v2.0/token"
    $resp = Invoke-RestMethod -Method Post -Uri $uri -Body $body
    return $resp.access_token
}

<#
.SYNOPSIS
    Normalizes a raw Windows or UPN username into a lowercase dotted prefix.
.DESCRIPTION
    Strips any leading domain separated by "/" or "\" and any trailing "@domain",
    inserts dots between camelCase/PascalCase word boundaries when no dot is
    already present, and converts the result to lowercase.
.PARAMETER RawUserName
    Raw user identifier such as "DOMAIN/NameSurname", "DOMAIN\NameSurname", or
    "NameSurname@domain".
.EXAMPLE
    Get-NormalizedUserName -RawUserName "MYCHERY/AnaSilva"
    Returns "ana.silva".
.NOTES
    Returns $null when RawUserName is null, empty, or whitespace.
#>
function Get-NormalizedUserName {
    param(
        [string]$RawUserName
    )

    if ([string]::IsNullOrWhiteSpace($RawUserName)) {
        return $null
    }

    # Handle DOMAIN/NameSurname, DOMAIN\NameSurname, or NameSurname@domain
    $leaf     = ($RawUserName.Trim() -split "[\\/]")[-1]
    $namePart = ($leaf -split "@")[0].Trim()

    if ($namePart -notmatch "\.") {
        $namePart = [regex]::Replace($namePart, "([a-z0-9])([A-Z])", '$1.$2')
        $namePart = [regex]::Replace($namePart, "([A-Z]+)([A-Z][a-z])", '$1.$2')
    }

    return $namePart.ToLowerInvariant()
}

<#
.SYNOPSIS
    Deletes matching Intune managed device and Autopilot records from the source tenant.
.DESCRIPTION
    Queries Microsoft Graph in the source tenant by BIOS serial number and deletes
    all matching managedDevices and windowsAutopilotDeviceIdentities entries so
    the device can be re-registered in the target tenant.
.PARAMETER Token
    OAuth bearer token for Microsoft Graph in the source tenant.
.PARAMETER SerialNumber
    BIOS serial number of the device being migrated.
.EXAMPLE
    Remove-SourceDeviceRecords -Token $srcToken -SerialNumber $serial
.NOTES
    Requires DeviceManagementManagedDevices.ReadWrite.All and
    DeviceManagementServiceConfig.ReadWrite.All permissions in the source tenant.
#>
function Remove-SourceDeviceRecords {
    param(
        [string]$Token,
        [string]$SerialNumber
    )

    $headers = @{ Authorization = "Bearer $Token" }
    $intuneUri = "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=serialNumber eq '$SerialNumber'"
    $devices = Invoke-RestMethod -Method Get -Headers $headers -Uri $intuneUri

    foreach ($device in $devices.value) {
        Invoke-RestMethod -Method Delete -Headers $headers -Uri "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices/$($device.id)" | Out-Null
    }

    $apUri = "https://graph.microsoft.com/beta/deviceManagement/windowsAutopilotDeviceIdentities?`$filter=contains(serialNumber,'$SerialNumber')"
    $ap = Invoke-RestMethod -Method Get -Headers $headers -Uri $apUri
    foreach ($item in $ap.value) {
        Invoke-RestMethod -Method Delete -Headers $headers -Uri "https://graph.microsoft.com/beta/deviceManagement/windowsAutopilotDeviceIdentities/$($item.id)" | Out-Null
    }
}

<#
.SYNOPSIS
    Registers the one-time startup scheduled task for post-migration tasks.
.DESCRIPTION
    Creates or overwrites the "EntraTenantPostMigrate" scheduled task to run
    the specified PowerShell script as SYSTEM at system startup with highest
    privileges, ignoring battery state restrictions.
.PARAMETER PostScriptPath
    Full local path to PostMigrate.ps1.
.EXAMPLE
    Register-PostMigrateTask -PostScriptPath "C:\ProgramData\IntuneMigration\PostMigrate.ps1"
#>
function Register-PostMigrateTask {
    param(
        [string]$PostScriptPath
    )

    $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PostScriptPath`""
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

    Register-ScheduledTask -TaskName "EntraTenantPostMigrate" -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
}

<#
.SYNOPSIS
    Registers the logon scheduled task for user profile folder migration.
.DESCRIPTION
    Creates or overwrites the "EntraTenantProfileMigrate" scheduled task to run
    the specified PowerShell script as SYSTEM at user logon with highest
    privileges so profile folders can be copied once the new profile exists.
.PARAMETER ProfileScriptPath
    Full local path to MigrateProfile.ps1.
.EXAMPLE
    Register-ProfileMigrateTask -ProfileScriptPath "C:\ProgramData\IntuneMigration\MigrateProfile.ps1"
#>
function Register-ProfileMigrateTask {
    param(
        [string]$ProfileScriptPath
    )

    $action    = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ProfileScriptPath`""
    $trigger   = New-ScheduledTaskTrigger -AtLogOn
    $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

    Register-ScheduledTask -TaskName "EntraTenantProfileMigrate" -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
}

<#
.SYNOPSIS
    Parses dsregcmd.exe /status output into a nested hashtable by section.
.DESCRIPTION
    Executes dsregcmd.exe /status and maps each boxed section header (such as
    "Device State" or "Tenant Details") and key-value pair into a nested
    hashtable for programmatic inspection.
.EXAMPLE
    $stats = Convert-IntuneStats
    $stats["Device State"]["AzureAdJoined"]
.NOTES
    Returns a hashtable keyed by section name.
#>
function Convert-IntuneStats {
    $rawOutput = & "$env:windir\system32\dsregcmd.exe" /status 2>&1

    $status = @{}
    $section = "General"

    foreach ($line in $rawOutput) {
        if ($line -match '^\s*\+\-+\+\s*$') { continue }

        if ($line -match '^\s*\|\s*([^|]+?)\s*\|\s*$') {
            $section = $Matches[1].trim()
            if (-not $status.ContainsKey($section)) {
                $status[$section] = @{}
            }
            continue
        }

        if ($line -match '^\s*([^:\r\n]+?)\s*:\s*(.*)$') {
            $key = $Matches[1].trim()
            $val = $Matches[2].trim()
            if (-not $status.ContainsKey($section)) {
                $status[$section] = @{}
            }
            $status[$section][$key] = $val
        }
    }

    return $status
}

<#
.SYNOPSIS
    Retrieves the Windows Autopilot hardware hash from local MDM WMI classes.
.DESCRIPTION
    Queries MDM_DevDetail_Ext01 under root/cimv2/mdm/dmmap and returns the
    trimmed DeviceHardwareData string when available.
.EXAMPLE
    $hwHash = Get-HardwareHash
.NOTES
    Returns $null if the WMI class or DeviceHardwareData property is unavailable.
#>
function Get-HardwareHash {
    $mdm = Get-CimInstance -Namespace "root/cimv2/mdm/dmmap" -ClassName "MDM_DevDetail_Ext01" -ErrorAction SilentlyContinue
    if ($mdm -and -not [string]::IsNullOrWhiteSpace($mdm.DeviceHardwareData)) {
        return $mdm.DeviceHardwareData.Trim()
    }

    return $null
}

<#
.SYNOPSIS
    Imports a device into Windows Autopilot in the target tenant if not already present.
.DESCRIPTION
    Checks windowsAutopilotDeviceIdentities in the target tenant by serial number.
    If a record already exists, returns its ID; otherwise submits the serial number
    and hardware hash to importedWindowsAutopilotDeviceIdentities.
.PARAMETER Token
    OAuth bearer token for Microsoft Graph in the target tenant.
.PARAMETER SerialNumber
    BIOS serial number of the device.
.PARAMETER HardwareHash
    Base64-encoded Autopilot hardware hash retrieved from MDM WMI.
.EXAMPLE
    $apId = Register-TargetAutopilot -Token $tgtToken -SerialNumber $serial -HardwareHash $hwHash
.NOTES
    Returns the existing or newly created Autopilot record ID.
#>
function Register-TargetAutopilot {
    param(
        [string]$Token,
        [string]$SerialNumber,
        [string]$HardwareHash
    )

    $headers = @{
        Authorization = "Bearer $Token"
        "Content-Type" = "application/json"
    }

    $existingUri = "https://graph.microsoft.com/beta/deviceManagement/windowsAutopilotDeviceIdentities?`$filter=contains(serialNumber,'$SerialNumber')"
    $existing = Invoke-RestMethod -Method Get -Headers $headers -Uri $existingUri

    if (@($existing.value).Count -gt 0) {
        return $existing.value[0].id
    }

    $body = @{
        serialNumber       = $SerialNumber
        hardwareIdentifier = $HardwareHash
    } | ConvertTo-Json

    $imported = Invoke-RestMethod -Method Post -Headers $headers `
        -Uri "https://graph.microsoft.com/beta/deviceManagement/importedWindowsAutopilotDeviceIdentities" `
        -Body $body

    return $imported.id
}

<#
.SYNOPSIS
    Assigns the Intune primary user on the target tenant device.
.DESCRIPTION
    Normalizes OldUserName to <name.surname>@<TargetDomain>, locates the target
    Intune managedDevice by serial number and the Entra ID user object (falling
    back to a userPrincipalName prefix search), and posts the user reference to
    the managedDevice users/$ref endpoint.
.PARAMETER Token
    OAuth bearer token for Microsoft Graph in the target tenant.
.PARAMETER SerialNumber
    BIOS serial number of the device.
.PARAMETER OldUserName
    Pre-migration username (such as "DOMAIN/NameSurname").
.PARAMETER TargetDomain
    Target Entra ID tenant domain. Defaults to "CheryAutomobileBR.onmicrosoft.com".
.EXAMPLE
    Set-TargetPrimaryUser -Token $tgtToken -SerialNumber $serial -OldUserName "MYCHERY/AnaSilva"
.NOTES
    Returns $true when the primary user reference is assigned; otherwise $false.
#>
function Set-TargetPrimaryUser {
    param(
        [string]$Token,
        [string]$SerialNumber,
        [string]$OldUserName,
        [string]$TargetDomain = "CheryAutomobileBR.onmicrosoft.com"
    )

    $namePart = Get-NormalizedUserName -RawUserName $OldUserName
    if ([string]::IsNullOrWhiteSpace($namePart)) {
        return $false
    }

    $targetUpn = "$namePart@$TargetDomain"

    $headers = @{
        Authorization  = "Bearer $Token"
        "Content-Type" = "application/json"
    }

    $mdUri = "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=serialNumber eq '$SerialNumber'"
    $md    = Invoke-RestMethod -Method Get -Headers $headers -Uri $mdUri
    $device = @($md.value) | Select-Object -First 1

    if (-not $device) {
        return $false
    }

    $userUri = "https://graph.microsoft.com/v1.0/users/$targetUpn"
    try {
        $user = Invoke-RestMethod -Method Get -Headers $headers -Uri $userUri
    } catch {
        $escapedName = $namePart -replace "'", "''"
        $filterUri = "https://graph.microsoft.com/v1.0/users?`$filter=startswith(userPrincipalName,'$escapedName@')"
        $users = Invoke-RestMethod -Method Get -Headers $headers -Uri $filterUri
        $user  = @($users.value) | Select-Object -First 1
    }

    if (-not $user) {
        return $false
    }

    $refBody = @{
        "@odata.id" = "https://graph.microsoft.com/v1.0/users/$($user.id)"
    } | ConvertTo-Json

    $refUri = "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices/$($device.id)/users/`$ref"
    Invoke-RestMethod -Method Post -Headers $headers -Uri $refUri -Body $refBody | Out-Null

    return $true
}

<#
.SYNOPSIS
    Copies user data folders from the old local profile to the new Entra profile.
.DESCRIPTION
    Matches the source profile directory (NameSurname) and the newest target
    profile directory (name.surname) under C:\Users, then uses robocopy with /XJ
    to copy each specified folder while skipping junction points.
.PARAMETER OldUserName
    Pre-migration username (such as "DOMAIN/NameSurname").
.PARAMETER TargetDomain
    Target tenant domain used to exclude the new profile when matching the old one.
    Defaults to "CheryAutomobileBR.onmicrosoft.com".
.PARAMETER Folders
    Array of relative user profile folder names to copy. Defaults to Desktop,
    Documents, Downloads, Pictures, and Favorites.
.EXAMPLE
    Copy-UserProfileFolders -OldUserName "MYCHERY/AnaSilva"
.NOTES
    Returns $true if at least one folder copied with robocopy exit code <= 7;
    otherwise returns $false (including when the new profile does not exist yet).
#>
function Copy-UserProfileFolders {
    param(
        [string]$OldUserName,
        [string]$TargetDomain = "CheryAutomobileBR.onmicrosoft.com",
        [string[]]$Folders = @("Desktop", "Documents", "Downloads", "Pictures", "Favorites")
    )

    if ([string]::IsNullOrWhiteSpace($OldUserName)) {
        return $false
    }

    $rawLeaf    = ($OldUserName.Trim() -split "[\\/]")[-1]
    $dottedName = Get-NormalizedUserName -RawUserName $OldUserName

    $oldProfile = Get-ChildItem -Path "C:\Users" -Directory -ErrorAction SilentlyContinue |
        Where-Object {
            ($_.Name -ieq $rawLeaf -or $_.Name -like "$rawLeaf.*" -or $_.Name -ieq $dottedName) -and
            $_.Name -notlike "*$TargetDomain*"
        } |
        Select-Object -First 1

    if (-not $oldProfile) {
        return $false
    }

    $newProfile = Get-ChildItem -Path "C:\Users" -Directory -ErrorAction SilentlyContinue |
        Where-Object {
            ($_.Name -like "$dottedName*" -or $_.Name -like "$rawLeaf*") -and
            ($_.FullName -ne $oldProfile.FullName)
        } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if (-not $newProfile) {
        return $false
    }

    $copiedAny = $false
    foreach ($folder in $Folders) {
        $srcDir = Join-Path $oldProfile.FullName $folder
        $dstDir = Join-Path $newProfile.FullName $folder

        if (Test-Path -Path $srcDir) {
            New-Item -ItemType Directory -Path $dstDir -Force | Out-Null
            & "$env:windir\system32\robocopy.exe" $srcDir $dstDir /E /R:1 /W:2 /XJ /NFL /NDL /NJH /NJS | Out-Null
            if ($LASTEXITCODE -le 7) {
                $copiedAny = $true
            }
        }
    }

    return $copiedAny
}

<#
.SYNOPSIS
    Creates or enables a temporary local administrator account for recovery.
.DESCRIPTION
    Creates the specified local user (or resets the password and re-enables an
    existing account) with PasswordNeverExpires enabled, then adds the user to
    the local administrators group ("Administradores" on pt-BR Windows, or
    "Administrators" on en-US Windows).
.PARAMETER Username
    Local account name to create or update. Defaults to "MigrationAdmin".
.PARAMETER Password
    SecureString password for the local administrator account.
.EXAMPLE
    $pass = ConvertTo-SecureString -String "Omoda@2026" -AsPlainText -Force
    New-BreakGlassAdmin -Username "MigrationAdmin" -Password $pass
.NOTES
    Requires 64-bit PowerShell so Microsoft.PowerShell.LocalAccounts cmdlets are available.
#>
function New-BreakGlassAdmin {
    param(
        [string]$Username = "MigrationAdmin",
        [securestring]$Password
    )

    $existing = Get-LocalUser -Name $Username -ErrorAction SilentlyContinue

    if ($existing) {
        Set-LocalUser -Name $Username -Password $Password -PasswordNeverExpires $true
        Enable-LocalUser -Name $Username
    } else {
        New-LocalUser -Name $Username -Password $Password -FullName "Migration Admin" -PasswordNeverExpires | Out-Null
    }

    $admin = Get-LocalGroup -Name "Administradores" -ErrorAction SilentlyContinue
    if (-not $admin) {
        $group = "Administrators"
    }
    else {
        $group = "Administradores"
    }

    $adminGroup = Get-LocalGroupMember -Group $group -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like "*\$Username"}

    if (-not $adminGroup) {
        Add-LocalGroupMember -Group $group -Member $Username
    }
}

<#
.SYNOPSIS
    Removes the temporary local break-glass administrator account.
.DESCRIPTION
    Checks whether the specified local user exists and deletes the account if found.
.PARAMETER Username
    Local account name to remove. Defaults to "MigrationAdmin".
.EXAMPLE
    Remove-BreakGlassAdmin -Username "MigrationAdmin"
.NOTES
    Returns $true if the account existed and was removed; otherwise $false.
#>
function Remove-BreakGlassAdmin {
    param(
        [string]$Username = "MigrationAdmin"
    )

    $existing = Get-LocalUser -Name $Username -ErrorAction SilentlyContinue
    if ($existing) {
        Remove-LocalUser -Name $Username
        return $true
    }

    return $false
}

<#
.SYNOPSIS
    Polls Microsoft Graph until the migrating device appears in target Intune.
.DESCRIPTION
    Repeatedly queries /v1.0/deviceManagement/managedDevices by BIOS serial number
    until a matching managedDevice object is found or TimeoutSeconds expires.
.PARAMETER Token
    OAuth bearer token for Microsoft Graph in the target tenant.
.PARAMETER SerialNumber
    BIOS serial number of the device.
.PARAMETER TimeoutSeconds
    Maximum total wait time in seconds before giving up. Defaults to 300.
.PARAMETER IntervalSeconds
    Pause in seconds between Graph API queries. Defaults to 15.
.EXAMPLE
    $device = Wait-TargetIntuneDevice -Token $tgtToken -SerialNumber $serial -TimeoutSeconds 600 -IntervalSeconds 15
.NOTES
    Returns the matched managedDevice object, or $null if the timeout is reached.
#>
function Wait-TargetIntuneDevice {
    param(
        [string]$Token,
        [string]$SerialNumber,
        [int]$TimeoutSeconds = 300,
        [int]$IntervalSeconds = 15
    )

    $headers = @{ Authorization = "Bearer $Token" }
    $escapedSerial = $SerialNumber -replace "'", "''"
    $mdUri = "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=serialNumber eq '$escapedSerial'"

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $md = Invoke-RestMethod -Method Get -Headers $headers -Uri $mdUri
        $device = @($md.value) | Select-Object -First 1

        if ($device) {
            return $device
        }

        Start-Sleep -Seconds $IntervalSeconds
    }

    return $null
}

<#
.SYNOPSIS
    Reads and parses the migration JSON configuration file.
.DESCRIPTION
    Loads the specified JSON file as UTF-8 text and converts it into a
    PSCustomObject containing tenant credentials, paths, and log names.
.PARAMETER ConfigPath
    Path to the JSON configuration file. Defaults to "$PSScriptRoot\config.json".
.EXAMPLE
    $config = Read-ConfigFile
.NOTES
    Returns the deserialized configuration object.
#>
function Read-ConfigFile {
    param(
        [string]$ConfigPath = (Join-Path $PSScriptRoot "config.json")
    )

    $config = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

    return $config
}

Export-ModuleMember -Function *