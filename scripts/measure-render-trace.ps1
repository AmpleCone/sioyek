#requires -Version 7.0
param([Parameter(Mandatory)] [string] $Trace, [string] $Samples)

$ErrorActionPreference = 'Stop'
$events = @(Get-Content -LiteralPath $Trace | ForEach-Object { ConvertFrom-Json -InputObject $_ })
if (!$events.Count) { throw 'Empty render trace' }

function Measure-Milliseconds([double[]] $Microseconds) {
    if (!$Microseconds.Count) { return @{ Count = 0 } }
    $sorted = @($Microseconds | Sort-Object)
    @{
        Count = $sorted.Count
        P50 = [math]::Round($sorted[[math]::Ceiling($sorted.Count * 0.50) - 1] / 1000, 2)
        P95 = [math]::Round($sorted[[math]::Ceiling($sorted.Count * 0.95) - 1] / 1000, 2)
        Max = [math]::Round($sorted[-1] / 1000, 2)
    }
}

$live = @{ PixmapCount = 0; PixmapBytes = 0L; TextureCount = 0; TextureRgbBytes = 0L; RunningTasks = 0 }
$peak = $live.Clone()
$queuePeak = 0
$retiredWithoutContext = 0
$navigation = @{}
$completedNavigation = @{}
$framebuffers = @($events | Where-Object event -eq 'framebuffer')
$phaseSamplesByName = $null
$firstFramebufferPaintMs = $null
$fullscreenClearMs = $null
$renders = @($events | Where-Object event -eq 'pixmap_render')
$uploads = @($events | Where-Object event -eq 'texture_upload')
$fullPageGroups = $renders | Where-Object { $_.columns -eq 1 -and $_.rows -eq 1 } |
    Group-Object document, page, zoom, dpr, annotations
$paired = @($fullPageGroups | Where-Object {
    $_.Group.slice -contains -1 -and $_.Group.slice -contains 0
})
$pairedBytes = ($paired | ForEach-Object {
    $_.Group | Where-Object slice -eq 0 | Measure-Object bytes -Sum | Select-Object -ExpandProperty Sum
} | Measure-Object -Sum).Sum

$sliceRenders = @($renders | Where-Object { $_.zoom -eq 4 -and ($_.columns * $_.rows) -gt 1 })
$sliceUploads = @($uploads | Where-Object { $_.zoom -eq 4 -and ($_.columns * $_.rows) -gt 1 })
$scrollCoverage = @()
if ($Samples) {
    $phaseSamplesByName = Import-Csv -LiteralPath $Samples | Group-Object Phase -AsHashTable
    if ($framebuffers.Count -and $phaseSamplesByName['startup']) {
        $sample = $phaseSamplesByName['startup'][0]
        $start = [double] $sample.MonotonicUs - 1000 * [double] $sample.ElapsedMs
        $firstFramebufferPaintMs = [math]::Round(($framebuffers[0].us - $start) / 1000, 2)
    }
    if ($phaseSamplesByName['fullscreen-request']) {
        $start = [long] $phaseSamplesByName['fullscreen-request'][0].MonotonicUs
        $target = $framebuffers | Where-Object { $_.fullscreen -and $_.us -ge $start } | Select-Object -First 1
        if ($target) {
            $leave = $framebuffers | Where-Object { !$_.fullscreen -and $_.us -gt $target.us } | Select-Object -First 1
            $clear = $events | Where-Object {
                $_.event -eq 'clear_frame' -and $_.us -ge $target.us -and
                (!$leave -or $_.us -lt $leave.us) -and
                $_.width -eq $target.width -and $_.height -eq $target.height -and $_.dpr -eq $target.dpr
            } | Select-Object -First 1
            if ($clear) { $fullscreenClearMs = [math]::Round(($clear.us - $start) / 1000, 2) }
        }
    }
    foreach ($phase in 'scroll-down', 'scroll-up') {
        $phaseSamples = $phaseSamplesByName[$phase]
        if (!$phaseSamples) { continue }
        $start = [long] $phaseSamples[0].MonotonicUs
        $end = [long] $phaseSamples[-1].MonotonicUs
        $frames = @($events | Where-Object {
            $_.event -eq 'frame_coverage' -and $_.zoom -eq 4 -and $_.us -ge $start -and $_.us -le $end
        })
        $intervals = @(for ($index = 1; $index -lt $frames.Count; $index++) {
            $frames[$index].us - $frames[$index - 1].us
        })
        $scrollCoverage += @{
            Phase = $phase
            Frames = $frames.Count
            Positions = @($frames.y | Sort-Object -Unique).Count
            FullyBlank = @($frames | Where-Object { $_.textured_pieces -eq 0 }).Count
            PartiallyBlank = @($frames | Where-Object { $_.textured_pieces -gt 0 -and $_.textured_pieces -lt $_.visible_pieces }).Count
            AllExact = @($frames | Where-Object { $_.exact_pieces -eq $_.visible_pieces }).Count
            FrameIntervalMs = Measure-Milliseconds @($intervals)
        }
    }
}

foreach ($entry in $events) {
    switch ($entry.event) {
        'pixmap_render'   { $live.PixmapCount++; $live.PixmapBytes += $entry.bytes }
        'pixmap_drop'     { $live.PixmapCount--; $live.PixmapBytes -= $entry.bytes }
        'texture_upload'  { $live.TextureCount++; $live.TextureRgbBytes += $entry.rgb_bytes }
        'texture_retire'  {
            $live.TextureCount--; $live.TextureRgbBytes -= $entry.rgb_bytes
            if (!$entry.context_current) { $retiredWithoutContext++ }
        }
        'queue'           { $queuePeak = [math]::Max($queuePeak, $entry.depth) }
        'task_begin'      { $live.RunningTasks++ }
        'task_end'        { $live.RunningTasks-- }
        'navigation'      { $navigation[$entry.started_us] = $entry }
        'clear_frame'     {
            if ($entry.navigation) {
                $target = $navigation[$entry.started_us]
                if ($target -and $target.page -eq $entry.page -and
                    (!$target.zoom -or [math]::Abs($target.zoom - $entry.zoom) -lt 0.001)) {
                    $completedNavigation[$entry.started_us] = $entry
                }
            }
        }
    }
    foreach ($key in @($live.Keys)) {
        $peak[$key] = [math]::Max($peak[$key], $live[$key])
    }
}

$paperClearMs = $null
if ($phaseSamplesByName -and $phaseSamplesByName['paper'] -and $navigation.Count) {
    $initialNavigation = $navigation.Keys | Sort-Object | Select-Object -First 1
    if ($completedNavigation.ContainsKey($initialNavigation)) {
        $paperClearMs = [math]::Round($completedNavigation[$initialNavigation].duration_us / 1000, 2)
    }
}

[ordered]@{
    RenderCount = $renders.Count
    TextureUploadCount = $uploads.Count
    PairedFullPageKeys = $paired.Count
    SliceZeroBytesInPairedKeys = [long] $pairedBytes
    Peak = $peak
    End = $live
    QueuePeak = $queuePeak
    TextureRetiresWithoutCurrentContext = $retiredWithoutContext
    NavigationCount = $navigation.Count
    ClearNavigationFrames = $completedNavigation.Count
    ClearNavigationFrameMs = Measure-Milliseconds @($completedNavigation.Values | ForEach-Object duration_us)
    NavigationFrameMsByZoom = @($completedNavigation.Values | Group-Object zoom | Sort-Object Name |
        ForEach-Object { @{ Zoom = $_.Name; Milliseconds = Measure-Milliseconds @($_.Group.duration_us) } })
    QueueWaitMs = Measure-Milliseconds @($events | Where-Object event -eq 'task_begin' | ForEach-Object queued_us)
    RenderMs = Measure-Milliseconds @($renders | ForEach-Object duration_us)
    UploadMs = Measure-Milliseconds @($uploads | ForEach-Object duration_us)
    SliceRendersAt4x = @($sliceRenders | Group-Object region | ForEach-Object {
        @{ Region = $_.Name; Count = $_.Count; Bytes = ($_.Group | Measure-Object bytes -Sum).Sum }
    })
    SliceUploadsAt4x = @($sliceUploads | Group-Object upload_region | ForEach-Object {
        @{ Region = $_.Name; Count = $_.Count; RgbBytes = ($_.Group | Measure-Object rgb_bytes -Sum).Sum }
    })
    ScrollCoverage = $scrollCoverage
    Framebuffers = $framebuffers
    FirstFramebufferPaintMs = $firstFramebufferPaintMs
    PaperClearMs = $paperClearMs
    FullscreenClearMs = $fullscreenClearMs
} | ConvertTo-Json -Depth 6
