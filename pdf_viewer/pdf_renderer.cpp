#include "pdf_renderer.h"
#include "render_performance.h"
#include "utils.h"
#include <QJsonDocument>
#include <QOpenGLContext>
#include <QRegularExpression>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <iterator>
#include <qdatetime.h>

RenderPerformance::RenderPerformance() : file(qEnvironmentVariable("SIOYEK_RENDER_TRACE")) {
    if (!file.fileName().isEmpty()) {
        enabled = file.open(QIODevice::WriteOnly | QIODevice::Truncate);
        if (!enabled) {
            qWarning("Sioyek could not open SIOYEK_RENDER_TRACE");
        }
    }
}

RenderPerformance* RenderPerformance::get() {
    static RenderPerformance trace;
    return trace.enabled ? &trace : nullptr;
}

qint64 RenderPerformance::now_us() {
    using namespace std::chrono;
    return duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count();
}

static const char* region_name(RenderRequestRegion region) {
    static const char* const regions[] = {"unclassified", "visible", "margin", "outside_margin", "future_page", "lookahead"};
    return regions[static_cast<int>(region)];
}

QString RenderPerformance::token(const void* pointer) {
    return pointer ? QString::number(reinterpret_cast<quintptr>(pointer), 16) : QString();
}

QString RenderPerformance::document_id(const std::wstring& path) {
    return QString::number(static_cast<qulonglong>(qHash(QString::fromStdWString(path))), 16);
}

QJsonObject RenderPerformance::request_fields(const RenderRequest& request) {
    return {
        {"document", document_id(request.path)},
        {"page", request.page + 1},
        {"slice", request.slice_index},
        {"columns", request.num_h_slices},
        {"rows", request.num_v_slices},
        {"zoom", request.zoom_level},
        {"dpr", request.display_scale},
        {"annotations", request.should_render_annotations},
        {"region", region_name(request.region)},
    };
}

static qint64 pixmap_bytes(const fz_pixmap* pixmap) {
    return static_cast<qint64>(pixmap->stride) * pixmap->h;
}

static qint64 read_pixmap_budget() {
    bool valid = false;
    const int mib = qEnvironmentVariableIntValue("SIOYEK_CPU_PIXMAP_BUDGET_MIB", &valid);
    if (valid && mib >= 0) return static_cast<qint64>(mib) * 1024 * 1024;
    if (qEnvironmentVariableIsSet("SIOYEK_CPU_PIXMAP_BUDGET_MIB")) {
        qWarning("SIOYEK_CPU_PIXMAP_BUDGET_MIB must be a nonnegative integer");
    }
    return 0;
}

static qint64 estimate_pixmap_bytes(const RenderRequest& request, const QSizeF& document_size, qint64 fallback) {
    const double scale = request.zoom_level * request.display_scale;
    const double width = document_size.width() * scale;
    const double height = document_size.height() * scale;
    if (!(width > 0 && height > 0) || !std::isfinite(width) || !std::isfinite(height)) return fallback;
    const int columns = request.slice_index < 0 ? 1 : request.num_h_slices;
    const int rows = request.slice_index < 0 ? 1 : request.num_v_slices;
    // Include pixel rounding and the remainder assigned to the last slice.
    const double pixel_width = std::ceil((std::ceil(width) + 2) / columns) + columns - 1;
    const double pixel_height = std::ceil((std::ceil(height) + 2) / rows) + rows - 1;
    constexpr qint64 max_estimate = qint64{1} << 58;
    return static_cast<qint64>(std::min(pixel_width * pixel_height * 3, static_cast<double>(max_estimate)));
}

static QJsonObject texture_fields(const RenderResponse& response, GLuint texture) {
    auto fields = RenderPerformance::request_fields(response.request);
    auto* context = QOpenGLContext::currentContext();
    auto* group = context ? context->shareGroup() : nullptr;
    fields.insert("texture", static_cast<qint64>(texture));
    fields.insert("rgb_bytes", static_cast<qint64>(response.width) * response.height * 3);
    fields.insert("context", RenderPerformance::token(context));
    fields.insert("share_group", RenderPerformance::token(group));
    fields.insert("owner_group", RenderPerformance::token(reinterpret_cast<void*>(response.texture_share_group)));
    fields.insert("context_current", context != nullptr);
    fields.insert("compatible_group", group && reinterpret_cast<quintptr>(group) == response.texture_share_group);
    return fields;
}

static void trace_render_document(const char* event, int thread_index, const std::wstring& path,
    const fz_document* document, const fz_context* context) {
    if (auto* trace = RenderPerformance::get()) {
        trace->record(event, {{"document", RenderPerformance::document_id(path)}, {"thread", thread_index},
            {"handle", RenderPerformance::token(document)}, {"mupdf_context", RenderPerformance::token(context)}});
    }
}

static void trace_task_estimate(const RenderRequest& request, int thread_index, fz_irect bbox) {
    RenderPerformance::get()->record("task_estimate", {
        {"thread", thread_index}, {"document", RenderPerformance::document_id(request.path)},
        {"zoom", request.zoom_level}, {"estimated_bytes", (static_cast<qint64>(bbox.x1) - bbox.x0) *
            (static_cast<qint64>(bbox.y1) - bbox.y0) * 3},
    });
}

// The whole-page MuPDF helper loads its own page. Only the opt-in trace makes
// this extra bounds lookup, and a failure here must not change the render path.
static void trace_whole_page_estimate(fz_context* context, fz_document* document,
    const RenderRequest& request, int thread_index, fz_matrix transform) {
    fz_page* page = nullptr;
    fz_var(page);
    fz_try(context) {
        page = fz_load_page(context, document, request.page);
        trace_task_estimate(request, thread_index, fz_round_rect(fz_transform_rect(fz_bound_page(context, page), transform)));
    }
    fz_always(context) {
        fz_drop_page(context, page);
    }
    fz_catch(context) {
        RenderPerformance::get()->record("task_estimate_unavailable", {{"thread", thread_index}});
    }
}

void RenderPerformance::record(const char* event, QJsonObject fields) {
    std::lock_guard<std::mutex> lock(mutex);
    fields.insert("event", QString::fromLatin1(event));
    fields.insert("us", now_us());
    file.write(QJsonDocument(fields).toJson(QJsonDocument::Compact) + '\n');
}

void RenderPerformance::snapshot_store(fz_context* context) {
    // Sample the fixed MuPDF version's reported totals only on explicit state queries.
    // The dump holds MuPDF's allocator lock while writing. Keep a small tail
    // in Qt memory so the output callback never reenters the MuPDF allocator.
    QByteArray tail;
    tail.reserve(1024);
    fz_output* output = nullptr;
    fz_var(output);
    fz_try(context) {
        output = fz_new_output(context, 0, &tail,
            [](fz_context*, void* state, const void* data, size_t size) {
                if (!size) return;
                auto& bytes = *static_cast<QByteArray*>(state);
                const auto keep = static_cast<qsizetype>(std::min<size_t>(size, 512));
                bytes.remove(0, std::max<qsizetype>(0, bytes.size() + keep - 1024));
                bytes.append(static_cast<const char*>(data) + size - keep, keep);
            }, nullptr, nullptr);
        fz_debug_store(context, output);
        fz_close_output(context, output);
        static const QRegularExpression totals(QStringLiteral("STORE\\s+max=(\\d+), size=(\\d+), actual size=(\\d+)"));
        const auto match = totals.match(QString::fromLatin1(tail));
        if (match.hasMatch()) {
            record("mupdf_store", {{"max_bytes", match.captured(1).toLongLong()},
                {"bytes", match.captured(2).toLongLong()}, {"listed_bytes", match.captured(3).toLongLong()}});
        } else {
            record("mupdf_store_unavailable");
        }
    }
    fz_always(context) {
        fz_drop_output(context, output);
    }
    fz_catch(context) {
        record("mupdf_store_unavailable");
    }
}

extern bool LINEAR_TEXTURE_FILTERING;
extern int NUM_V_SLICES;
extern int NUM_H_SLICES;
extern bool TOUCH_MODE;
//extern bool AUTO_EMBED_ANNOTATIONS;
extern bool CASE_SENSITIVE_SEARCH;
extern bool SMARTCASE_SEARCH;
extern float GAMMA;
extern float DARK_MODE_CONTRAST;
extern float CUSTOM_BACKGROUND_COLOR[3];
extern float CUSTOM_TEXT_COLOR[3];
extern float CUSTOM_COLOR_CONTRAST;
extern int MAX_PENDING_REQUESTS;
extern unsigned int CACHE_INVALID_MILIES;

PdfRenderer::PdfRenderer(int num_threads, bool* should_quit_pointer, fz_context* context_to_clone) : context_to_clone(context_to_clone),
pixmaps_to_drop(num_threads),
pixmap_budget_bytes(read_pixmap_budget()),
pixmap_drop_mutex(num_threads),
thread_rendering_mutex(num_threads),
thread_contexts(num_threads),
should_quit_pointer(should_quit_pointer),
num_threads(num_threads)
{
    if (auto* trace = RenderPerformance::get()) {
        trace->record("cpu_pixmap_budget", {{"limit_bytes", pixmap_budget_bytes}});
    }

    // this interval must be less than cache invalidation time
    garbage_collect_timer.setInterval(1000);
    garbage_collect_timer.start();

    for (int i = 0; i < num_threads; i++) {
        thread_busy_status.push_back(false);
    }
    QObject::connect(&garbage_collect_timer, &QTimer::timeout, [&]() {
        delete_old_pages();
        });
}

fz_context* PdfRenderer::init_context() {
    return fz_clone_context(context_to_clone);
}


void PdfRenderer::start_threads() {

    for (int i = 0; i < num_threads; i++) {
        worker_threads.push_back(std::thread([&, i]() {
            run(i);
            }));
    }
    search_thread = std::thread([&]() {
        run_search(num_threads);
        });
}

void PdfRenderer::join_threads()
{
    for (auto& worker : worker_threads) {
        worker.join();
    }
    search_thread.join();
}


void PdfRenderer::add_request(RenderRequest req) {
    if (pixmap_budget_bytes && !req.visible && req.estimated_pixmap_bytes > pixmap_budget_bytes) return;

    std::lock_guard<std::mutex> lock(pending_requests_mutex);
    // If the zoom changed, queued requests for the old zoom are obsolete.
    pending_render_requests.erase(std::remove_if(pending_render_requests.begin(), pending_render_requests.end(),
        [&req](const RenderRequest& queued) {
            return queued.path == req.path && queued.page == req.page && queued.zoom_level != req.zoom_level;
        }), pending_render_requests.end());

    const auto duplicate = std::find(pending_render_requests.begin(), pending_render_requests.end(), req);
    if (duplicate != pending_render_requests.end()) {
        if (pixmap_budget_bytes && req.visible) {
            duplicate->visible = true;
            duplicate->region = req.region;
            duplicate->estimated_pixmap_bytes = req.estimated_pixmap_bytes;
            // A fresh paint must outrank older requests, even when reusing one
            // that was already queued before the user returned to this page.
            std::rotate(duplicate, std::next(duplicate), pending_render_requests.end());
        }
    } else {
        if (RenderPerformance::get()) req.queued_us = RenderPerformance::now_us();
        pending_render_requests.push_back(std::move(req));
    }
    if (pending_render_requests.size() > static_cast<size_t>(MAX_PENDING_REQUESTS)) {
        auto oldest = pending_render_requests.begin();
        if (pixmap_budget_bytes) {
            const auto background = std::find_if(oldest, pending_render_requests.end(),
                [](const RenderRequest& queued) { return !queued.visible; });
            if (background != pending_render_requests.end()) oldest = background;
        }
        pending_render_requests.erase(oldest);
    }
    if (auto* trace = RenderPerformance::get()) {
        trace->record("queue", {{"depth", static_cast<int>(pending_render_requests.size())}});
    }
}
void PdfRenderer::add_request(std::wstring document_path,
    int page,
    std::wstring term,
    bool is_regex,
    std::vector<SearchResult>* out,
    float* percent_done,
    bool* is_searching,
    std::mutex* mut,
    std::optional<std::pair<int, int>> range) {

    //fz_document* doc = get_document_with_path(document_path);
    if (document_path.size() > 0) {

        SearchRequest req;
        req.path = document_path;
        req.start_page = page;
        req.search_term = term;
        req.search_results_mutex = mut;
        req.search_results = out;
        req.percent_done = percent_done;
        req.is_searching = is_searching;
        req.range = range;
        req.is_regex = is_regex;

        search_request_mutex.lock();
        pending_search_request = req;
        search_request_mutex.unlock();
    }
    else {
        std::wcout << "Error: could not find document" << std::endl;
    }
}

//should only be called from the main thread

GLuint PdfRenderer::find_rendered_page(std::wstring path, int page, bool should_render_annotations, int index, int num_h_slices, int num_v_slices, float zoom_level, float display_scale, int* page_width, int* page_height, bool* exact_match, RenderRequestRegion region, const QSizeF& document_size, bool visible) {
    if (exact_match) *exact_match = false;
    //fz_document* doc = get_document_with_path(path);
    if (path.size() > 0) {
        RenderRequest req;
        req.path = path;
        req.page = page;
        req.zoom_level = zoom_level;
        req.slice_index = index;
        req.num_h_slices = num_h_slices;
        req.num_v_slices = num_v_slices;
        req.display_scale = display_scale;
        req.should_render_annotations = should_render_annotations;
        req.region = region;
        req.visible = visible;
        cached_response_mutex.lock();
        GLuint result = 0;
        for (auto& cached_resp : cached_responses) {
            if (cached_resp.pending) continue;

            if ((cached_resp.request == req) && (cached_resp.invalid == false)) {
                cached_resp.last_access_time = QDateTime::currentMSecsSinceEpoch();

                if (page_width) *page_width = cached_resp.width;
                if (page_height) *page_height = cached_resp.height;

                // We can only use OpenGL in the main thread, so we can not upload the rendered
                // pixmap into a texture in the worker thread, so whenever we get a rendered page
                // in the main thread, we initialize its OpenGL texture if it is not initialized already
                if (cached_resp.texture != 0) {
                    result = cached_resp.texture;
                }
                else {
                    glGenTextures(1, &result);
                    if (!result) break;
                    glBindTexture(GL_TEXTURE_2D, result);

                    if (LINEAR_TEXTURE_FILTERING) {
                        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
                        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
                    }
                    else {
                        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
                        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                    }

#ifdef GL_CLAMP
                    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP);
                    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP);
#else
                    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
#endif


                    // OpenGL usually expects powers of two textures and since our pixmaps dimensions are
                    // often not powers of two, we set the unpack alignment to 1 (no alignment) 

                    auto* trace = RenderPerformance::get();
                    if (trace) {
                        auto* context = QOpenGLContext::currentContext();
                        cached_resp.texture_share_group = reinterpret_cast<quintptr>(context ? context->shareGroup() : nullptr);
                        if (result) trace->record("texture_create", texture_fields(cached_resp, result));
                    }
                    const qint64 upload_start = trace ? RenderPerformance::now_us() : 0;
                    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
                    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGB, cached_resp.pixmap->w, cached_resp.pixmap->h, 0, GL_RGB, GL_UNSIGNED_BYTE, cached_resp.pixmap->samples);
                    glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
                    if (trace && result) {
                        const qint64 upload_us = RenderPerformance::now_us() - upload_start;
                        auto fields = texture_fields(cached_resp, result);
                        fields.insert("upload_region", region_name(region));
                        fields.insert("duration_us", upload_us);
                        trace->record("texture_upload", fields);
                    }

                    // don't need the pixmap anymore
                    queue_pixmap_drop(cached_resp, "upload");
                    cached_resp.pixmap = nullptr;
                    cached_resp.texture = result;

                }
                break;
            }
        }
        cached_response_mutex.unlock();
        if (result == 0) {
            if (!TOUCH_MODE || !no_rerender) {
                if (pixmap_budget_bytes) {
                    req.estimated_pixmap_bytes = estimate_pixmap_bytes(req, document_size, pixmap_budget_bytes);
                }
                add_request(std::move(req));
            }
            return try_closest_rendered_page(
                path,
                page,
                should_render_annotations,
                index,
                num_h_slices,
                num_v_slices,
                zoom_level,
                display_scale,
                page_width,
                page_height
            );
        }
        if (exact_match) *exact_match = true;
        return result;
    }
    return 0;
}

GLuint PdfRenderer::try_closest_rendered_page(std::wstring doc_path, int page, bool should_render_annotations, int index, int num_h_slices, int num_v_slices, float zoom_level, float display_scale, int* page_width, int* page_height) {
    /*
    If the requested page is not available, we try to find the rendered page with the closest
    possible zoom level to our request and return that instead
    */
    cached_response_mutex.lock();

    float min_diff = 10000.0f;
    GLuint best_texture = 0;

    for (const auto& cached_resp : cached_responses) {
        if (cached_resp.pending) continue;
        if ((cached_resp.request.slice_index == index) &&
            (cached_resp.request.num_h_slices == num_h_slices) &&
            (cached_resp.request.num_v_slices == num_v_slices) &&
            (cached_resp.request.path == doc_path) &&
            (cached_resp.request.display_scale == display_scale) &&
            (cached_resp.request.should_render_annotations == should_render_annotations) &&
            (cached_resp.request.page == page) &&
            (cached_resp.texture != 0)) {
            float diff = cached_resp.request.zoom_level - zoom_level;
            if (diff <= min_diff) {
                min_diff = diff;
                best_texture = cached_resp.texture;
                if (page_width) *page_width = static_cast<int>(cached_resp.width * zoom_level / cached_resp.request.zoom_level);
                if (page_height) *page_height = static_cast<int>(cached_resp.height * zoom_level / cached_resp.request.zoom_level);
            }
        }
    }
    cached_response_mutex.unlock();
    return best_texture;
}

void PdfRenderer::delete_old_pages(bool force_all, bool invalidate_all) {
    /*
    Deletes old cached pages. This function should only be called from the main thread.
    OpenGL textures are released immediately but pixmaps should be freed from the thread
    that created them, so we add old pixmaps to pixmaps_to_delete and delete them later from the worker thread
    */

    if (no_rerender) {
        // don't release while resizing, can cause a blank screen
        return;
    }

    cached_response_mutex.lock();
    std::vector<int> indices_to_delete;
    unsigned int now = QDateTime::currentMSecsSinceEpoch();
    std::vector<int> cached_response_times;

    for (size_t i = 0; i < cached_responses.size(); i++) {
        cached_response_times.push_back(now - cached_responses[i].last_access_time);
    }

    int N = num_cached_pages * NUM_V_SLICES * NUM_H_SLICES;

    if (invalidate_all) {
        for (size_t i = 0; i < cached_responses.size(); i++) {
            cached_responses[i].invalid = true;
        }
        are_documents_invalidated = true;
    }

    if (force_all) {
        for (size_t i = 0; i < cached_responses.size(); i++) {
            indices_to_delete.push_back(i);
        }
        are_documents_invalidated = true;
    }
    else if (cached_response_times.size() > (size_t) N) {
        // we never delete N most recent pages
        // todo: make this configurable
        std::nth_element(cached_response_times.begin(), cached_response_times.begin() + N - 1, cached_response_times.end());


        unsigned int time_threshold = now - cached_response_times[N - 1];

        for (size_t i = 0; i < cached_responses.size(); i++) {
            if ((cached_responses[i].last_access_time < time_threshold)
                && ((now - cached_responses[i].last_access_time) > CACHE_INVALID_MILIES)) {
                indices_to_delete.push_back(i);
            }
        }
    }

    // We erase from back to front so that erasing one element does not change
    // the index of other elements
    for (int j = indices_to_delete.size() - 1; j >= 0; j--) {
        int index_to_delete = indices_to_delete[j];
        RenderResponse resp = cached_responses[index_to_delete];

        if (resp.texture == 0) {
            queue_pixmap_drop(resp, "eviction");
        }

        if (resp.texture != 0) {
            auto* trace = RenderPerformance::get();
            if (trace) trace->record("texture_retire", texture_fields(resp, resp.texture));
            glDeleteTextures(1, &resp.texture);
            if (trace) trace->record("texture_delete_call", texture_fields(resp, resp.texture));
        }

        cached_responses.erase(cached_responses.begin() + index_to_delete);
    }
    cached_response_mutex.unlock();
}

void PdfRenderer::run_search(int thread_index)
{
    fz_context* mupdf_context = init_context();

    while (!(*should_quit_pointer)) {
        if (pending_search_request.has_value()) {

            search_request_mutex.lock();
            SearchRequest req = pending_search_request.value();
            pending_search_request = {};
            search_request_mutex.unlock();

            SearchCaseSensitivity search_case_sensitivity = SearchCaseSensitivity::CaseInsensitive;
            if (CASE_SENSITIVE_SEARCH) search_case_sensitivity = SearchCaseSensitivity::CaseSensitive;
            if (SMARTCASE_SEARCH) search_case_sensitivity = SearchCaseSensitivity::SmartCase;

            search_is_busy = true;
            searching_mutex.lock();
            fz_document* doc = get_document_with_path(thread_index, mupdf_context, req.path);

            int num_pages_in_document = fz_count_pages(mupdf_context, doc);

            int page_begin = 0;
            int page_end = num_pages_in_document - 1;

            if (req.range) {
                page_begin = req.range.value().first - 1;
                page_end = req.range.value().second - 1;
            }
            // make sure page range is valid {
            if (page_begin < 0) page_begin = 0;
            if (page_begin > num_pages_in_document - 1) page_begin = num_pages_in_document - 1;
            if (page_end < 0) page_end = 0;
            if (page_end > num_pages_in_document - 1) page_end = num_pages_in_document - 1;
            //}

            int num_pages = page_end - page_begin + 1;

            req.search_results_mutex->lock();
            req.search_results->clear();
            *req.is_searching = true;
            req.search_results_mutex->unlock();

            if (req.start_page > page_end || req.start_page < page_begin) {
                req.start_page = page_begin;
            }

            int num_handled_pages = 0;
            int i = req.start_page;
            while (num_handled_pages < num_pages && (!pending_search_request.has_value()) && (!(*should_quit_pointer))) {
                num_handled_pages++;

                fz_page* page = fz_load_page(mupdf_context, doc, i);

                fz_stext_page* stext_page = fz_new_stext_page_from_page_number(mupdf_context, doc, i, nullptr);

                std::vector<fz_stext_char*> flat_chars;
                get_flat_chars_from_stext_page(stext_page, flat_chars, false);
                std::wstring page_text;
                std::vector<int> page_begin_indices;
                flat_char_prism2(flat_chars, i, page_text, page_begin_indices);
                req.search_results_mutex->lock();

                std::vector<SearchResult> page_results;
                if (req.is_regex == false) {
                    page_results = search_text_with_index(page_text, page_begin_indices, req.search_term, search_case_sensitivity, 0, 0, 0);
                }
                else {
                    page_results = search_regex_with_index(page_text, page_begin_indices, req.search_term, search_case_sensitivity, 0, 0, 0);
                }

                for (auto& pr : page_results) {
                    pr.page = i;
                }

                req.search_results->insert(req.search_results->end(), page_results.begin(), page_results.end());
                req.search_results_mutex->unlock();

                if (num_handled_pages % 16 == 0) {
                    *req.percent_done = (float)num_handled_pages / num_pages;
                    //*invalidate_pointer = true;
                    emit search_advance();
                }

                fz_drop_stext_page(mupdf_context, stext_page);


                i++;
                if (i > page_end) {
                    i = page_begin;
                }
            }
            searching_mutex.unlock();
            req.search_results_mutex->lock();
            *req.is_searching = false;
            //*invalidate_pointer = true;
            //if (on_search_invalidate) {
            //	on_search_invalidate();
            //}
            emit search_advance();
            req.search_results_mutex->unlock();
        }
        else {
            search_is_busy = false;
            sleep_ms(100);
        }
    }
}

PdfRenderer::~PdfRenderer() {
}

fz_document* PdfRenderer::get_document_with_path(int thread_index, fz_context* mupdf_context, std::wstring path) {

    std::pair<int, std::wstring> document_id = std::make_pair(thread_index, path);

    {
        std::lock_guard<std::mutex> lock(opened_documents_mutex);
        if (opened_documents.find(document_id) != opened_documents.end()) {
            return opened_documents.at(document_id);
        }
    }

    fz_document* ret_val = nullptr;
    fz_try(mupdf_context) {
        //		ret_val = fz_open_document(mupdf_context, utf8_encode(path).c_str());
        ret_val = open_document_with_file_name(mupdf_context, path);

        if (fz_needs_password(mupdf_context, ret_val)) {
            if (document_passwords.find(path) != document_passwords.end()) {
                fz_authenticate_password(mupdf_context, ret_val, document_passwords[path].c_str());
            }
        }

        {

            std::lock_guard<std::mutex> lock(opened_documents_mutex);
            opened_documents[make_pair(thread_index, path)] = ret_val;
            trace_render_document("render_document_open", thread_index, path, ret_val, mupdf_context);
        }
    }
    fz_catch(mupdf_context) {
        std::wcout << "Error: could not open document" << std::endl;
    }

    return ret_val;
}

void PdfRenderer::queue_pixmap_drop(const RenderResponse& response, const char* reason) {
    if (!response.pixmap) return;
    std::lock_guard<std::mutex> lock(pixmap_drop_mutex[response.thread]);
    auto* trace = RenderPerformance::get();
    const qint64 queued_us = trace ? RenderPerformance::now_us() : 0;
    if (trace) {
        auto fields = RenderPerformance::request_fields(response.request);
        fields.insert("thread", response.thread);
        fields.insert("pixmap", RenderPerformance::token(response.pixmap));
        fields.insert("bytes", pixmap_bytes(response.pixmap));
        fields.insert("reason", reason);
        trace->record("pixmap_queued_for_drop", fields);
    }
    pixmaps_to_drop[response.thread].push_back({response.pixmap, queued_us});
    if (pixmap_budget_bytes) {
        const auto bytes = pixmap_bytes(response.pixmap);
        ready_pixmap_bytes -= bytes;
        deferred_pixmap_bytes += bytes;
    }
}

void PdfRenderer::delete_old_pixmaps(int thread_index, fz_context* mupdf_context, bool between_tasks) {
    // The worker owns these pixmaps. Exclude the UI's document release path,
    // which uses the same context while holding the worker's rendering lock.
    std::lock_guard<std::mutex> context_lock(thread_rendering_mutex[thread_index]);
    std::lock_guard<std::mutex> drop_lock(pixmap_drop_mutex[thread_index]);
    for (size_t i = 0; i < pixmaps_to_drop[thread_index].size(); i++) {
        auto* trace = RenderPerformance::get();
        const auto deferred = pixmaps_to_drop[thread_index][i];
        const auto* pixmap = deferred.pixmap;
        const qint64 bytes = (trace || pixmap_budget_bytes) ? pixmap_bytes(pixmap) : 0;
        const QString token = trace ? RenderPerformance::token(pixmap) : QString();
        fz_try(mupdf_context) {
            fz_drop_pixmap(mupdf_context, deferred.pixmap);
            if (pixmap_budget_bytes) deferred_pixmap_bytes -= bytes;
            if (trace && bytes) trace->record("pixmap_drop", {
                {"bytes", bytes}, {"thread", thread_index}, {"pixmap", token},
                {"release_delay_us", RenderPerformance::now_us() - deferred.queued_us},
                {"between_tasks", between_tasks},
            });
        }
        fz_catch(mupdf_context) {
            std::wcout << "Error: could not drop pixmap" << std::endl;
        }
    }
    pixmaps_to_drop[thread_index].clear();
}

// Called with cached_response_mutex held, so claims and publications are serialized.
bool PdfRenderer::try_reserve_pixmap(const RenderRequest& request) {
    if (!pixmap_budget_bytes) return true;

    const qint64 deferred = deferred_pixmap_bytes.load();
    const qint64 used = reserved_pixmap_bytes + ready_pixmap_bytes + deferred;
    const qint64 estimate = request.estimated_pixmap_bytes;
    const bool oversized = request.visible && used == 0 && estimate > pixmap_budget_bytes;
    const bool admitted = oversized || estimate <= pixmap_budget_bytes - used;
    if (admitted) reserved_pixmap_bytes += estimate;
    if (auto* trace = RenderPerformance::get()) {
        auto fields = RenderPerformance::request_fields(request);
        fields.insert("visible", request.visible);
        fields.insert("estimated_bytes", estimate);
        fields.insert("reserved_bytes", reserved_pixmap_bytes);
        fields.insert("ready_bytes", ready_pixmap_bytes);
        fields.insert("deferred_bytes", deferred);
        fields.insert("oversized", oversized);
        trace->record(admitted ? "cpu_pixmap_reserve" : "cpu_pixmap_wait", fields);
    }
    if (admitted) return true;

    // Let ongoing work and already queued releases run first. If completed
    // CPU-only entries are all that prevent a visible request from proceeding,
    // retire an old one without touching uploaded textures.
    if (request.visible && reserved_pixmap_bytes == 0 && deferred == 0) {
        auto victim = cached_responses.end();
        const unsigned int now = QDateTime::currentMSecsSinceEpoch();
        for (auto it = cached_responses.begin(); it != cached_responses.end(); ++it) {
            if (it->pending || it->texture || !it->pixmap) continue;
            const unsigned int age = now - it->last_access_time;
            // A recent visible result may still be waiting for its first paint.
            if (!it->invalid && it->request.visible && age < CACHE_INVALID_MILIES) continue;
            if (victim == cached_responses.end() || age > now - victim->last_access_time) victim = it;
        }
        if (victim != cached_responses.end()) {
            queue_pixmap_drop(*victim, "cpu_budget");
            cached_responses.erase(victim);
        }
    }
    return false;
}

void PdfRenderer::clear_cache() {
    delete_old_pages(false, true);
}

void PdfRenderer::run(int thread_index) {
    fz_context* mupdf_context = init_context();
    thread_contexts[thread_index] = mupdf_context;

    while (!(*should_quit_pointer)) {
        std::unique_lock<std::mutex> pending_lock(pending_requests_mutex);

        while (pending_render_requests.size() == 0) {
            pending_lock.unlock();
            cached_response_mutex.lock();
            for (int i = 0; i < cached_responses.size(); i++) {
                if ((cached_responses[i].thread == thread_index) && (cached_responses[i].texture == 0) && (cached_responses[i].pixmap == nullptr)) {
                    cached_responses[i].invalid = true;
                }
            }
            cached_response_mutex.unlock();
            delete_old_pixmaps(thread_index, mupdf_context);
            if (*should_quit_pointer) break;

            thread_busy_status[thread_index] = false;
            sleep_ms(100);
            pending_lock.lock();
        }
        if (*should_quit_pointer) break;
        //cout << "worker thread running ... pending requests: " << pending_render_requests.size() << endl;

        auto selected = std::prev(pending_render_requests.end());
        if (pixmap_budget_bytes) {
            const auto visible = std::find_if(pending_render_requests.rbegin(), pending_render_requests.rend(),
                [](const RenderRequest& queued) { return queued.visible; });
            if (visible != pending_render_requests.rend()) selected = std::prev(visible.base());
        }
        RenderRequest req = *selected;

        // if the request is already rendered, just return the previous result
        cached_response_mutex.lock();

        if (are_documents_invalidated) {
            std::lock_guard<std::mutex> lock(opened_documents_mutex);
            for (auto [key, document] : opened_documents) {
                fz_drop_document(mupdf_context, document);
                trace_render_document("render_document_drop", key.first, key.second, document, mupdf_context);
            }
            opened_documents.clear();
            are_documents_invalidated = false;
        }

        bool is_already_rendered = false;
        for (const auto& cached_rep : cached_responses) {
            if ((cached_rep.request == req) && (cached_rep.invalid == false)) is_already_rendered = true;
        }

        if (!is_already_rendered) {
            if (!try_reserve_pixmap(req)) {
                // A background request may be made again on a later paint.
                // Keep it queued only when active work can make room for it.
                const bool discard_prefetch = !req.visible && reserved_pixmap_bytes == 0 &&
                    deferred_pixmap_bytes.load() == 0;
                if (discard_prefetch) {
                    pending_render_requests.erase(selected);
                    if (auto* trace = RenderPerformance::get()) {
                        trace->record("queue", {{"depth", static_cast<int>(pending_render_requests.size())}});
                    }
                }
                cached_response_mutex.unlock();
                pending_lock.unlock();
                delete_old_pixmaps(thread_index, mupdf_context);
                thread_busy_status[thread_index] = false;
                if (!discard_prefetch) sleep_ms(100);
                continue;
            }
            RenderResponse resp;
            resp.thread = thread_index;
            resp.request = req;
            resp.last_access_time = QDateTime::currentMSecsSinceEpoch();
            resp.texture = 0;
            resp.invalid = false;
            resp.pending = true;
            cached_responses.push_back(resp);
        }

        cached_response_mutex.unlock();
        pending_render_requests.erase(selected);
        auto* trace = RenderPerformance::get();
        if (trace) {
            trace->record("queue", {{"depth", static_cast<int>(pending_render_requests.size())}});
        }
        pending_lock.unlock();
        thread_rendering_mutex[thread_index].lock();
        thread_busy_status[thread_index] = true;

        if (!is_already_rendered) {
            const qint64 task_start = trace ? RenderPerformance::now_us() : 0;
            if (trace) {
                auto fields = RenderPerformance::request_fields(req);
                fields.insert("thread", thread_index);
                fields.insert("queued_us", task_start - req.queued_us);
                trace->record("task_begin", fields);
            }

            fz_pixmap* rendered_pixmap = nullptr;
            fz_page* page = nullptr;
            fz_device* draw_device = nullptr;
            fz_var(rendered_pixmap);
            fz_var(page);
            fz_var(draw_device);
            bool failed = false;
            fz_try(mupdf_context) {
                fz_matrix transform_matrix = fz_pre_scale(fz_identity, req.zoom_level * req.display_scale, req.zoom_level * req.display_scale);
                fz_document* doc = get_document_with_path(thread_index, mupdf_context, req.path);
                if (req.slice_index == -1) {
                    if (req.should_render_annotations) {
                        if (trace) trace_whole_page_estimate(mupdf_context, doc, req, thread_index, transform_matrix);
                        rendered_pixmap = fz_new_pixmap_from_page_number(mupdf_context, doc, req.page, transform_matrix, fz_device_rgb(mupdf_context), 0);
                    }
                    else {
                        page = fz_load_page(mupdf_context, doc, req.page);
                        if (trace) trace_task_estimate(req, thread_index, fz_round_rect(fz_transform_rect(fz_bound_page(mupdf_context, page), transform_matrix)));
                        rendered_pixmap = fz_new_pixmap_from_page_contents(mupdf_context, page, transform_matrix, fz_device_rgb(mupdf_context), 0);
                    }
                }
                else {
                    page = fz_load_page(mupdf_context, doc, req.page);
                    fz_rect rect = fz_bound_page(mupdf_context, page);

                    fz_irect bbox = get_index_irect(rect, req.slice_index, transform_matrix, req.num_h_slices, req.num_v_slices);
                    if (trace) trace_task_estimate(req, thread_index, bbox);

                    rendered_pixmap = fz_new_pixmap_with_bbox(mupdf_context, fz_device_rgb(mupdf_context), bbox, nullptr, 0); // todo: use alpha

                    fz_clear_pixmap_with_value(mupdf_context, rendered_pixmap, 0xFF);
                    draw_device = fz_new_draw_device(mupdf_context, transform_matrix, rendered_pixmap);

                    if (req.should_render_annotations) {
                        fz_run_page(mupdf_context, page, draw_device, fz_identity, nullptr); // todo: use cookie to report progress
                    }
                    else {
                        fz_run_page_contents(mupdf_context, page, draw_device, fz_identity, nullptr); // todo: use cookie to report progress
                    }

                    fz_close_device(mupdf_context, draw_device);
                }

                if (GAMMA != 1.0f) {
                    fz_gamma_pixmap(mupdf_context, rendered_pixmap, GAMMA);
                }
            }
            fz_always(mupdf_context) {
                fz_drop_device(mupdf_context, draw_device);
                fz_drop_page(mupdf_context, page);
            }
            fz_catch(mupdf_context) {
                failed = true;
                if (trace) trace->record("task_error", {{"thread", thread_index},
                    {"discarded_bytes", rendered_pixmap ? pixmap_bytes(rendered_pixmap) : 0}});
                std::cerr << "Error: could not render page" << std::endl;
            }

            const qint64 render_us = trace ? RenderPerformance::now_us() - task_start : 0;
            bool published = false;
            {
                // Until publication, the worker owns the pixmap, even if the cache
                // evicted or invalidated the pending response while it was drawing.
                std::lock_guard<std::mutex> lock(cached_response_mutex);
                const int index = get_pending_response_index_with_thread_index(req, thread_index);
                published = !failed && rendered_pixmap && index >= 0 && !cached_responses[index].invalid;
                if (trace && !failed && rendered_pixmap) {
                    auto fields = RenderPerformance::request_fields(req);
                    fields.insert("bytes", pixmap_bytes(rendered_pixmap));
                    fields.insert("pixmap", RenderPerformance::token(rendered_pixmap));
                    fields.insert("thread", thread_index);
                    fields.insert("duration_us", render_us);
                    fields.insert("published", published);
                    trace->record("pixmap_render", fields);
                }
                if (published) {
                    if (pixmap_budget_bytes) {
                        reserved_pixmap_bytes -= req.estimated_pixmap_bytes;
                        ready_pixmap_bytes += pixmap_bytes(rendered_pixmap);
                    }
                    cached_responses[index].last_access_time = QDateTime::currentMSecsSinceEpoch();
                    cached_responses[index].pixmap = rendered_pixmap;
                    cached_responses[index].width = rendered_pixmap->w;
                    cached_responses[index].height = rendered_pixmap->h;
                    cached_responses[index].pending = false;
                } else if (index >= 0) {
                    cached_responses.erase(cached_responses.begin() + index);
                }
            }
            if (published) {
                emit render_advance();
            } else if (rendered_pixmap) {
                const auto bytes = trace && !failed ? pixmap_bytes(rendered_pixmap) : 0;
                const QString token = bytes ? RenderPerformance::token(rendered_pixmap) : QString();
                fz_drop_pixmap(mupdf_context, rendered_pixmap);
                if (bytes) trace->record("pixmap_drop", {
                    {"bytes", bytes}, {"thread", thread_index}, {"pixmap", token}, {"reason", "unpublished"},
                });
            }
            if (!published && pixmap_budget_bytes) {
                std::lock_guard<std::mutex> lock(cached_response_mutex);
                reserved_pixmap_bytes -= req.estimated_pixmap_bytes;
            }
            if (trace) trace->record("task_end", {{"thread", thread_index}});
        }
        thread_rendering_mutex[thread_index].unlock();
        // A busy global queue must not hold up releases owned by this worker.
        delete_old_pixmaps(thread_index, mupdf_context, true);
    }
}

void PdfRenderer::add_password(std::wstring path, std::string password) {
    document_passwords[path] = password;
    delete_old_pages(true, false);
}

bool operator==(const RenderRequest& lhs, const RenderRequest& rhs) {
    if (rhs.path != lhs.path) {
        return false;
    }
    if (rhs.slice_index != lhs.slice_index) {
        return false;
    }
    if (rhs.num_h_slices != lhs.num_h_slices) {
        return false;
    }
    if (rhs.num_v_slices != lhs.num_v_slices) {
        return false;
    }
    if (rhs.page != lhs.page) {
        return false;
    }
    if (rhs.zoom_level != lhs.zoom_level) {
        return false;
    }
    if (rhs.display_scale != lhs.display_scale) {
        return false;
    }
    if (rhs.should_render_annotations != lhs.should_render_annotations) {
        return false;
    }
    return true;
}


bool PdfRenderer::is_search_busy() {
    return pending_search_request.has_value() || search_is_busy;

}
bool PdfRenderer::is_busy() {
    for (int i = 0; i < num_threads; i++) {
        if (thread_busy_status[i]) {
            return true;
        }
    }
    return pending_render_requests.size() > 0;
}

void PdfRenderer::free_all_resources_for_document(std::wstring doc_path) {
    searching_mutex.lock();
    for (int i = 0; i < num_threads; i++) {
        thread_rendering_mutex[i].lock();
    }
    
    delete_old_pages(true, true); // todo: this is overkill, just delete the pixmaps for the document

    for (int i = 0; i < num_threads; i++) {
        auto index = std::make_pair(i, doc_path);
        if (opened_documents.find(index) != opened_documents.end()) {
            fz_document* doc_to_delete = opened_documents[index];
            fz_drop_document(thread_contexts[i], doc_to_delete);
            trace_render_document("render_document_drop", i, doc_path, doc_to_delete, thread_contexts[i]);
            opened_documents.erase(index);
        }
    }

    for (int i = 0; i < num_threads; i++) {
        thread_rendering_mutex[i].unlock();
    }
    searching_mutex.unlock();
}

void PdfRenderer::debug() {
    cached_response_mutex.lock();
    for (auto resp : cached_responses) {
        std::wcout << resp.request.path << L" " << resp.request.page << " " << resp.request.slice_index << L" " << resp.request.zoom_level << "(" << resp.width << "*" << resp.height << ")" << std::endl;
    }
    std::wcout << "________________________________________\n";
    cached_response_mutex.unlock();
}

int PdfRenderer::get_pending_response_index_with_thread_index(const RenderRequest& req, int thread_index){
    // assumes we hold a lock on cached_response_mutex

    for (int i = 0; i < cached_responses.size(); i++) {
        if (cached_responses[i].pending && (cached_responses[i].request == req) && (cached_responses[i].thread == thread_index)) {
            return i;
        }
    }
    return -1;
}

void PdfRenderer::set_num_cached_pages(int n_cached_pages) {
    num_cached_pages = n_cached_pages;
}
