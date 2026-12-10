#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT' -or $PSVersionTable.PSVersion.Major -ne 5) {
    throw 'Run this uninstaller with Windows PowerShell 5.1 (powershell.exe).'
}
$root = Split-Path $PSScriptRoot -Parent
$scriptPath = Join-Path $root 'src\BluetoothAutoConnect.ps1'
$nativePath = Join-Path $root 'src\BluetoothNative.cs'
foreach ($path in @($scriptPath, $nativePath)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Required file not found: $path" }
}
$directory = Join-Path $env:LOCALAPPDATA 'Bluetooth-AutoConnect'
$launcher = Join-Path $directory 'launcher.vbs'
$marker = "' Bluetooth-AutoConnect launcher"
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$runName = 'Bluetooth-AutoConnect'
$wscript = Join-Path $env:WINDIR 'System32\wscript.exe'
$expected = '"{0}" //NoLogo "{1}"' -f $wscript, $launcher
$existing = $null
if (Test-Path -LiteralPath $runKey) { $existing = Get-ItemProperty -LiteralPath $runKey -ErrorAction Stop }
if ($existing -and $existing.PSObject.Properties[$runName] -and $existing.$runName -ne $expected) {
    throw "Startup entry '$runName' belongs to another command. Nothing was removed."
}
if ((Test-Path -LiteralPath $launcher) -and (Get-Content -LiteralPath $launcher -TotalCount 1) -ne $marker) {
    throw "Unrecognized launcher; nothing was removed: $launcher"
}

& $scriptPath -Stop
if ($existing -and $existing.PSObject.Properties[$runName]) {
    Remove-ItemProperty -LiteralPath $runKey -Name $runName
}
if (Test-Path -LiteralPath $launcher) { Remove-Item -LiteralPath $launcher }
Write-Host 'Uninstalled. Pairings, configuration, source files and logs were preserved.'
