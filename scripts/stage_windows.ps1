param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('x64', 'arm64')]
    [string]$Architecture
)

# Copies what the portable Windows release needs next to bpb.exe: the core with the Wintun it
# loads (python scripts/build_core.py windows-<arch>), the geo data, Psiphon and Tor.
# Run after `flutter build windows` and the Psiphon and Tor scripts.

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$release = Join-Path $root "build\windows\$Architecture\runner\Release"
$dependencies = Join-Path $root "build\windows\$Architecture\dependencies"
$core = Join-Path $root "dist\core\windows-$Architecture"

if (-not (Test-Path -LiteralPath $release -PathType Container)) {
    throw "Flutter Windows release runner is missing: $release"
}
foreach ($name in @('bpb-core.exe', 'wintun.dll', 'wintun-LICENSE.txt')) {
    if (-not (Test-Path -LiteralPath (Join-Path $core $name) -PathType Leaf)) {
        throw "Missing core file: $core\$name. Run: python scripts/build_core.py windows-$Architecture"
    }
}
foreach ($name in @('geoip.dat', 'geosite.dat', 'psiphon_config.json')) {
    $source = Join-Path $root "android\app\src\main\assets\$name"
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
        throw "Missing required asset: $source"
    }
}
foreach ($name in @('bpb-psiphon.exe', 'tor-expert')) {
    if (-not (Test-Path -LiteralPath (Join-Path $dependencies $name))) {
        throw "Missing Windows dependency: $name. Run the Windows Psiphon and Tor build steps first."
    }
}

foreach ($name in @('bpb-core.exe', 'wintun.dll', 'wintun-LICENSE.txt')) {
    Copy-Item -LiteralPath (Join-Path $core $name) -Destination $release -Force
}
foreach ($name in @('geoip.dat', 'geosite.dat')) {
    Copy-Item -LiteralPath (Join-Path $root "android\app\src\main\assets\$name") -Destination $release -Force
}
foreach ($name in @('bpb-psiphon.exe', 'psiphon_config.json')) {
    Copy-Item -LiteralPath (Join-Path $dependencies $name) -Destination $release -Force
}
$torSource = Join-Path $dependencies 'tor-expert'
$torTarget = Join-Path $release 'tor-expert'
New-Item -ItemType Directory -Force -Path $torTarget | Out-Null
Copy-Item -Path (Join-Path $torSource '*') -Destination $torTarget -Recurse -Force
