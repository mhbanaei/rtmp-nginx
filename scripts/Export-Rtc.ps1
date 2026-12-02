# Rebuild the RTC ("ready to commit") folder: a clean, secret-free copy of this
# project that can be committed and pushed to a public repository.
#
# Only source, assets and documentation are copied. Database (data\db.json with
# stream keys), logs, HLS output, local backups, node_modules and tool state are
# never included, and the script aborts if a live stream key shows up anywhere.
#
# An existing .git inside RTC is preserved, so RTC can stay its own repository
# and only needs a commit/push after each export.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Export-Rtc.ps1
#   ... -File scripts\Export-Rtc.ps1 -Destination D:\publish\restream42
#   npm run release

param(
    [string]$Destination
)

$ErrorActionPreference = 'Stop'

$projectRoot = Split-Path -Parent $PSScriptRoot
if (-not $Destination) { $Destination = Join-Path $projectRoot 'RTC' }
$Destination = [System.IO.Path]::GetFullPath($Destination)

if ($Destination -eq [System.IO.Path]::GetFullPath($projectRoot)) {
    throw 'The RTC destination must be a subfolder, not the project root.'
}

# Whitelist. Anything not listed here (data/, media/, backups/, node_modules/,
# .runtime/, .freebuff/, logs) never reaches the publishable copy.
$files = @('README.md', 'package.json', 'package-lock.json', 'start.bat', 'cli.js', 'aparat_push.py', '.gitignore')
$dirs = @('server', 'public', 'scripts', 'docs')

New-Item -ItemType Directory -Force -Path $Destination | Out-Null
Get-ChildItem -LiteralPath $Destination -Force |
    Where-Object { $_.Name -ne '.git' } |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force }

foreach ($name in $files) {
    $source = Join-Path $projectRoot $name
    if (Test-Path -LiteralPath $source) {
        Copy-Item -LiteralPath $source -Destination $Destination -Force
    }
}
foreach ($name in $dirs) {
    $source = Join-Path $projectRoot $name
    if (Test-Path -LiteralPath $source) {
        Copy-Item -LiteralPath $source -Destination $Destination -Recurse -Force
    }
}

# Safety net: no stream key may ever reach a publishable folder.
$secrets = @()
$dbPath = Join-Path $projectRoot 'data\db.json'
if (Test-Path -LiteralPath $dbPath) {
    $db = Get-Content -Raw -LiteralPath $dbPath | ConvertFrom-Json
    foreach ($user in @($db.users)) {
        if ($user.streamKey) { $secrets += $user.streamKey }
        foreach ($dest in @($user.destinations)) {
            if ($dest.streamKey) { $secrets += $dest.streamKey }
        }
    }
}

$publishedFiles = Get-ChildItem -LiteralPath $Destination -Recurse -File -Force |
    Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' }
foreach ($secret in ($secrets | Where-Object { $_ } | Select-Object -Unique)) {
    $hit = $publishedFiles |
        Select-String -SimpleMatch -Pattern $secret -List -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($hit) {
        throw ("A stream key was found in {0}. Aborting before this can be committed." -f $hit.Path)
    }
}

$gitDir = Join-Path $Destination '.git'
if (-not (Test-Path -LiteralPath $gitDir)) {
    git -C $Destination init -q
}

$fileCount = ($publishedFiles | Measure-Object).Count
Write-Host ("RTC refreshed: {0} ({1} files, no database, logs or stream keys)" -f $Destination, $fileCount) -ForegroundColor Green
Write-Host 'Publish it with:'
Write-Host ("  git -C `"{0}`" add -A" -f $Destination)
Write-Host ("  git -C `"{0}`" commit -m `"update`"" -f $Destination)
Write-Host ("  git -C `"{0}`" push" -f $Destination)
