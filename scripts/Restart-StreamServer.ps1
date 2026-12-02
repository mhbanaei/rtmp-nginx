# Restart the Restream 42 server (RTMP 1935 + HLS 8080 + panel 9998).
#
# There is no nginx config to reload: the streaming server is the Node process
# that owns port 9998. A "reload" therefore means a controlled restart, which
# drops the current OBS publish for a few seconds (OBS reconnects on its own when
# "Reconnect" is enabled in OBS Settings -> Stream).
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Restart-StreamServer.ps1
#   ... -File scripts\Restart-StreamServer.ps1 -IfDown      (start only if stopped)
#   ... -File scripts\Restart-StreamServer.ps1 -Force       (skip the confirmation prompt)

param(
    [switch]$IfDown,
    [switch]$Force
)

. "$PSScriptRoot\Common.ps1"

$existing = Get-ListenerProcess -Port $script:PanelPort

if ($existing -and $existing.ProcessName -ne 'node') {
    throw ("Port {0} is owned by {1} (pid {2}), not the streaming server. Refusing to touch it." -f $script:PanelPort, $existing.ProcessName, $existing.Id)
}

if ($existing -and $IfDown) {
    Write-Host ("Server already running on port {0} (pid {1})." -f $script:PanelPort, $existing.Id)
    exit 0
}

if ($existing -and -not $Force) {
    $answer = Read-Host ("Restarting stops the live publish for a few seconds. Continue? [y/N]")
    if ($answer -notmatch '^(y|yes)$') {
        Write-Host 'Aborted.'
        exit 0
    }
}

if ($existing) {
    Write-Host ("Stopping node pid {0}..." -f $existing.Id)
    Stop-Process -Id $existing.Id -Force
    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-TcpPort -Port $script:PanelPort -TimeoutMs 500)) { break }
        Start-Sleep -Milliseconds 300
    }
    if (Test-TcpPort -Port $script:PanelPort -TimeoutMs 500) {
        throw ("Port {0} is still in use; stop the process manually." -f $script:PanelPort)
    }
}

# Make sure no orphaned relay/muxer ffmpeg keeps writing to destinations.
$ffmpeg = @(Get-Process -Name ffmpeg -ErrorAction SilentlyContinue)
if ($ffmpeg.Count -gt 0) {
    Write-Host ("Cleaning up {0} orphaned ffmpeg process(es)..." -f $ffmpeg.Count)
    $ffmpeg | Stop-Process -Force -ErrorAction SilentlyContinue
}

# Some desktop tooling injects NODE_OPTIONS shims (for example a loopback-only
# preload) through the parent shell. Clear it so the RTMP/HLS listeners bind to
# every interface and stay reachable from OBS, VLC and remote viewers.
$env:NODE_OPTIONS = $null

New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null
$stdout = Join-Path $script:LogDir 'server.log'
$stderr = Join-Path $script:LogDir 'server.err.log'

Write-Host ('Starting: node server/index.js  (logs: {0})' -f $stdout)

# Win32_Process.Create fully detaches the server: it keeps running after this
# script (and its console) exits, and it never shares this shell's handles.
# Forward streaming settings from this shell to the detached server process.
$envNames = @(
    'PORT', 'RTMP_PORT', 'HLS_PORT', 'RTMP_APP', 'RESTREAM_DATA', 'FFMPEG_PATH',
    'PYTHON_PATH', 'VIEWER_PASSWORD', 'HLS_MEDIA_DIR', 'HLS_SEGMENT_SECONDS', 'HLS_PLAYLIST_SIZE'
)
$envPrefix = ''
foreach ($name in $envNames) {
    $value = [Environment]::GetEnvironmentVariable($name)
    if ($value) { $envPrefix += ('set "{0}={1}" && ' -f $name, $value) }
}

$commandLine = 'cmd.exe /c "{0}set NODE_OPTIONS= && node server/index.js 1>>"{1}" 2>>"{2}""' -f $envPrefix, $stdout, $stderr
$createArgs = @{
    CommandLine      = $commandLine
    CurrentDirectory = $script:ProjectRoot
}
$created = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments $createArgs
if ($created.ReturnValue -ne 0) {
    throw ("Failed to start the server (Win32_Process.Create returned {0})." -f $created.ReturnValue)
}

$deadline = (Get-Date).AddSeconds(30)
$healthy = $false
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500
    $health = Invoke-JsonApi -Url ("http://127.0.0.1:{0}/api/health" -f $script:PanelPort)
    if ($health -and $health.ok) { $healthy = $true; break }
}

if (-not $healthy) {
    Write-Host 'Server did not become healthy. Last log lines:' -ForegroundColor Red
    if (Test-Path -LiteralPath $stdout) { Get-Content -LiteralPath $stdout -Tail 25 }
    if (Test-Path -LiteralPath $stderr) { Get-Content -LiteralPath $stderr -Tail 25 }
    exit 1
}

$listener = Get-ListenerProcess -Port $script:PanelPort
Write-Host 'Server is healthy.' -ForegroundColor Green
if ($listener) {
    Write-Host ("PID {0}" -f $listener.Id)
    $listener.Id | Set-Content -LiteralPath (Join-Path $script:ProjectRoot 'data\server.pid')
}
Write-Host ("Panel: http://127.0.0.1:{0}   RTMP: {1}   HLS: http://127.0.0.1:{2}/" -f $script:PanelPort, $script:RtmpPort, $script:HlsPort)
