# Replaces the portable install with the files of a downloaded release archive, after the app exits.
# The app copies this file out of its own folder before starting it, because it overwrites that folder.
# Needs .NET 4.5 (System.IO.Compression.FileSystem) instead of Expand-Archive, which needs PowerShell 5.
param([int]$ProcessId, [string]$Archive, [string]$InstallDirectory, [string]$Executable)
$ErrorActionPreference = 'Stop'
try {
  Wait-Process -Id $ProcessId -ErrorAction SilentlyContinue
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $zip = [System.IO.Compression.ZipFile]::OpenRead($Archive)
  try {
    foreach ($entry in $zip.Entries) {
      if ([IO.Path]::IsPathRooted($entry.FullName) -or
          $entry.FullName -split '[/\\]' -contains '..') {
        throw 'The update archive contains an unsafe path.'
      }
    }
  } finally { $zip.Dispose() }
  $stage = Join-Path $env:TEMP ('bpb-update-' + [guid]::NewGuid().ToString('N'))
  [System.IO.Compression.ZipFile]::ExtractToDirectory($Archive, $stage)
  if (-not (Test-Path -LiteralPath (Join-Path $stage 'bpb.exe') -PathType Leaf)) {
    throw 'The archive does not contain bpb.exe.'
  }
  Copy-Item -Path (Join-Path $stage '*') -Destination $InstallDirectory -Recurse -Force
  Start-Process -FilePath $Executable -WorkingDirectory $InstallDirectory
  Remove-Item -LiteralPath $stage -Recurse -Force
  Remove-Item -LiteralPath $Archive -Force
} catch {
  Add-Type -AssemblyName PresentationFramework
  [System.Windows.MessageBox]::Show("BPB could not apply the update: $($_.Exception.Message)", 'BPB update') | Out-Null
  if ($stage -and (Test-Path -LiteralPath $stage)) { Remove-Item -LiteralPath $stage -Recurse -Force }
}
