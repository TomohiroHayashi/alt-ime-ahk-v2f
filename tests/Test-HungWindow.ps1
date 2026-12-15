<#
.SYNOPSIS
    Regression test: does an Alt tap still get masked while the foreground app is hung?

.DESCRIPTION
    Starts the script under test, opens a window of its own, makes it the
    foreground window and then hangs its thread (it stops reading messages).
    It then taps LAlt and counts, with a keyboard hook of its own, how many
    taps the script masked with F13. A tap the script did not mask reaches
    the app as a lone Alt and opens the menu bar.

    The bug this guards against: IME_SET() sent WM_IME_CONTROL to the hung
    window's IME window with a plain SendMessage, which never returns, so the
    script's main thread stopped for good. The Alt hotkeys depend on a #HotIf
    expression that only the main thread can evaluate, so every later Alt
    went through unmasked. While waiting for #HotIf, the hook also overran
    the system's LowLevelHooksTimeout, and Windows removes a hook that does
    so 11 times: Alt stayed unmasked even after the app recovered.

    Phase 1 taps while the window is hung. Phase 2 lets the window recover,
    then taps again. Every tap of both phases must be masked.

    Exit every other instance of alt-ime-ahk first (including one started by
    Task Scheduler as admin): a second keyboard hook makes the result
    meaningless.

.PARAMETER AhkExe
    Path to AutoHotkey v2 (AutoHotkey64.exe). Not needed when -Script is an .exe.

.PARAMETER Script
    The .ahk script (or compiled .exe) to test. Defaults to the script in the
    repository root.

.PARAMETER Taps
    Number of taps per phase.

.EXAMPLE
    .\tests\Test-HungWindow.ps1 -AhkExe C:\Tools\AutoHotkey\AutoHotkey64.exe

.NOTES
    Exit code 0 when every tap was masked, 1 when at least one was not,
    2 when the test could not run.
#>
[CmdletBinding()]
param(
    [string]$AhkExe,
    [string]$Script,
    [ValidateRange(1, 100)][int]$Taps = 15
)

$ErrorActionPreference = 'Stop'
# Any unexpected error means the test did not run; never let it look like a pass.
trap { Write-Host "Test error: $_" -ForegroundColor Red; exit 2 }

Add-Type -ReferencedAssemblies System.Windows.Forms -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

public static class HungWindow {
    delegate IntPtr HookProc(int code, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll")] static extern void keybd_event(byte vk, byte sc, uint flags, UIntPtr extra);
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int vk);
    [DllImport("user32.dll")] static extern IntPtr SetWindowsHookEx(int id, HookProc fn, IntPtr mod, uint thread);
    [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr wParam, IntPtr lParam);
    [DllImport("kernel32.dll")] static extern IntPtr GetModuleHandle(string name);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, IntPtr pid);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint from, uint to, bool attach);
    [DllImport("user32.dll")] static extern bool IsHungAppWindow(IntPtr hwnd);
    [DllImport("kernel32.dll")] static extern void Sleep(uint ms);

    const byte VK_LMENU = 0xA4, SC_ALT = 0x38, VK_UNASSIGNED = 0x88;
    const int VK_F13 = 0x7C, WH_KEYBOARD_LL = 13, WM_KEYDOWN = 0x100, WM_SYSKEYDOWN = 0x104;
    const uint KEYEVENTF_KEYUP = 0x2;

    static int f13Downs;
    static HookProc hookProc; // kept in a field so the GC cannot collect it
    static volatile bool hang, recover;
    public static IntPtr Hwnd;

    // Counts the F13 presses the script under test sends to mask an Alt tap.
    public static void WatchF13() {
        var ready = new ManualResetEvent(false);
        var t = new Thread(() => {
            hookProc = (code, wParam, lParam) => {
                int msg = (int)wParam;
                if (code >= 0 && (msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN) && Marshal.ReadInt32(lParam) == VK_F13)
                    Interlocked.Increment(ref f13Downs);
                return CallNextHookEx(IntPtr.Zero, code, wParam, lParam);
            };
            SetWindowsHookEx(WH_KEYBOARD_LL, hookProc, GetModuleHandle(null), 0);
            ready.Set();
            Application.Run(); // a low-level hook is called through this thread's message loop
        });
        t.IsBackground = true;
        t.Start();
        ready.WaitOne();
    }

    // A window with a text box, on its own thread. Hang() stops that thread
    // from reading messages until Recover().
    public static void OpenWindow() {
        var created = new ManualResetEvent(false);
        var t = new Thread(() => {
            var form = new Form { Text = "Test-HungWindow", Width = 400, Height = 200, TopMost = true };
            form.Controls.Add(new TextBox { Dock = DockStyle.Fill, Multiline = true });
            var timer = new System.Windows.Forms.Timer { Interval = 50 };
            // Waits with the native Sleep: a managed wait on an STA thread keeps
            // pumping messages, so the window would never hang.
            timer.Tick += (s, e) => { if (hang) { hang = false; while (!recover) Sleep(50); } };
            timer.Start();
            form.Load += (s, e) => { Hwnd = form.Handle; created.Set(); };
            Application.Run(form);
        });
        t.SetApartmentState(ApartmentState.STA);
        t.IsBackground = true;
        t.Start();
        created.WaitOne();
    }

    // holdAlt: Windows lets a process take the foreground while Alt is down. Only
    // call it before the script under test starts, since Alt is what it reacts to.
    public static bool BringToFront(bool holdAlt) {
        IntPtr fg = GetForegroundWindow();
        uint fgThread = GetWindowThreadProcessId(fg, IntPtr.Zero), me = GetCurrentThreadId();
        bool attached = fg != IntPtr.Zero && fgThread != me && AttachThreadInput(me, fgThread, true);
        if (holdAlt) keybd_event(VK_LMENU, SC_ALT, 0, UIntPtr.Zero);
        SetForegroundWindow(Hwnd);
        if (holdAlt) {
            // An unassigned key between Alt down and up, so the lone Alt opens no menu.
            keybd_event(VK_UNASSIGNED, 0, 0, UIntPtr.Zero);
            keybd_event(VK_UNASSIGNED, 0, KEYEVENTF_KEYUP, UIntPtr.Zero);
            keybd_event(VK_LMENU, SC_ALT, KEYEVENTF_KEYUP, UIntPtr.Zero);
        }
        if (attached) AttachThreadInput(me, fgThread, false);
        Thread.Sleep(500);
        return IsForeground();
    }

    public static bool IsForeground() { return GetForegroundWindow() == Hwnd; }
    public static bool IsHung() { return IsHungAppWindow(Hwnd); }
    public static void Hang() { hang = true; }
    public static void Recover() { recover = true; }

    public static bool AltIsDown() { return (GetAsyncKeyState(VK_LMENU) & 0x8000) != 0; }

    public static void ReleaseAlt() {
        keybd_event(VK_LMENU, SC_ALT, KEYEVENTF_KEYUP, UIntPtr.Zero);
        Thread.Sleep(100);
    }

    // Returns how many of the taps were masked with F13.
    public static int Tap(int taps, int gapMs, int settleMs) {
        int before = Interlocked.CompareExchange(ref f13Downs, 0, 0);
        for (int i = 0; i < taps; i++) {
            keybd_event(VK_LMENU, SC_ALT, 0, UIntPtr.Zero);
            Thread.Sleep(30);
            keybd_event(VK_LMENU, SC_ALT, KEYEVENTF_KEYUP, UIntPtr.Zero);
            Thread.Sleep(gapMs);
        }
        Thread.Sleep(settleMs);
        return Interlocked.CompareExchange(ref f13Downs, 0, 0) - before;
    }
}
'@

# Resolved here, not as a param default: Windows PowerShell leaves $PSScriptRoot
# empty in param defaults under -File.
if (-not $Script) { $Script = Join-Path (Split-Path -Parent $PSScriptRoot) 'alt-ime-ahk-v2f.ahk' }
$Script = (Resolve-Path $Script).Path
if ($Script -like '*.exe') {
    $exe = $Script; $arguments = @()
} else {
    if (-not $AhkExe) { Write-Error 'Pass -AhkExe (path to AutoHotkey64.exe) to run an .ahk script.'; exit 2 }
    $exe = (Resolve-Path $AhkExe).Path; $arguments = @("`"$Script`"")
}

$others = Get-Process -ErrorAction SilentlyContinue |
    Where-Object { $_.ProcessName -match '^alt-ime-ahk|^AutoHotkey' }
if ($others) {
    $list = ($others | ForEach-Object { "$($_.ProcessName) (pid $($_.Id))" }) -join ', '
    Write-Host "Another AutoHotkey / alt-ime-ahk process is running: $list" -ForegroundColor Red
    Write-Host 'Exit it from the tray icon first; a second keyboard hook makes this test meaningless.'
    exit 2
}

[HungWindow]::WatchF13()
[HungWindow]::OpenWindow()
if (-not [HungWindow]::BringToFront($true)) {
    Write-Host 'Could not make the test window the foreground window. Cannot test.' -ForegroundColor Red
    exit 2
}

Write-Host "Testing: $Script"
$startArgs = @{ FilePath = $exe; PassThru = $true }
if ($arguments) { $startArgs.ArgumentList = $arguments }
$proc = Start-Process @startArgs
$failed = $false
try {
    Start-Sleep -Seconds 2 # let the script install its keyboard hook
    if ($proc.HasExited) { Write-Error "The script exited early (exit code $($proc.ExitCode))."; exit 2 }
    if (-not [HungWindow]::IsForeground() -and -not [HungWindow]::BringToFront($false)) {
        Write-Host 'The test window lost the foreground. Cannot test.' -ForegroundColor Red
        exit 2
    }

    # Without this, a script that never masks anything, or a watcher that never
    # sees F13, would make every result below meaningless.
    $masked = [HungWindow]::Tap(3, 300, 500)
    if ($masked -ne 3) {
        Write-Host "Before the hang, only $masked of 3 taps were masked. Cannot test." -ForegroundColor Red
        exit 2
    }

    [HungWindow]::Hang()
    $deadline = (Get-Date).AddSeconds(15)
    while (-not [HungWindow]::IsHung() -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 250 }
    if (-not [HungWindow]::IsHung() -or -not [HungWindow]::IsForeground()) {
        Write-Host 'The test window did not become a hung foreground window. Cannot test.' -ForegroundColor Red
        exit 2
    }

    # A hook that waits for #HotIf can take over a second per key event, so give
    # the unmasked case time to finish before counting.
    $phases = [ordered]@{}
    $phases['While hung'] = [HungWindow]::Tap($Taps, 500, 3000)
    [HungWindow]::Recover()
    Start-Sleep -Seconds 2
    $phases['After recovery'] = [HungWindow]::Tap($Taps, 500, 3000)

    foreach ($name in $phases.Keys) {
        $n = $phases[$name]
        $color = if ($n -eq $Taps) { 'Green' } else { 'Red' }
        Write-Host ("{0}: {1} of {2} taps masked" -f $name, $n, $Taps) -ForegroundColor $color
        if ($n -ne $Taps) { $failed = $true }
    }
} finally {
    [HungWindow]::Recover()
    if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }
    if ([HungWindow]::AltIsDown()) { [HungWindow]::ReleaseAlt() }
}

if ($failed) { Write-Host 'FAIL' -ForegroundColor Red; exit 1 }
Write-Host 'PASS' -ForegroundColor Green
exit 0
