# Small read-only queries: -Action Version -Path <exe> | -Action IsAdmin. Writes the answer to stdout.
param(
  [ValidateSet('Version', 'IsAdmin')][string]$Action,
  [string]$Path
)
$ErrorActionPreference = 'Stop'

function Get-AppVersion([string]$File) {
  (Get-Item -LiteralPath $File).VersionInfo.ProductVersion
}

function Test-Administrator {
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $principal = New-Object Security.Principal.WindowsPrincipal($identity)
  $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

switch ($Action) {
  'Version' { Get-AppVersion $Path }
  'IsAdmin' { Test-Administrator }
}
