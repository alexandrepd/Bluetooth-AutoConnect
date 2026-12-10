#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT' -or $PSVersionTable.PSVersion.Major -ne 5) {
    throw 'Run this installer with Windows PowerShell 5.1 (powershell.exe).'
}

$root = Split-Path $PSScriptRoot -Parent
$scriptPath = Join-Path $root 'src\BluetoothAutoConnect.ps1'
$nativePath = Join-Path $root 'src\BluetoothNative.cs'
$configPath = Join-Path $root 'config\settings.json'
foreach ($path in @($scriptPath, $nativePath, $configPath)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Required file not found: $path" }
}
$powershell = Join-Path $PSHOME 'powershell.exe'
$wscript = Join-Path $env:WINDIR 'System32\wscript.exe'
$cscript = Join-Path $env:WINDIR 'System32\cscript.exe'
foreach ($path in @($powershell, $wscript, $cscript)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Required Windows component not found: $path" }
}

# Validates all settings and asks for a device only if none is configured.
& $scriptPath -ConfigPath $configPath

$directory = Join-Path $env:LOCALAPPDATA 'Bluetooth-AutoConnect'
$launcher = Join-Path $directory 'launcher.vbs'
$errorLog = Join-Path $directory 'startup-error.log'
$marker = "' Bluetooth-AutoConnect launcher"
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$runName = 'Bluetooth-AutoConnect'
$runCommand = '"{0}" //NoLogo "{1}"' -f $wscript, $launcher
$existing = $null
if (Test-Path -LiteralPath $runKey) { $existing = Get-ItemProperty -LiteralPath $runKey -ErrorAction Stop }
if ($existing -and $existing.PSObject.Properties[$runName] -and $existing.$runName -ne $runCommand) {
    throw "Startup entry '$runName' belongs to another command. It was not changed."
}
if ((Test-Path -LiteralPath $launcher) -and (Get-Content -LiteralPath $launcher -TotalCount 1) -ne $marker) {
    throw "Refusing to overwrite an unrecognized launcher: $launcher"
}

$null = New-Item -ItemType Directory -Path $directory -Force
$escapedScript = $scriptPath.Replace("'", "''")
$escapedConfig = $configPath.Replace("'", "''")
$escapedLog = $errorLog.Replace("'", "''")
$command = "try { & '$escapedScript' -Watch -ConfigPath '$escapedConfig' } catch { `$_ | Out-String | Set-Content -LiteralPath '$escapedLog' -Encoding UTF8; exit 1 }"
$arguments = '"{0}" -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -Command "{1}"' -f $powershell, $command
$launcherText = @"
$marker
If WScript.Arguments.Count > 0 Then
    If WScript.Arguments(0) = "/Check" Then WScript.Quit 0
End If
CreateObject("WScript.Shell").Run "$($arguments.Replace('"', '""'))", 0, False
"@
$candidate = Join-Path $directory ([Guid]::NewGuid().ToString('N') + '.vbs')
try {
    Set-Content -LiteralPath $candidate -Value $launcherText -Encoding Unicode
    & $cscript //NoLogo //E:VBScript $candidate /Check
    if ($LASTEXITCODE -ne 0) {
        throw 'Windows Script Host/VBScript is unavailable or blocked. Startup was not registered; no components were downloaded or enabled.'
    }
    Move-Item -LiteralPath $candidate -Destination $launcher -Force
    if (-not (Test-Path -LiteralPath $runKey)) { $null = New-Item -Path $runKey -Force }
    New-ItemProperty -LiteralPath $runKey -Name $runName -Value $runCommand -PropertyType String -Force | Out-Null
}
finally {
    if (Test-Path -LiteralPath $candidate) { Remove-Item -LiteralPath $candidate }
}

Write-Host 'Installed for the current user. The hidden monitor will start at your next login.'
Write-Host 'No monitor was started or restarted now. Stop an existing manual monitor with Ctrl+C.'
Write-Host "Keep this repository at: $root"
Write-Host "Startup errors: $errorLog"
