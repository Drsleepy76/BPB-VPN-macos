# Shows a standard Open/Save file dialog and writes the chosen path to stdout (nothing if cancelled).
# Keep this file ASCII and PowerShell 2.0 compatible: Windows PowerShell 5.1 reads BOM-less files as
# ANSI, and older Windows ships older PowerShell.
param(
  [ValidateSet('Open', 'Save')][string]$Kind,
  [string]$Initial
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$owner = New-Object System.Windows.Forms.Form
$owner.TopMost = $true
if ($Kind -eq 'Save') {
  $dialog = New-Object System.Windows.Forms.SaveFileDialog
  if ($Initial) { $dialog.FileName = $Initial }
} else {
  $dialog = New-Object System.Windows.Forms.OpenFileDialog
}
$dialog.Filter = 'JSON files (*.json)|*.json|All files (*.*)|*.*'
if ($dialog.ShowDialog($owner) -eq 'OK') { [Console]::Out.Write($dialog.FileName) }
