param([string]$BuildDir = (Join-Path $PSScriptRoot '..\..\zig-out'))

# ghostwin.exe is a GUI-subsystem program, and a shell does not wait for one:
# the prompt returns while a CLI action still runs. ghostwin.com is the
# console-subsystem launcher beside it that a shell does wait for. Because
# .COM comes before .EXE in PATHEXT, `ghostwin +action` runs the launcher.
#
# No GUI and no global input. The console checks run in a hidden console of
# their own, with PowerShell as the shell, and read that console's text.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'support.ps1')
$BuildDir = (Get-Item -LiteralPath $BuildDir).FullName

# $Detail is shown only with a failure.
function Assert-True([bool]$Condition, [string]$Description, [string]$Detail = '') {
    if (-not $Condition) { throw ("FAIL: $Description" + $(if ($Detail) { "`n$Detail" })) }
    Write-Output "PASS=$Description"
}

# IMAGE_OPTIONAL_HEADER.Subsystem: 2 is GUI, 3 is console.
function Get-Subsystem([string]$Path) {
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $header = [BitConverter]::ToInt32($bytes, 0x3C)
    [BitConverter]::ToUInt16($bytes, $header + 24 + 68)
}

function Invoke-Captured([string]$FileName, [string]$Arguments) {
    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = $FileName
    $start.Arguments = $Arguments
    $start.WorkingDirectory = Split-Path -Parent $FileName
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $child = New-Object System.Diagnostics.Process
    $child.StartInfo = $start
    try {
        if (-not $child.Start()) { throw "Could not start $FileName $Arguments" }
        $stdout = $child.StandardOutput.ReadToEndAsync()
        $stderr = $child.StandardError.ReadToEndAsync()
        if (-not $child.WaitForExit(30000)) {
            $child.Kill()
            $child.WaitForExit()
            throw "$FileName $Arguments timed out"
        }
        [pscustomobject]@{ ExitCode = $child.ExitCode; Out = $stdout.Result; Err = $stderr.Result }
    } finally { $child.Dispose() }
}

$stage = Join-Path $env:TEMP ('ghostty-cli-launcher-' + [guid]::NewGuid().ToString('N'))
$passed = $false
try {
    # A local directory: the checkout may be a WSL path.
    New-Item -ItemType Directory -Path $stage | Out-Null
    $launcherSource = Join-Path $BuildDir 'bin\ghostwin.com'
    Assert-True (Test-Path -LiteralPath $launcherSource -PathType Leaf) 'the build installs ghostwin.com beside ghostwin.exe'
    foreach ($name in 'ghostwin.exe', 'ghostwin.com', 'conpty.dll', 'OpenConsole.exe') {
        Copy-Item -LiteralPath (Join-Path $BuildDir "bin\$name") -Destination $stage
    }
    New-Item -ItemType Directory -Path (Join-Path $stage 'share\terminfo') | Out-Null
    Copy-Item -LiteralPath (Join-Path $BuildDir 'share\terminfo\ghostty.terminfo') -Destination (Join-Path $stage 'share\terminfo')
    $launcher = Join-Path $stage 'ghostwin.com'

    Assert-True ((Get-Subsystem $launcher) -eq 3) 'ghostwin.com is a console-subsystem program'

    $version = Invoke-Captured $launcher '+version'
    Assert-True ($version.ExitCode -eq 0 -and $version.Out -match '(?m)^GhostWin \d+\.\d+\.\d+') 'an action prints through a pipe and exits 0'
    $bogus = Invoke-Captured $launcher '+bogus'
    Assert-True ($bogus.ExitCode -eq 1) "an action's exit code comes back (got $($bogus.ExitCode))"
    Assert-True ($bogus.Err -match 'unknown CLI action') 'an unknown action explains itself through a pipe'

    # PowerShell, like cmd, waits for a console program and not for a GUI
    # one. Each marker must come after the output of the command before it.
    $result = Join-Path $stage 'console.txt'
    $helper = Join-Path $stage 'console-helper.ps1'
    $helperSource = @'
$env:PATH = '__STAGE__;' + $env:PATH
$global:LASTEXITCODE = $null
ghostwin +version
[Console]::WriteLine('MARK-VERSION exit=' + $LASTEXITCODE)
$global:LASTEXITCODE = $null
ghostwin +bogus
[Console]::WriteLine('MARK-BOGUS exit=' + $LASTEXITCODE)
# A program the shell did not wait for prints during this time.
Start-Sleep -Seconds 4
$raw = $Host.UI.RawUI
$rect = New-Object System.Management.Automation.Host.Rectangle 0, 0, ($raw.BufferSize.Width - 1), $raw.CursorPosition.Y
$cells = $raw.GetBufferContents($rect)
$lines = for ($y = 0; $y -lt $cells.GetLength(0); $y++) {
    $line = New-Object System.Text.StringBuilder
    for ($x = 0; $x -lt $cells.GetLength(1); $x++) {
        $cell = $cells[$y, $x]
        [void]$line.Append($cell.Character)
    }
    $line.ToString().TrimEnd()
}
[System.IO.File]::WriteAllLines('__RESULT__', [string[]]$lines)
'@
    $helperSource = $helperSource.Replace('__STAGE__', $stage.Replace("'", "''")).Replace('__RESULT__', $result.Replace("'", "''"))
    [System.IO.File]::WriteAllText($helper, $helperSource)
    $engine = (Get-Process -Id $PID).Path
    $console = Start-Process -FilePath $engine -WindowStyle Hidden -PassThru -ArgumentList @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', "`"$helper`"")
    if (-not $console.WaitForExit(60000)) {
        & taskkill.exe /PID $console.Id /T /F 2>$null | Out-Null
        throw 'The console helper timed out.'
    }
    if (-not (Test-Path -LiteralPath $result)) { throw 'The console helper wrote no result.' }
    $lines = @(Get-Content -LiteralPath $result)
    function Find-Line([string]$Pattern) {
        for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match $Pattern) { return $i } }
        -1
    }
    $text = "Console:`n" + ($lines -join "`n")
    # On a console the version is a hyperlink, so an escape sequence precedes it.
    $versionLine = Find-Line 'GhostWin \d+\.\d+\.\d+'
    $versionMark = Find-Line '^MARK-VERSION '
    $bogusLine = Find-Line 'unknown CLI action'
    $bogusMark = Find-Line '^MARK-BOGUS '
    Assert-True ($versionLine -ge 0 -and $versionLine -lt $versionMark) 'the shell waits for `ghostwin +version`' $text
    Assert-True ($lines[$versionMark] -ceq 'MARK-VERSION exit=0') 'the shell sees exit code 0 of `ghostwin +version`' $text
    Assert-True ($bogusLine -gt $versionMark -and $bogusLine -lt $bogusMark) 'an unknown action explains itself on the console' $text
    Assert-True ($lines[$bogusMark] -ceq 'MARK-BOGUS exit=1') 'the shell sees exit code 1 of an unknown action' $text
    $passed = $true
} finally {
    Complete-TestArtifacts $stage $passed
}
