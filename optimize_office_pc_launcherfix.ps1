[CmdletBinding()]
param(
    [switch]$RemoveBuiltInApps,
    [switch]$DisableSearch = $true,
    [switch]$DisableHibernate = $true,
    [switch]$CreateRestorePoint,
    [switch]$SetHighPerformancePowerPlan,
    [switch]$DisableOneDriveStartup = $true,
    [switch]$ApplyCurrentUserTweaks = $true
)

$ErrorActionPreference = 'Stop'

function Write-Log {
    param([string]$Message)
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$ts] $Message"
    Write-Host $line
    if ($script:LogFile) {
        Add-Content -Path $script:LogFile -Value $line -Encoding UTF8
    }
}

function Ensure-Admin {
    $currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($currentIdentity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this script as Administrator.'
    }
}

function Ensure-RegistryPath {
    param([string]$Path)
    if (-not (Test-Path $Path)) {
        New-Item -Path $Path -Force | Out-Null
    }
}

function Invoke-NativeChecked {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments,
        [string]$SuccessMessage,
        [string]$FailurePrefix
    )

    $output = & $FilePath @Arguments 2>&1
    $code = $LASTEXITCODE
    if ($code -eq 0) {
        if ($SuccessMessage) { Write-Log $SuccessMessage }
        return $true
    }

    $joined = ($output | Out-String).Trim()
    if (-not $joined) { $joined = 'no output' }
    Write-Log ("{0}. ExitCode={1}. Output={2}" -f $FailurePrefix, $code, $joined)
    return $false
}

function Set-RegValueSafe {
    param(
        [string]$Path,
        [string]$Name,
        [string]$Value,
        [ValidateSet('REG_DWORD','REG_SZ','REG_EXPAND_SZ')][string]$Type = 'REG_DWORD'
    )

    try {
        Ensure-RegistryPath -Path $Path
        $nativePath = $Path -replace '^HKCU:', 'HKCU' -replace '^HKLM:', 'HKLM'
        $ok = Invoke-NativeChecked -FilePath 'reg.exe' -Arguments @('add', $nativePath, '/v', $Name, '/t', $Type, '/d', $Value, '/f') -SuccessMessage ("Registry {0} :: {1} = {2}" -f $Path, $Name, $Value) -FailurePrefix ("Failed to set registry value {0} :: {1}" -f $Path, $Name)
        if (-not $ok) { return }
    } catch {
        Write-Log ("Failed to set registry value {0} :: {1}: {2}" -f $Path, $Name, $_.Exception.Message)
    }
}

function Save-ServiceState {
    param([string[]]$Names)
    $state = foreach ($name in $Names) {
        $svc = Get-CimInstance Win32_Service -Filter "Name='$name'" -ErrorAction SilentlyContinue
        if ($svc) {
            [PSCustomObject]@{
                Name      = $svc.Name
                State     = $svc.State
                StartMode = $svc.StartMode
            }
        }
    }
    $state | ConvertTo-Json -Depth 3 | Set-Content -Path $script:ServiceStateFile -Encoding UTF8
    Write-Log ("Service state backup saved to {0}" -f $script:ServiceStateFile)
}

function Set-ServiceStartupSafely {
    param(
        [string]$Name,
        [ValidateSet('Automatic','Manual','Disabled')][string]$StartupType,
        [switch]$StopNow
    )

    $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $svc) {
        Write-Log ("Service not found, skipping: {0}" -f $Name)
        return
    }

    try {
        Set-Service -Name $Name -StartupType $StartupType -ErrorAction Stop
        Write-Log ("Service {0} -> StartupType = {1}" -f $Name, $StartupType)
    } catch {
        Write-Log ("Failed to change startup type for {0}: {1}" -f $Name, $_.Exception.Message)
    }

    if ($StopNow) {
        try {
            $svc.Refresh()
            if ($svc.Status -ne 'Stopped') {
                Stop-Service -Name $Name -Force -ErrorAction Stop
                Write-Log ("Service stopped: {0}" -f $Name)
            }
        } catch {
            Write-Log ("Failed to stop service {0}: {1}" -f $Name, $_.Exception.Message)
        }
    }
}

function Disable-OptionalFeatureIfPresent {
    param([string]$FeatureName)
    try {
        $feature = Get-WindowsOptionalFeature -Online -FeatureName $FeatureName -ErrorAction SilentlyContinue
        if ($feature -and $feature.State -eq 'Enabled') {
            Disable-WindowsOptionalFeature -Online -FeatureName $FeatureName -NoRestart -ErrorAction Stop | Out-Null
            Write-Log ("Windows feature disabled: {0}" -f $FeatureName)
        } elseif ($feature) {
            Write-Log ("Windows feature already disabled: {0}" -f $FeatureName)
        } else {
            Write-Log ("Windows feature not found: {0}" -f $FeatureName)
        }
    } catch {
        Write-Log ("Failed to process feature {0}: {1}" -f $FeatureName, $_.Exception.Message)
    }
}

function Remove-BuiltInAppSafe {
    param([string]$Mask)

    try {
        $pkgs = Get-AppxPackage -AllUsers | Where-Object { $_.Name -like $Mask }
        foreach ($pkg in $pkgs) {
            try {
                Remove-AppxPackage -Package $pkg.PackageFullName -AllUsers -ErrorAction Stop
                Write-Log ("Removed Appx from profiles: {0}" -f $pkg.Name)
            } catch {
                Write-Log ("Failed to remove Appx from profiles {0}: {1}" -f $pkg.Name, $_.Exception.Message)
            }
        }
    } catch {
        Write-Log ("Failed reading Appx {0}: {1}" -f $Mask, $_.Exception.Message)
    }

    try {
        $prov = Get-AppxProvisionedPackage -Online | Where-Object { $_.DisplayName -like $Mask }
        foreach ($p in $prov) {
            try {
                Remove-AppxProvisionedPackage -Online -PackageName $p.PackageName -ErrorAction Stop | Out-Null
                Write-Log ("Removed provisioned Appx: {0}" -f $p.DisplayName)
            } catch {
                Write-Log ("Failed to remove provisioned Appx {0}: {1}" -f $p.DisplayName, $_.Exception.Message)
            }
        }
    } catch {
        Write-Log ("Failed reading provisioned Appx {0}: {1}" -f $Mask, $_.Exception.Message)
    }
}

function Disable-RunValueIfExists {
    param(
        [string]$Path,
        [string]$Name
    )
    try {
        if (Test-Path $Path) {
            $item = Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue
            if ($null -ne $item) {
                Remove-ItemProperty -Path $Path -Name $Name -ErrorAction Stop
                Write-Log ("Startup entry removed: {0} :: {1}" -f $Path, $Name)
            } else {
                Write-Log ("Startup entry not present: {0} :: {1}" -f $Path, $Name)
            }
        } else {
            Write-Log ("Startup path not present: {0}" -f $Path)
        }
    } catch {
        Write-Log ("Failed to disable startup entry {0}: {1}" -f $Name, $_.Exception.Message)
    }
}

Ensure-Admin

$BaseDir = 'C:\OfficeLite'
if (-not (Test-Path $BaseDir)) {
    New-Item -Path $BaseDir -ItemType Directory -Force | Out-Null
}
$script:LogFile = Join-Path $BaseDir ("optimize_{0}.log" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
$script:ServiceStateFile = Join-Path $BaseDir 'service_state_before.json'

Write-Log '=== Office PC optimization started ==='
Write-Log ("Computer: {0}" -f $env:COMPUTERNAME)
Write-Log ("User: {0}" -f $env:USERNAME)

$servicesToBackup = @(
    'WSearch',
    'XblAuthManager',
    'XblGameSave',
    'XboxNetApiSvc',
    'XboxGipSvc',
    'MapsBroker',
    'Fax',
    'WMPNetworkSvc',
    'RemoteRegistry',
    'DiagTrack',
    'WerSvc'
)
Save-ServiceState -Names $servicesToBackup

if ($CreateRestorePoint) {
    try {
        Enable-ComputerRestore -Drive 'C:\' -ErrorAction SilentlyContinue | Out-Null
        Checkpoint-Computer -Description 'Before_OfficeLite_Optimization' -RestorePointType 'MODIFY_SETTINGS' | Out-Null
        Write-Log 'Restore point created'
    } catch {
        Write-Log ("Failed to create restore point: {0}" -f $_.Exception.Message)
    }
}

if ($SetHighPerformancePowerPlan) {
    Invoke-NativeChecked -FilePath 'powercfg.exe' -Arguments @('/setactive', 'SCHEME_MIN') -SuccessMessage 'High performance power plan enabled' -FailurePrefix 'Failed to enable High performance plan' | Out-Null
}

if ($DisableHibernate) {
    Invoke-NativeChecked -FilePath 'powercfg.exe' -Arguments @('/hibernate', 'off') -SuccessMessage 'Hibernate disabled' -FailurePrefix 'Failed to disable hibernate' | Out-Null
}

if ($DisableSearch) {
    Set-ServiceStartupSafely -Name 'WSearch' -StartupType Disabled -StopNow
}

Set-ServiceStartupSafely -Name 'XblAuthManager' -StartupType Disabled -StopNow
Set-ServiceStartupSafely -Name 'XblGameSave' -StartupType Disabled -StopNow
Set-ServiceStartupSafely -Name 'XboxNetApiSvc' -StartupType Disabled -StopNow
Set-ServiceStartupSafely -Name 'XboxGipSvc' -StartupType Disabled -StopNow
Set-ServiceStartupSafely -Name 'MapsBroker' -StartupType Disabled -StopNow
Set-ServiceStartupSafely -Name 'Fax' -StartupType Disabled -StopNow
Set-ServiceStartupSafely -Name 'WMPNetworkSvc' -StartupType Disabled -StopNow
Set-ServiceStartupSafely -Name 'RemoteRegistry' -StartupType Disabled -StopNow
Set-ServiceStartupSafely -Name 'DiagTrack' -StartupType Disabled -StopNow
Set-ServiceStartupSafely -Name 'WerSvc' -StartupType Manual -StopNow

$optionalFeatures = @(
    'SMB1Protocol',
    'WorkFolders-Client',
    'FaxServicesClientPackage',
    'LegacyComponents',
    'MicrosoftWindowsPowerShellV2',
    'MicrosoftWindowsPowerShellV2Root',
    'TFTP',
    'TelnetClient'
)
foreach ($feature in $optionalFeatures) {
    Disable-OptionalFeatureIfPresent -FeatureName $feature
}

if ($ApplyCurrentUserTweaks) {
    Write-Log 'Applying current-user tweaks'
    Set-RegValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' -Name 'SubscribedContent-338388Enabled' -Value '0'
    Set-RegValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' -Name 'SubscribedContent-338389Enabled' -Value '0'
    Set-RegValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' -Name 'SubscribedContent-353698Enabled' -Value '0'
    Set-RegValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' -Name 'SoftLandingEnabled' -Value '0'
    Set-RegValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' -Name 'TaskbarDa' -Value '0'
    Set-RegValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' -Name 'TaskbarMn' -Value '0'
    Set-RegValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name 'EnableTransparency' -Value '0'
    Set-RegValueSafe -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' -Name 'VisualFXSetting' -Value '2'
}

if ($DisableOneDriveStartup) {
    Disable-RunValueIfExists -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'OneDrive'
    Disable-RunValueIfExists -Path 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'OneDrive'
}

if ($RemoveBuiltInApps) {
    $appMasks = @(
        'Microsoft.BingNews',
        'Microsoft.GetHelp',
        'Microsoft.Getstarted',
        'Microsoft.MicrosoftSolitaireCollection',
        'Microsoft.People',
        'Microsoft.SkypeApp',
        'Microsoft.Xbox*',
        'Microsoft.ZuneMusic',
        'Microsoft.ZuneVideo',
        'Microsoft.MixedReality.Portal',
        'Clipchamp.Clipchamp',
        'Microsoft.YourPhone',
        'Microsoft.MicrosoftOfficeHub',
        'Microsoft.Todos',
        'Microsoft.PowerAutomateDesktop'
    )

    foreach ($mask in $appMasks) {
        Remove-BuiltInAppSafe -Mask $mask
    }
}

Write-Log 'Optimization completed. Reboot is recommended.'
Write-Log 'Safe list preserved: Print Spooler, crypto services, network, certificates, RPC, Windows Installer.'
exit 0
