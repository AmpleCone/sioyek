// SPDX-License-Identifier: GPL-3.0-only
// Splitter layout and pane navigation adapted from mxksm/sioyek-app.
#include "main_widget.h"

#include "document.h"
#include "document_view.h"
#include "pdf_view_opengl_widget.h"
#include "pdf_renderer.h"
#include "utils.h"
#include <QTimer>
#include <QApplication>

#include <QFileInfo>
#ifdef Q_OS_MACOS
#include <QGestureEvent>
#endif
#include <QLabel>
#include <QLayout>
#include <QScrollBar>
#include <QResizeEvent>
#include <QScopedValueRollback>
#include <QSplitter>
#include <QSplitterHandle>
#include <algorithm>
#include <array>
#include <set>

extern std::vector<MainWidget*> windows;

#ifndef SIOYEK_ANDROID
namespace {
class PdfSplitHandle final : public QSplitterHandle {
    MainWidget* owner_;
public:
    PdfSplitHandle(Qt::Orientation orientation, QSplitter* splitter, MainWidget* owner)
        : QSplitterHandle(orientation, splitter), owner_(owner) {}
protected:
    void mouseMoveEvent(QMouseEvent* event) override {
        owner_->resize_split_preserving_zoom([&] { QSplitterHandle::mouseMoveEvent(event); });
    }
    void mouseReleaseEvent(QMouseEvent* event) override {
        owner_->resize_split_preserving_zoom([&] { QSplitterHandle::mouseReleaseEvent(event); });
    }
};

class PdfSplitter final : public QSplitter {
    MainWidget* owner_;
public:
    PdfSplitter(Qt::Orientation orientation, MainWidget* owner)
        : QSplitter(orientation, owner), owner_(owner) {}
protected:
    QSplitterHandle* createHandle() override {
        return new PdfSplitHandle(orientation(), this, owner_);
    }
};
}
#endif

std::vector<MainWidget*> MainWidget::reader_panes() {
    // Keep embedded readers out of the top-level window list and session geometry.
    auto panes = windows;
    for (auto window : windows) {
        if (window->split_pane_) panes.push_back(window->split_pane_);
    }
    return panes;
}

MainWidget* MainWidget::active_pane() {
    auto owner = split_owner();
    return owner->focused_pane_ ? owner->focused_pane_.data() : owner;
}

bool MainWidget::eventFilter(QObject* object, QEvent* event) {
    if (object == opengl_widget && event->type() == QEvent::Resize) sync_reader_geometry();
#ifdef Q_OS_MACOS
    if (object == opengl_widget && event->type() == QEvent::Gesture) {
        auto* gestures = static_cast<QGestureEvent*>(event);
        if (auto* pinch = gestures->gesture(Qt::PinchGesture)) {
            sync_reader_geometry();
            gestures->accept(pinch);
            return this->event(gestures);
        }
    }
#endif
    if (object == scroll_bar && event->type() == QEvent::MouseButtonPress && split_owner()->split_pane_)
        activate_reader_pane(Qt::MouseFocusReason);
    return QWidget::eventFilter(object, event);
}

MainWidget* MainWidget::reader_for_key_event() {
    auto owner = split_owner();
    if (!owner->split_pane_) return this;
    auto focus = QApplication::focusWidget();
    if (focus && focus->window() == owner &&
        (focus == owner->split_pane_ || owner->split_pane_->isAncestorOf(focus))) {
        return owner->split_pane_;
    }
    // A field or selector belonging to the first pane can pass keys up to its reader.
    if (focus && focus != owner && focus->window() == owner && owner->isAncestorOf(focus))
        return owner;
    return owner->active_pane();
}

void MainWidget::activate_reader_pane(Qt::FocusReason reason) {
    auto owner = split_owner();
    auto previous = owner->active_pane();
    if (previous != this) {
        owner->focused_pane_ = this;
        input_handler->reset_key_sequence();
        previous->set_last_performed_command({});
        previous->set_fixed_velocity(0, 0);
        previous->smooth_scroll_speed = 0;
    }
    if (!hasFocus()) setFocus(reason);
    if (owner->split_pane_) owner->update_split_focus();
}

namespace {
struct PaneReadingState {
    DocumentViewState state;
    int width;
    bool auto_width;
};

PaneReadingState capture_reading_state(MainWidget* pane) {
    pane->sync_reader_geometry();
    auto view = pane->dv();
    return {view->get_state(), view->get_view_width(), view->get_is_auto_resize_mode()};
}

void apply_reading_state(MainWidget* pane, PaneReadingState reading, bool full_state) {
    pane->sync_reader_geometry();
    auto view = pane->dv();
    if (!pane->doc() || reading.state.document_path != pane->doc()->get_path()) return;
    auto state = reading.state.book_state;
    const int width = view->get_view_width();
    if (reading.width > 0 && width > 0 && width != reading.width && state.zoom_level > 0)
        state.zoom_level *= float(width) / reading.width;
    if (full_state) {
        view->set_book_state(state);
        view->set_auto_resize_mode(reading.auto_width);
    } else if (width != reading.width) {
        view->set_zoom_level(state.zoom_level, false, false);
        view->set_offsets(state.offset_x, state.offset_y);
    }
    pane->invalidate_render();
}
}

void MainWidget::update_split_focus() {
    auto owner = split_owner();
    auto active = owner->active_pane();
    if (owner->split_pane_ && active->doc()) {
        owner->setWindowTitle(QFileInfo(QString::fromStdWString(active->doc()->get_path())).fileName());
    }
    for (auto pane : {owner, owner->split_pane_.data()}) {
        if (!pane) continue;
        if (!owner->split_pane_) {
            if (pane->split_focus_indicator_) pane->split_focus_indicator_->hide();
            continue;
        }
        if (!pane->split_focus_indicator_) {
            pane->split_focus_indicator_ = new QLabel(pane);
            pane->split_focus_indicator_->setAttribute(Qt::WA_TransparentForMouseEvents);
        }
        auto badge = pane->split_focus_indicator_;
        badge->setText(owner->linked_navigation_ ? "LINKED" : "ACTIVE");
        float background[3];
        pane->opengl_widget->get_background_color(background);
        const auto color = QColor::fromRgbF(background[0], background[1], background[2]);
        const bool dark = color.lightnessF() < 0.5;
        badge->setStyleSheet(dark
            ? "QLabel { background: #e0e0e0; color: #242424; padding: 3px 7px; font-weight: bold; }"
            : "QLabel { background: #333333; color: #f5f5f5; padding: 3px 7px; font-weight: bold; }");
        badge->adjustSize();
        const auto canvas = pane->central_widget;
        const QPoint bottom = canvas->mapTo(pane, QPoint(0, canvas->height()));
        badge->move(bottom.x() + 8, bottom.y() - badge->height() - 8 -
            (pane->should_show_status_label() ? get_status_bar_height() : 0));
        badge->setVisible(owner->linked_navigation_ || active == pane);
        badge->raise();
    }
}

void MainWidget::focus_split_pane(int side) {
    auto owner = split_owner();
    if (!owner->split_pane_) return;
    auto target = side == 0 ? owner : side == 1 ? owner->split_pane_.data()
        : owner->active_pane() == owner ? owner->split_pane_.data() : owner;
    target->activate_reader_pane(Qt::ShortcutFocusReason);
}

void MainWidget::resize_split_preserving_zoom(const std::function<void()>& resize) {
    auto owner = split_owner();
    if (!owner->split_pane_) {
        resize();
        return;
    }
    const std::array<MainWidget*, 2> panes{owner, owner->split_pane_.data()};
    const std::array<PaneReadingState, 2> states{capture_reading_state(panes[0]), capture_reading_state(panes[1])};
    QScopedValueRollback<bool> resizing(owner->resizing_split_, true);
    resize();
    owner->activate_reader_layouts();
    for (size_t i = 0; i < panes.size(); ++i)
        apply_reading_state(panes[i], states[i], false);
    const auto sizes = owner->pdf_splitter_->sizes();
    if (sizes.size() == 2 && sizes[0] + sizes[1] > 0) {
        owner->split_fractions_[owner->pdf_splitter_->orientation() == Qt::Vertical] =
            double(sizes[0]) / (sizes[0] + sizes[1]);
    }
    owner->update_split_focus();
}

void MainWidget::adjust_split_divider(int steps, Qt::Orientation orientation) {
    auto owner = split_owner();
    auto splitter = owner->pdf_splitter_;
    if (!splitter || (steps && splitter->orientation() != orientation)) return;
    const auto sizes = splitter->sizes();
    if (sizes.size() != 2 || sizes[0] + sizes[1] <= 0) return;
    const int total = sizes[0] + sizes[1];
    const double fraction = steps ? double(sizes[0]) / total + 0.05 * std::clamp(steps, -20, 20) : 0.5;
    const int first = qRound(total * std::clamp(fraction, 0.0, 1.0));
    owner->resize_split_preserving_zoom([&] { splitter->setSizes({first, total - first}); });
}

void MainWidget::activate_reader_layouts() {
    // A splitter changes child rectangles synchronously, but Qt can defer their
    // nested layouts. Settle the layouts before converting a saved zoom.
    if (layout()) layout()->activate();
    for (auto pane : {this, split_pane_.data()}) {
        if (!pane) continue;
        if (pane != this && pane->layout()) {
            pane->layout()->invalidate();
            pane->layout()->setGeometry(pane->rect());
            QCoreApplication::sendPostedEvents(pane, QEvent::LayoutRequest);
        }
        if (pane->central_widget->layout()) {
            pane->central_widget->layout()->setGeometry(pane->central_widget->contentsRect());
        }
        pane->sync_reader_geometry();
    }
}

void MainWidget::restore_split_geometry() {
    const auto orientation = pdf_splitter_->orientation();
    const int extent = orientation == Qt::Horizontal ? pdf_splitter_->width() : pdf_splitter_->height();
    const int total = std::max(0, extent - pdf_splitter_->handleWidth());
    const int first = qRound(total * split_fractions_[orientation == Qt::Vertical]);
    pdf_splitter_->setSizes({first, total - first});
    activate_reader_layouts();
}

void MainWidget::toggle_split(Qt::Orientation orientation) {
#ifndef SIOYEK_ANDROID
    auto owner = split_owner();
    if (owner != this) {
        owner->toggle_split(orientation);
        return;
    }
    QScopedValueRollback<bool> resizing(resizing_split_, true);
    if (split_pane_ && pdf_splitter_->orientation() != orientation) {
        auto active = active_pane();
        resize_split_preserving_zoom([&] {
            pdf_splitter_->setOrientation(orientation);
            restore_split_geometry();
        });
        active->activate_reader_pane(Qt::ShortcutFocusReason);
    } else if (split_pane_) {
        auto second = split_pane_.data();
        auto survivor = active_pane();
        if (!survivor->doc() && doc()) survivor = this;
        auto companion = survivor == this ? second : this;
        split_companion_was_first_ = companion == this;
        const auto companion_state = capture_reading_state(companion);
        split_companion_ = companion->doc() ? std::optional(companion_state.state) : std::nullopt;
        split_companion_width_ = companion_state.width;
        split_companion_auto_width_ = companion_state.auto_width;
        const auto surviving_state = capture_reading_state(survivor);
        if (companion->doc() && companion->doc() != survivor->doc()) companion->dv()->persist(true);

        second->validation_interval_timer->stop();
        second->opengl_widget->cancel_search();
        if (second->helper_opengl_widget_) second->helper_opengl_widget_->hide();
        second->hide();
        auto splitter = pdf_splitter_;
        split_pane_.clear();
        focused_pane_.clear();
        linked_navigation_ = false;
        takeCentralWidget();
        pdf_splitter_ = nullptr;
        central_widget->setParent(this);
        central_widget->setMinimumSize(0, 0);
        setCentralWidget(central_widget);
        central_widget->show();
        central_widget->lower();
        splitter->hide();
        // The collapse command can still be running on the secondary pane.
        splitter->deleteLater();

        activate_reader_layouts();
        if (survivor == second && second->doc()) {
            open_document(surviving_state.state);
            history = std::move(second->history);
            current_history_index = second->current_history_index;
        }
        apply_reading_state(this, surviving_state, true);
        input_handler->reset_key_sequence();
        setFocus(Qt::ShortcutFocusReason);
    } else {
        if (!doc()) return;
        auto first = capture_reading_state(this);
        auto second = first;
        int focus = 1;
        const auto tabs = document_manager->get_tabs();
        if (split_companion_ &&
            std::find(tabs.begin(), tabs.end(), split_companion_->document_path) != tabs.end() &&
            QFileInfo(QString::fromStdWString(split_companion_->document_path)).isFile()) {
            second = {*split_companion_, split_companion_width_, split_companion_auto_width_};
            if (split_companion_was_first_) std::swap(first, second);
            else focus = 0;
        }
        split_companion_.reset();
        auto pane = new MainWidget(mupdf_context, db_manager, document_manager, config_manager,
            command_manager, input_handler, checksummer, should_quit, pdf_renderer, this);
        split_pane_ = pane;
        focused_pane_ = this;
        const auto palette = opengl_widget->get_current_color_mode();
        pane->opengl_widget->set_dark_mode(palette == PdfViewOpenGLWidget::ColorPalette::Dark);
        if (palette == PdfViewOpenGLWidget::ColorPalette::Custom) pane->opengl_widget->set_custom_color_mode(true);

        const QRect central_geometry = central_widget->geometry();
        takeCentralWidget();
        pdf_splitter_ = new PdfSplitter(orientation, this);
        pdf_splitter_->setChildrenCollapsible(false);
        pdf_splitter_->setHandleWidth(3);
        pdf_splitter_->setStyleSheet("QSplitter::handle { background: palette(mid); }");
        pdf_splitter_->addWidget(central_widget);
        pdf_splitter_->addWidget(pane);
        central_widget->setMinimumSize(120, 120);
        pane->setMinimumSize(120, 120);
        setCentralWidget(pdf_splitter_);
        pdf_splitter_->lower();
        pdf_splitter_->setGeometry(central_geometry);
        central_widget->show();
        pane->show();
        restore_split_geometry();

        if (doc()->get_path() != first.state.document_path) open_document(first.state);
        pane->open_document(second.state);
        apply_reading_state(this, first, true);
        apply_reading_state(pane, second, true);
        pane->invalidate_render();
        focus_split_pane(focus);
    }
    update_split_focus();
    invalidate_render();
#endif
}

void MainWidget::swap_split_panes() {
    auto owner = split_owner();
    auto other = owner->split_pane_.data();
    if (!other || !owner->doc() || !other->doc()) return;
    const bool focus_first = owner->active_pane() == owner;
    const auto first = capture_reading_state(owner);
    const auto second = capture_reading_state(other);
    owner->open_document(second.state);
    other->open_document(first.state);
    apply_reading_state(owner, second, true);
    apply_reading_state(other, first, true);
    owner->focus_split_pane(focus_first ? 1 : 0);
}

void MainWidget::toggle_linked_navigation() {
    auto owner = split_owner();
    if (!owner->split_pane_) owner->toggle_split();
    if (!owner->split_pane_) return;
    owner->linked_navigation_ = !owner->linked_navigation_;
    owner->update_split_focus();
}

void MainWidget::mirror_split_navigation(Command* command) {
    auto owner = split_owner();
    if (!owner->split_pane_ || !owner->linked_navigation_ || owner->replaying_linked_navigation_) return;
    static const std::set<std::string> commands{
        "move_up", "move_down", "move_left", "move_right", "next_page", "previous_page",
        "screen_up", "screen_down", "goto_beginning", "goto_end", "goto_top_of_page", "goto_bottom_of_page",
        "zoom_in", "zoom_out", "fit_to_page_width", "fit_to_page_height", "fit_to_page_smart",
        "fit_to_page_width_smart", "fit_to_page_height_smart", "fit_to_page_width_ratio",
        "rotate_clockwise", "rotate_counterclockwise"};
    if (!commands.count(command->get_name())) return;
    auto other = this == owner ? owner->split_pane_.data() : owner;
    if (!other->doc()) return;
    auto mirrored = command_manager->get_command_with_name(other, command->get_name());
    if (!mirrored) return;
    QScopedValueRollback<bool> replaying(owner->replaying_linked_navigation_, true);
    mirrored->set_num_repeats(command->get_num_repeats());
    mirrored->run();
}
