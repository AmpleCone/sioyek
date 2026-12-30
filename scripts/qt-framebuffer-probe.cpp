#include <QApplication>
#include <QJsonDocument>
#include <QJsonObject>
#include <QOpenGLExtraFunctions>
#include <QOpenGLWidget>
#include <QSurfaceFormat>
#include <QTimer>
#include <cstdio>

class FramebufferProbe : public QOpenGLWidget {
    void paintGL() override {
        auto* gl = context()->extraFunctions();
        gl->glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
        if (reported_) {
            return;
        }
        reported_ = true;

        GLint viewport[4] = {};
        GLint samples = 0;
        GLint maxTextureSize = 0;
        GLint depthBits = 0;
        GLint stencilBits = 0;
        GLint depthObject = 0;
        GLint stencilObject = 0;
        gl->glGetIntegerv(GL_VIEWPORT, viewport);
        gl->glGetIntegerv(GL_SAMPLES, &samples);
        gl->glGetIntegerv(GL_MAX_TEXTURE_SIZE, &maxTextureSize);
        gl->glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT,
            GL_FRAMEBUFFER_ATTACHMENT_DEPTH_SIZE, &depthBits);
        gl->glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_STENCIL_ATTACHMENT,
            GL_FRAMEBUFFER_ATTACHMENT_STENCIL_SIZE, &stencilBits);
        gl->glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT,
            GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &depthObject);
        gl->glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_STENCIL_ATTACHMENT,
            GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &stencilObject);

        const QJsonObject data {
            {"qt", qVersion()},
            {"renderer", reinterpret_cast<const char*>(gl->glGetString(GL_RENDERER))},
            {"glVersion", reinterpret_cast<const char*>(gl->glGetString(GL_VERSION))},
            {"dpr", devicePixelRatioF()},
            {"logicalWidth", width()},
            {"logicalHeight", height()},
            {"framebufferWidth", viewport[2]},
            {"framebufferHeight", viewport[3]},
            {"samples", samples},
            {"maxTextureSize", maxTextureSize},
            {"depthBits", depthBits},
            {"stencilBits", stencilBits},
            {"depthStencilSameObject", depthObject != 0 && depthObject == stencilObject},
        };
        const auto line = QJsonDocument(data).toJson(QJsonDocument::Compact);
        std::puts(line.constData());
        std::fflush(stdout);
    }

    bool reported_ = false;
};

int main(int argc, char** argv) {
    if (argc != 2 || (qstrcmp(argv[1], "0") != 0 && qstrcmp(argv[1], "4") != 0)) {
        std::fputs("Usage: qt-framebuffer-probe 0|4\n", stderr);
        return 2;
    }
    QSurfaceFormat format;
    format.setRenderableType(QSurfaceFormat::OpenGL);
    format.setVersion(3, 3);
    format.setProfile(QSurfaceFormat::CoreProfile);
    const int requestedSamples = argv[1][0] == '4' ? 4 : 0;
    format.setSamples(requestedSamples);
    QSurfaceFormat::setDefaultFormat(format);
    QCoreApplication::setAttribute(Qt::AA_ShareOpenGLContexts);

    QApplication app(argc, argv);
    FramebufferProbe probe;
    probe.setFormat(format);
    probe.resize(900, 700);
    probe.show();
    QTimer::singleShot(4000, &app, &QCoreApplication::quit);
    return app.exec();
}
