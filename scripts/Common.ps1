# Shared helpers for the Restream 42 management scripts.
# The stream key is read from data\db.json and is never printed by these tools.

$ErrorActionPreference = 'Stop'

$script:ProjectRoot = Split-Path -Parent $PSScriptRoot
$script:DbPath      = Join-Path $script:ProjectRoot 'data\db.json'
$script:LogDir      = Join-Path $script:ProjectRoot 'data\logs'

# The server ignores PORT=0 and falls back to 9998, so only accept positive values here.
function Resolve-Port {
    param([string]$Name, [int]$Default)
    $raw = [Environment]::GetEnvironmentVariable($Name)
    if ($raw) {
        $parsed = 0
        if ([int]::TryParse($raw, [ref]$parsed) -and $parsed -gt 0) { return $parsed }
    }
    return $Default
}

$script:PanelPort = Resolve-Port 'PORT' 9998
$script:HlsPort   = Resolve-Port 'HLS_PORT' 8080
$script:RtmpPort  = Resolve-Port 'RTMP_PORT' 1935

function Get-StreamDb {
    if (-not (Test-Path -LiteralPath $script:DbPath)) {
        throw "Database not found: $script:DbPath"
    }
    Get-Content -Raw -LiteralPath $script:DbPath | ConvertFrom-Json
}

<#
    Returns a user record from db.json.
    -Username selects the account explicitly; otherwise the account that is live
    right now is used, and failing that the first approved account.
#>
function Get-StreamUser {
    param([string]$Username)

    $db = Get-StreamDb
    $users = @($db.users)

    if ($Username) {
        $match = $users | Where-Object { $_.username -eq $Username } | Select-Object -First 1
        if (-not $match) { throw "No account named '$Username' in db.json" }
        return $match
    }

    $live = $users | Where-Object { $_.liveSince } | Select-Object -First 1
    if ($live) { return $live }

    $approved = $users | Where-Object { $_.status -eq 'approved' } | Select-Object -First 1
    if ($approved) { return $approved }

    throw 'No account found in db.json'
}

function Get-RtmpUrl {
    param([string]$Username, [string]$HostName = '127.0.0.1')
    $user = Get-StreamUser -Username $Username
    $app = if ($env:RTMP_APP) { $env:RTMP_APP } else { 'live' }
    "rtmp://${HostName}:$script:RtmpPort/$app/$($user.streamKey)"
}

function Get-HlsUrl {
    param([string]$Username, [string]$HostName = '127.0.0.1')
    $user = Get-StreamUser -Username $Username
    "http://${HostName}:$script:HlsPort/hls/$($user.streamKey).m3u8"
}

function Test-TcpPort {
    param([string]$HostName = '127.0.0.1', [int]$Port, [int]$TimeoutMs = 2000)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $task = $client.ConnectAsync($HostName, $Port)
        if (-not $task.Wait($TimeoutMs)) { return $false }
        return $client.Connected
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Get-ListenerProcess {
    param([int]$Port)
    try {
        $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop |
            Select-Object -First 1
        if (-not $conn) { return $null }
        return Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
    } catch {
        return $null
    }
}

function Invoke-JsonApi {
    param([string]$Url, [int]$TimeoutSec = 5)
    try {
        return Invoke-RestMethod -Uri $Url -TimeoutSec $TimeoutSec -UseBasicParsing
    } catch {
        return $null
    }
}
