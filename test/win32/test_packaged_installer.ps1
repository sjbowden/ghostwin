# Installs and removes the packaged installer, with its real identity.
# Only for a disposable machine: it changes the user's PATH and folder menu
# and would replace an installed GhostWin. The workflows run it on the
# runner; anywhere else it refuses without -Force.
param(
    # Holds ghostwin-x64-<version>-setup.exe and update.json.
    [Parameter(Mandatory = $true)][string]$PackageDir,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -cne 'true' -and -not $Force) {
    throw 'This installs and removes the real GhostWin. It is for a CI runner; pass -Force on a disposable machine.'
}

$setup = (Get-Item (Join-Path $PackageDir '*-setup.exe')).FullName
$expected = (Get-Content -LiteralPath (Join-Path $PackageDir 'update.json') -Raw | ConvertFrom-Json).version
$app = "$env:LOCALAPPDATA\Programs\GhostWin"
$silent = '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART'

$install = Start-Process $setup -ArgumentList $silent -Wait -PassThru
if ($install.ExitCode -ne 0) { throw "Setup exited with $($install.ExitCode)" }
$about = & "$app\ghostwin.exe" --version | Out-String
if (-not $about.StartsWith("GhostWin $expected")) { throw "Installed: $about" }
if (-not (Test-Path "$app\app-$expected\conpty.dll")) { throw 'No version directory.' }
$path = [Environment]::GetEnvironmentVariable('Path', 'User')
if ($path -split ';' -notcontains $app) { throw 'Not on PATH.' }
if (-not (Test-Path 'HKCU:\Software\Classes\Directory\shell\GhostWin\command')) { throw 'No folder menu.' }

$remove = Start-Process "$app\unins000.exe" -ArgumentList $silent -Wait -PassThru
if ($remove.ExitCode -ne 0) { throw "The uninstaller exited with $($remove.ExitCode)" }
for ($i = 0; (Test-Path $app) -and $i -lt 50; $i++) { Start-Sleep -Milliseconds 200 }
if (Test-Path $app) { throw 'The uninstaller left files behind.' }
$path = [Environment]::GetEnvironmentVariable('Path', 'User')
if ("$path" -split ';' -contains $app) { throw 'Still on PATH.' }
Write-Output "PASS=installed and removed GhostWin $expected"
