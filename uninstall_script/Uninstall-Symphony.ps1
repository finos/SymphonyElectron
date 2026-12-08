<#
.SYNOPSIS
    Unattended enterprise uninstallation script for Symphony Desktop Application.
.DESCRIPTION
    Handles both machine-wide and per-user installations (MSI and NSIS/auto-updater):
    - Terminates running Symphony processes.
    - Uninstalls MSI installations using the fixed UpgradeCode {36402281-8141-4797-8A90-07CFA75EFA55}.
    - Uninstalls NSIS installations (applied by auto-updater) registered in HKLM and in every user profile.
    - Cleans per-user registry entries (protocols, auto-launch Run keys, application registrations)
      for every currently-loaded user profile.
    - Removes residual installation directories (Program Files and %LOCALAPPDATA%\Programs\Symphony).
    Deliberately NOT touched: user data under AppData (e.g. %APPDATA%\Symphony) and
    HKLM:\SOFTWARE\Policies\Symphony.
.PARAMETER LogPath
    Log file location.
.NOTES
    Must run elevated (admin or SYSTEM). Exit codes: 0 = success, 3010 = success/reboot required,
    1 = at least one step failed, 5 = not elevated.
    Limitation: msiexec cannot always remove a per-user MSI belonging to ANOTHER user from an elevated
    context (1605). In that case files and registry entries are cleaned manually and a warning is logged.
#>

[CmdletBinding()]
param(
    [string]$LogPath = (Join-Path $env:windir "Temp\Symphony-Uninstall.log")
)

# Re-launch in 64-bit PowerShell so registry/file-system redirection does not hide the 64-bit MSI install.
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    $ps64 = Join-Path $env:windir "sysnative\WindowsPowerShell\v1.0\powershell.exe"
    & $ps64 -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -LogPath $LogPath
    exit $LASTEXITCODE
}

$ErrorActionPreference = "Stop"
$script:rebootRequired = $false
$script:failed = $false

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    Write-Host $line
    try { Add-Content -LiteralPath $LogPath -Value $line } catch { }
}

function Invoke-Safe {
    param([string]$What, [scriptblock]$Block)
    try {
        & $Block
    } catch {
        $script:failed = $true
        Write-Log "$What failed: $($_.Exception.Message)" "ERROR"
    }
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Log "This script must be run elevated (administrator or SYSTEM)." "ERROR"
    exit 5
}

Write-Log "Symphony uninstallation started."

# ---------------------------------------------------------------- helpers

function Invoke-Process {
    param([string]$File, [string]$Arguments, [int]$TimeoutSec = 600)
    $p = Start-Process -FilePath $File -ArgumentList $Arguments -PassThru -WindowStyle Hidden
    $null = $p.Handle
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
        throw "Timeout after ${TimeoutSec}s: $File $Arguments"
    }
    return $p.ExitCode
}

function Stop-SymphonyProcesses {
    $names = @("Symphony", "ScreenShareIndicatorFrame", "ScreenSnippet", "SymphonyNativeWindowHandleHelper")
    foreach ($name in $names) {
        Get-Process -Name $name -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and $_.Path -match '\\Symphony\\' } |
            ForEach-Object {
                Write-Log "Stopping process $($_.Name) (PID $($_.Id))"
                Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
            }
    }
}

function Remove-RegKey {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) {
        Remove-Item -LiteralPath $Path -Recurse -Force
        Write-Log "Removed registry key $Path"
    }
}

function Remove-RegValue {
    param([string]$Path, [string]$Name)
    if ((Test-Path -LiteralPath $Path) -and ($null -ne (Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue))) {
        Remove-ItemProperty -LiteralPath $Path -Name $Name -Force
        Write-Log "Removed registry value $Path\$Name"
    }
}

function Remove-Directory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        Write-Log "Skipping $Path (reparse point)" "WARN"
        return
    }
    Remove-Item -LiteralPath $Path -Recurse -Force
    Write-Log "Removed directory $Path"
}

function Invoke-MsiUninstall {
    param([string]$ProductCode)
    $msiLog = Join-Path $env:windir ("Temp\Symphony-msi-{0}.log" -f $ProductCode.Trim('{', '}'))
    $exitCode = 0
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        Write-Log "msiexec /x $ProductCode (attempt $attempt)"
        $exitCode = Invoke-Process -File "msiexec.exe" -Arguments "/x `"$ProductCode`" /qn /norestart /l*v `"$msiLog`""
        if ($exitCode -ne 1618) { break }  # 1618 = another installation in progress
        Start-Sleep -Seconds 30
    }
    switch ($exitCode) {
        0       { Write-Log "MSI $ProductCode uninstalled." }
        3010    { $script:rebootRequired = $true; Write-Log "MSI $ProductCode uninstalled, reboot required." }
        1641    { $script:rebootRequired = $true; Write-Log "MSI $ProductCode uninstalled, reboot initiated/required." }
        1605    { Write-Log "MSI $ProductCode not visible to msiexec in this context (1605)." "WARN" }
        default { $script:failed = $true; Write-Log "MSI $ProductCode uninstall returned $exitCode (see $msiLog)" "ERROR" }
    }
    return $exitCode
}

function Split-CommandLine {
    param([string]$CommandLine)
    $cmd = $CommandLine.Trim()
    if ($cmd -match '^"([^"]+)"\s*(.*)$') {
        return [pscustomobject]@{ Exe = $Matches[1]; Args = $Matches[2].Trim() }
    }
    if ($cmd -match '^(.+?\.exe)\s*(.*)$') {
        return [pscustomobject]@{ Exe = $Matches[1]; Args = $Matches[2].Trim() }
    }
    return [pscustomobject]@{ Exe = $cmd; Args = "" }
}

# Uninstalls every Symphony entry (MSI or NSIS) found under an "Uninstall" registry key.
function Uninstall-SymphonyEntries {
    param([string]$UninstallPath)
    if (-not (Test-Path -LiteralPath $UninstallPath)) { return }

    foreach ($key in @(Get-ChildItem -LiteralPath $UninstallPath)) {
        $props = Get-ItemProperty -LiteralPath $key.PSPath
        $isSymphony = ($props.DisplayName -match '^Symphony(\sMessaging)?$') -or ($key.PSChildName -eq 'com.symphony.electron-desktop')
        if (-not $isSymphony) { continue }

        $uninstallString = $props.QuietUninstallString
        if (-not $uninstallString) { $uninstallString = $props.UninstallString }

        # MSI entry: the key name is the ProductCode
        if ($key.PSChildName -match '^\{[0-9A-Fa-f-]{36}\}$' -and ($props.WindowsInstaller -eq 1 -or $uninstallString -match 'msiexec')) {
            $code = Invoke-MsiUninstall -ProductCode $key.PSChildName
            if ($code -eq 1605) { Remove-RegKey $key.PSPath }
            continue
        }

        if (-not $uninstallString -or $uninstallString -match 'msiexec') { continue }

        # NSIS entry
        $cmd = Split-CommandLine $uninstallString
        if (-not (Test-Path -LiteralPath $cmd.Exe)) {
            Write-Log "NSIS uninstaller not found: $($cmd.Exe), dropping stale entry $($key.PSChildName)" "WARN"
            Remove-RegKey $key.PSPath
            continue
        }

        $nsisArgs = $cmd.Args -replace '(^|\s)_\?=.*$', ''
        if ($nsisArgs -cnotmatch '(^|\s)/S(\s|$)') { $nsisArgs = ("$nsisArgs /S").Trim() }
        # _?= makes the uninstaller run in-place and synchronously (it must be the last argument, unquoted);
        # the installation directory is removed by the caller afterwards.
        $nsisArgs = "$nsisArgs _?=$(Split-Path -Parent $cmd.Exe)"

        Write-Log "Running NSIS uninstaller: $($cmd.Exe) $nsisArgs"
        $exitCode = Invoke-Process -File $cmd.Exe -Arguments $nsisArgs
        if ($exitCode -ne 0) {
            Write-Log "NSIS uninstaller returned $exitCode" "WARN"
        }
        Remove-RegKey $key.PSPath
    }
}

# ---------------------------------------------------------------- 1. Stop processes

Invoke-Safe "Stopping processes" { Stop-SymphonyProcesses }

# ---------------------------------------------------------------- 2. Machine-wide MSI (UpgradeCode)
# The UpgradeCode remains constant across all builds even though ProductId changes

Invoke-Safe "MSI uninstall via UpgradeCode" {
    $upgradeCode = "{36402281-8141-4797-8A90-07CFA75EFA55}"
    $installer = New-Object -ComObject WindowsInstaller.Installer
    foreach ($productCode in @($installer.RelatedProducts($upgradeCode))) {
        $null = Invoke-MsiUninstall -ProductCode $productCode
    }
}

# ---------------------------------------------------------------- 3. Machine-wide Uninstall entries (NSIS per-machine, leftover MSI)

foreach ($path in @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"
)) {
    Invoke-Safe "Uninstall entries in $path" { Uninstall-SymphonyEntries -UninstallPath $path }
}

# ---------------------------------------------------------------- 4. Per-user cleanup (currently-loaded profiles)

function Clear-SymphonyUserHive {
    param([string]$HiveRoot)   # e.g. Registry::HKEY_USERS\S-1-5-21-...
    Uninstall-SymphonyEntries -UninstallPath "$HiveRoot\Software\Microsoft\Windows\CurrentVersion\Uninstall"

    $run = "$HiveRoot\Software\Microsoft\Windows\CurrentVersion\Run"
    foreach ($name in @("Symphony", "com.symphony.electron-desktop", "electron.app.Symphony")) {
        Remove-RegValue $run $name
    }
    foreach ($cls in @("symphony", "Symphony.tel", "Symphony.sms")) {
        Remove-RegKey "$HiveRoot\Software\Classes\$cls"
    }
    Remove-RegKey "$HiveRoot\Software\Symphony"
    Remove-RegValue "$HiveRoot\Software\RegisteredApplications" "Symphony"
}

$profiles = @(Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\*" |
    Where-Object { $_.PSChildName -match '^S-1-(5-21|12-1)-' })

foreach ($profile in $profiles) {
    $sid = $profile.PSChildName
    $profilePath = [Environment]::ExpandEnvironmentVariables($profile.ProfileImagePath)

    Invoke-Safe "Profile $sid ($profilePath)" {
        # Only clean profiles whose hive is currently loaded (e.g. the interactive user).
        if (Test-Path "Registry::HKEY_USERS\$sid") {
            Clear-SymphonyUserHive -HiveRoot "Registry::HKEY_USERS\$sid"
        } else {
            Write-Log "Hive for $sid not loaded, per-user registry cleanup skipped." "WARN"
        }

        # Per-user installation directory (MSI per-user and NSIS auto-update)
        Remove-Directory (Join-Path $profilePath "AppData\Local\Programs\Symphony")
    }
}

# .DEFAULT profile auto-launch value (also cleaned by the MSI)
Invoke-Safe "HKU\.DEFAULT Run value" {
    Remove-RegValue "Registry::HKEY_USERS\.DEFAULT\Software\Microsoft\Windows\CurrentVersion\Run" "Symphony"
}

# ---------------------------------------------------------------- 5. Machine-wide leftovers

Invoke-Safe "Stopping processes (second pass)" { Stop-SymphonyProcesses }

$programFiles = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
Invoke-Safe "Removing Program Files directory" { Remove-Directory (Join-Path $programFiles "Symphony") }

# HKLM:\SOFTWARE\Policies\Symphony is intentionally left untouched (administrator-managed).
Invoke-Safe "HKLM registry cleanup" {
    foreach ($cls in @("symphony", "Symphony.tel", "Symphony.sms")) {
        Remove-RegKey "HKLM:\SOFTWARE\Classes\$cls"
    }
    Remove-RegValue "HKLM:\SOFTWARE\RegisteredApplications" "Symphony"
    Remove-RegValue "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run" "Symphony"
}

# ---------------------------------------------------------------- Result

if ($script:failed) {
    Write-Log "Symphony uninstallation finished with errors. Log: $LogPath" "ERROR"
    exit 1
}
if ($script:rebootRequired) {
    Write-Log "Symphony uninstallation finished, reboot required."
    exit 3010
}
Write-Log "Symphony uninstallation finished successfully."
exit 0
