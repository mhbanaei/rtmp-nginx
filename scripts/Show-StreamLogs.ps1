# Show or follow the streaming server log.
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Show-StreamLogs.ps1
#   ... -File scripts\Show-StreamLogs.ps1 -Tail 200
#   ... -File scripts\Show-StreamLogs.ps1 -Follow
#   ... -File scripts\Show-StreamLogs.ps1 -Filter 'hls|reject'

param(
    [int]$Tail = 80,
    [switch]$Follow,
    [string]$Filter
)

. "$PSScriptRoot\Common.ps1"

$files = @()
$stdout = Join-Path $script:LogDir 'server.log'
$stderr = Join-Path $script:LogDir 'server.err.log'
foreach ($f in @($stdout, $stderr)) {
    if (Test-Path -LiteralPath $f) { $files += $f }
}

if ($files.Count -eq 0) {
    Write-Host ("No log files yet in {0}." -f $script:LogDir)
    Write-Host 'Start the server with scripts\Restart-StreamServer.ps1 so it logs to files.'
    exit 0
}

function Show-Lines {
    param([string]$Path, [int]$Count, [string]$Pattern)
    Write-Host ('--- ' + $Path + ' ---') -ForegroundColor Cyan
    $lines = Get-Content -LiteralPath $Path -Tail $Count -ErrorAction SilentlyContinue
    if ($Pattern) {
        $lines = $lines | Where-Object { $_ -match $Pattern }
    }
    if ($lines) { $lines } else { Write-Host '(no matching lines)' }
}

foreach ($f in $files) { Show-Lines -Path $f -Count $Tail -Pattern $Filter }

if ($Follow) {
    Write-Host 'Following (Ctrl+C to stop)...' -ForegroundColor DarkGray
    Get-Content -LiteralPath $stdout -Tail 1 -Wait
}
