param([Parameter(Mandatory=$true)][string]$ExePath)

# `ghostwin +list-themes` typed at a shell prompt must own the keyboard until
# it exits. The executable is a GUI-subsystem program, which a shell does not
# wait for, so the theme browser and the prompt used to read the same input.
# The console launcher beside the executable (same name, .com) is what the
# shell runs for the bare name and does wait for.
#
# The window is started through the launcher too, which must return at once
# when no action is named. All messages target a validated child HWND
# belonging to this test; no global input or focus APIs are used. The theme
# browser's own "write theme" key reports which row the keys selected.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'support.ps1')
Exit-IfSessionLocked 'list_themes'
Add-Type @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public class ListThemesTest {
    public const uint WM_KEYDOWN = 0x0100, WM_KEYUP = 0x0101, WM_CHAR = 0x0102;
    public static int ProcessId;
    public delegate bool EnumProc(IntPtr h, IntPtr data);
    [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr parent, EnumProc callback, IntPtr data);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder text, int count);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder text, int count);
    [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool PostMessage(IntPtr h, uint message, IntPtr w, IntPtr l);
    public static IntPtr Check(IntPtr h) {
        uint pid;
        if (h == IntPtr.Zero || GetWindowThreadProcessId(h, out pid) == 0 || pid != ProcessId)
            throw new Exception("Refusing a window not owned by this test process");
        return h;
    }
    public static IntPtr Terminal(IntPtr parent) {
        IntPtr terminal = IntPtr.Zero;
        EnumProc callback = delegate(IntPtr h, IntPtr data) {
            uint pid; GetWindowThreadProcessId(h, out pid);
            var name = new StringBuilder(128); GetClassName(h, name, name.Capacity);
            if (pid == ProcessId && name.ToString() == "GhosttyTerminal") terminal = h;
            return true;
        };
        EnumChildWindows(Check(parent), callback, IntPtr.Zero);
        return terminal;
    }
    public static string Title(IntPtr h) {
        var text = new StringBuilder(256); GetWindowText(Check(h), text, text.Capacity);
        return text.ToString();
    }
    public static void Post(IntPtr terminal, uint message, long w, long l) {
        var name = new StringBuilder(128); GetClassName(Check(terminal), name, name.Capacity);
        if (name.ToString() != "GhosttyTerminal") throw new Exception("Expected the test terminal HWND");
        if (!PostMessage(terminal, message, new IntPtr(w), new IntPtr(l)))
            throw new Exception("Could not post to the test terminal");
    }
}
'@

$ExePath = (Get-Item -LiteralPath $ExePath).FullName
$stage = Split-Path -Parent $ExePath
# The runner stages the executable under another name; the launcher starts
# the .exe that shares its own name.
$command = [IO.Path]::GetFileNameWithoutExtension($ExePath)
$launcher = Join-Path $stage "$command.com"
if (-not (Test-Path -LiteralPath $launcher -PathType Leaf)) {
    throw "FAIL: the console launcher $command.com is not beside $ExePath"
}

$taskDir = Join-Path $env:TEMP ('ghostty-list-themes-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $taskDir | Out-Null
# The theme browser writes the chosen theme below the configuration
# directory; keep that, and any user themes, out of the real one.
$env:XDG_CONFIG_HOME = Join-Path $taskDir 'config'
$saved = Join-Path $env:XDG_CONFIG_HOME 'ghostty\auto\theme.ghostty'
$env:PATH = $stage + ';' + $env:PATH
$proc = $null
$script:window = [IntPtr]::Zero
$script:terminal = [IntPtr]::Zero

function Wait-For($condition, $description, $seconds = 30) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while (-not (& $condition)) {
        if ($proc) {
            $proc.Refresh()
            if ($proc.HasExited) { throw "GhostWin exited while waiting for $description" }
        }
        if ((Get-Date) -gt $deadline) { throw "Timed out: $description. Diagnostics: $taskDir" }
        Start-Sleep -Milliseconds 100
    }
}

function Send-Key([int]$virtualKey, [int]$scanCode, [switch]$Extended) {
    $flags = ($scanCode -shl 16) -bor 1
    if ($Extended) { $flags = $flags -bor (1 -shl 24) }
    [ListThemesTest]::Post($terminal, [ListThemesTest]::WM_KEYDOWN, $virtualKey, $flags)
    [ListThemesTest]::Post($terminal, [ListThemesTest]::WM_KEYUP, $virtualKey, 0xC0000000L -bor $flags)
    Start-Sleep -Milliseconds 150
}

function Send-Line([string]$text) {
    foreach ($ch in $text.ToCharArray()) {
        [ListThemesTest]::Post($terminal, [ListThemesTest]::WM_CHAR, [int]$ch, 1)
        Start-Sleep -Milliseconds 15
    }
    Start-Sleep -Milliseconds 300
    Send-Key 0x0D 0x1C
}

# The fourth theme of the list, which three Down keys select.
function Get-FourthTheme {
    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = $ExePath
    $start.Arguments = '+list-themes --plain'
    $start.WorkingDirectory = $stage
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $child = New-Object System.Diagnostics.Process
    $child.StartInfo = $start
    try {
        if (-not $child.Start()) { throw 'Could not list the themes.' }
        $stdout = $child.StandardOutput.ReadToEndAsync()
        $stderr = $child.StandardError.ReadToEndAsync()
        if (-not $child.WaitForExit(30000)) { $child.Kill(); throw 'Listing the themes timed out.' }
        $names = @($stdout.Result -split "\r?\n" | Where-Object { $_ })
        if ($child.ExitCode -ne 0 -or $names.Count -lt 4) { throw "Could not list the themes: $($stderr.Result)" }
        $names[3] -replace ' \((resources|user)\)$', ''
    } finally { $child.Dispose() }
}

# $titleCommand makes the shell set the window title to 'ghostty-ready',
# which shows that its prompt reads what this test types.
function Test-Shell([string]$shell, [string]$shellCommand, [string]$titleCommand) {
    $script:proc = $null
    if (Test-Path -LiteralPath $saved) { Remove-Item -LiteralPath $saved }
    try {
        # No action is named, so the launcher must not wait for the window.
        $arguments = '--config-default-files=false --auto-update=off --shell-integration=none' +
            ' --command="' + $shellCommand + '"'
        $start = Start-Process -FilePath $launcher -ArgumentList $arguments -PassThru -WindowStyle Hidden
        if (-not $start.WaitForExit(15000)) {
            & taskkill.exe /PID $start.Id /T /F 2>$null | Out-Null
            throw "FAIL: $command.com waited for a window it started without an action"
        }
        if ($start.ExitCode -ne 0) { throw "FAIL: $command.com exited with $($start.ExitCode) after starting a window" }
        $deadline = (Get-Date).AddSeconds(15)
        do {
            $child = Get-CimInstance Win32_Process -Filter "ParentProcessId = $($start.Id)" |
                Where-Object { $_.ExecutablePath -eq $ExePath } | Select-Object -First 1
            if (-not $child) { Start-Sleep -Milliseconds 100 }
        } while (-not $child -and (Get-Date) -lt $deadline)
        if (-not $child) { throw "FAIL: $command.com did not start $ExePath" }
        $script:proc = Get-Process -Id $child.ProcessId
        [ListThemesTest]::ProcessId = $proc.Id
        Write-Output "PASS=$shell`: the launcher starts a window and returns"

        Wait-For { $proc.Refresh(); $proc.MainWindowHandle -ne [IntPtr]::Zero } 'test window'
        $script:window = [ListThemesTest]::Check($proc.MainWindowHandle)
        Wait-For { $script:terminal = [ListThemesTest]::Terminal($window); $script:terminal -ne [IntPtr]::Zero } 'owned terminal child'
        Send-Line $titleCommand
        Wait-For { [ListThemesTest]::Title($window) -ceq 'ghostty-ready' } "$shell prompt"

        Send-Line "$command +list-themes"
        Wait-For { [ListThemesTest]::Title($window) -like '*Theme Preview*' } 'theme browser'
        # The browser asks the terminal what it supports before it reads keys.
        Start-Sleep -Milliseconds 2500
        1..3 | ForEach-Object { Send-Key 0x28 0x50 -Extended } # Down
        Send-Key 0x0D 0x1C # Enter: the save screen
        Send-Key 0x57 0x11 # w: write the theme
        Wait-For { (Test-Path -LiteralPath $saved) -and
            ([System.IO.File]::ReadAllText($saved).Trim() -ceq "theme = $expected") } "the theme browser saving '$expected'" 15
        Write-Output "PASS=$shell`: keys reach the theme browser, which saved '$expected'"

        Send-Key 0x1B 0x01 # Esc: back to the list
        Send-Key 0x51 0x10 # q
        Wait-For { [ListThemesTest]::Title($window) -notlike '*Theme Preview*' } 'the theme browser exiting' 15
        $marker = Join-Path $taskDir "prompt-$shell.txt"
        Send-Line "echo back > `"$marker`""
        Wait-For { Test-Path -LiteralPath $marker } "the $shell prompt taking a command afterwards" 15
        Write-Output "PASS=$shell`: the prompt takes the next command and saw none of the browser's keys"
    } finally {
        if ($proc) {
            $proc.Refresh()
            if (-not $proc.HasExited) {
                # Only terminate the process tree created above, never other Ghostty instances.
                & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null
                $proc.WaitForExit(5000) | Out-Null
            }
        }
    }
}

$passed = $false
try {
    $expected = Get-FourthTheme
    Test-Shell 'cmd' 'cmd.exe' 'title ghostty-ready'
    Test-Shell 'powershell' 'powershell.exe -NoLogo -NoProfile' '$Host.UI.RawUI.WindowTitle = ''ghostty-ready'''
    $passed = $true
} finally {
    # A failure keeps the saved theme and prompt markers for diagnosis.
    Complete-TestArtifacts $taskDir $passed
}
