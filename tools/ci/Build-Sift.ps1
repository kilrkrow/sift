<#
  CI build for Sift on a GitHub-hosted Windows runner.

  1. Installs Lazarus 4.8 (FPC 3.2.2) and the official i386-win32 cross add-on
     from SourceForge, after checking each installer's SHA-256.
  2. Builds Release-win64 and Release-win32 (After-Link.ps1 runs
     Check-Imports.ps1 on each exe, as on the dev machine).
  3. Builds and runs tests\siftcoretests for both architectures. Any FAIL
     fails the build, except the known live-log oracle issue in KnownFailures.
  4. Packages sift-vX.Y.Z-win64.zip, sift-vX.Y.Z-win32.zip and SHA256SUMS.txt
     in the same layout as the v0.1.1 release.

  Writes "version" to GITHUB_OUTPUT. Needs no token.
#>
param(
  [string]$OutDir = 'dist'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Set-Location $Root
$LazDir = 'C:\lazarus'
$LB = Join-Path $LazDir 'lazbuild.exe'

# Installers from lazarus-ide.org's SourceForge project. SHA-256 computed from
# the downloaded files; SHA-1 matched SourceForge's own listing (2026-12-14).
$Installers = @(
  @{ File = 'lazarus-4.8-fpc-3.2.2-win64.exe'
     Sha256 = 'ed25ee171d55e23cf14e0633159fdd2325efba56e186f8ab817ad3bf97d267d7' },
  @{ File = 'lazarus-4.8-fpc-3.2.2-cross-i386-win32-win64.exe'
     Sha256 = 'f734f78a5d608cb846b711af73f63b3ae956b4d703160d0b9a327bf191639f2a' }
)
$BaseUrl = 'https://downloads.sourceforge.net/project/lazarus/Lazarus%20Windows%2064%20bits/Lazarus%204.8'

# Fails on the runner's live System log the same way it does on the dev
# machine (issue #10); it compares against a Get-WinEvent oracle.
$KnownFailures = @('TEquivalenceTests.TimeWindowsMatch')

function Write-Summary([string]$Text) {
  Write-Host $Text
  if ($env:GITHUB_STEP_SUMMARY) { Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value $Text -Encoding utf8 }
}

function Invoke-Checked([string]$What, [scriptblock]$Block) {
  Write-Host "::group::$What"
  & $Block
  $code = $LASTEXITCODE
  Write-Host '::endgroup::'
  if ($code -ne 0) { throw "$What failed (exit $code)" }
}

# --- 1. Toolchain ---------------------------------------------------------
if (-not (Test-Path $LB)) {
  foreach ($i in $Installers) {
    $out = Join-Path $env:RUNNER_TEMP $i.File
    Invoke-Checked "Download $($i.File)" {
      curl.exe -fsSL --retry 5 --retry-delay 20 --retry-all-errors -A curl -o $out "$BaseUrl/$($i.File)"
    }
    $h = (Get-FileHash -Algorithm SHA256 $out).Hash.ToLowerInvariant()
    if ($h -ne $i.Sha256) { throw "SHA-256 mismatch for $($i.File): got $h" }
    Write-Host "verified $($i.File) $h"
    $p = Start-Process -FilePath $out -Wait -PassThru -ArgumentList @(
      '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', "/DIR=$LazDir")
    if ($p.ExitCode -ne 0) { throw "$($i.File) installer exit $($p.ExitCode)" }
  }
}
if (-not (Test-Path $LB)) { throw "lazbuild not found at $LB" }
Invoke-Checked 'lazbuild --version' { & $LB --version }

# --- 2. Version -------------------------------------------------------------
[xml]$lpi = Get-Content -Raw 'src\app\sift.lpi'
$Version = $lpi.CONFIG.ProjectOptions.VersionInfo.StringTable.ProductVersion
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "Unexpected ProductVersion '$Version' in sift.lpi" }
if (-not (Select-String -Path README.md -SimpleMatch "version $Version" -Quiet)) {
  throw "README Status does not say version $Version"
}
Write-Summary "## Sift $Version, built from $(git rev-parse HEAD)"
if ($env:GITHUB_OUTPUT) { Add-Content -Path $env:GITHUB_OUTPUT -Value "version=$Version" }

# --- 3. Release builds ------------------------------------------------------
$Targets = @(
  @{ Arch = 'win64'; Mode = 'Release-win64'; Exe = 'src\app\bin\x86_64-win64\sift.exe' },
  @{ Arch = 'win32'; Mode = 'Release-win32'; Exe = 'src\app\bin\i386-win32\sift.exe' }
)
foreach ($t in $Targets) {
  Invoke-Checked "Build $($t.Mode)" { & $LB --build-all "--build-mode=$($t.Mode)" src\app\sift.lpi }
  if (-not (Test-Path $t.Exe)) { throw "$($t.Exe) was not produced" }
  $pv = (Get-Item $t.Exe).VersionInfo.ProductVersion
  if ($pv -ne $Version) { throw "$($t.Exe) ProductVersion '$pv' is not '$Version'" }
}

# --- 4. Core tests ----------------------------------------------------------
$TestTargets = @(
  @{ Arch = 'win64'; Args = @(); Exe = 'tests\bin\x86_64-win64\siftcoretests.exe' },
  @{ Arch = 'win32'; Args = @('--cpu=i386', '--os=win32'); Exe = 'tests\bin\i386-win32\siftcoretests.exe' }
)
$bad = @()
foreach ($t in $TestTargets) {
  Invoke-Checked "Build siftcoretests $($t.Arch)" { & $LB --build-all @($t.Args) tests\siftcoretests.lpi }
  Write-Host "::group::Run siftcoretests $($t.Arch)"
  $lines = & $t.Exe 2>&1 | ForEach-Object { "$_" }
  $code = $LASTEXITCODE
  $lines | ForEach-Object { Write-Host $_ }
  Write-Host '::endgroup::'
  $fails = @($lines | ForEach-Object {
    if ($_ -match '^\s*FAIL\s+\S+\s+(\S+)') { $Matches[1] } })
  $pass = @($lines | Where-Object { $_ -match '^\s*PASS\s' }).Count
  $skip = @($lines | Where-Object { $_ -match '^\s*SKIP\s' }).Count
  $unexpected = @($fails | Where-Object { $KnownFailures -notcontains $_ })
  Write-Summary ("- tests {0}: {1} pass, {2} skip, {3} fail{4} (exit {5})" -f $t.Arch, $pass, $skip,
    $fails.Count, $(if ($fails.Count) { ': ' + ($fails -join ', ') } else { '' }), $code)
  if ($pass -eq 0) { $bad += "$($t.Arch): no tests ran" }
  if ($unexpected.Count) { $bad += "$($t.Arch): " + ($unexpected -join ', ') }
  if ($code -ne 0 -and $fails.Count -eq 0) { $bad += "$($t.Arch): exit $code with no FAIL line" }
}
if ($bad.Count) { throw "Test failures: $($bad -join '; ')" }

# --- 5. Package -------------------------------------------------------------
$Dist = Join-Path $Root $OutDir
if (Test-Path $Dist) { Remove-Item -Recurse -Force $Dist }
New-Item -ItemType Directory -Path $Dist | Out-Null
$sums = @()
foreach ($t in $Targets) {
  $name = "sift-v$Version-$($t.Arch)"
  $dir = Join-Path $Dist $name
  New-Item -ItemType Directory -Path $dir | Out-Null
  Copy-Item $t.Exe, 'README.md', 'LICENSE' -Destination $dir
  $zip = Join-Path $Dist "$name.zip"
  Compress-Archive -Path $dir -DestinationPath $zip
  $sums += '{0}  {1}/sift.exe' -f (Get-FileHash -Algorithm SHA256 (Join-Path $dir 'sift.exe')).Hash.ToLowerInvariant(), $name
  $sums += '{0}  {1}.zip' -f (Get-FileHash -Algorithm SHA256 $zip).Hash.ToLowerInvariant(), $name
  Remove-Item -Recurse -Force $dir
}
[IO.File]::WriteAllText((Join-Path $Dist 'SHA256SUMS.txt'), (($sums -join "`n") + "`n"))
Write-Summary "`n``````"
$sums | ForEach-Object { Write-Summary $_ }
Write-Summary '```'
