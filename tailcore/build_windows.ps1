[CmdletBinding()]
param(
    [ValidateSet('x64')][string]$Architecture = 'x64',
    [switch]$DebugBuild
)
$ErrorActionPreference = 'Stop'

$root = Split-Path $PSScriptRoot -Parent
$target = 'x86_64-pc-windows-msvc'
$profile = if ($DebugBuild) { 'debug' } else { 'release' }

# Match Windows host CMakeLists.txt (MultiThreaded /MT static CRT) so MSVC links cleanly without LNK2038.
$env:RUSTFLAGS = '-C target-feature=+crt-static'

$cargoArgs = @(
    'build',
    '--manifest-path', (Join-Path $PSScriptRoot 'Cargo.toml'),
    '--target', $target,
    '-p', 'tailcore-ffi'
)
if (-not $DebugBuild) {
    $cargoArgs += '--release'
}

Write-Host "[tailcore] Building tailcore_ffi.lib ($target / $profile / crt-static)..."
& cargo @cargoArgs | Out-Host
if ($LASTEXITCODE -ne 0) {
    throw "cargo build tailcore-ffi failed (exit $LASTEXITCODE)"
}

$libPath = Join-Path $PSScriptRoot "target\$target\$profile\tailcore_ffi.lib"
if (-not (Test-Path -LiteralPath $libPath)) {
    throw "Expected static library missing: $libPath"
}
Write-Output $libPath
