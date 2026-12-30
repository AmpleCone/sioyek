#pragma once

#include <QFile>
#include <QJsonObject>
#include <mutex>
#include <string>

struct fz_context;
struct RenderRequest;

// Enabled only when SIOYEK_RENDER_TRACE names a writable output file.
class RenderPerformance {
public:
    static RenderPerformance* get();
    static qint64 now_us();
    static QString token(const void* pointer);
    static QString document_id(const std::wstring& path);
    static QJsonObject request_fields(const RenderRequest& request);

    void record(const char* event, QJsonObject fields = {});
    void snapshot_store(fz_context* context);

private:
    RenderPerformance();

    QFile file;
    std::mutex mutex;
    bool enabled = false;
};
