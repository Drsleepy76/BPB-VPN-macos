# -Action Set: points the current user's system proxy at 127.0.0.1:-Port, first saving the previous
# settings to -Backup (only if no backup exists yet).
# -Action Restore: puts back what -Backup holds and deletes it.
# PowerShell 2.0 compatible: JSON goes through JavaScriptSerializer (ConvertTo-Json and
# Get-Content -Raw need 3.0). The backup stays plain JSON with enable/server/override.
param(
  [ValidateSet('Set', 'Restore')][string]$Action,
  [string]$Backup,
  [int]$Port
)
$ErrorActionPreference = 'Stop'
$key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
Add-Type -AssemblyName System.Web.Extensions
$json = New-Object System.Web.Script.Serialization.JavaScriptSerializer

if ($Action -eq 'Set') {
  if (-not (Test-Path -LiteralPath $Backup)) {
    $p = Get-ItemProperty -LiteralPath $key
    New-Item -ItemType Directory -Force -Path (Split-Path $Backup) | Out-Null
    $old = @{ enable = [int]$p.ProxyEnable; server = [string]$p.ProxyServer; override = [string]$p.ProxyOverride }
    [IO.File]::WriteAllText($Backup, $json.Serialize($old))
  }
  Set-ItemProperty -LiteralPath $key -Name ProxyEnable -Value 1
  Set-ItemProperty -LiteralPath $key -Name ProxyServer -Value "127.0.0.1:$Port"
  Set-ItemProperty -LiteralPath $key -Name ProxyOverride -Value 'localhost;127.*;10.*;172.16.*;172.17.*;172.18.*;172.19.*;172.20.*;172.21.*;172.22.*;172.23.*;172.24.*;172.25.*;172.26.*;172.27.*;172.28.*;172.29.*;172.30.*;172.31.*;192.168.*;<local>'
} else {
  # A duplicate/concurrent restore may find the backup already removed: do nothing.
  if (-not (Test-Path -LiteralPath $Backup)) { return }
  $old = $json.DeserializeObject([IO.File]::ReadAllText($Backup))
  Set-ItemProperty -LiteralPath $key -Name ProxyEnable -Value ([int]$old['enable'])
  if ($old['server']) {
    Set-ItemProperty -LiteralPath $key -Name ProxyServer -Value $old['server']
  } else {
    Remove-ItemProperty -LiteralPath $key -Name ProxyServer -ErrorAction SilentlyContinue
  }
  if ($old['override']) {
    Set-ItemProperty -LiteralPath $key -Name ProxyOverride -Value $old['override']
  } else {
    Remove-ItemProperty -LiteralPath $key -Name ProxyOverride -ErrorAction SilentlyContinue
  }
  Remove-Item -LiteralPath $Backup -Force -ErrorAction SilentlyContinue
}

# Tell running programs the proxy settings changed (INTERNET_OPTION_SETTINGS_CHANGED, _REFRESH).
Add-Type -Namespace BPB -Name Wininet -MemberDefinition '[DllImport("wininet.dll")] public static extern bool InternetSetOption(IntPtr h, int o, IntPtr b, int l);'
[void][BPB.Wininet]::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0)
[void][BPB.Wininet]::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0)
