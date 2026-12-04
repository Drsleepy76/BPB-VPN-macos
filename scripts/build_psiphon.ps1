param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('x64', 'arm64')]
    [string]$Architecture
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$goArch = if ($Architecture -eq 'x64') { 'amd64' } else { 'arm64' }
$output = Join-Path $root "build\windows\$Architecture\dependencies"
$config = Join-Path $root 'android\app\src\main\assets\psiphon_config.json'
$oldGoos = $env:GOOS
$oldGoarch = $env:GOARCH
$oldCgo = $env:CGO_ENABLED
$oldToolchain = $env:GOTOOLCHAIN

New-Item -ItemType Directory -Force -Path $output | Out-Null
Copy-Item -LiteralPath $config -Destination (Join-Path $output 'psiphon_config.json') -Force
try {
    $env:GOOS = 'windows'
    $env:GOARCH = $goArch
    $env:CGO_ENABLED = '0'
    $env:GOTOOLCHAIN = 'go1.26.10'
    Push-Location (Join-Path $root 'psiphon')
    try {
        go build -trimpath -buildvcs=false -ldflags '-s -w -buildid= -checklinkname=0' -o (Join-Path $output 'bpb-psiphon.exe') .
        if ($LASTEXITCODE -ne 0) { throw "Psiphon build failed: $LASTEXITCODE" }
    } finally {
        Pop-Location
    }
} finally {
    $env:GOOS = $oldGoos
    $env:GOARCH = $oldGoarch
    $env:CGO_ENABLED = $oldCgo
    $env:GOTOOLCHAIN = $oldToolchain
}
