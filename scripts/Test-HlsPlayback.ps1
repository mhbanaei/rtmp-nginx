# HLS playback test: playlist, segments and a real decode check.
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Test-HlsPlayback.ps1
#   ... -File scripts\Test-HlsPlayback.ps1 -Username 042
#   ... -File scripts\Test-HlsPlayback.ps1 -HostName v42.ir -Decode
# The stream key never appears in the output.

param(
    [string]$Username,
    [string]$HostName = '127.0.0.1',
    [switch]$Decode
)

. "$PSScriptRoot\Common.ps1"

Write-Host '=== HLS playback ==='

if (-not (Test-TcpPort -HostName $HostName -Port $script:HlsPort)) {
    Write-Host ("TCP {0}:{1} : CLOSED" -f $HostName, $script:HlsPort) -ForegroundColor Red
    exit 1
}
Write-Host ("TCP {0}:{1} : OPEN" -f $HostName, $script:HlsPort) -ForegroundColor Green

$url = Get-HlsUrl -Username $Username -HostName $HostName
Write-Host ("Playlist URL: http://{0}:{1}/hls/<STREAM_KEY>.m3u8" -f $HostName, $script:HlsPort)

try {
    $response = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 8
} catch {
    Write-Host ("Playlist request failed: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
    Write-Host 'If 404 "stream is starting", the publisher just connected; retry in a few seconds.'
    exit 2
}

if ($response.Content -notmatch '#EXTM3U') {
    Write-Host 'Response is not an HLS playlist.' -ForegroundColor Red
    exit 2
}

$segments = @([regex]::Matches($response.Content, '(?m)^seg_\d+\.ts$')).Count
$targetDuration = ([regex]::Match($response.Content, '#EXT-X-TARGETDURATION:(\d+)')).Groups[1].Value
Write-Host ("Playlist OK: {0} segments, target duration {1}s" -f $segments, $targetDuration) -ForegroundColor Green

if ($segments -gt 0) {
    $base = $url.Substring(0, $url.LastIndexOf('/') + 1)
    $firstSeg = $base + ([regex]::Match($response.Content, '(?m)^seg_\d+\.ts$')).Value
    try {
        $seg = Invoke-WebRequest -Uri $firstSeg -UseBasicParsing -TimeoutSec 8
        Write-Host ("Segment fetch OK: {0} bytes, content-type {1}" -f $seg.RawContentLength, $seg.Headers['Content-Type']) -ForegroundColor Green
    } catch {
        Write-Host ("Segment fetch failed: {0}" -f $_.Exception.Message) -ForegroundColor Red
        exit 3
    }
}

if ($Decode) {
    Write-Host 'Decoding 3 seconds with ffmpeg...'
    $out = Join-Path $env:TEMP ("r42-hls-{0}.out" -f ([guid]::NewGuid().ToString('N')))
    $err = Join-Path $env:TEMP ("r42-hls-{0}.err" -f ([guid]::NewGuid().ToString('N')))
    $ffArgs = @('-hide_banner', '-v', 'error', '-t', '3', '-i', $url, '-f', 'null', '-')
    $proc = Start-Process -FilePath 'ffmpeg' -ArgumentList $ffArgs -NoNewWindow -PassThru `
        -RedirectStandardOutput $out -RedirectStandardError $err
    $finished = $proc.WaitForExit(20000)
    if (-not $finished) { try { $proc.Kill() } catch { } }
    $errText = if (Test-Path -LiteralPath $err) { Get-Content -Raw -LiteralPath $err } else { '' }
    Remove-Item -LiteralPath $out, $err -ErrorAction SilentlyContinue
    if ($finished -and $proc.ExitCode -eq 0) {
        Write-Host 'HLS DECODE OK' -ForegroundColor Green
        exit 0
    }
    Write-Host ('Decode reported problems: ' + $errText.Trim()) -ForegroundColor Yellow
    exit 4
}

exit 0
