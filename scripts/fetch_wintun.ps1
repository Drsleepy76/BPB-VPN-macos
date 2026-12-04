param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('x64', 'arm64')]
    [string]$Architecture
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$goArch = if ($Architecture -eq 'x64') { 'amd64' } else { 'arm64' }
$build = Join-Path $root "build\windows\$Architecture"
$dependencies = Join-Path $build 'dependencies'
$archive = Join-Path $root 'build\wintun-0.14.1.zip'
$sha256 = '07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51'

New-Item -ItemType Directory -Force -Path $dependencies, (Split-Path -Parent $archive) | Out-Null
if (-not (Test-Path -LiteralPath $archive -PathType Leaf)) {
    Invoke-WebRequest -Uri 'https://www.wintun.net/builds/wintun-0.14.1.zip' -OutFile $archive
}
if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant() -ne $sha256) {
    throw "Wintun archive checksum mismatch: $archive"
}

Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::OpenRead($archive)
try {
    foreach ($entry in @(
        @{ Source = "wintun/bin/$goArch/wintun.dll"; Destination = 'wintun.dll' },
        @{ Source = 'wintun/LICENSE.txt'; Destination = 'wintun-LICENSE.txt' }
    )) {
        $file = $zip.GetEntry($entry.Source)
        if ($null -eq $file) { throw "Missing Wintun archive entry: $($entry.Source)" }
        [System.IO.Compression.ZipFileExtensions]::ExtractToFile(
            $file,
            (Join-Path $dependencies $entry.Destination),
            $true
        )
    }
} finally {
    $zip.Dispose()
}
