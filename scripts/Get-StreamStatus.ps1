# Server status: processes, ports, live streams, HLS output and firewall rules.
# Usage:  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Get-StreamStatus.ps1

. "$PSScriptRoot\Common.ps1"

function Line { param([string]$Text) Write-Host $Text }

Line '=== Restream 42 / RTMP + HLS status ==='
Line ("Time: {0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))

$health = Invoke-JsonApi -Url ("http://127.0.0.1:{0}/api/health" -f $script:PanelPort)
$panelProc = Get-ListenerProcess -Port $script:PanelPort
Line ''
Line '--- Processes / listeners ---'
if ($panelProc) {
    Line ("Panel  {0}/tcp : {1} (pid {2})" -f $script:PanelPort, $panelProc.ProcessName, $panelProc.Id)
} else {
    Line ("Panel  {0}/tcp : NOT LISTENING" -f $script:PanelPort)
}
$rtmpProc = Get-ListenerProcess -Port $script:RtmpPort
if ($rtmpProc) {
    Line ("RTMP   {0}/tcp : {1} (pid {2})" -f $script:RtmpPort, $rtmpProc.ProcessName, $rtmpProc.Id)
} else {
    Line ("RTMP   {0}/tcp : NOT LISTENING" -f $script:RtmpPort)
}
$hlsProc = Get-ListenerProcess -Port $script:HlsPort
if ($hlsProc) {
    Line ("HLS    {0}/tcp : {1} (pid {2})" -f $script:HlsPort, $hlsProc.ProcessName, $hlsProc.Id)
} else {
    Line ("HLS    {0}/tcp : NOT LISTENING" -f $script:HlsPort)
}
$ffmpegCount = @(Get-Process -Name ffmpeg -ErrorAction SilentlyContinue).Count
Line ("ffmpeg processes (relays + HLS muxers): {0}" -f $ffmpegCount)

Line ''
Line '--- API health ---'
if ($health) {
    Line ("ok={0}  RTMP port={1}  live publishers={2}  relay jobs={3}" -f $health.ok, $health.ingest.port, $health.live, $health.relays)
    Line ("HLS muxers={0}  HLS HTTP running={1}  viewer password={2}" -f $health.hls.muxers, $health.hls.running, $health.viewerPassword)
    Line ("External relaying enabled: {0}" -f $health.relaysEnabled)
} else {
    Line 'Panel API did not answer (server not running or wrong PORT).'
}

Line ''
Line '--- Accounts ---'
try {
    $db = Get-StreamDb
    foreach ($u in @($db.users)) {
        $state = 'offline'
        if ($u.liveSince) { $state = 'LIVE since ' + $u.liveSince }
        Line ("{0,-14} status={1,-9} role={2,-6} {3}" -f $u.username, $u.status, $u.role, $state)
    }
} catch {
    Line ("Cannot read db.json: {0}" -f $_.Exception.Message)
}

Line ''
Line '--- HLS output (media directory) ---'
$mediaDir = Join-Path $script:ProjectRoot 'media'
if (Test-Path -LiteralPath $mediaDir) {
    $dirs = @(Get-ChildItem -LiteralPath $mediaDir -Directory -ErrorAction SilentlyContinue)
    if ($dirs.Count -eq 0) { Line 'empty (no active streams)' }
    foreach ($d in $dirs) {
        $segments = @(Get-ChildItem -LiteralPath $d.FullName -Filter '*.ts' -ErrorAction SilentlyContinue)
        $playlist = Test-Path -LiteralPath (Join-Path $d.FullName 'index.m3u8')
        $mb = 0
        if ($segments.Count -gt 0) {
            $mb = [math]::Round((($segments | Measure-Object -Property Length -Sum).Sum / 1MB), 1)
        }
        $label = $d.Name.Substring(0, [Math]::Min(6, $d.Name.Length)) + '...'
        Line ("stream {0}: playlist={1} segments={2} ({3} MB)" -f $label, $playlist, $segments.Count, $mb)
    }
} else {
    Line 'media directory not created yet'
}

Line ''
Line '--- Firewall (inbound allow rules covering 1935 / 8080) ---'
$allRules = @(Get-NetFirewallRule -Direction Inbound -Enabled True -Action Allow -ErrorAction SilentlyContinue)
$found = 0
foreach ($rule in $allRules) {
    $ports = @(($rule | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue).LocalPort)
    if ($ports -contains '8080' -or $ports -contains '1935') {
        $found += 1
        Line ("{0,-42} ports: {1}" -f $rule.DisplayName, ($ports -join ','))
    }
}
if ($found -eq 0) {
    Line 'No inbound allow rule for 1935 or 8080. Remote OBS/VLC/browser access will be blocked.'
}
