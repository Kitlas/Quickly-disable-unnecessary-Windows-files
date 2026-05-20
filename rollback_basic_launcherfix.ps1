[CmdletBinding()]
param()

$ErrorActionPreference = 'Continue'
$BaseDir = 'C:\OfficeLite'
$StateFile = Join-Path $BaseDir 'service_state_before.json'

if (-not (Test-Path $StateFile)) {
    Write-Host 'service_state_before.json not found. Nothing to restore.'
    exit 1
}

$state = Get-Content $StateFile -Raw | ConvertFrom-Json
foreach ($svc in $state) {
    try {
        $startup = switch ($svc.StartMode) {
            'Auto' { 'Automatic' }
            'Manual' { 'Manual' }
            'Disabled' { 'Disabled' }
            Default { 'Manual' }
        }
        Set-Service -Name $svc.Name -StartupType $startup -ErrorAction Stop
        Write-Host ("Restored startup type: {0} -> {1}" -f $svc.Name, $startup)
    } catch {
        Write-Host ("Failed to restore startup type for {0}: {1}" -f $svc.Name, $_.Exception.Message)
    }
}

try {
    & powercfg.exe /hibernate on | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Write-Host 'Hibernate re-enabled'
    } else {
        Write-Host 'Could not re-enable hibernate automatically'
    }
} catch {
    Write-Host ("Failed to re-enable hibernate: {0}" -f $_.Exception.Message)
}

Write-Host 'Rollback completed. Reboot is recommended.'
