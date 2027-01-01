#include "pdf_renderer.h"
#include "utils.h"
#include <qdatetime.h>
#include <QOpenGLContext>
#include <cmath>
#include <limits>

Q_LOGGING_CATEGORY(splitRenderLog, "sioyek.split.render", QtWarningMsg)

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
pixmap_drop_mutex(num_threads),
thread_rendering_mutex(num_threads),
thread_contexts(num_threads),
should_quit_pointer(should_quit_pointer),
num_threads(num_threads)
{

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


void PdfRenderer::add_request(std::wstring document_path, int page, bool should_render_annotations, float zoom_level, float display_scale, int index, int num_h_slices, int num_v_slices, bool prefetch) {
    //fz_document* doc = get_document_with_path(document_path);
    if (document_path.size() > 0) {
        RenderRequest req;
        req.path = document_path;
        req.page = page;
        req.zoom_level = zoom_level;
        req.slice_index = index;
        req.num_h_slices = num_h_slices;
        req.num_v_slices = num_v_slices;
        req.display_scale = display_scale;
        req.should_render_annotations = should_render_annotations;
        req.prefetch = prefetch;

        pending_requests_mutex.lock();
        // Each pane may need a different zoom of the same visible page.
        for (int i = pending_render_requests.size() - 1; i >= 0; i--) {
            if (!prefetch && pending_render_requests[i].prefetch && pending_render_requests[i].path == req.path &&
                pending_render_requests[i].page == req.page && pending_render_requests[i].zoom_level != zoom_level) {
                qCDebug(splitRenderLog) << "supersede prefetch" << QString::fromStdWString(req.path) << req.page
                    << pending_render_requests[i].zoom_level << pending_render_requests[i].slice_index;
                pending_render_requests.erase(pending_render_requests.begin() + i);
            }
        }
        bool should_add = true;
        for (size_t i = 0; i < pending_render_requests.size(); i++) {
            if (pending_render_requests[i] == req) {
                if (!prefetch && pending_render_requests[i].prefetch) {
                    pending_render_requests.erase(pending_render_requests.begin() + i);
                    pending_render_requests.push_back(req);
                }
                should_add = false;
                break;
            }
        }
        if (should_add) {
            qCDebug(splitRenderLog) << "enqueue" << QString::fromStdWString(req.path)
                << req.page << req.zoom_level << req.display_scale << req.slice_index << "prefetch" << prefetch;
            if (prefetch) {
                const auto first_visible = std::find_if(pending_render_requests.begin(), pending_render_requests.end(),
                    [](const RenderRequest& request) { return !request.prefetch; });
                pending_render_requests.insert(first_visible, req);
            } else {
                pending_render_requests.push_back(req);
            }
        }
        if (pending_render_requests.size() > (size_t) MAX_PENDING_REQUESTS) {
            const auto& dropped = pending_render_requests.front();
            qCDebug(splitRenderLog) << "queue limit" << QString::fromStdWString(dropped.path)
                << dropped.page << dropped.zoom_level << dropped.display_scale << dropped.slice_index << "prefetch" << dropped.prefetch;
            pending_render_requests.erase(pending_render_requests.begin());
        }
        pending_requests_mutex.unlock();
    }
    else {
        std::wcout << "Error: could not find documnet" << std::endl;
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

        std::lock_guard<std::mutex> request_lock(search_request_mutex);
        if (pending_search_request) {
            std::lock_guard<std::mutex> result_lock(*pending_search_request->search_results_mutex);
            *pending_search_request->is_searching = false;
        }
        pending_search_request = req;
    }
    else {
        std::wcout << "Error: could not find document" << std::endl;
    }
}

void PdfRenderer::cancel_search(std::mutex* owner) {
    std::unique_lock<std::mutex> lock(search_request_mutex);
    if (pending_search_request && pending_search_request->search_results_mutex == owner)
        pending_search_request.reset();
    if (active_search_owner == owner) {
        active_search_cancelled = true;
        search_finished.wait(lock, [&] { return active_search_owner != owner; });
    }
}

//should only be called from the main thread

GLuint PdfRenderer::find_rendered_page(std::wstring path, int page, bool should_render_annotations, int index, int num_h_slices, int num_v_slices, float zoom_level, float display_scale, int* page_width, int* page_height, bool prefetch, bool allow_enqueue, bool* exact) {
    if (exact) *exact = false;
    //fz_document* doc = get_document_with_path(path);
    if (!path.empty() && std::isfinite(zoom_level) && zoom_level > 0 && display_scale > 0) {
        RenderRequest req;
        req.path = path;
        req.page = page;
        req.zoom_level = zoom_level;
        req.slice_index = index;
        req.num_h_slices = num_h_slices;
        req.num_v_slices = num_v_slices;
        req.display_scale = display_scale;
        req.should_render_annotations = should_render_annotations;
        cached_response_mutex.lock();
        GLuint result = 0;
        bool already_rendering = false;
        for (auto& cached_resp : cached_responses) {
            if ((cached_resp.request == req) && !cached_resp.invalid) {
                if (cached_resp.pending) {
                    already_rendering = true;
                    continue;
                }
                cached_resp.last_access_time = QDateTime::currentMSecsSinceEpoch();

                if (page_width) *page_width = cached_resp.width;
                if (page_height) *page_height = cached_resp.height;

                // We can only use OpenGL in the main thread, so we can not upload the rendered
                // pixmap into a texture in the worker thread, so whenever we get a rendered page
                // in the main thread, we initialize its OpenGL texture if it is not initialized already
                if (prefetch) {
                    cached_response_mutex.unlock();
                    return 0;
                }
                if (cached_resp.texture != 0) {
                    result = cached_resp.texture;
                }
                else {
                    glGenTextures(1, &result);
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

                    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
                    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGB, cached_resp.pixmap->w, cached_resp.pixmap->h, 0, GL_RGB, GL_UNSIGNED_BYTE, cached_resp.pixmap->samples);
                    glPixelStorei(GL_UNPACK_ALIGNMENT, 4);

                    // don't need the pixmap anymore
                    pixmap_drop_mutex[cached_resp.thread].lock();
                    pixmaps_to_drop[cached_resp.thread].push_back(cached_resp.pixmap);
                    cached_resp.texture = result;
                    pixmap_drop_mutex[cached_resp.thread].unlock();

                }
                break;
            }
        }
        cached_response_mutex.unlock();
        if (exact) *exact = result != 0;
        if (result == 0) {
            if (!already_rendering && allow_enqueue) {
                add_request(path, page, should_render_annotations, zoom_level, display_scale,
                    index, num_h_slices, num_v_slices, prefetch);
            }
            if (prefetch) return 0;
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

    float min_diff = std::numeric_limits<float>::infinity();
    float best_zoom = 0;
    RenderResponse* best = nullptr;

    for (auto& cached_resp : cached_responses) {
        if (cached_resp.pending || cached_resp.invalid) continue;
        if ((cached_resp.request.slice_index == index) &&
            (cached_resp.request.num_h_slices == num_h_slices) &&
            (cached_resp.request.num_v_slices == num_v_slices) &&
            (cached_resp.request.path == doc_path) &&
            (cached_resp.request.display_scale == display_scale) &&
            (cached_resp.request.should_render_annotations == should_render_annotations) &&
            (cached_resp.request.page == page) &&
            (cached_resp.texture != 0)) {
            const float ratio = cached_resp.request.zoom_level / zoom_level;
            if (ratio <= 0 || !std::isfinite(ratio)) continue;
            const float diff = std::max(ratio, 1.0f / ratio);
            if (diff < min_diff || (diff == min_diff && cached_resp.request.zoom_level > best_zoom)) {
                min_diff = diff;
                best_zoom = cached_resp.request.zoom_level;
                best = &cached_resp;
                if (page_width) *page_width = qRound(cached_resp.width / ratio);
                if (page_height) *page_height = qRound(cached_resp.height / ratio);
            }
        }
    }
    if (best) best->last_access_time = QDateTime::currentMSecsSinceEpoch();
    const GLuint texture = best ? best->texture : 0;
    cached_response_mutex.unlock();
    return texture;
}

void PdfRenderer::delete_old_pages(bool force_all, bool invalidate_all) {
    /*
    Deletes old cached pages. This function should only be called from the main thread.
    OpenGL textures are released immediately but pixmaps should be freed from the thread
    that created them, so we add old pixmaps to pixmaps_to_delete and delete them later from the worker thread
    */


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

        pixmap_drop_mutex[resp.thread].lock();
        if (resp.texture == 0) {
            pixmaps_to_drop[resp.thread].push_back(resp.pixmap);
        }
        pixmap_drop_mutex[resp.thread].unlock();

        if (resp.texture != 0) {
            qCDebug(splitRenderLog) << "evict texture" << resp.texture << QOpenGLContext::currentContext();
            glDeleteTextures(1, &resp.texture);
        }

        cached_responses.erase(cached_responses.begin() + index_to_delete);
    }
    cached_response_mutex.unlock();
}

void PdfRenderer::run_search(int thread_index)
{
    fz_context* mupdf_context = init_context();

    while (!(*should_quit_pointer)) {
        std::unique_lock<std::mutex> searching_lock(searching_mutex);
        std::unique_lock<std::mutex> request_lock(search_request_mutex);
        if (pending_search_request) {
            SearchRequest req = std::move(*pending_search_request);
            pending_search_request.reset();
            active_search_owner = req.search_results_mutex;
            active_search_cancelled = false;
            request_lock.unlock();

            SearchCaseSensitivity search_case_sensitivity = SearchCaseSensitivity::CaseInsensitive;
            if (CASE_SENSITIVE_SEARCH) search_case_sensitivity = SearchCaseSensitivity::CaseSensitive;
            if (SMARTCASE_SEARCH) search_case_sensitivity = SearchCaseSensitivity::SmartCase;

            fz_document* doc = get_document_with_path(thread_index, mupdf_context, req.path);

            int num_pages_in_document = 0;
            if (doc) {
                fz_try(mupdf_context) { num_pages_in_document = fz_count_pages(mupdf_context, doc); }
                fz_catch(mupdf_context) { num_pages_in_document = 0; }
            }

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

            int num_pages = num_pages_in_document > 0 ? page_end - page_begin + 1 : 0;

            req.search_results_mutex->lock();
            req.search_results->clear();
            *req.is_searching = true;
            req.search_results_mutex->unlock();

            if (req.start_page > page_end || req.start_page < page_begin) {
                req.start_page = page_begin;
            }

            int num_handled_pages = 0;
            int i = req.start_page;
            while (num_handled_pages < num_pages && !(*should_quit_pointer)) {
                {
                    std::lock_guard<std::mutex> lock(search_request_mutex);
                    if (active_search_cancelled || pending_search_request) break;
                }
                num_handled_pages++;

                fz_stext_page* stext_page = nullptr;
                fz_var(stext_page);
                fz_try(mupdf_context) { stext_page = fz_new_stext_page_from_page_number(mupdf_context, doc, i, nullptr); }
                fz_catch(mupdf_context) { stext_page = nullptr; }
                if (!stext_page) break;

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
                if (num_handled_pages % 16 == 0) {
                    *req.percent_done = (float)num_handled_pages / num_pages;
                }
                req.search_results_mutex->unlock();

                if (num_handled_pages % 16 == 0) {
                    //*invalidate_pointer = true;
                    emit search_advance();
                }

                fz_drop_stext_page(mupdf_context, stext_page);


                i++;
                if (i > page_end) {
                    i = page_begin;
                }
            }
            req.search_results_mutex->lock();
            *req.is_searching = false;
            //*invalidate_pointer = true;
            //if (on_search_invalidate) {
            //	on_search_invalidate();
            //}
            emit search_advance();
            req.search_results_mutex->unlock();
            request_lock.lock();
            active_search_owner = nullptr;
            request_lock.unlock();
            search_finished.notify_all();
        }
        else {
            request_lock.unlock();
            searching_lock.unlock();
            sleep_ms(100);
        }
    }
    {
        std::lock_guard<std::mutex> lock(opened_documents_mutex);
        for (auto iter = opened_documents.begin(); iter != opened_documents.end();) {
            if (iter->first.first == thread_index) {
                fz_drop_document(mupdf_context, iter->second);
                iter = opened_documents.erase(iter);
            } else {
                ++iter;
            }
        }
    }
    fz_drop_context(mupdf_context);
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
        }
    }
    fz_catch(mupdf_context) {
        std::wcout << "Error: could not open document" << std::endl;
    }

    return ret_val;
}

void PdfRenderer::delete_old_pixmaps(int thread_index, fz_context* mupdf_context) {
    // The worker owns these pixmaps. Exclude the UI's document release path,
    // which uses the same context while holding the worker's rendering lock.
    std::lock_guard<std::mutex> context_lock(thread_rendering_mutex[thread_index]);
    std::lock_guard<std::mutex> drop_lock(pixmap_drop_mutex[thread_index]);
    for (size_t i = 0; i < pixmaps_to_drop[thread_index].size(); i++) {
        fz_try(mupdf_context) {
            fz_drop_pixmap(mupdf_context, pixmaps_to_drop[thread_index][i]);
        }
        fz_catch(mupdf_context) {
            std::wcout << "Error: could not drop pixmap" << std::endl;
        }
    }
    pixmaps_to_drop[thread_index].clear();
}
void PdfRenderer::clear_cache() {
    delete_old_pages(false, true);
}

void PdfRenderer::run(int thread_index) {
    fz_context* mupdf_context = init_context();
    thread_contexts[thread_index] = mupdf_context;

    while (!(*should_quit_pointer)) {
        pending_requests_mutex.lock();

        while (pending_render_requests.size() == 0) {
            pending_requests_mutex.unlock();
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
            pending_requests_mutex.lock();
        }
        if (*should_quit_pointer) break;
        //cout << "worker thread running ... pending requests: " << pending_render_requests.size() << endl;

        RenderRequest req = pending_render_requests[pending_render_requests.size() - 1];

        // if the request is already rendered, just return the previous result
        cached_response_mutex.lock();

        if (are_documents_invalidated) {
            std::lock_guard<std::mutex> lock(opened_documents_mutex);
            for (auto [_, document] : opened_documents) {
                fz_drop_document(mupdf_context, document);
            }
            opened_documents.clear();
            are_documents_invalidated = false;
        }

        bool is_already_rendered = false;
        for (const auto& cached_rep : cached_responses) {
            if ((cached_rep.request == req) && (cached_rep.invalid == false)) is_already_rendered = true;
        }

        if (!is_already_rendered) {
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
        pending_render_requests.pop_back();
        pending_requests_mutex.unlock();
        thread_rendering_mutex[thread_index].lock();
        thread_busy_status[thread_index] = true;

        if (!is_already_rendered) {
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
                        rendered_pixmap = fz_new_pixmap_from_page_number(mupdf_context, doc, req.page, transform_matrix, fz_device_rgb(mupdf_context), 0);
                    }
                    else {
                        page = fz_load_page(mupdf_context, doc, req.page);
                        rendered_pixmap = fz_new_pixmap_from_page_contents(mupdf_context, page, transform_matrix, fz_device_rgb(mupdf_context), 0);
                    }
                }
                else {
                    page = fz_load_page(mupdf_context, doc, req.page);
                    fz_rect rect = fz_bound_page(mupdf_context, page);

                    fz_irect bbox = get_index_irect(rect, req.slice_index, transform_matrix, req.num_h_slices, req.num_v_slices);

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
                std::cerr << "Error: could not render page" << std::endl;
            }

            bool published = false;
            {
                // Until publication, the worker owns the pixmap, even if the cache
                // evicted or invalidated the pending response while it was drawing.
                std::lock_guard<std::mutex> lock(cached_response_mutex);
                const int index = get_pending_response_index_with_thread_index(req, thread_index);
                published = !failed && rendered_pixmap && index >= 0 && !cached_responses[index].invalid;
                if (published) {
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
                qCDebug(splitRenderLog) << "render complete" << QString::fromStdWString(req.path)
                    << req.page << req.zoom_level << req.display_scale << req.slice_index;
                emit render_advance();
            } else if (rendered_pixmap) {
                fz_drop_pixmap(mupdf_context, rendered_pixmap);
            }
        }
        thread_rendering_mutex[thread_index].unlock();
        // A busy global queue must not hold up releases owned by this worker.
        delete_old_pixmaps(thread_index, mupdf_context);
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
    std::lock_guard<std::mutex> lock(search_request_mutex);
    return pending_search_request.has_value() || active_search_owner;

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
