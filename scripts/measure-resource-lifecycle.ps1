#requires -Version 7.0
param(
    [Parameter(Mandatory)] [string] $Run
)

$ErrorActionPreference = 'Stop'
$samples = @(Import-Csv -LiteralPath (Join-Path $Run 'samples.csv'))
$events = @(Get-Content -LiteralPath (Join-Path $Run 'render-trace.jsonl') |
    ForEach-Object { ConvertFrom-Json $_ })
$checkpoints = @($samples | Where-Object Phase -in 'lifecycle-anchor-stable', 'lifecycle-recovery-30s',
    'lifecycle-closed-60s', 'lifecycle-flush-30s', 'lifecycle-stress-flushed')

$stock = [ordered]@{
    UnuploadedCount = 0; UnuploadedBytes = 0L
    DeferredCount = 0; DeferredBytes = 0L
    OrphanCount = 0; OrphanBytes = 0L
    EstimatedInFlightCount = 0; EstimatedInFlightBytes = 0L
    CachedTextureCount = 0; CachedTextureRgbBytes = 0L
    PendingTextureDeleteCount = 0; PendingTextureDeleteRgbBytes = 0L
    DocumentObjects = 0; RenderDocumentHandles = 0
}
$peaks = @{}; foreach ($key in $stock.Keys) { $peaks[$key] = 0L }
$pixmaps = @{}
$textures = @{}
$jobs = @{}
$renderKeys = @{}
$documents = @{}
$handles = @{}
$observations = @()
$release = [Collections.Generic.List[double]]::new()
$textureCalls = 0; $invalidTextureCalls = 0; $textureCreates = 0; $retireRequests = 0
$betweenTaskCount = 0; $betweenTaskBytes = 0L
$unpublishedRenders = 0; $renderCount = 0
$cpuBudget = $null
$cpuBudgetReserve = 0; $cpuBudgetWait = 0; $cpuBudgetOversized = 0; $cpuBudgetRetires = 0
$cpuBudgetPeakClaimed = 0L; $cpuPixmapPeakWithEstimates = 0L
$point = 0
$lastStore = $null

function Capture-Stock($Sample) {
    $live = [ordered]@{}
    foreach ($key in $stock.Keys) { $live[$key] = $stock[$key] }
    $resources = @($pixmaps.Values) + @($textures.Values) + @($jobs.Values)
    [ordered]@{
        Phase = $Sample.Phase
        PrivateBytes = [long] $Sample.PrivateBytes
        WorkingSetBytes = [long] $Sample.WorkingSetBytes
        MuPdfStoreBytes = if ($lastStore) { $lastStore.bytes }
        Stock = $live
        Documents = @($documents.Values | Sort-Object -Unique)
        Handles = @($handles.Values | Group-Object document | ForEach-Object {
            @{ Document = $_.Name; Count = $_.Count }
        })
        DocumentZoom = @($resources | Group-Object Document,Zoom,State | ForEach-Object {
            $first = $_.Group[0]
            @{ Document = $first.Document; Zoom = $first.Zoom; State = $first.State;
                Count = $_.Count; Bytes = ($_.Group | Measure-Object Bytes -Sum).Sum }
        })
    }
}

foreach ($e in $events) {
    while ($point -lt $checkpoints.Count -and [long] $checkpoints[$point].MonotonicUs -lt $e.us) {
        $observations += Capture-Stock $checkpoints[$point]
        $point++
    }
    switch ($e.event) {
        'cpu_pixmap_budget' { $cpuBudget = $e.limit_bytes }
        'cpu_pixmap_reserve' {
            ++$cpuBudgetReserve
            if ($e.oversized) { ++$cpuBudgetOversized }
            $cpuBudgetPeakClaimed = [math]::Max($cpuBudgetPeakClaimed,
                $e.reserved_bytes + $e.ready_bytes + $e.deferred_bytes)
        }
        'cpu_pixmap_wait' { ++$cpuBudgetWait }
        'task_estimate' {
            if ($e.estimated_bytes -gt 0) {
                $jobs[$e.thread] = @{ Document = $e.document; Zoom = $e.zoom; State = 'EstimatedInFlight'; Bytes = $e.estimated_bytes }
                $stock.EstimatedInFlightCount++
                $stock.EstimatedInFlightBytes += $e.estimated_bytes
            }
        }
        { $_ -in 'task_end', 'pixmap_render' } {
            if ($jobs.ContainsKey($e.thread)) {
                $stock.EstimatedInFlightCount--
                $stock.EstimatedInFlightBytes -= $jobs[$e.thread].Bytes
                $jobs.Remove($e.thread)
            }
            if ($e.event -eq 'pixmap_render') {
                ++$renderCount
                $renderKey = "$($e.document):$($e.page):$($e.zoom):$($e.dpr):$($e.slice):$($e.columns):$($e.rows):$($e.annotations)"
                $renderKeys[$renderKey]++
                $kind = if ($e.published) { 'Unuploaded' } else { ++$unpublishedRenders; 'Orphan' }
                $pixmaps["$($e.thread):$($e.pixmap)"] = @{ Document = $e.document; Zoom = $e.zoom; State = $kind; Bytes = $e.bytes }
                $stock["${kind}Count"]++
                $stock["${kind}Bytes"] += $e.bytes
            }
        }
        'pixmap_queued_for_drop' {
            if ($e.reason -eq 'cpu_budget') { ++$cpuBudgetRetires }
            $resource = $pixmaps["$($e.thread):$($e.pixmap)"]
            if (!$resource) { throw "Release queue entry has no creation event at $($e.us)" }
            $stock["$($resource.State)Count"]--
            $stock["$($resource.State)Bytes"] -= $resource.Bytes
            $resource.State = 'Deferred'
            $stock.DeferredCount++
            $stock.DeferredBytes += $resource.Bytes
        }
        'pixmap_drop' {
            $id = "$($e.thread):$($e.pixmap)"
            $resource = $pixmaps[$id]
            if (!$resource) { throw "Pixmap drop has no creation event at $($e.us)" }
            $stock["$($resource.State)Count"]--
            $stock["$($resource.State)Bytes"] -= $resource.Bytes
            $pixmaps.Remove($id)
            if ($null -ne $e.release_delay_us) { $release.Add($e.release_delay_us / 1000) }
            if ($e.between_tasks) { ++$betweenTaskCount; $betweenTaskBytes += $e.bytes }
        }
        'texture_create' { ++$textureCreates }
        'texture_upload' {
            $textures["$($e.owner_group):$($e.texture)"] = @{
                Document = $e.document; Zoom = $e.zoom; Bytes = $e.rgb_bytes; State = 'CachedTexture'
            }
            ++$stock.CachedTextureCount
            $stock.CachedTextureRgbBytes += $e.rgb_bytes
        }
        'texture_retire' {
            ++$retireRequests
            $resource = $textures["$($e.owner_group):$($e.texture)"]
            if (!$resource) { throw "Texture retirement has no upload at $($e.us)" }
            $resource.State = 'PendingTextureDelete'
            --$stock.CachedTextureCount
            $stock.CachedTextureRgbBytes -= $resource.Bytes
            ++$stock.PendingTextureDeleteCount
            $stock.PendingTextureDeleteRgbBytes += $resource.Bytes
        }
        'texture_delete_call' {
            ++$textureCalls
            $id = "$($e.owner_group):$($e.texture)"
            if ($e.compatible_group) {
                $resource = $textures[$id]
                --$stock.PendingTextureDeleteCount
                $stock.PendingTextureDeleteRgbBytes -= $resource.Bytes
                $textures.Remove($id)
            } else { ++$invalidTextureCalls }
        }
        'mupdf_store' { $lastStore = $e }
        'document_object_create' { $documents[$e.object] = $e.document; ++$stock.DocumentObjects }
        'document_object_destroy' { $documents.Remove($e.object); --$stock.DocumentObjects }
        'render_document_open' { $handles[$e.handle] = $e; ++$stock.RenderDocumentHandles }
        'render_document_drop' { $handles.Remove($e.handle); --$stock.RenderDocumentHandles }
    }
    foreach ($key in $stock.Keys) {
        $peaks[$key] = [math]::Max($peaks[$key], $stock[$key])
    }
    $cpuPixmapPeakWithEstimates = [math]::Max($cpuPixmapPeakWithEstimates,
        $stock.EstimatedInFlightBytes + $stock.UnuploadedBytes + $stock.DeferredBytes + $stock.OrphanBytes)
}
while ($point -lt $checkpoints.Count) {
    $observations += Capture-Stock $checkpoints[$point]
    $point++
}
$release.Sort()
[ordered]@{
    Peak = $peaks
    Checkpoints = $observations
    RenderCount = $renderCount
    RepeatRenderCount = $renderCount - $renderKeys.Count
    CpuPixmapPeakWithEstimates = $cpuPixmapPeakWithEstimates
    CpuBudget = [ordered]@{
        LimitBytes = $cpuBudget
        ReserveCount = $cpuBudgetReserve
        BlockedPollCount = $cpuBudgetWait
        OversizedVisibleCount = $cpuBudgetOversized
        RetiredUnuploadedCount = $cpuBudgetRetires
        PeakClaimedAtAdmissionBytes = $cpuBudgetPeakClaimed
    }
    UnpublishedRenders = $unpublishedRenders
    TextureCreates = $textureCreates
    TextureRetireRequests = $retireRequests
    TextureDeleteCalls = $textureCalls
    IncompatibleTextureDeleteCalls = $invalidTextureCalls
    ReleaseDelayCount = $release.Count
    BetweenTaskReleaseCount = $betweenTaskCount
    BetweenTaskReleaseBytes = $betweenTaskBytes
    ReleaseDelayP95Ms = if ($release.Count) { [math]::Round($release[[math]::Ceiling($release.Count * 0.95) - 1], 2) }
    ReleaseDelayMaxMs = if ($release.Count) { [math]::Round($release[-1], 2) }
    End = $stock
} | ConvertTo-Json -Depth 9
