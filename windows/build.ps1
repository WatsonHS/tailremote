[CmdletBinding()]
param(
    [ValidateSet('x64')][string]$Architecture='x64',
    [string]$Version='2.0.0',
    [string]$Cache=(Join-Path $env:LOCALAPPDATA 'TailRemoteBuild'),
    [switch]$TailCore,
    [switch]$Tests,
    [switch]$UnitTests,
    [switch]$HttpTests
)
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
New-Item -ItemType Directory -Force $Cache | Out-Null
$Cache=(Resolve-Path $Cache).Path

$extraCmakeArgs = @()
if($TailCore){
    $tailcoreLib = & "$root/tailcore/build_windows.ps1" -Architecture $Architecture | Select-Object -Last 1
    $extraCmakeArgs += "-DTAILREMOTE_USE_TAILCORE_RS=ON"
    $extraCmakeArgs += "-DTAILCORE_LIB_PATH=$tailcoreLib"
} else {
    & "$root/tailrtc/scripts/build_mbedtls_min.ps1" -Architecture $Architecture | Out-Host
    $extraCmakeArgs += "-DTAILREMOTE_USE_TAILCORE_RS=OFF"
}

$buildSuffix = if($TailCore){"$Architecture-tailcore"}else{$Architecture}
$build="$Cache/build-$buildSuffix"
$platform='x64'
$buildUnitTests=if($Tests -or $UnitTests){'ON'}else{'OFF'}
$buildHttpTests=if($HttpTests){'ON'}else{'OFF'}
& cmake -S "$root/windows" -B $build -A $platform `
    "-DTAILREMOTE_BUILD_TESTS=$buildUnitTests" `
    "-DTAILREMOTE_HTTP_TESTS=$buildHttpTests" `
    "-DTAILREMOTE_VERSION=$Version" `
    @extraCmakeArgs | Out-Host
if($LASTEXITCODE -ne 0){throw 'CMake configure failed'}
& cmake --build $build --config Release --parallel | Out-Host
if($LASTEXITCODE -ne 0){throw 'Windows build failed'}
$out="$build/Release"
foreach($doc in @('LICENSE','THIRD_PARTY_LICENSES.md')){
    $docPath=Join-Path $root $doc
    if(Test-Path -LiteralPath $docPath){Copy-Item -LiteralPath $docPath -Destination $out -Force}
}
Write-Output $out
