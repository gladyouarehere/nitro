$ErrorActionPreference = "Stop"

$ZigVersion = "0.17.0"
$ZigArchive = "zig-x86_64-windows-$ZigVersion.zip"
$ZigSha256 = "b5663f69581dcf391293fbf16c06cb80d81d806545ce618b4d0bab7f0eb8c428"
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$DownloadDir = Join-Path $Root ".downloads"
$ToolsDir = Join-Path $Root ".tools"
$ArchivePath = Join-Path $DownloadDir $ZigArchive
$ZigDir = Join-Path $ToolsDir "zig-x86_64-windows-$ZigVersion"
$ZigExe = Join-Path $ZigDir "zig.exe"

if (-not (Test-Path -LiteralPath $ZigExe)) {
    New-Item -ItemType Directory -Force -Path $DownloadDir, $ToolsDir | Out-Null
    if (-not (Test-Path -LiteralPath $ArchivePath)) {
        $Url = "https://ziglang.org/download/$ZigVersion/$ZigArchive"
        Write-Host "Downloading pinned Zig $ZigVersion..."
        Invoke-WebRequest -Uri $Url -OutFile $ArchivePath
    }

    $ActualSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $ArchivePath).Hash.ToLowerInvariant()
    if ($ActualSha256 -ne $ZigSha256) {
        throw "Zig archive SHA-256 mismatch. Delete '$ArchivePath' and try again."
    }
    Expand-Archive -LiteralPath $ArchivePath -DestinationPath $ToolsDir -Force
}

& $ZigExe build @args
exit $LASTEXITCODE
