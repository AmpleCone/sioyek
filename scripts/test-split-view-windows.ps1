param(
    [string]$RuntimeDir = (Join-Path $PSScriptRoot '../../sioyek-build/out/split-view/run'),
    [string]$FixtureDir = (Join-Path $PSScriptRoot '../.perf/delivery-fixtures'),
    [double]$Scale = 1,
    [int]$Samples = 0,
    [switch]$NativeInput,
    [switch]$NativeSearchOnly,
    [switch]$NativeSmartJump,
    [switch]$SmartJumpOverview,
    [switch]$PixelOnly,
    [switch]$Sliced
)
$ErrorActionPreference = 'Stop'
$runtime = (Resolve-Path -LiteralPath $RuntimeDir).Path
$testRoot = Join-Path (Split-Path -Parent $runtime) 'tmp'
$fixtureRoot = (Resolve-Path -LiteralPath $FixtureDir).Path
New-Item -ItemType Directory -Force -Path $testRoot | Out-Null
$first = Join-Path $fixtureRoot 'paper.pdf'
$second = Join-Path $fixtureRoot 'images.pdf'
$instance = 'split-view-smoke-' + [Guid]::NewGuid().ToString('N')
$sandbox = Join-Path $testRoot $instance
New-Item -ItemType Directory -Path $sandbox | Out-Null
& robocopy.exe $runtime $sandbox /E /XF '*.db' '*.db-*' last_document_path.txt prefs_user.config keys_user.config /NJH /NJS /NFL /NDL /NP | Out-Null
if ($LASTEXITCODE -ge 8) { throw 'Could not copy the portable test deployment' }
$exe = Join-Path $sandbox 'sioyek.exe'
@(
    'should_launch_new_window 0'
    'should_load_tutorial_when_no_other_file 0'
    'single_main_window_size 1000 720'
    'wheel_zoom_on_cursor 1'
    'alphabetic_link_tags 0'
    "msaa_samples $Samples"
    "sliced_rendering $([int]$Sliced.IsPresent)"
    if ($NativeSearchOnly) { 'super_fast_search 0' }
    if ($NativeSmartJump -and !$SmartJumpOverview) { 'right_click_command smart_jump_under_cursor' }
) | Set-Content -LiteralPath (Join-Path $sandbox 'prefs_user.config') -Encoding ascii

function Start-Viewer([string[]]$Arguments) {
    $start = [Diagnostics.ProcessStartInfo]::new($exe)
    $start.WorkingDirectory = $sandbox
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.Environment['APPDATA'] = $sandbox
    $start.Environment['LOCALAPPDATA'] = $sandbox
    $start.Environment['PATH'] = "$runtime;$env:PATH"
    $start.Environment['QT_PLUGIN_PATH'] = $runtime
    $start.Environment['QML_IMPORT_PATH'] = Join-Path $runtime 'qml'
    $start.Environment['QT_SCALE_FACTOR'] = $Scale.ToString([Globalization.CultureInfo]::InvariantCulture)
    $start.Environment['QT_FORCE_STDERR_LOGGING'] = '1'
    foreach ($arg in (@('--instance-name', $instance) + $Arguments)) { $start.ArgumentList.Add($arg) }
    return [Diagnostics.Process]::Start($start)
}

function Invoke-Viewer([string[]]$Arguments) {
    $client = Start-Viewer $Arguments
    try {
        $stdout = $client.StandardOutput.ReadToEndAsync()
        $stderr = $client.StandardError.ReadToEndAsync()
        if (!$client.WaitForExit(10000)) { $client.Kill(); throw "Client timeout: $Arguments" }
        $diagnostic = $stderr.GetAwaiter().GetResult()
        if ($client.ExitCode -ne 0 -or $diagnostic -match 'cannot connect|Cannot start IPC|cannot attach') {
            throw "Client failure: $Arguments. $diagnostic"
        }
        return $stdout.GetAwaiter().GetResult()
    } finally { $client.Dispose() }
}

function Command([string]$Name) {
    if ($Name -eq 'close_window') {
        Invoke-Viewer @('--nofocus', '--execute-command', $Name) | Out-Null
    } else {
        Invoke-Viewer @('--nofocus', '--execute-command', $Name, '--wait-for-response') | Out-Null
    }
}

function State {
    $arguments = @('--nofocus', '--execute-command', 'get_state_json', '--wait-for-response')
    try { $stdout = Invoke-Viewer $arguments }
    catch {
        if ($_.Exception.Message -notlike 'Client timeout:*') { throw }
        Write-Host 'Retrying the read-only viewer state after an IPC timeout'
        $stdout = Invoke-Viewer $arguments
    }
    $line = ($stdout -split '\r?\n' | Where-Object { $_.TrimStart().StartsWith('[') } | Select-Object -Last 1)
    if (!$line) { throw "No viewer state: $stdout" }
    $state = @(ConvertFrom-Json -InputObject $line)[0]
    return $state
}

function Confirm([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
    Write-Output "PASS $Message"
}

function Confirm-Viewport($Pane, [string]$Message) {
    Confirm ($Pane.view_width -eq $Pane.canvas_width -and $Pane.view_height -eq $Pane.canvas_height -and
        $Pane.view_width -gt 0 -and $Pane.view_height -gt 0) $Message
}

function Write-PixelFixture([string]$Path, [switch]$Reference) {
    $stream = "1 0 0 rg 100 225 200 50 re f`n"
    $objects = @(
        '<< /Type /Catalog /Pages 2 0 R >>'
        '<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 2 >>'
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 401 503] /Resources << >> /Contents 4 0 R /Annots [6 0 R] >>'
        "<< /Length $($stream.Length) >>`nstream`n${stream}endstream"
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 401 503] /Resources << >> /Contents 4 0 R >>'
        '<< /Type /Annot /Subtype /Link /Rect [100 225 300 275] /Border [0 0 0] /Dest [5 0 R /Fit] >>'
    )
    if ($Reference) {
        $objects[2] = '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 401 503] /Resources << /Font << /F1 7 0 R >> >> /Contents 4 0 R >>'
        $objects[4] = '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 401 503] /Resources << /Font << /F1 7 0 R >> >> /Contents 6 0 R >>'
        $source = "BT /F1 20 Tf 170 245 Td (See Figure 1.) Tj ET`n"
        $target = "BT /F1 20 Tf 60 400 Td (Figure 1. Smart Jump target) Tj ET`n"
        $objects[3] = "<< /Length $($source.Length) >>`nstream`n${source}endstream"
        $objects[5] = "<< /Length $($target.Length) >>`nstream`n${target}endstream"
        $objects += '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>'
    }
    $pdf = [Text.StringBuilder]::new("%PDF-1.4`n")
    $offsets = foreach ($i in 0..($objects.Count - 1)) {
        $pdf.Length
        [void]$pdf.Append("$($i+1) 0 obj`n$($objects[$i])`nendobj`n")
    }
    $xref = $pdf.Length
    $size = $objects.Count + 1
    [void]$pdf.Append("xref`n0 $size`n0000000000 65535 f `n")
    foreach ($offset in $offsets) { [void]$pdf.Append(("{0:0000000000} 00000 n `n" -f $offset)) }
    [void]$pdf.Append("trailer`n<< /Size $size /Root 1 0 R >>`nstartxref`n$xref`n%%EOF`n")
    [IO.File]::WriteAllText($Path, $pdf.ToString(), [Text.Encoding]::ASCII)
}

function Confirm-RenderedPixels($Pane, [string]$Path) {
    $frame = [System.Drawing.Bitmap]::new($Path)
    try {
        $row = [int](($Pane.view_height / 2 + (253 - $Pane.y_offset) * $Pane.zoom) * $Pane.device_pixel_ratio)
        $column = [int](($Pane.view_width / 2 + $Pane.x_offset * $Pane.zoom) * $Pane.device_pixel_ratio)
        if ($row -lt 0 -or $row -ge $frame.Height -or $column -lt 0 -or $column -ge $frame.Width) {
            throw 'Test rectangle center is outside the framebuffer'
        }
        $redWidth = 0
        $redHeight = 0
        $left = $frame.Width
        $top = $frame.Height
        for ($x = 0; $x -lt $frame.Width; ++$x) {
            $pixel = $frame.GetPixel($x, $row)
            if ($pixel.R -ge 210 -and $pixel.G -lt 50 -and $pixel.B -lt 50) {
                $left = [math]::Min($left, $x)
                ++$redWidth
            }
        }
        for ($y = 0; $y -lt $frame.Height; ++$y) {
            $pixel = $frame.GetPixel($column, $y)
            if ($pixel.R -ge 210 -and $pixel.G -lt 50 -and $pixel.B -lt 50) {
                $top = [math]::Min($top, $y)
                ++$redHeight
            }
        }
        $physicalZoom = $Pane.zoom * $Pane.device_pixel_ratio
        Write-Output "PDF rectangle actual=${redWidth}x${redHeight} expected=$([math]::Round(200 * $physicalZoom))x$([math]::Round(50 * $physicalZoom)) physical pixels"
        Confirm ([math]::Abs($redWidth - 200 * $physicalZoom) -le 3 -and
            [math]::Abs($redHeight - 50 * $physicalZoom) -le 3) 'split framebuffer draws known PDF geometry at the expected physical scale'
        Confirm ([math]::Abs($left - ($column - 100 * $physicalZoom)) -le 3 -and
            [math]::Abs($top - ($row - 25 * $physicalZoom)) -le 3) 'split framebuffer rectangle starts at the expected physical position'
    } finally { $frame.Dispose() }
}

if ($NativeInput -or $NativeSearchOnly -or $NativeSmartJump) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class SplitInput {
    [StructLayout(LayoutKind.Sequential)] public struct Point { public int x, y; }
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int left, top, right, bottom; }
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern bool AttachThreadInput(uint from, uint to, bool attach);
    [DllImport("user32.dll")] private static extern bool BringWindowToTop(IntPtr window);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr window, int command);
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr window, out Rect bounds);
    [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr window, ref Point point);
    [DllImport("user32.dll")] public static extern bool GetCursorPos(out Point point);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(Point point);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
    [DllImport("user32.dll")] private static extern bool EnumWindows(Visitor visitor, IntPtr extra);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] public static extern void keybd_event(byte key, byte scan, uint flags, UIntPtr extra);
    [DllImport("user32.dll")] public static extern uint MapVirtualKey(uint key, uint mapType);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr LoadKeyboardLayout(string name, uint flags);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr window, uint message, IntPtr wparam, IntPtr lparam);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
    private delegate bool Visitor(IntPtr window, IntPtr extra);
    public static bool FocusViewer(IntPtr window) {
        if (window == IntPtr.Zero) return false;
        if (SetForegroundWindow(window) || GetForegroundWindow() == window) return true;
        uint current = GetCurrentThreadId();
        uint foreground = GetWindowThreadProcessId(GetForegroundWindow(), out _);
        if (foreground == 0 || current == foreground || !AttachThreadInput(current, foreground, true)) return false;
        try {
            BringWindowToTop(window);
            SetForegroundWindow(window);
            return GetForegroundWindow() == window;
        } finally {
            AttachThreadInput(current, foreground, false);
        }
    }
    public static int VisibleWindows(uint pid) {
        int count = 0;
        EnumWindows((window, extra) => {
            GetWindowThreadProcessId(window, out uint owner);
            if (owner == pid && IsWindowVisible(window)) ++count;
            return true;
        }, IntPtr.Zero);
        return count;
    }
}
'@
}

function Send-SplitKey([byte]$key,[bool]$shift = $false) {
    if ([SplitInput]::GetForegroundWindow() -ne $viewer.MainWindowHandle) { throw 'Test viewer lost foreground focus' }
    [SplitInput]::keybd_event(0x11, 0, 0, [UIntPtr]::Zero)
    if ($shift) { [SplitInput]::keybd_event(0x10, 0, 0, [UIntPtr]::Zero) }
    try {
        [SplitInput]::keybd_event($key, 0, 0, [UIntPtr]::Zero)
        [SplitInput]::keybd_event($key, 0, 2, [UIntPtr]::Zero)
    } finally {
        if ($shift) { [SplitInput]::keybd_event(0x10, 0, 2, [UIntPtr]::Zero) }
        [SplitInput]::keybd_event(0x11, 0, 2, [UIntPtr]::Zero)
    }
    Start-Sleep -Milliseconds 250
}

function Focus-TestViewer {
    $viewer.Refresh()
    $target = $viewer.MainWindowHandle
    if (![SplitInput]::FocusViewer($target)) {
        $shell = New-Object -ComObject WScript.Shell
        [void]$shell.AppActivate($viewer.Id)
    }
    Start-Sleep -Milliseconds 200
    Confirm ([SplitInput]::GetForegroundWindow() -eq $target -and $target -ne 0) 'native test viewer has foreground'
}

function Send-SearchKey([byte]$Key, [bool]$Shift = $false) {
    if ([SplitInput]::GetForegroundWindow() -ne $viewer.MainWindowHandle) { throw 'Test viewer lost foreground focus' }
    $scan = [byte][SplitInput]::MapVirtualKey($Key, 0)
    if ($Shift) { [SplitInput]::keybd_event(0x10, 0, 0, [UIntPtr]::Zero) }
    try {
        [SplitInput]::keybd_event($Key, $scan, 0, [UIntPtr]::Zero)
        Start-Sleep -Milliseconds 40
        [SplitInput]::keybd_event($Key, $scan, 2, [UIntPtr]::Zero)
    } finally {
        if ($Shift) { [SplitInput]::keybd_event(0x10, 0, 2, [UIntPtr]::Zero) }
    }
}

function Get-SearchStage([string]$Stage, [bool]$Right, [string]$EditorValue) {
    $focus = powershell.exe -NoProfile -Command @'
Add-Type -AssemblyName UIAutomationClient
$element = [Windows.Automation.AutomationElement]::FocusedElement
$current = $element.Current
[pscustomobject]@{
    pid = $current.ProcessId
    widget = $current.ClassName
    left = $current.BoundingRectangle.Left
    value = $element.GetCurrentPropertyValue([Windows.Automation.ValuePatternIdentifiers]::ValueProperty)
} | ConvertTo-Json -Compress
'@ | ConvertFrom-Json
    $state = State
    Write-Host "$Stage focus=$($focus.widget) x=$($focus.left) text=$($focus.value) active=$($state.active_pane)/$($state.secondary_pane.active_pane) results=$($state.num_search_results)/$($state.secondary_pane.num_search_results) y=$($state.y_offset)/$($state.secondary_pane.y_offset) linked=$($state.linked_navigation)"
    if ($state.active_pane -eq $Right -or $state.secondary_pane.active_pane -ne $Right) {
        throw "$Stage changed the active pane"
    }
    if ($focus.pid -ne $viewer.Id -or ($focus.widget -eq 'MyLineEdit') -ne $PSBoundParameters.ContainsKey('EditorValue') -or
        ($PSBoundParameters.ContainsKey('EditorValue') -and $focus.value -cne $EditorValue)) {
        throw "$Stage has unexpected Qt keyboard focus or editor text"
    }
    return $state
}

function Test-NativeSearch {
    Focus-TestViewer
    # Keep the test's native letters out of the system IME composition path.
    $layout = [SplitInput]::LoadKeyboardLayout('00000409', 0)
    if ($layout -eq [IntPtr]::Zero -or ![SplitInput]::PostMessage($viewer.MainWindowHandle, 0x50, [IntPtr]::Zero, $layout)) {
        throw 'Could not request the English keyboard layout for the test window'
    }
    Command 'toggle_split'
    foreach ($different in @($false, $true)) {
        foreach ($right in @($false, $true)) {
            if ($different) {
                if ($right) {
                    Command 'swap_split_panes'
                } else {
                    Command 'focus_right_pane'
                    Invoke-Viewer @('--nofocus', '--reuse-window', $second) | Out-Null
                }
            }
            foreach ($linked in @($false, $true)) {
                if ((State).linked_navigation -ne $linked) { Command 'toggle_linked_navigation' }
                if ($right) { Send-SplitKey 0x48; Send-SearchKey 0x1B; Send-SplitKey 0x4C }
                else { Send-SplitKey 0x4C; Send-SearchKey 0x1B; Send-SplitKey 0x48 }
                Send-SearchKey 0x1B
                Command 'goto_beginning'
                $case = "different=$different right=$right linked=$linked"
                $before = Get-SearchStage "$case before" $right
                $reader = if ($right) { $before.secondary_pane } else { $before }
                $other = if ($right) { $before } else { $before.secondary_pane }
                $otherPath = if ($different) { $second } else { $first }
                Confirm ([IO.Path]::GetFullPath($reader.document_path) -eq $first -and
                    [IO.Path]::GetFullPath($other.document_path) -eq $otherPath) "$case has the expected PDFs"

                # Exercise both default shortcuts through the Windows keyboard path.
                if ($linked) { Send-SplitKey 0x46 } else { Send-SearchKey 0xBF }
                $null = Get-SearchStage "$case open" $right -EditorValue ''
                foreach ($letter in 'THE'.ToCharArray()) { Send-SearchKey ([byte]$letter) }
                $null = Get-SearchStage "$case type" $right -EditorValue 'the'
                Send-SearchKey 0x0D
                $state = Get-SearchStage "$case Enter" $right
                for ($i = 0; $i -lt 12; ++$i) {
                    $reader = if ($right) { $state.secondary_pane } else { $state }
                    if ($reader.num_search_results -gt 0) { break }
                    Start-Sleep -Milliseconds 150
                    $state = State
                }
                $result = Get-SearchStage "$case results" $right
                $reader = if ($right) { $result.secondary_pane } else { $result }
                $peer = if ($right) { $result } else { $result.secondary_pane }
                Confirm ($reader.num_search_results -gt 0 -and !$peer.searching) "$case keeps search results in the origin"

                Send-SearchKey 0x4E
                $jump = Get-SearchStage "$case next" $right
                $moved = if ($right) { $jump.secondary_pane } else { $jump }
                $peer = if ($right) { $jump } else { $jump.secondary_pane }
                Confirm ($moved.y_offset -ne $reader.y_offset -and $peer.y_offset -eq $other.y_offset) "$case next result moves only the origin"
                Send-SearchKey 0x4E $true
                $null = Get-SearchStage "$case previous" $right
                Send-SearchKey 0x1B
                $null = Get-SearchStage "$case clear results" $right
                Send-SearchKey 0xBF
                $null = Get-SearchStage "$case reopen" $right -EditorValue ''
                Send-SearchKey 0x1B
                $cancelled = Get-SearchStage "$case Esc" $right
                $reader = if ($right) { $cancelled.secondary_pane } else { $cancelled }
                Confirm (!$reader.searching) "$case Esc closes the editor without starting a search"
            }
        }
    }
}

function Move-TestPointer([int]$x,[int]$y) {
    $point = [SplitInput+Point]::new()
    $point.x = $x
    $point.y = $y
    [uint32]$owner = 0
    [void][SplitInput]::GetWindowThreadProcessId([SplitInput]::WindowFromPoint($point), [ref]$owner)
    if ($owner -ne $viewer.Id) { throw "Test coordinate ($x, $y) belongs to PID $owner instead of $($viewer.Id)" }
    [void][SplitInput]::SetCursorPos($x, $y)
}

function Test-NativeSmartJump {
    $pdf = Join-Path $sandbox 'smart-jump.pdf'
    Write-PixelFixture $pdf -Reference
    Invoke-Viewer @('--nofocus', '--reuse-window', $pdf) | Out-Null
    $windowRect = if ($SmartJumpOverview) { '80 60 900 600' } else { '80 60 1057 733' }
    Command "set_window_rect($windowRect);toggle_split"
    Focus-TestViewer
    $previousDpi = [SplitInput]::SetThreadDpiAwarenessContext([IntPtr](-4))
    $original = [SplitInput+Point]::new()
    [void][SplitInput]::GetCursorPos([ref]$original)
    try {
        foreach ($different in @($false, $true)) {
            if ($different) {
                Command 'focus_right_pane'
                Invoke-Viewer @('--nofocus', '--reuse-window', $first) | Out-Null
            }
            foreach ($secondary in @($false, $true)) {
                if ($different -and $secondary) { Command 'swap_split_panes' }
                foreach ($layout in @('horizontal', 'vertical')) {
                    if ((State).split_layout -ne $layout) {
                        Command $(if ($layout -eq 'horizontal') { 'toggle_split' } else { 'toggle_horizontal_split' })
                    }
                    Command 'center_split_divider'
                    $own = if ($secondary) { 'focus_right_pane' } else { 'focus_left_pane' }
                    $peer = if ($secondary) { 'focus_left_pane' } else { 'focus_right_pane' }
                    foreach ($linked in @($false, $true)) {
                        if ((State).linked_navigation) { Command 'toggle_linked_navigation' }
                        Command "$peer;fit_to_page_height"
                        if ($linked) { Command 'zoom_out' }
                        Command "$own;fit_to_page_height"
                        if ($linked) { Command 'toggle_linked_navigation' }
                        for ($click = 0; $click -lt 2; ++$click) {
                            Command "$own;close_overview;goto_page_with_page_number(1);$peer;close_overview"
                            $before = State
                            $reader = if ($secondary) { $before.secondary_pane } else { $before }
                            $other = if ($secondary) { $before } else { $before.secondary_pane }
                            $label = "layout=$layout secondary=$secondary different=$different linked=$linked click=$click"
                            if ($reader.document_path -notlike '*smart-jump.pdf' -or $reader.center_page -ne 0 -or
                                ($reader.document_path -eq $other.document_path) -eq $different) { throw "$label fixture setup failed" }
                            $origin = [SplitInput+Point]::new()
                            [void][SplitInput]::ClientToScreen($viewer.MainWindowHandle, [ref]$origin)
                            $dpr = $reader.device_pixel_ratio
                            $x = $reader.canvas_width / 2 + (235 - 401 / 2 + $reader.x_offset) * $reader.zoom
                            $y = $reader.canvas_height / 2 + (251 - $reader.y_offset) * $reader.zoom
                            if ($secondary) {
                                if ($layout -eq 'horizontal') { $x += $before.split_sizes[0] + 3 }
                                else { $y += $before.split_sizes[0] + 3 }
                            }
                            if ([SplitInput]::GetForegroundWindow() -ne $viewer.MainWindowHandle) { Focus-TestViewer }
                            Move-TestPointer ($origin.x + [math]::Round($x * $dpr)) ($origin.y + [math]::Round($y * $dpr))
                            [SplitInput]::mouse_event(0x08, 0, 0, 0, [UIntPtr]::Zero)
                            [SplitInput]::mouse_event(0x10, 0, 0, 0, [UIntPtr]::Zero)
                            Start-Sleep -Milliseconds 180
                            $after = State
                            $jumped = if ($secondary) { $after.secondary_pane } else { $after }
                            $untouched = if ($secondary) { $after } else { $after.secondary_pane }
                            Write-Output "$label DPR=$dpr zoom=$($reader.zoom)/$($other.zoom) page=$($jumped.center_page) overview=$($jumped.overview.target_page) y=$($jumped.y_offset)"
                            $reachedTarget = if ($SmartJumpOverview) {
                                $jumped.overview -and $jumped.overview.target_page -eq 1 -and $jumped.center_page -eq 0
                            } else { $jumped.center_page -eq 1 }
                            Confirm ($jumped.active_pane -and $reachedTarget -and
                                $untouched.document_path -eq $other.document_path -and $untouched.x_offset -eq $other.x_offset -and
                                $untouched.y_offset -eq $other.y_offset -and $untouched.zoom -eq $other.zoom -and
                                !$untouched.overview) "$label right-click targets only the receiving pane"
                        }
                    }
                }
            }
        }
    } finally {
        [void][SplitInput]::SetCursorPos($original.x, $original.y)
        [void][SplitInput]::SetThreadDpiAwarenessContext($previousDpi)
    }
}

function Test-PixelFixture {
    if ((State).split_layout -ne 'horizontal') { Command 'toggle_split' }
    Command 'focus_right_pane'
    $pixelFixture = Join-Path $sandbox 'pixel-fixture.pdf'
    Write-PixelFixture $pixelFixture
    Invoke-Viewer @('--nofocus', '--reuse-window', $pixelFixture) | Out-Null
    Command 'goto_page_with_page_number(1);fit_to_page_height;goto_page_with_page_number(1)'
    $pixelState = (State).secondary_pane
    Confirm ($pixelState.document_path -like '*pixel-fixture.pdf' -and $pixelState.center_page -eq 0) 'pixel fixture is on page one in the secondary pane'
    Write-Output "Pixel view: $($pixelState.view_width)x$($pixelState.view_height), zoom=$($pixelState.zoom), DPR=$($pixelState.device_pixel_ratio), offsets=$($pixelState.x_offset),$($pixelState.y_offset)"
    $splitPng = Join-Path $sandbox 'split-pixels.png'
    Command 'wait_for_renders_to_finish'
    for ($i = 0; $i -lt 4; ++$i) {
        Command "framebuffer_screenshot($splitPng)"
        $renderedState = (State).secondary_pane
        Write-Output "Captured view zoom=$($renderedState.zoom), center=$($renderedState.center_page), offsets=$($renderedState.x_offset),$($renderedState.y_offset)"
        try {
            Confirm-RenderedPixels $renderedState $splitPng
            break
        } catch {
            if ($i -eq 3) { throw }
            Start-Sleep -Milliseconds 150
        }
    }
    $beforeLink = State
    Command 'open_link(0)'
    $afterLink = State
    Confirm ($afterLink.secondary_pane.center_page -eq 1 -and $beforeLink.secondary_pane.center_page -eq 0 -and
        $afterLink.y_offset -eq $beforeLink.y_offset) 'internal PDF link jumps within the invoking pane'
    if ($NativeInput) {
        Command 'goto_page_with_page_number(1);portal_to_link(0)'
        $beforePortal = State
        Focus-TestViewer
        [SplitInput]::keybd_event(0x09, 0, 0, [UIntPtr]::Zero)
        [SplitInput]::keybd_event(0x09, 0, 2, [UIntPtr]::Zero)
        Start-Sleep -Milliseconds 250
        $afterPortal = State
        Confirm ($afterPortal.secondary_pane.active_pane -and $afterPortal.secondary_pane.center_page -eq 1 -and
            $afterPortal.y_offset -eq $beforePortal.y_offset) 'native Tab follows a portal without switching panes'
    }
}

$viewer = Start-Viewer @($first)
$viewerOut = $viewer.StandardOutput.ReadToEndAsync()
$viewerErr = $viewer.StandardError.ReadToEndAsync()
try {
    $deadline = (Get-Date).AddSeconds(18)
    do {
        Start-Sleep -Milliseconds 200
        $viewer.Refresh()
        if ($viewer.HasExited) { throw "Viewer exited during startup: $($viewer.ExitCode)" }
    } until ($viewer.MainWindowHandle -ne 0 -or (Get-Date) -ge $deadline)
    $state = State
    Confirm (!$viewer.HasExited -and $state.document_path) 'Windows Qt viewer opened'
    Confirm ($state.document_path -like '*paper.pdf' -and !$state.secondary_pane) 'single pane opens PDF'
    if ($NativeSmartJump) {
        Test-NativeSmartJump
        Command 'close_window'
        Confirm ($viewer.WaitForExit(12000) -and $viewer.ExitCode -eq 0) 'Smart Jump test viewer exits normally'
        return
    }
    if ($NativeSearchOnly) {
        Test-NativeSearch
        Command 'close_window'
        Confirm ($viewer.WaitForExit(12000) -and $viewer.ExitCode -eq 0) 'search test viewer exits normally'
        return
    }
    Command 'set_window_rect(80 60 1057 733);fit_to_page_width'
    $single = State
    Confirm-Viewport $single 'single reader uses actual canvas size'
    $png = Join-Path $sandbox 'single.png'
    Invoke-Viewer @('--nofocus', '--execute-command', 'framebuffer_screenshot', '--execute-command-data', $png, '--wait-for-response') | Out-Null
    for ($i = 0; $i -lt 30 -and !(Test-Path -LiteralPath $png -PathType Leaf); ++$i) {
        Start-Sleep -Milliseconds 100
    }
    Confirm (Test-Path -LiteralPath $png -PathType Leaf) 'single pane captured a rendered framebuffer'
    Add-Type -AssemblyName System.Drawing
    $bitmap = [System.Drawing.Image]::FromFile($png)
    try {
        Confirm ([math]::Abs($bitmap.Width - $single.view_width * $single.device_pixel_ratio) -le 1 -and
            [math]::Abs($bitmap.Height - $single.view_height * $single.device_pixel_ratio) -le 1) 'framebuffer matches physical pixels at current DPR'
    } finally { $bitmap.Dispose() }

    Command 'toggle_split'
    $state = State
    Confirm ($state.split_layout -eq 'horizontal' -and $state.secondary_pane.document_path -eq $state.document_path) 'side-by-side split opens the same PDF'
    Confirm ($state.secondary_pane.active_pane) 'new secondary pane receives focus'
    Confirm-Viewport $state 'first pane uses canvas dimensions'
    Confirm-Viewport $state.secondary_pane 'second pane uses canvas dimensions'
    Write-Output "Zoom and width single=$($single.zoom)/$($single.view_width) split=$($state.zoom)/$($state.view_width) and $($state.secondary_pane.zoom)/$($state.secondary_pane.view_width)"
    Confirm ([math]::Abs($state.zoom / $state.view_width - $single.zoom / $single.view_width) -lt 0.00002 -and
        [math]::Abs($state.secondary_pane.zoom / $state.secondary_pane.view_width - $single.zoom / $single.view_width) -lt 0.00002) 'split preserves relative page width instead of cropping the original zoom'
    if ($PixelOnly) {
        Test-PixelFixture
        Command 'close_window'
        Confirm ($viewer.WaitForExit(12000) -and $viewer.ExitCode -eq 0) 'pixel test viewer exits normally'
        return
    }
    Command 'focus_left_pane;goto_beginning;focus_right_pane;next_page'
    $macroMove = State
    Confirm ($macroMove.secondary_pane.active_pane -and $macroMove.secondary_pane.page_number -gt $macroMove.page_number) 'a macro changes its reader only after an explicit pane switch'
    Command 'goto_beginning'
    $state = State
    Command 'search(the)'
    $searchState = State
    for ($i = 0; $i -lt 8 -and $searchState.secondary_pane.num_search_results -lt 1; ++$i) {
        Start-Sleep -Milliseconds 140
        $searchState = State
    }
    Confirm ($searchState.secondary_pane.num_search_results -gt 0 -and !$searchState.searching) 'text search results belong to the active pane'
    Command 'escape;goto_beginning'
    $state = State
    Command 'zoom_in'
    $zoomed = State
    Command 'next_page'
    $moved = State
    Confirm ($moved.secondary_pane.zoom -gt $state.secondary_pane.zoom -and $moved.zoom -eq $state.zoom) 'secondary zoom is independent'
    Write-Output "Page before zoom=$($state.secondary_pane.page_number) before flip=$($zoomed.secondary_pane.page_number) after flip=$($moved.secondary_pane.page_number), centers $($zoomed.secondary_pane.center_page)/$($moved.secondary_pane.center_page)"
    Confirm ($moved.secondary_pane.page_number -gt $zoomed.secondary_pane.page_number -and $moved.page_number -eq $state.page_number) 'secondary page navigation is independent'
    Command 'goto_page_with_page_number(3);prev_state'
    $back = State
    Confirm ($back.secondary_pane.page_number -eq $moved.secondary_pane.page_number -and $back.page_number -eq $moved.page_number) 'navigation history goes back only in the active pane'
    Command 'next_state'
    Confirm ((State).secondary_pane.page_number -eq 2) 'navigation history goes forward in the same pane'
    Command 'prev_state'
    $moved = State
    Command 'focus_left_pane'
    Confirm ((State).active_pane) 'focus switches to left pane'
    Command 'move_down'
    Start-Sleep -Milliseconds 250
    $scrolled = State
    Write-Output "Scroll offsets before=$($moved.y_offset)/$($moved.secondary_pane.y_offset) after=$($scrolled.y_offset)/$($scrolled.secondary_pane.y_offset)"
    Confirm ($scrolled.active_pane -and $scrolled.y_offset -gt $moved.y_offset -and $scrolled.secondary_pane.y_offset -eq $moved.secondary_pane.y_offset) 'focus left and scroll only left'

    Command 'set_window_rect(90 62 1143 691)'
    $resized = State
    Confirm-Viewport $resized 'first reader follows whole-window resize'
    Confirm-Viewport $resized.secondary_pane 'second reader follows whole-window resize'
    Confirm ($resized.view_width -ne $scrolled.view_width -and $resized.zoom -eq $scrolled.zoom -and
        $resized.y_offset -eq $scrolled.y_offset) 'whole-window resize keeps manual zoom and reading position'
    Command 'focus_right_pane;fit_to_page_height'
    $fitHeight = State
    Confirm ($fitHeight.secondary_pane.active_pane -and $fitHeight.zoom -eq $resized.zoom -and
        $fitHeight.secondary_pane.zoom -ne $resized.secondary_pane.zoom) 'fit-to-height uses only the newly focused pane'
    Command 'focus_left_pane'
    $scrolled = State

    Command 'move_split_divider_right'
    $wider = State
    Confirm ($wider.split_sizes[0] -gt $scrolled.split_sizes[0] -and $wider.y_offset -eq $scrolled.y_offset) 'move divider while keeping reading position'
    Command 'center_split_divider'
    $centered = State
    Confirm ([math]::Abs($centered.split_sizes[0] - $centered.split_sizes[1]) -le 2) 'center divider'
    Command 'focus_right_pane'
    Invoke-Viewer @('--nofocus', '--reuse-window', $second) | Out-Null
    $different = State
    Confirm ($different.document_path -like '*paper.pdf' -and $different.secondary_pane.document_path -like '*images.pdf') 'open a different PDF in the active pane'
    Command "goto_tab($first)"
    $reused = State
    Confirm ($reused.secondary_pane.active_pane -and $reused.secondary_pane.document_path -eq $reused.document_path) 'tab switch can open a PDF already displayed in the other pane'
    Command "goto_tab($second);focus_left_pane"
    $beforeId = State
    Invoke-Viewer @('--nofocus', '--window-id', [string]$beforeId.secondary_pane.window_id, '--execute-command', 'zoom_in', '--wait-for-response') | Out-Null
    $afterId = State
    Confirm ($afterId.active_pane -and $afterId.zoom -eq $beforeId.zoom -and
        $afterId.secondary_pane.zoom -gt $beforeId.secondary_pane.zoom) 'explicit pane ID dispatch leaves keyboard focus and the other reader unchanged'
    Command 'focus_right_pane'
    $different = State
    Command 'toggle_horizontal_split'
    $vertical = State
    Confirm ($vertical.split_layout -eq 'vertical' -and $vertical.secondary_pane.active_pane -and $vertical.secondary_pane.document_path -eq $different.secondary_pane.document_path) 'reorient existing panes without losing focus or PDFs'
    Command 'toggle_linked_navigation'
    $linkedBefore = State
    Command 'zoom_in'
    $linkedAfter = State
    Confirm ($linkedAfter.linked_navigation -and $linkedAfter.zoom -gt $linkedBefore.zoom -and $linkedAfter.secondary_pane.zoom -gt $linkedBefore.secondary_pane.zoom) 'linked zoom applies to both panes'
    Command 'swap_split_panes'
    $swapped = State
    Write-Output "Swap state prior focus=$($linkedAfter.active_pane) after=$($swapped.active_pane) PDFs=$($swapped.document_path) / $($swapped.secondary_pane.document_path)"
    Confirm ($swapped.active_pane -and $swapped.document_path -like '*images.pdf' -and $swapped.secondary_pane.document_path -like '*paper.pdf') 'swap keeps focus on the same PDF'

    Command 'focus_bottom_pane'
    Command 'search(the);toggle_horizontal_split'
    $collapsed = State
    Confirm (!$collapsed.secondary_pane -and $collapsed.document_path -like '*paper.pdf') 'collapse during search retains the active PDF'
    Command 'toggle_horizontal_split'
    $reopened = State
    Confirm ($reopened.secondary_pane.active_pane -and $reopened.secondary_pane.document_path -like '*paper.pdf' -and $reopened.document_path -like '*images.pdf') 'reopen remembers both PDFs and focus'
    for ($i = 0; $i -lt 6; ++$i) {
        Command 'toggle_horizontal_split;toggle_horizontal_split'
    }
    $repeated = State
    Confirm ($repeated.secondary_pane.active_pane -and $repeated.document_path -like '*images.pdf') 'six close and reopen cycles'
    if ($NativeInput) {
        Command 'toggle_horizontal_split'
        Focus-TestViewer
        $hwnd = $viewer.MainWindowHandle
        Send-SplitKey 0xdc
        Confirm ((State).split_layout -eq 'horizontal') 'native Ctrl+backslash opens side-by-side panes'
        Send-SplitKey 0xdc $true
        Confirm ((State).split_layout -eq 'vertical') 'native Ctrl+Shift+backslash reorients panes'
        Send-SplitKey 0x4a
        Confirm ((State).secondary_pane.active_pane) 'native Ctrl+J focuses the lower pane'
        $beforeMax = State
        [void][SplitInput]::ShowWindow($hwnd, 3)
        Start-Sleep -Milliseconds 250
        $max = State
        Confirm-Viewport $max.secondary_pane 'lower canvas dimensions stay accurate when maximized'
        Confirm ($max.secondary_pane.active_pane -and $max.view_height -gt $beforeMax.view_height) 'maximize preserves active pane'
        [void][SplitInput]::ShowWindow($hwnd, 9)
        Start-Sleep -Milliseconds 250
        $restored = State
        Confirm-Viewport $restored.secondary_pane 'restore updates lower canvas dimensions'
        Confirm ($restored.secondary_pane.active_pane -and $restored.view_height -eq $beforeMax.view_height) 'restore keeps active pane and prior dimensions'

        $original = [SplitInput+Point]::new()
        [void][SplitInput]::GetCursorPos([ref]$original)
        $previousDpi = [SplitInput]::SetThreadDpiAwarenessContext([IntPtr](-4))
        try {
            $bounds = [SplitInput+Rect]::new()
            $origin = [SplitInput+Point]::new()
            [void][SplitInput]::GetClientRect($hwnd, [ref]$bounds)
            [void][SplitInput]::ClientToScreen($hwnd, [ref]$origin)
            $x = $origin.x + [int]($bounds.right / 2)
            Move-TestPointer $x ($origin.y + [int]($bounds.bottom / 6))
            [SplitInput]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero)
            [SplitInput]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero)
            Start-Sleep -Milliseconds 200
            $beforeMouse = State
            Confirm ($beforeMouse.active_pane) 'click makes the upper pane active'
            [SplitInput]::mouse_event(0x800, 0, 0, 4294967176, [UIntPtr]::Zero)
            Start-Sleep -Milliseconds 250
            $afterWheel = State
            Confirm ($afterWheel.y_offset -gt $beforeMouse.y_offset -and $afterWheel.secondary_pane.y_offset -eq $beforeMouse.secondary_pane.y_offset) 'wheel scroll affects only the receiving pane'

            $cursorY = [int]($bounds.bottom / 6)
            $logicalY = $cursorY / $afterWheel.device_pixel_ratio
            $anchorBefore = $afterWheel.y_offset + ($logicalY - $afterWheel.view_height / 2) / $afterWheel.zoom
            [SplitInput]::keybd_event(0x11, 0, 0, [UIntPtr]::Zero)
            try { [SplitInput]::mouse_event(0x800, 0, 0, 120, [UIntPtr]::Zero) }
            finally { [SplitInput]::keybd_event(0x11, 0, 2, [UIntPtr]::Zero) }
            Start-Sleep -Milliseconds 250
            $wheelZoom = State
            $anchorAfter = $wheelZoom.y_offset + ($logicalY - $wheelZoom.view_height / 2) / $wheelZoom.zoom
            Confirm ($wheelZoom.zoom -gt $afterWheel.zoom -and $wheelZoom.secondary_pane.zoom -eq $afterWheel.secondary_pane.zoom -and
                [math]::Abs($anchorAfter - $anchorBefore) -lt 3) 'Ctrl+wheel zoom anchors on the cursor in the receiving pane'

            Command 'center_split_divider'
            $beforeDrag = State
            $y = $origin.y + [int]($bounds.bottom / 2)
            Move-TestPointer $x $y
            [SplitInput]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero)
            try {
                Move-TestPointer $x ($y + 60)
                Start-Sleep -Milliseconds 120
            } finally { [SplitInput]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero) }
            $afterDrag = State
            Confirm ($afterDrag.split_sizes[0] -gt $beforeDrag.split_sizes[0]) 'native mouse drag moves the divider'
        } finally {
            [void][SplitInput]::SetCursorPos($original.x, $original.y)
            [void][SplitInput]::SetThreadDpiAwarenessContext($previousDpi)
        }
        Command 'focus_bottom_pane'
        $windowCount = [SplitInput]::VisibleWindows($viewer.Id)
        Command 'toggle_window_configuration'
        Start-Sleep -Milliseconds 250
        Confirm ([SplitInput]::VisibleWindows($viewer.Id) -gt $windowCount) 'helper window can open while split view is active'
        Command 'toggle_window_configuration'
        Start-Sleep -Milliseconds 250
        Confirm ([SplitInput]::VisibleWindows($viewer.Id) -eq $windowCount) 'helper window can close without closing split view'
    }
    Test-PixelFixture
    Command 'close_window'
    Confirm ($viewer.WaitForExit(12000) -and $viewer.ExitCode -eq 0) 'close window from secondary pane and exit normally'
} finally {
    if (!$viewer.HasExited) { $viewer.Kill(); [void]$viewer.WaitForExit(5000) }
    $viewerOut.GetAwaiter().GetResult() | Set-Content -LiteralPath (Join-Path $sandbox 'viewer.stdout')
    $viewerErr.GetAwaiter().GetResult() | Set-Content -LiteralPath (Join-Path $sandbox 'viewer.stderr')
    $viewer.Dispose()
    Write-Output "Test data: $sandbox"
}
