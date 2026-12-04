param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('x64', 'arm64')]
    [string]$Architecture
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$goArch = if ($Architecture -eq 'x64') { 'amd64' } else { 'arm64' }
$runner = Join-Path $root "build\windows\$Architecture\runner"
$release = Join-Path $runner 'Release'
$dependencies = Join-Path $root "build\windows\$Architecture\dependencies"

if ((go env GOARCH) -ne $goArch) { throw "Expected Go architecture $goArch on this runner." }
foreach ($name in @('geoip.dat', 'geosite.dat', 'psiphon_config.json')) {
    $source = Join-Path $root "android\app\src\main\assets\$name"
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
        throw "Missing required asset: $source"
    }
}
foreach ($name in @('bpb-psiphon.exe', 'tor-expert', 'wintun.dll', 'wintun-LICENSE.txt')) {
    if (-not (Test-Path -LiteralPath (Join-Path $dependencies $name))) {
        throw "Missing Windows dependency: $name. Run the Windows Psiphon and Tor build steps first."
    }
}
if (-not (Test-Path -LiteralPath $release -PathType Container)) {
    throw "Flutter Windows release runner is missing: $release"
}
foreach ($name in @('geoip.dat', 'geosite.dat')) {
    Copy-Item -LiteralPath (Join-Path $root "android\app\src\main\assets\$name") -Destination $release -Force
}
foreach ($name in @('wintun.dll', 'wintun-LICENSE.txt')) {
    Copy-Item -LiteralPath (Join-Path $dependencies $name) -Destination $release -Force
}
$oldGoos = $env:GOOS
$oldGoarch = $env:GOARCH
try {
    $env:GOOS = 'windows'
    $env:GOARCH = $goArch
    Push-Location (Join-Path $root 'core')
    try {
        go build -o (Join-Path $release 'bpb-core.exe') .\cmd
        if ($LASTEXITCODE -ne 0) { throw "Core build failed: $LASTEXITCODE" }
    } finally {
        Pop-Location
    }
} finally {
    $env:GOOS = $oldGoos
    $env:GOARCH = $oldGoarch
}

foreach ($name in @('bpb-psiphon.exe', 'psiphon_config.json')) {
    Copy-Item -LiteralPath (Join-Path $dependencies $name) -Destination $release -Force
}
$torSource = Join-Path $dependencies 'tor-expert'
$torTarget = Join-Path $release 'tor-expert'
New-Item -ItemType Directory -Force -Path $torTarget | Out-Null
Copy-Item -Path (Join-Path $torSource '*') -Destination $torTarget -Recurse -Force
