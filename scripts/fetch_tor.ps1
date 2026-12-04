param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('x64', 'arm64')]
    [string]$Architecture
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$version = '16.0.3'
$bundleArch = 'x86_64'
# Tor does not publish a Windows ARM64 expert bundle; Windows 11 ARM64 can run this x64 bundle.
$archiveName = "tor-expert-bundle-windows-$bundleArch-$version.tar.gz"
$url = "https://dist.torproject.org/torbrowser/$version/$archiveName"
$sha256 = 'b70cabe2b93b5b1fd144466e42afaabe7a1a470228912657b3b5776e9cb7a9f1'
$build = Join-Path $root "build\windows\$Architecture"
$dependencies = Join-Path $build 'dependencies'
$archive = Join-Path $build $archiveName
$torDirectory = Join-Path $dependencies 'tor-expert'

New-Item -ItemType Directory -Force -Path $dependencies, $torDirectory | Out-Null
if (-not (Test-Path -LiteralPath $archive -PathType Leaf)) {
    Invoke-WebRequest -Uri $url -OutFile $archive
}
if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant() -ne $sha256) {
    throw "Tor archive checksum mismatch: $archive"
}

& tar.exe -xzf $archive -C $torDirectory
if ($LASTEXITCODE -ne 0) { throw "Tor archive extraction failed: $LASTEXITCODE" }
foreach ($file in @(
    'tor\tor.exe',
    'tor\pluggable_transports\lyrebird.exe',
    'tor\pluggable_transports\pt_config.json',
    'data\geoip',
    'data\geoip6',
    'docs\tor.txt',
    'docs\lyrebird.txt'
)) {
    if (-not (Test-Path -LiteralPath (Join-Path $torDirectory $file) -PathType Leaf)) {
        throw "Missing Tor bundle file: $file"
    }
}
