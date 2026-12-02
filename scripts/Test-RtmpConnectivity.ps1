# RTMP connectivity test: TCP reachability on 1935 plus an optional real play test.
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Test-RtmpConnectivity.ps1
#   ... -File scripts\Test-RtmpConnectivity.ps1 -Play -Username 042
#   ... -File scripts\Test-RtmpConnectivity.ps1 -Play -HostName v42.ir
# The stream key is read from db.json and is never printed.

param(
    [string]$Username,
    [string]$HostName = '127.0.0.1',
    [switch]$Play
)

. "$PSScriptRoot\Common.ps1"

Write-Host '=== RTMP connectivity ==='
Write-Host ("Target: rtmp://{0}:{1} (app: {2})" -f $HostName, $script:RtmpPort, $(if ($env:RTMP_APP) { $env:RTMP_APP } else { 'live' }))

$tcp = Test-TcpPort -HostName $HostName -Port $script:RtmpPort
if ($tcp) {
    Write-Host ("TCP {0}:{1} : OPEN" -f $HostName, $script:RtmpPort) -ForegroundColor Green
} else {
    Write-Host ("TCP {0}:{1} : CLOSED or filtered" -f $HostName, $script:RtmpPort) -ForegroundColor Red
    exit 1
}

if (-not $Play) {
    Write-Host 'Publish/playback not tested (use -Play).'
    exit 0
}

$url = Get-RtmpUrl -Username $Username -HostName $HostName
Write-Host 'Playing stream for up to 12 seconds...'

$out = Join-Path $env:TEMP ("r42-rtmp-{0}.out" -f ([guid]::NewGuid().ToString('N')))
$err = Join-Path $env:TEMP ("r42-rtmp-{0}.err" -f ([guid]::NewGuid().ToString('N')))

$ffArgs = @(
    '-v', 'error',
    '-rtmp_live', 'live',
    '-show_entries', 'stream=codec_type,codec_name,width,height',
    '-of', 'default=noprint_wrappers=1',
    $url
)
$proc = Start-Process -FilePath 'ffprobe' -ArgumentList $ffArgs -NoNewWindow -PassThru `
    -RedirectStandardOutput $out -RedirectStandardError $err
$finished = $proc.WaitForExit(12000)
if (-not $finished) {
    try { $proc.Kill() } catch { }
}

$stdout = if (Test-Path -LiteralPath $out) { Get-Content -Raw -LiteralPath $out } else { '' }
$stderr = if (Test-Path -LiteralPath $err) { Get-Content -Raw -LiteralPath $err } else { '' }
Remove-Item -LiteralPath $out, $err -ErrorAction SilentlyContinue

if ($stdout -and $stdout.Trim()) {
    Write-Host 'RTMP PLAYBACK OK' -ForegroundColor Green
    Write-Host $stdout.Trim()
    exit 0
}

Write-Host 'RTMP playback produced no stream.' -ForegroundColor Yellow
if ($stderr -and $stderr.Trim()) { Write-Host 'Details:' $stderr.Trim() }
Write-Host 'Either nobody is publishing, or the key belongs to an unapproved account.'
exit 2
