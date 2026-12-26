<#
.SYNOPSIS
    Builds release binary, portable ZIP, and Windows installer EXE cleanly from source.
.NOTES
    Outputs are placed in ./dist/ (ignored by git) and never touch user data folders.
#>
param(
    [string]$MsysBin = "C:\msys64\ucrt64\bin",
    [string]$ExtensionsDir = ""
)

$ErrorActionPreference = "Stop"
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
python (Join-Path $RepoRoot "scripts/sync-version.py")
if ($LASTEXITCODE -ne 0) { throw "Version sync failed" }
$DistDir = Join-Path $RepoRoot "dist"
$Version = (Select-String -Path (Join-Path $RepoRoot "Cargo.toml") -Pattern '^version\s*=\s*"([^"]+)"' | Select-Object -First 1).Matches.Groups[1].Value

if (Test-Path $MsysBin) {
    $env:PATH = "$MsysBin;$env:PATH"
}

Write-Host "==> Building release binary (v$Version)..." -ForegroundColor Cyan
Push-Location $RepoRoot
$ErrorActionPreference = "Continue"
cargo build --release --locked
$buildEc = $LASTEXITCODE
$ErrorActionPreference = "Stop"
Pop-Location
if ($buildEc -ne 0) { throw "cargo build --release failed ($buildEc)" }

$ExePath = Join-Path $RepoRoot "target\release\ytm-rs.exe"
$WvLoader = Get-ChildItem (Join-Path $RepoRoot "target\release\build") -Recurse -Filter WebView2Loader.dll | Where-Object {
    $b = [IO.File]::ReadAllBytes($_.FullName)
    $pe = [BitConverter]::ToInt32($b, 0x3C)
    [BitConverter]::ToUInt16($b, $pe + 4) -eq 0x8664
} | Select-Object -First 1
if (-not $WvLoader) { throw "x64 WebView2Loader.dll (PE 0x8664) not found" }

$StagePort = Join-Path $DistDir "_stage_portable"
$StagePay  = Join-Path $DistDir "_stage_payload"
Remove-Item $StagePort, $StagePay -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Path $StagePort, $StagePay -Force | Out-Null

Copy-Item $ExePath (Join-Path $StagePort "ytm-rs.exe") -Force
Copy-Item $ExePath (Join-Path $StagePay "ytm-rs.exe") -Force
Copy-Item $WvLoader.FullName (Join-Path $StagePort "WebView2Loader.dll") -Force
Copy-Item $WvLoader.FullName (Join-Path $StagePay "WebView2Loader.dll") -Force

foreach ($dll in @("libgcc_s_seh-1.dll", "libstdc++-6.dll", "libwinpthread-1.dll")) {
    $srcDll = Join-Path $MsysBin $dll
    if (Test-Path $srcDll) {
        Copy-Item $srcDll (Join-Path $StagePort $dll) -Force
        Copy-Item $srcDll (Join-Path $StagePay $dll) -Force
    }
}

$portableNote = "Spotube portable: its data (settings, extensions, cache) lives in the data folder beside this file."
[IO.File]::WriteAllText((Join-Path $StagePort "portable.txt"), $portableNote, (New-Object Text.UTF8Encoding($false)))

if ($ExtensionsDir -and (Test-Path $ExtensionsDir)) {
    Get-ChildItem $ExtensionsDir -Directory | Where-Object {
        (Test-Path (Join-Path $_.FullName "manifest.json")) -or (Test-Path (Join-Path $_.FullName "main.js"))
    } | ForEach-Object {
        $id = $_.Name
        $dstPort = Join-Path $StagePort "data\extensions\$id"
        $dstPay  = Join-Path $StagePay "starter_extensions\$id"
        New-Item -ItemType Directory -Path $dstPort, $dstPay -Force | Out-Null
        foreach ($ef in @("main.js", "manifest.json")) {
            $srcFile = Join-Path $_.FullName $ef
            if (Test-Path $srcFile) {
                Copy-Item $srcFile (Join-Path $dstPort $ef) -Force
                Copy-Item $srcFile (Join-Path $dstPay $ef) -Force
            }
        }
    }
}

Add-Type -AssemblyName System.IO.Compression.FileSystem
$PortZip = Join-Path $DistDir "Spotube-portable-$Version-win64.zip"
$PayZip  = Join-Path $RepoRoot "installer_win\payload.zip"
Remove-Item $PortZip, $PayZip -Force -ErrorAction SilentlyContinue
$zipLevel = if ([Enum]::GetNames([IO.Compression.CompressionLevel]) -contains 'SmallestSize') {
    [IO.Compression.CompressionLevel]::SmallestSize
} else {
    [IO.Compression.CompressionLevel]::Optimal
}
[IO.Compression.ZipFile]::CreateFromDirectory($StagePort, $PortZip, $zipLevel, $false)
[IO.Compression.ZipFile]::CreateFromDirectory($StagePay, $PayZip, $zipLevel, $false)

Write-Host "==> Building Windows Installer..." -ForegroundColor Cyan
Push-Location (Join-Path $RepoRoot "installer_win")
$ErrorActionPreference = "Continue"
cargo test --offline
$testEc = $LASTEXITCODE
if ($testEc -eq 0) {
    cargo build --release --offline
    $instEc = $LASTEXITCODE
} else {
    $instEc = $testEc
}
$ErrorActionPreference = "Stop"
Pop-Location
if ($instEc -ne 0) { throw "installer_win build failed ($instEc)" }

$SetupDest = Join-Path $DistDir "Spotube-setup-$Version-win64.exe"
Copy-Item (Join-Path $RepoRoot "installer_win\target\release\ytm-rs-installer.exe") $SetupDest -Force
Remove-Item $StagePort, $StagePay -Recurse -Force

$SrcZip = Join-Path $DistDir "ytm-rs-lossless-$Version-source.zip"
Remove-Item $SrcZip -Force -ErrorAction SilentlyContinue
if (Get-Command git -ErrorAction SilentlyContinue) {
    $ErrorActionPreference = "Continue"
    git -C $RepoRoot archive -9 --format=zip --prefix="ytm-rs-lossless-$Version/" -o $SrcZip HEAD
    $arcEc = $LASTEXITCODE
    $ErrorActionPreference = "Stop"
    if ($arcEc -ne 0) { throw "git archive source zip failed ($arcEc)" }
}

$Outputs = @($SetupDest, $PortZip) + $(if (Test-Path $SrcZip) { @($SrcZip) } else { @() })
$SumLines = foreach ($f in $Outputs) {
    $h = (Get-FileHash $f -Algorithm SHA256).Hash.ToLowerInvariant()
    "$h  $(Split-Path $f -Leaf)"
}
[IO.File]::WriteAllText((Join-Path $DistDir "SHA256SUMS.txt"), (($SumLines -join "`n") + "`n"), (New-Object Text.UTF8Encoding($false)))

Write-Host "==> Built packages cleanly:" -ForegroundColor Green
Get-Item $Outputs | Select-Object Name, Length | Format-Table -AutoSize
