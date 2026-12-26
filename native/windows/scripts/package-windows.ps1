# Builds the DeskFuse Windows x64 installer (NSIS) from the WinUI 3 client and
# the cross-built native core. Packaging only: nothing here signs the payload,
# and the manifest records that honestly so release tooling can publish it as
# `not-signed` instead of pretending Authenticode is valid.
#
# Run on Windows: Python 3.12+, dotnet 8, NSIS (makensis) and the published dfw_native.dll.
#
#   .\package-windows.ps1 -ProjectRoot C:\src\DeskFuse `
#       -ReleaseMetadata .\release.json `
#       -NativeLibrary C:\artifacts\dfw_native.dll `
#       -OutputDirectory dist\windows
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string] $ProjectRoot,
    [Parameter(Mandatory = $true)] [string] $ReleaseMetadata,
    [Parameter(Mandatory = $true)] [string] $OutputDirectory,
    [Parameter(Mandatory = $true)] [string] $NativeLibrary,
    [string] $Makensis = 'C:\Program Files (x86)\NSIS\makensis.exe'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$ProjectRoot = (Resolve-Path -LiteralPath $ProjectRoot).Path
if (-not [System.IO.Path]::IsPathRooted($OutputDirectory)) {
    $OutputDirectory = Join-Path (Get-Location).Path $OutputDirectory
}
$OutputDirectory = [System.IO.Path]::GetFullPath($OutputDirectory)
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null

$release = Get-Content -Raw -LiteralPath $ReleaseMetadata | ConvertFrom-Json
$version = [string] $release.version
if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "Invalid release version '$version'" }

$uiProject = Join-Path $ProjectRoot 'native\windows\ui\DeskFuse.Windows.csproj'
$installer = Join-Path $ProjectRoot 'native\windows\installer\DeskFuse.nsi'
$work = Join-Path $ProjectRoot 'dist\windows-package'
$stage = Join-Path $work 'app'
$outDir = Join-Path $work 'output'
Remove-Item -Recurse -Force -Path $work -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

if (-not (Test-Path -LiteralPath $Makensis)) {
    $found = Get-ChildItem 'C:\Program Files*\NSIS\makensis.exe' -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($null -eq $found) { throw 'makensis.exe not found; install NSIS' }
    $Makensis = $found.FullName
}

$dotnetArgs = @('publish', $uiProject, '-c', 'Release', '-r', 'win-x64',
    '--self-contained', 'true', '-o', $stage,
    "-p:Version=$version",
    "-p:FileVersion=$version.$($release.build_number)",
    "-p:AssemblyVersion=$version.0",
    '-p:WindowsAppSDKSelfContained=true')
$dll = (Resolve-Path -LiteralPath $NativeLibrary).Path
$dotnetArgs += "-p:DeskFuseNativeLibrary=$dll"
Write-Output "dotnet $($dotnetArgs -join ' ')"
& dotnet @dotnetArgs
if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed with exit code $LASTEXITCODE" }

if (-not (Test-Path -LiteralPath (Join-Path $stage 'DeskFuseWin.exe'))) {
    throw 'dotnet publish did not produce DeskFuseWin.exe'
}
if (-not (Test-Path -LiteralPath (Join-Path $stage 'dfw_native.dll'))) {
    throw 'dfw_native.dll is missing from the published application'
}
$notices = @{
    'LICENSE' = 'LICENSE'
    'PRIVACY.md' = 'PRIVACY.md'
    'THIRD_PARTY_NOTICES.md' = 'THIRD_PARTY_NOTICES.md'
    'licenses\Apache-2.0.txt' = 'resources\licenses\Apache-2.0.txt'
    'licenses\Lucide.txt' = 'resources\icons\LICENSE'
}
foreach ($name in $notices.Keys) {
    $expected = Get-FileHash -LiteralPath (Join-Path $ProjectRoot $notices[$name]) -Algorithm SHA256
    $published = Get-FileHash -LiteralPath (Join-Path $stage $name) -Algorithm SHA256
    if ($published.Hash -ne $expected.Hash) { throw "Published license differs from source: $name" }
}
foreach ($name in 'licenses\msquic\LICENSE', 'licenses\msquic\THIRD-PARTY-NOTICES', 'licenses\QRCoder.txt') {
    if ((Get-Item -LiteralPath (Join-Path $stage $name)).Length -eq 0) { throw "Empty license: $name" }
}
& (Join-Path $PSScriptRoot 'test-native-library.ps1') (Join-Path $stage 'dfw_native.dll')
Copy-Item -LiteralPath $ReleaseMetadata -Destination (Join-Path $stage 'release.json') -Force

& python (Join-Path $PSScriptRoot 'installer-files.py') $stage (Join-Path $outDir 'payload.nsh')
if ($LASTEXITCODE -ne 0) { throw 'Cannot generate installer file list' }
& $Makensis "/DAPP_VERSION=$version" "/DSTAGE_DIR=$stage" "/DOUTPUT_DIR=$outDir" $installer
if ($LASTEXITCODE -ne 0) { throw "makensis failed with exit code $LASTEXITCODE" }

$asset = 'DeskFuse-windows-x64-setup.exe'
$source = Join-Path $outDir $asset
if (-not (Test-Path -LiteralPath $source)) { throw "NSIS did not produce $asset" }
$target = Join-Path $OutputDirectory $asset
Copy-Item -LiteralPath $source -Destination $target -Force

$signature = Get-AuthenticodeSignature -LiteralPath $target
$sha = (Get-FileHash -Algorithm SHA256 -LiteralPath $target).Hash.ToLowerInvariant()

$manifest = [ordered]@{
    version = $version
    build_number = $release.build_number
    release_id = $release.release_id
    target = 'win-x64'
    installer_sha256 = $sha
    authenticode = [string] $signature.Status
    release_signed = ($signature.Status -eq 'Valid')
}
$manifestPath = "$target.manifest.json"
($manifest | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath $manifestPath -Encoding UTF8
"$sha  $asset" | Set-Content -LiteralPath "$target.sha256" -Encoding ASCII

Write-Output "installer: $target"
Write-Output "authenticode: $($signature.Status)"
Write-Output "sha256: $sha"
