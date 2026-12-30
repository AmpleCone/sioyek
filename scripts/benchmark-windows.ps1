#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Runtime,
    [string] $Executable,
    [string] $PaperPdf,
    [string] $ComplexPdf,
    [ValidateSet(0.5, 1, 2)] [double] $Scale = 1,
    [ValidateSet(0, 2, 4)] [int] $MsaaSamples,
    [switch] $LegacyMsaaEnvironment,
    [ValidateRange(1, 1024)] [int] $MuPdfStoreSizeMiB,
    [ValidateRange(0, [int]::MaxValue)] [int] $CpuPixmapBudgetMiB = 0,
    [switch] $Sliced,
    [switch] $GpuCounters,
    [switch] $RenderTrace,
    [switch] $QualityOnly,
    [switch] $SliceScroll,
    [switch] $SliceScrollOnly,
    [ValidateRange(12, 250)] [int] $ScrollStepMs = 55,
    [switch] $Lifecycle,
    [switch] $LifecycleStress,
    [switch] $LifecycleEviction,
    [switch] $LifecycleStoreSnapshots,
    [switch] $LifecycleFlushProbe,
    [switch] $Quick
)

$ErrorActionPreference = 'Stop'
$msaaRequested = if ($PSBoundParameters.ContainsKey('MsaaSamples')) { $MsaaSamples }
$storeRequested = if ($PSBoundParameters.ContainsKey('MuPdfStoreSizeMiB')) { $MuPdfStoreSizeMiB }
if ($SliceScrollOnly) { $SliceScroll = $true }
if ($SliceScroll -and !$Sliced) { throw 'Slice scroll scenarios require -Sliced' }
$lifecycleModes = @($Lifecycle, $LifecycleStress, $LifecycleEviction).Where({ $_.IsPresent }).Count
if ($lifecycleModes -and !$RenderTrace) { throw 'Lifecycle scenarios require -RenderTrace' }
if ($lifecycleModes -gt 1) { throw 'Choose one lifecycle scenario for each isolated run' }
if ($LifecycleFlushProbe -and !$Lifecycle) { throw 'The post-close flush probe requires -Lifecycle' }
if ($LifecycleStoreSnapshots -and !$lifecycleModes) { throw 'Store snapshots require a lifecycle scenario' }
$runtimePath = (Resolve-Path -LiteralPath $Runtime).Path
$stamp = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
$run = (New-Item -ItemType Directory -Force (Join-Path $PSScriptRoot "../.perf/$stamp")).FullName
$deployment = (New-Item -ItemType Directory (Join-Path $run 'app')).FullName
$instanceName = "sioyek-perf-$stamp"
$samplesPath = Join-Path $run 'samples.csv'
$statePath = Join-Path $run 'states.jsonl'
$gpuPath = Join-Path $run 'gpu.csv'
$tracePath = Join-Path $run 'render-trace.jsonl'

function New-Fixture([string] $Path, [int] $Pages, [int] $Marks, [switch] $TintPage, [switch] $MsaaChart, [int] $HeavyFirstPageMarks) {
    # A deterministic PDF with separate page streams. Graphics add drawing work
    # without requiring downloads, PDF libraries or installed fonts.
    $pdf = [Text.StringBuilder]::new()
    $offsets = [Collections.Generic.List[int]]::new()
    function Add-Object([string] $Body) {
        $offsets.Add($pdf.Length)
        # All PDF bytes are ASCII, so string offsets are byte offsets.
        [void] $pdf.Append("$($offsets.Count) 0 obj`n$Body`nendobj`n")
    }
    [void] $pdf.Append("%PDF-1.4`n")
    Add-Object '<< /Type /Catalog /Pages 2 0 R >>'
    $kids = (0..($Pages - 1) | ForEach-Object { "$(4 + 2 * $_) 0 R" }) -join ' '
    Add-Object "<< /Type /Pages /Count $Pages /Kids [ $kids ] >>"
    Add-Object '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>'
    for ($page = 1; $page -le $Pages; $page++) {
        $streamIndex = 3 + 2 * $page
        Add-Object "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F 3 0 R >> >> /Contents $streamIndex 0 R >>"
        $drawing = [Text.StringBuilder]::new()
        if ($MsaaChart) {
            [void] $drawing.Append(@'
0 g
BT /F 18 Tf 70 670 Td (Text rasterized by MuPDF) Tj ET
BT /F 6 Tf 70 640 Td (6 pt   Integral, contour and boundary) Tj ET
BT /F 8 Tf 70 618 Td (8 pt   Integral, contour and boundary) Tj ET
BT /F 12 Tf 70 590 Td (12 pt   Integral, contour and boundary) Tj ET
BT /F 18 Tf 70 520 Td (Fine lines inside the PDF) Tj ET
0.12 0.24 0.55 RG
0.2 w 70 410 m 490 492 l S
0.35 w 70 396 m 490 473 l S
0.6 w 70 380 m 490 455 l S
1 w 70 365 m 490 438 l S
0 g
BT /F 18 Tf 70 315 Td (Native Sioyek ink) Tj ET

'@)
        } elseif ($TintPage) {
            # Every interior pixel has a background, including the slice joints.
            [void] $drawing.Append("0.87 0.92 0.97 rg 0 0 612 792 re f 0.18 0.3 0.5 RG 2 w 24 24 m 588 768 l S`n")
        }
        if (!$MsaaChart) {
            [void] $drawing.Append("BT /F 24 Tf 54 730 Td (Benchmark page $page of $Pages) Tj ET`n")
            [void] $drawing.Append("BT /F 12 Tf 54 690 Td (Example: integral of x squared from zero to one = 1/3) Tj ET`n")
            [void] $drawing.Append("0.15 0.3 0.7 RG 0.5 w`n")
        }
        $marksOnPage = if ($page -eq 1 -and $HeavyFirstPageMarks) { $HeavyFirstPageMarks } else { $Marks }
        for ($mark = 0; $mark -lt $marksOnPage; $mark++) {
            $x = 50 + (($mark * 17 + $page * 13) % 500)
            $y = 60 + (($mark * 37 + $page * 7) % 600)
            [void] $drawing.Append("$x $y m $($x + 11) $($y + 3) $($x + 17) $($y + 30) $($x + 24) $($y + 12) c S`n")
        }
        Add-Object "<< /Length $($drawing.Length) >>`nstream`n${drawing}endstream"
    }
    $xref = $pdf.Length
    $count = $offsets.Count + 1
    [void] $pdf.Append("xref`n0 $count`n0000000000 65535 f `n")
    foreach ($offset in $offsets) { [void] $pdf.Append(("{0:0000000000} 00000 n `n" -f $offset)) }
    [void] $pdf.Append("trailer`n<< /Size $count /Root 1 0 R >>`nstartxref`n$xref`n%%EOF`n")
    [IO.File]::WriteAllText($Path, $pdf.ToString(), [Text.Encoding]::ASCII)
}

$long = Join-Path $run 'sequence.pdf'
New-Fixture $long 112 40
if ($PaperPdf) { $paper = (Resolve-Path -LiteralPath $PaperPdf).Path }
else { $paper = Join-Path $run 'paper.pdf'; New-Fixture $paper 8 100 }
if ($ComplexPdf) { $complex = (Resolve-Path -LiteralPath $ComplexPdf).Path }
else { $complex = Join-Path $run 'complex.pdf'; New-Fixture $complex 16 6000 }
if ($SliceScroll) {
    $scrollPdf = Join-Path $run 'scroll.pdf'
    New-Fixture $scrollPdf 8 400 -TintPage
}
if ($LifecycleEviction) {
    $evictionPdf = Join-Path $run 'eviction.pdf'
    New-Fixture $evictionPdf 16 80 -HeavyFirstPageMarks 36000
}
if ($QualityOnly -and $null -ne $msaaRequested) {
    $msaaChart = Join-Path $run 'msaa-chart.pdf'
    New-Fixture $msaaChart 1 0 -MsaaChart
    $ink = @(
        @{ type = 97; alpha = 1; creation_time = '2020-01-01T00:00:00Z'
            point_xs = @(-225,-187,-145,-95,-48,5,64,126,185)
            point_ys = @(530,542,529,552,552,529,555,540,561)
            point_thicknesses = @(0.25,0.35,0.45,0.6,0.85,0.7,0.5,0.35,0.25) }
        @{ type = 98; alpha = 0.75; creation_time = '2020-01-01T00:00:00Z'
            point_xs = @(-228,-201,-160,-103,-62,-6,48,105,154,197)
            point_ys = @(607,570,598,605,579,618,590,616,588,625)
            point_thicknesses = @(0.5,0.8,1.3,1.8,2,1.8,1.35,1,0.65,0.4) }
        @{ type = 98; alpha = 1; creation_time = '2020-01-01T00:00:00Z'
            point_xs = @(-227,-129,-41,58,139,201)
            point_ys = @(651,672,642,679,649,678)
            point_thicknesses = @(0.45,0.45,0.45,0.45,0.45,0.45) }
    )
    $inkPath = "$msaaChart.sioyek.drawings"
    @{ drawings = @{ '0' = $ink } } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $inkPath
}

# Copy the deployment, omitting any reading history, databases and user settings.
Get-ChildItem -LiteralPath $runtimePath | Where-Object {
    $_.PSIsContainer -or $_.Extension -in '.dll', '.exe' -or $_.Name -in 'prefs.config', 'keys.config', 'qt.conf'
} | Copy-Item -Recurse -Destination $deployment
$prefs = @(
    'should_load_tutorial_when_no_other_file 0'
    'single_main_window_size 900 700'
    'single_main_window_move 30 30'
)
if ($Sliced) { $prefs += 'sliced_rendering 1' }
if ($LifecycleEviction) { $prefs += 'num_cached_pages 1' }
if ($null -ne $msaaRequested -and !$LegacyMsaaEnvironment) { $prefs += "msaa_samples $msaaRequested" }
if ($null -ne $storeRequested) { $prefs += "mupdf_store_size_mib $storeRequested" }
if ($msaaChart) {
    $prefs += 'highlight_color_a 0.06 0.20 0.68', 'highlight_color_b 0.82 0.14 0.16'
}
$prefs | Set-Content -LiteralPath (Join-Path $deployment 'prefs_user.config') -Encoding ascii
New-Item -ItemType File (Join-Path $deployment 'keys_user.config') | Out-Null
$exe = Join-Path $deployment 'sioyek.exe'
if ($Executable) {
    Copy-Item -LiteralPath (Resolve-Path -LiteralPath $Executable).Path -Destination $exe -Force
}
$inputPaths = @($exe, $paper, $complex, $long)
if ($SliceScroll) { $inputPaths += $scrollPdf }
if ($msaaChart) { $inputPaths += $msaaChart, $inkPath }
if ($evictionPdf) { $inputPaths += $evictionPdf }
$inputs = Get-FileHash -LiteralPath $inputPaths
[ordered]@{
    Started = (Get-Date).ToString('o')
    Runtime = $runtimePath
    ExecutableOverride = $Executable
    Inputs = @($inputs | Select-Object Path, Hash)
    OsVersion = [Environment]::OSVersion.Version.ToString()
    QtCoreVersion = (Get-Item (Join-Path $deployment 'Qt6Core.dll')).VersionInfo.FileVersion
    LogicalProcessors = [Environment]::ProcessorCount
    SessionId = (Get-Process -Id $PID).SessionId
    ClientInteractive = [Environment]::UserInteractive
    DisplayScaleFactor = $Scale
    MsaaSamples = $msaaRequested
    LegacyMsaaEnvironment = [bool] $LegacyMsaaEnvironment
    MuPdfStoreSizeMiB = $storeRequested
    SlicedOverride = [bool] $Sliced
    CollectGpuCounters = [bool] $GpuCounters
    RenderTrace = [bool] $RenderTrace
    QualityOnly = [bool] $QualityOnly
    SliceScroll = [bool] $SliceScroll
    SliceScrollOnly = [bool] $SliceScrollOnly
    ScrollStepMs = $ScrollStepMs
    SlicePrefetchAblation = $env:SIOYEK_TEST_LIMIT_SLICE_PREFETCH
    Lifecycle = [bool] $Lifecycle
    CpuPixmapBudgetMiB = $CpuPixmapBudgetMiB
    LifecycleStress = [bool] $LifecycleStress
    LifecycleEviction = [bool] $LifecycleEviction
    LifecycleStoreSnapshots = [bool] $LifecycleStoreSnapshots
    LifecycleFlushProbe = [bool] $LifecycleFlushProbe
    Quick = [bool] $Quick
} | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $run 'metadata.json')

function Start-Sioyek([string[]] $Arguments, [switch] $CaptureOutput, [switch] $TraceViewer) {
    $info = [Diagnostics.ProcessStartInfo]::new($exe)
    $info.WorkingDirectory = $deployment
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $CaptureOutput
    $info.RedirectStandardError = $CaptureOutput
    $info.CreateNoWindow = $true
    $info.Environment['APPDATA'] = $deployment
    $info.Environment['LOCALAPPDATA'] = $deployment
    $info.Environment['QT_SCALE_FACTOR'] = $Scale.ToString([Globalization.CultureInfo]::InvariantCulture)
    $info.Environment['QT_FORCE_STDERR_LOGGING'] = '1'
    [void] $info.Environment.Remove('SIOYEK_MSAA_SAMPLES')
    [void] $info.Environment.Remove('SIOYEK_TRACE_STORE_SNAPSHOTS')
    [void] $info.Environment.Remove('SIOYEK_CPU_PIXMAP_BUDGET_MIB')
    if ($CpuPixmapBudgetMiB) { $info.Environment['SIOYEK_CPU_PIXMAP_BUDGET_MIB'] = [string] $CpuPixmapBudgetMiB }
    if ($null -ne $msaaRequested -and $LegacyMsaaEnvironment) {
        $info.Environment['SIOYEK_MSAA_SAMPLES'] = [string] $msaaRequested
    }
    if ($TraceViewer) {
        $info.Environment['SIOYEK_RENDER_TRACE'] = $tracePath
        if ($LifecycleStoreSnapshots) { $info.Environment['SIOYEK_TRACE_STORE_SNAPSHOTS'] = '1' }
    } else {
        [void] $info.Environment.Remove('SIOYEK_RENDER_TRACE')
    }
    foreach ($argument in (@('--instance-name', $instanceName) + $Arguments)) {
        $info.ArgumentList.Add($argument)
    }
    [Diagnostics.Process]::Start($info)
}

function Invoke-Sioyek([string[]] $Arguments, [switch] $CaptureOutput) {
    $client = Start-Sioyek $Arguments -CaptureOutput
    try {
        $output = $client.StandardOutput.ReadToEndAsync()
        $errors = $client.StandardError.ReadToEndAsync()
        if (!$client.WaitForExit(8000)) {
            $client.Kill()
            throw "Sioyek command timed out: $Arguments"
        }
        $diagnostic = $errors.GetAwaiter().GetResult()
        if ($client.ExitCode -ne 0 -or $diagnostic -match 'cannot connect|Cannot start IPC|cannot attach') {
            throw "Sioyek command failed: $Arguments. $diagnostic"
        }
        if ($CaptureOutput) { return $output.GetAwaiter().GetResult() }
    } finally { $client.Dispose() }
}

function Record-State([string] $Phase, [string] $Pdf) {
    $output = Invoke-Sioyek @('--execute-command', 'get_state_json', '--wait-for-response', '--nofocus', $Pdf) -CaptureOutput
    $json = ($output -split '\r?\n' | Where-Object { $_.TrimStart().StartsWith('[') } | Select-Object -Last 1)
    if (!$json) { throw "No JSON state for $Phase. Sioyek output: $output" }
    $windows = @((ConvertFrom-Json -InputObject $json) | Where-Object { $_.document_path })
    @{ Phase = $Phase; Windows = $windows } | ConvertTo-Json -Compress -Depth 12 |
        Add-Content -LiteralPath $statePath
    return $windows
}

function Confirm-View([string] $Phase, [string] $Pdf, [int] $Page = 0, [double] $Zoom = 0) {
    $windows = @(Record-State $Phase $Pdf)
    $state = $windows | Where-Object { [IO.Path]::GetFullPath($_.document_path) -eq $Pdf } | Select-Object -First 1
    if (!$state -or ($Page -gt 0 -and $state.page_number -ne ($Page - 1)) -or
        ($Zoom -gt 0 -and [math]::Abs($state.zoom_level - $Zoom) -gt 0.01)) {
        throw "Unexpected viewer state in $Phase (expected $Pdf, page $Page, zoom $Zoom; got page index $($state.page_number), zoom $($state.zoom_level))"
    }
}

function Sample([string] $Phase) {
    $app.Refresh()
    if ($app.HasExited) { throw "Viewer exited during $Phase" }
    $elapsed = $clock.Elapsed.TotalMilliseconds
    $cpu = $app.TotalProcessorTime.TotalMilliseconds
    $cpuPercent = if ($elapsed -gt $previous.Elapsed) {
        100 * ($cpu - $previous.Cpu) / ($elapsed - $previous.Elapsed)
    }
    [pscustomobject] @{
        Phase = $Phase
        ElapsedMs = [math]::Round($elapsed, 1)
        MonotonicUs = [long]([Diagnostics.Stopwatch]::GetTimestamp() * (1e6 / [Diagnostics.Stopwatch]::Frequency))
        PrivateBytes = $app.PrivateMemorySize64
        WorkingSetBytes = $app.WorkingSet64
        LifetimePeakWorkingSetBytes = $app.PeakWorkingSet64
        CpuMs = $cpu
        CpuPercentOfOneCore = [math]::Round($cpuPercent, 2)
    }
    $previous.Elapsed = $elapsed
    $previous.Cpu = $cpu
}

function Sample-Gpu([string] $Phase, [int] $Snapshots = 1) {
    if ($GpuCounters) {
        try {
            $gpu = Get-Counter '\GPU Process Memory(*)\Dedicated Usage', '\GPU Process Memory(*)\Shared Usage' -MaxSamples $Snapshots
            $gpu.CounterSamples | Where-Object { $_.InstanceName -like "pid_$($app.Id)_*" -and $_.Status -eq 0 } |
                Select-Object @{Name='Phase'; Expression={ $Phase }}, Timestamp, InstanceName, Path,
                    @{Name='Bytes'; Expression={ [long] $_.CookedValue }} |
                Export-Csv -LiteralPath $gpuPath -Append
        } catch {
            Write-Warning "GPU counters unavailable: $($_.Exception.Message)"
            $script:GpuCounters = $false
        }
    }
}

function Hold([string] $Phase, [int] $Count = 12) {
    for ($index = 0; $index -lt $Count; $index++) {
        Sample $Phase
        Start-Sleep -Milliseconds 150
    }
    $snapshots = if ($null -ne $msaaRequested -and $Phase -in 'idle', 'paper', 'fullscreen') { 3 } else { 1 }
    Sample-Gpu $Phase $snapshots
}

function Hold-Seconds([string] $Phase, [int] $Seconds) {
    $deadline = $clock.Elapsed.TotalSeconds + $Seconds
    do {
        Sample $Phase
        Start-Sleep -Milliseconds 250
    } while ($clock.Elapsed.TotalSeconds -lt $deadline)
}

function Navigate([string] $Pdf, [int] $Page, [double] $Zoom, [int] $Y = 396) {
    $zoomArgument = $Zoom.ToString([Globalization.CultureInfo]::InvariantCulture)
    Invoke-Sioyek @('--nofocus', '--reuse-window', '--page', "$Page", '--yloc', "$Y", '--zoom', $zoomArgument, $Pdf)
}

function Capture-Frame([string] $Name, [string] $Pdf, [int] $Page, [double] $Zoom, [int] $Y = 396) {
    Navigate $Pdf $Page $Zoom $Y
    Start-Sleep -Seconds 2
    Confirm-View $Name $Pdf $Page $Zoom
    Save-Frame $Name $Pdf
}

function Save-Frame([string] $Name, [string] $Pdf) {
    $png = (Join-Path $run "$Name.png").Replace('\', '/')
    Invoke-Sioyek @('--execute-command', "wait_for_renders_to_finish;framebuffer_screenshot($png)", '--nofocus', $Pdf)
    $deadline = (Get-Date).AddSeconds(8)
    do {
        $digest = $null
        if (Test-Path -LiteralPath $png) {
            # Sioyek writes the PNG asynchronously and initially holds it open.
            try { $digest = Get-FileHash -LiteralPath $png } catch {
                if ((Get-Date) -ge $deadline) { throw }
            }
        }
        if ($digest) {
            $digest | Select-Object Path, Hash |
                Export-Csv -LiteralPath (Join-Path $run 'frames.csv') -Append
            return
        }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
    throw "No readable framebuffer capture for $Name"
}

function Send-ViewerArguments([string[]] $Arguments) {
    # Same argv format as the Windows CLI (RunGuard and serialize_string_array).
    # Send short requests in one write to avoid starting 100 Qt processes.
    $arguments = @($exe) + $Arguments
    $message = [IO.MemoryStream]::new()
    $pipe = [IO.Pipes.NamedPipeClientStream]::new('.', $instanceName, [IO.Pipes.PipeDirection]::InOut)
    try {
        $message.Write([BitConverter]::GetBytes([Net.IPAddress]::HostToNetworkOrder($arguments.Length)))
        foreach ($argument in $arguments) {
            $bytes = [Text.Encoding]::BigEndianUnicode.GetBytes($argument)
            $message.Write([BitConverter]::GetBytes([Net.IPAddress]::HostToNetworkOrder($bytes.Length)))
            $message.Write($bytes)
        }
        $pipe.Connect(3000)
        $pipe.Write($message.ToArray())
        $pipe.WaitForPipeDrain()
    } finally {
        $pipe.Dispose()
        $message.Dispose()
    }
}

function Navigate-Sequence([int] $Page) {
    Send-ViewerArguments @('--nofocus', '--reuse-window', '--page', "$Page", '--yloc', '396', '--zoom', '1', $long)
}

function Lifecycle-Checkpoint([string] $Phase, [string] $Pdf) {
    $views = @(Record-State $Phase $Pdf)
    if (!$views.Count) { throw "No document view for lifecycle checkpoint $Phase" }
    Sample $Phase
    Sample-Gpu $Phase
}

function Test-Lifecycle {
    Navigate $paper 1 1
    Hold 'lifecycle-anchor'
    Lifecycle-Checkpoint 'lifecycle-anchor-stable' $paper
    Invoke-Sioyek @('--new-window', '--nofocus', '--page', '4', '--yloc', '396', '--zoom', '1', $long)
    Hold 'lifecycle-open'
    for ($cycle = 1; $cycle -le 5; $cycle++) {
        $page = 4 + 8 * ($cycle - 1)
        foreach ($zoom in 1, 4, 1) {
            # Keep each dwell long enough to finish rendering, including the first 100% step.
            Sample "lifecycle-$cycle-zoom-$zoom"
            Send-ViewerArguments @('--nofocus', '--reuse-window', '--page', "$page", '--yloc', '396', '--zoom', "$zoom", $long)
            Hold "lifecycle-$cycle-zoom-$zoom" 12
        }
        Confirm-View "lifecycle-cycle-$cycle" $long $page 1
    }
    Hold-Seconds 'lifecycle-recovery' 30
    Lifecycle-Checkpoint 'lifecycle-recovery-30s' $long
    Invoke-Sioyek @('--execute-command', 'close_window', '--nofocus', $long)
    Hold-Seconds 'lifecycle-closed' 60
    $remaining = @(Record-State 'lifecycle-closed-60s' $paper)
    if ($remaining.Count -ne 1 -or [IO.Path]::GetFullPath($remaining[0].document_path) -ne $paper) {
        throw 'After close the anchor document must be the only remaining view'
    }
    Sample 'lifecycle-closed-60s'
    Sample-Gpu 'lifecycle-closed-60s'
    if ($LifecycleFlushProbe) {
        # This existing UI command purges application render entries. It does
        # not ask the OS or the driver to shrink their memory pools.
        Invoke-Sioyek @('--execute-command', 'toggle_pdf_annotations', '--nofocus', $paper)
        Hold-Seconds 'lifecycle-after-flush' 30
        Lifecycle-Checkpoint 'lifecycle-flush-30s' $paper
    }
}

function Test-LifecycleStress {
    Navigate $complex 2 4
    Hold 'lifecycle-stress-open' 20
    foreach ($page in ((1..16) + (16..1) + (1..16))) {
        Send-ViewerArguments @('--nofocus', '--reuse-window', '--page', "$page", '--yloc', '396', '--zoom', '4', $complex)
        Start-Sleep -Milliseconds 55
        Sample 'lifecycle-stress-render'
    }
    Hold 'lifecycle-stress-drain' 24
    Confirm-View 'lifecycle-stress-drain' $complex 16 4

    # Idle force-eviction exercises the real UI command without invalidating active work.
    Invoke-Sioyek @('--execute-command', 'toggle_pdf_annotations', '--nofocus', $complex)
    Hold 'lifecycle-stress-flush' 20
    Lifecycle-Checkpoint 'lifecycle-stress-flushed' $complex
}

function Test-LifecycleEviction {
    Navigate $evictionPdf 2 1
    Hold 'lifecycle-eviction-warm'
    Send-ViewerArguments @('--nofocus', '--reuse-window', '--page', '1', '--yloc', '396', '--zoom', '4', $evictionPdf)
    Start-Sleep -Milliseconds 350
    foreach ($page in 3..16) {
        Send-ViewerArguments @('--nofocus', '--reuse-window', '--page', "$page", '--yloc', '396', '--zoom', '1', $evictionPdf)
        Start-Sleep -Milliseconds 150
        Sample 'lifecycle-eviction-render'
    }
    Hold-Seconds 'lifecycle-eviction-drain' 10
    Confirm-View 'lifecycle-eviction-drain' $evictionPdf 16 1
}

function Test-SliceScroll {
    Sample 'scroll-cold'
    Navigate $scrollPdf 4 4 120
    Hold 'scroll-cold' 18
    $start = (Record-State 'scroll-start' $scrollPdf) | Select-Object -First 1
    if ($start.page_number -ne 3 -or $start.zoom_level -ne 4) { throw 'Unexpected start for slice scrolling' }
    foreach ($direction in 'down', 'up') {
        Sample "scroll-$direction"
        for ($step = 0; $step -lt 70; $step++) {
            Send-ViewerArguments @('--nofocus', '--execute-command', "move_$direction", $scrollPdf)
            Start-Sleep -Milliseconds $ScrollStepMs
            Sample "scroll-$direction"
        }
        Hold "scroll-$direction-settled" 8
        $end = (Record-State "scroll-$direction-end" $scrollPdf) | Select-Object -First 1
        $distance = ($end.y_offset - $start.y_offset) * $(if ($direction -eq 'down') { 1 } else { -1 })
        if ($distance -lt 800 -or $end.zoom_level -ne 4) {
            throw "Scroll $direction moved only $distance document units or changed zoom"
        }
        $start = $end
    }
}

$clock = [Diagnostics.Stopwatch]::StartNew()
$previous = @{ Elapsed = 0.0; Cpu = 0.0 }
$app = Start-Sioyek @() -CaptureOutput -TraceViewer:$RenderTrace
$appOutput = $app.StandardOutput.ReadToEndAsync()
$appErrors = $app.StandardError.ReadToEndAsync()
try {
    & {
        Hold 'startup' 20
        if ($app.MainWindowHandle -eq 0) { throw 'No GUI window. Run in an interactive Windows desktop.' }
        if ($app.MainWindowTitle -ne 'sioyek') { throw "Expected empty startup window, got: $($app.MainWindowTitle)" }
        if ($Lifecycle) {
            Test-Lifecycle
            return
        }
        if ($LifecycleStress) {
            Test-LifecycleStress
            return
        }
        if ($LifecycleEviction) {
            Test-LifecycleEviction
            return
        }
        if ($QualityOnly) {
            if ($msaaChart) {
                Capture-Frame 'msaa-window' $msaaChart 1 1
                Send-ViewerArguments @('--execute-command', 'toggle_fullscreen', '--nofocus', $msaaChart)
                Start-Sleep -Seconds 2
                Confirm-View 'msaa-fullscreen' $msaaChart 1 1
                Save-Frame 'msaa-fullscreen' $msaaChart
            } elseif ($SliceScroll) {
                foreach ($joint in 158, 317, 475, 634) {
                    Capture-Frame "slice-joint-$joint" $scrollPdf 4 4 $joint
                }
            } else {
                Capture-Frame 'paper-1x' $paper 1 1
                Capture-Frame 'complex-1x' $complex 1 1
                Capture-Frame 'sequence-1x' $long 4 1
                Capture-Frame 'sequence-4x' $long 4 4
            }
            return
        }
        if ($SliceScrollOnly) {
            Test-SliceScroll
            return
        }
        Hold 'idle'

        Navigate $paper 1 1
        Hold 'paper'
        Confirm-View 'paper' $paper 1 1
        Navigate $complex 1 1
        Hold 'complex' 18
        Confirm-View 'complex' $complex 1 1

        Navigate $long 1 1
        Hold 'sequence-first'
        Confirm-View 'sequence-first' $long 1 1
        $lastPage = if ($Quick) { 4 } else { 101 }
        for ($page = 2; $page -le $lastPage; $page++) {
            Navigate-Sequence $page
            Start-Sleep -Milliseconds 150
            Sample 'sequence'
        }
        Hold 'sequence-end'
        Confirm-View 'sequence-end' $long $lastPage 1
        for ($index = 0; $index -lt 12; $index++) {
            Navigate-Sequence ($lastPage - ($index % 2))
            Start-Sleep -Milliseconds 150
            Sample 'revisit'
        }
        Confirm-View 'revisit' $long ($lastPage - 1) 1

        foreach ($zoom in @(1, 2, 4)) {
            Navigate $long 4 $zoom
            Hold "zoom-$zoom" 18
            Confirm-View "zoom-$zoom" $long 4 $zoom
        }
        if ($SliceScroll) { Test-SliceScroll }
        Navigate $long 4 1
        Hold 'zoom-reset'
        Invoke-Sioyek @('--execute-command', 'set_window_rect', '--execute-command-data', '30 30 700 500', $long)
        Hold 'resize'
        Confirm-View 'resize' $long
        Sample 'fullscreen-request'
        Send-ViewerArguments @('--execute-command', 'toggle_fullscreen', '--nofocus', $long)
        Hold 'fullscreen'
        Confirm-View 'fullscreen' $long
        Invoke-Sioyek @('--execute-command', 'toggle_fullscreen', $long)
        Hold 'fullscreen-exit'
        Confirm-View 'fullscreen-exit' $long

        Navigate $paper 1 1
        Hold 'close-anchor'
        Confirm-View 'close-anchor' $paper 1 1
        for ($cycle = 1; $cycle -le 3; $cycle++) {
            Invoke-Sioyek @('--new-window', '--nofocus', '--page', '4', '--yloc', '396', '--zoom', '1', $long)
            Hold "reopened-$cycle"
            Confirm-View "reopened-$cycle" $long 4 1
            Invoke-Sioyek @('--execute-command', 'close_window', '--nofocus', $long)
            Hold "closed-$cycle" 24
            $remaining = @(Record-State "closed-$cycle" $paper)
            if ($remaining.Count -ne 1 -or [IO.Path]::GetFullPath($remaining[0].document_path) -ne $paper) {
                throw "After close, expected only the anchor paper in cycle $cycle"
            }
        }
    } | Export-Csv -LiteralPath $samplesPath
    if ($RenderTrace -and !(Test-Path -LiteralPath $tracePath)) {
        throw 'No render trace was created by this executable'
    }
    Write-Output $run
} finally {
    if (!$app.HasExited) {
        [void] $app.CloseMainWindow()
        if (!$app.WaitForExit(3000)) { $app.Kill(); $app.WaitForExit() }
    }
    $appOutput.GetAwaiter().GetResult() | Set-Content -LiteralPath (Join-Path $run 'viewer-stdout.txt')
    $appErrors.GetAwaiter().GetResult() | Set-Content -LiteralPath (Join-Path $run 'viewer-stderr.txt')
    $app.Dispose()
}
