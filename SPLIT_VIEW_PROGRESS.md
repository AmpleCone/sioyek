# Sioyek 分栏开发进度

## Project Status

| 项目 | 当前基线 |
|---|---|
| 开发仓库与分支 | `F:\Dev\Project\sioyek_custom`，`custom/optimized`。分栏开发已合入此分支 |
| 分支基准 | `custom/optimized` 的 `dcfb82c`，保留原有内存优化 |
| 最近已构建和验证的源码 | SV-008 的 Windows 构建，基于 `89ea11a`。普通 DPI、HiDPI、切片和 SV-007 原生键盘矩阵已复跑 |
| 参考仓库 | `F:\Dev\Project\sioyek-reference`，`development`，`a4667a1`。开发仓库的 `reference` remote 指向 [mxksm/sioyek-app](https://github.com/mxksm/sioyek-app) |
| 共同祖先 | `78b94e2115f60eb124df266d13eb2838da42c5b5` |
| Windows 构建 | Visual Studio 2026 Build Tools 18.13.2、MSVC x64、Qt 6.8.2、qmake + `jom` 或 `nmake`。构建脚本复用 `sioyek-upstream` 的 MuPDF 和现有 zlib 静态库。参见 [构建环境说明](../sioyek-build/README.md) 与 [定制版构建说明](CUSTOM_BUILD.md) |
| 构建与部署 | 从 `cmd.exe` 运行 [build.cmd](../sioyek-build/out/split-view/build.cmd)。成功后将 `out\split-view\app\release\sioyek.exe` 复制到现有 `out\split-view\run`，更新其中的 `keys.config`、`prefs.config`（如本轮有变更），保留便携运行库及用户文件 |
| 已验证的运行程序 | `F:\Dev\Project\sioyek-build\out\split-view\run\sioyek.exe`。SHA-256 为 `DD2F83B3D84867017230B6E9B1A02FD21FE155281128542D7A264486C2347E6D` |

参考提交主线为 `7ad6392`（双栏）、`7c0efbb`（上下布局）、`cb4b4c1`（调整栏宽时保留相对倍率）、`badbd20`（联动）、`8718329`（物理像素和缓存倍率）及 `7efe654`（翻页边界）。会话和工作区布局可参考 `6f63bb5`。这些是对照点，当前分支采用选择性移植。

**当前迭代，2027-01-01。** 基于 `custom/optimized` 的 `89ea11a` 完成 SV-008 的针对性修复和 Windows 验证。最终便携 EXE 已部署。64 次原生右键及既有分栏回归通过。macOS 闪烁的根因和修复效果仍待实机核实。

## Implementation Overview

| 范围 | 实现 |
|---|---|
| 布局与生命周期 | [main_widget_split.cpp](pdf_viewer/main_widget_split.cpp) 的 `PdfSplitter`、`PdfSplitHandle` 和 `MainWidget::toggle_split()` 将主阅读区与嵌入的第二个 `MainWidget` 放入同一 `QSplitter`。`activate_reader_layouts()` 先落实嵌套布局，再按实际栏宽恢复倍率。折叠时保留活动文档，按需延迟销毁副栏 |
| 活动栏与命令 | `activate_reader_pane()`、`reader_for_key_event()` 处理 Qt 焦点和键盘目标。[main_widget.cpp](pdf_viewer/main_widget.cpp) 的 `event()` 在阅读栏截获 Portal 的 Tab / Shift+Tab。[input.cpp](pdf_viewer/input.cpp) 的 `MacroCommand` 在显式切换活动栏后重建尚未执行的子命令。[main.cpp](pdf_viewer/main.cpp) 按活动栏、文件或明确指定的栏位 ID 分派 IPC |
| 视图状态 | 每栏有独立的 `DocumentView`、`PdfViewOpenGLWidget`、当前文档、位置、倍率、搜索结果、选择和导航历史。相同路径可共享 `Document`，因此书签和标注按文档共享。构建 Portal 的待处理状态在各阅读栏同步，联动导航只影响白名单命令 |
| 几何与绘制 | `MainWidget::sync_reader_geometry()` 从画布同步逻辑视口。[document_view.cpp](pdf_viewer/document_view.cpp) 的 `document_to_window_rect_pixel_perfect()` 对齐物理像素。[pdf_view_opengl_widget.cpp](pdf_viewer/pdf_view_opengl_widget.cpp) 的 `initializeGL()`、`resizeGL()` 和 `render_page()` 管理 FBO 尺寸与每栏独有的 VAO、动态顶点、UV 和线条缓冲区。着色器和页面纹理共享 |
| 渲染调度与回收 | [pdf_renderer.cpp](pdf_viewer/pdf_renderer.cpp) 的 `find_rendered_page()`、`add_request()` 复用全局渲染器和页面缓存。缓存键包括文档、页号、倍率、DPR、注释和切片参数。可见请求保留不同倍率，预取优先级较低。副栏关闭时 `cancel_search()` 等待后台解除引用。共享纹理继续按现有数量和访问时间策略回收 |
| fork 差异 | 保留本地原生标签选择器和主题状态栏，分隔比例、另一栏及焦点在窗口内记忆。fork 的浮动标签栏、命名工作区和跨重启分栏布局尚未移植。沿用本地缓存回收与 MuPDF store 配置 |

## Feature Checklist

### 已实现并验证

- [x] 单栏 PDF 阅读，左右及上下分栏，鼠标或快捷键切换活动栏。
- [x] 相同或不同 PDF 独立导航，标签切换、栏位 ID 路由、组合命令、搜索和历史前后跳转。
- [x] 原生键盘交互搜索、命中跳转和 Esc 保留发起栏的焦点及活动状态，覆盖左右栏、文档组合和联动开关。
- [x] 独立缩放、适应栏高、光标锚点缩放、拖动与居中分隔条。
- [x] DPR 1 和 DPR 1.5 的 framebuffer 尺寸、内容位置和像素尺寸。
- [x] 启用切片渲染后，DPR 1.5 下右栏的矩形位置、尺寸及内部链接。
- [x] 交换、联动、反复收展、搜索时收起、副栏关闭窗口并正常退出。
- [x] PDF 内部链接、真实 Tab Portal、helper window 开关、整窗调整大小及最大化恢复。

### 已实现，验证范围待扩展

- [ ] 切片渲染跨栏及缩放后的拼接质量，长时间阅读的 RSS 和 GPU 内存稳定性。
- [ ] 两栏书签创建、跳转与共享，同文档标注同步、编辑 Portal、跨文档 Portal。
- [ ] 跨不同 DPI 的物理显示器、触控板捏合、长时间异步扩展命令与副栏关闭并发。
- [ ] macOS 实机验证左右及上下分栏、活动栏与搜索框焦点、Retina framebuffer、触控板滚动和捏合、全屏及副栏销毁。

### 未实现或与参考 fork 不同

- [ ] 跨重启恢复双栏布局和工作区。当前只在同一窗口内恢复收起的布局。
- [ ] 参考 fork 的浮动共享标签栏、最近标签切换以及每栏备用标签历史。当前使用原生标签选择器。

## Bug Tracker

| ID / 状态 / 优先级 | 复现及预期 | 已确认根因与修复 | 回归及提交 |
|---|---|---|---|
| **SV-001** 已修复 · P0 | 左右分栏，右栏打开已知尺寸矩形的 PDF，调整倍率后截 framebuffer。预期矩形位置及尺寸与右栏视图状态一致。修复前实测曾为 `0 × 135`，预期约 `567 × 142`，也曾截到白帧 | 两个 OpenGL 上下文共用可变顶点、UV 和线条缓冲区。[pdf_view_opengl_widget.cpp](pdf_viewer/pdf_view_opengl_widget.cpp) 改为每个 widget 创建、使用及释放自己的动态缓冲区 | 矩形位置及尺寸在 DPR 1、1.5 均通过原有 3 物理像素尺寸容差。 `576c54b` |
| **SV-002** 已修复 · P1 | 单栏适应宽度后分栏。预期倍率随实际栏宽等比变化。右栏曾用布局完成前的 120 像素计算，最终画布为 527 像素 | [main_widget_split.cpp](pdf_viewer/main_widget_split.cpp) 先落实 Qt 子布局再换算倍率，[main_widget.cpp](pdf_viewer/main_widget.cpp) 以实际 GL 画布统一逻辑视口 | 1057 像素的单栏分成两个 527 像素栏，确认倍率随宽度转换。同时通过整窗调整和最大化恢复。 `576c54b` |
| **SV-003** 已修复 · P1 | 执行 `focus_left_pane;goto_beginning;focus_right_pane;next_page`。预期最后翻右栏。原组合命令可继续操作旧栏。焦点在阅读区时 Tab 还可能被 Qt 用来遍历焦点 | [input.cpp](pdf_viewer/input.cpp) 重建切栏后尚未执行的子命令。[main_widget.cpp](pdf_viewer/main_widget.cpp) 保留阅读区 Tab 的 Portal 语义，按当前栏打开标签 | 组合命令、定向栏位 ID、同文档标签切换及真实 Tab Portal 通过。 `576c54b` |
| **SV-004** 已修复 · P1 | 从页首翻下一页，或打开目标为第 2 页页首的 PDF 链接。预期栏位显示到达目标页。此前精确页边界可能仍归上一页 | [document_view.cpp](pdf_viewer/document_view.cpp) 按目标页真实起点移动，[document.cpp](pdf_viewer/document.cpp) 用 `upper_bound` 让页首归本页 | 独立翻页、历史前后跳转、内部 PDF 链接及 Tab Portal 通过。 `576c54b` |
| **SV-005** 已修复 · P1 | 在副栏发起搜索并立即折叠或关闭。预期不再访问被销毁的搜索结果状态。修复前确认了悬空引用路径，无独立崩溃日志 | 搜索任务持有 widget 字段指针。[pdf_renderer.cpp](pdf_viewer/pdf_renderer.cpp) 在销毁前撤销排队请求并等待活动请求解除引用，[main_widget.cpp](pdf_viewer/main_widget.cpp) 给 Qt 应用信号连接指定 widget 生命周期 | 搜索时折叠、六轮收展及正常退出通过。长期内存泄漏仍待测。 `ac8f432`、`7b84484` |
| **SV-006** 已修复 · P1 | 同页以不同倍率显示，或在分数 DPR 下绘制奇数尺寸纹理。预期两栏请求共存，纹理按物理像素绘制。原排队逻辑会互相取消不同倍率，绘制还会截断逻辑小数 | [pdf_renderer.cpp](pdf_viewer/pdf_renderer.cpp) 保留不同倍率的可见请求并按比例选临时纹理。[document_view.cpp](pdf_viewer/document_view.cpp) 使用物理像素对齐 | 不同倍率导航和物理像素夹具通过。DPR 1.5 下启用切片后，右栏矩形尺寸与位置也通过。 `ac8f432`、`576c54b` |
| **SV-007** 已修复 · P1 | 在活动栏打开搜索框，输入 `the` 并按 Enter。旧版在提交时切换逻辑活动栏，预期保留发起栏 | 隐藏有焦点的文本框触发 Qt 自动焦点遍历。提交及取消时先还焦点再隐藏 | 旧版左右栏均复现。修复版八组原生键盘回归通过。`1f2d41b` |
| **SV-008** 已缓解，待 macOS 验证 · P1 | macOS 实机分栏后右键执行 Smart Jump，另一栏偶发闪烁。预期另一栏内容稳定 | 已确认并收敛共享渲染通知引起的额外重绘，修正坐标与占位渲染。闪烁帧类型及根因待确认 | Windows 64 次原生右键及既有分栏回归通过。修复见本记录所属提交 |

新问题取下一个未使用编号。没有实际复现时标为「待调查」，保留复现条件、证据来源、预期/实际、代码位置及待查项。修复提交和通过日志就绪后再标为「已修复」，不删除旧条目。

### SV-007 搜索过程切换活动栏

- **旧版复现。** 同一 `paper.pdf` 下，左右栏均可复现。用 `/` 打开搜索框，输入 `the`，按 Enter。打开和输入时 Qt 无障碍焦点为发起栏的 `MyLineEdit`，逻辑活动栏保持。Enter 后焦点回到发起栏 `MainWidget`，逻辑活动栏却翻转。右栏旧版实测有 9 个右栏命中，按 `n` 只移动右栏，此时逻辑活动栏仍为左栏。取消已打开的搜索框也可触发切换。原生输入探针以非零 HWND 为启动条件，并为测试窗口请求英语键盘布局，避免 IME 的 Enter 先提交组合文本。[旧版分阶段日志](../sioyek-build/out/split-view/sv007-before.log) · [旧版回归失败](../sioyek-build/out/split-view/sv007-regression-before.log)
- **根因与修复。** Enter 由 `MyLineEdit` 传给 `MainWidget::key_event()`。原先先隐藏有焦点的文本框，Qt 可按焦点链选中另一栏。`focusInEvent()` 处理遍历焦点并经 `activate_reader_pane()` 改写 `focused_pane_`，原栏随后 `setFocus()` 恢复 Qt 焦点时不会把逻辑活动栏改回。逐阶段实测与只改变操作顺序的对照验证定位到了隐藏动作，日志未直接采集瞬间的 `QFocusEvent::reason()`。Enter 提交和 Esc 使用的文本框取消路径均改为先恢复阅读器焦点，再隐藏文本框。[提交路径](pdf_viewer/main_widget.cpp#L2319) · [焦点激活](pdf_viewer/main_widget.cpp#L5120) · [逻辑活动栏](pdf_viewer/main_widget_split.cpp#L91) · [取消路径](pdf_viewer/main_widget.cpp#L10650)
- **命令及搜索所有权。** `reader_for_key_event()` 按 Qt 焦点选阅读栏，`advance_command()` 在该栏保存待命令，`handle_pending_text_command()` 提交到原实例。异步搜索写回发起栏的 GL widget，`search_advance` 只通知更新 UI。跳转 `n` / `N` 操作接收按键栏的 `DocumentView`，搜索和跳转均不在联动白名单。焦点还原顺序也影响普通文本命令、正则和章节搜索及密码输入。启用联动时两栏均显示 `LINKED`，回归直接读取两栏 `active_pane`。[命令路由](pdf_viewer/main_widget_split.cpp#L77) · [待命令](pdf_viewer/main_widget.cpp#L5792) · [搜索](pdf_viewer/main_widget.cpp#L5896) · [联动白名单](pdf_viewer/main_widget_split.cpp#L369)

### SV-008 macOS 分栏右键闪烁

- **触发路径。** `mousePressEvent()` 激活接收栏。默认右键在按下时打开本栏的 overview，内链、文本引用和 Portal 使用同一入口。配置 `right_click_command smart_jump_under_cursor` 时，按下和释放都进入宏分支，使用文本引用解析、`long_jump_to_destination()`、本栏历史及位置更新。待创建 Portal 改写共享文档中的 Portal 数据。helper window 按本栏最近的 Portal 更新。联动白名单不含 Smart Jump，正常跳转不会同步另一栏的位置。参考 fork 也使用共享完成通知和窗口级光标取点。[右键处理](pdf_viewer/main_widget.cpp#L2472) · [跳转入口](pdf_viewer/main_widget.cpp#L3807) · [分栏联动](pdf_viewer/main_widget_split.cpp#L382)
- **已确认并收敛的刷新。** CPU 渲染线程发布 MuPDF pixmap 后会发出共享 `render_advance`，旧版为每个阅读器调用 `invalidate_render()`。两栏在 GUI 线程各自通过 `paintGL()` 绘制，懒上传纹理，Qt 合成到同一顶层窗口。现在只让上一帧仍欠缺精确页纹理的阅读器或可见 helper 响应该通知，临时倍率纹理仍可替换为最终纹理。Qt 仍可因焦点、布局或顶层合成安排绘制。另修正了 Smart Jump 命令的窗口到画布坐标转换、沿用旧 overview 候选索引的风险，并为缺贴图占位显式设置共享着色器的 alpha。[请求与缓存](pdf_viewer/pdf_renderer.cpp) · [画布绘制](pdf_viewer/pdf_view_opengl_widget.cpp#L744) · [Qt 6.8 的合成和保留规则](https://doc.qt.io/qt-6.8/qopenglwidget.html)
- **根因边界。** SV-001 的独立 VAO 和动态缓冲照常使用。右键路径没有直接清理另一栏的缓存，也没有调用同步 `repaint()`、`makeCurrent()` 或重建 FBO。仍需用实机确认闪烁对应丢失纹理、共享对象可见性还是 Cocoa 合成。缓存回收调用点可能处于无当前 GL context 的定时器回调，日志可核对实际发生时机。队列上限也允许淘汰等待中的任务。两者与本次偶发闪烁的联系尚无证据，本轮保留缓存行为。
- **Windows 画布追踪。** 两组最终日志共记录 64 次原生右键和 1436 次绘制，所有绘制的 FBO 都匹配画布预期。每次按下后 250 毫秒窗口内，对侧共绘制 32 次，没有采到对侧纹理缺失或由渲染完成通知引起的对侧刷新。回归断言对侧文档、位置和倍率保持稳定。此处采集的是画布调用和渲染资源，未逐帧采集桌面合成图像，无法据此确认 macOS 闪烁消失。[直接跳转轨迹](../sioyek-build/out/split-view/sv008-mouse-dpr1-render.log) · [预览轨迹](../sioyek-build/out/split-view/sv008-overview-hidpi-render.log)
- **macOS 验证。** 退出已运行的实例，从终端启动本次构建，保留屏幕录制和同一轮日志。先以同一 PDF 和联动关闭在两栏交替右键 20 次，再换不同 PDF、不同倍率和上下分栏复测。记录右键映射、屏幕 DPR、MSAA 和切片设置，标记录屏中首个异常帧。用日志中的 widget 地址对照 `right click`、`paint`、FBO、纹理命中和完成通知。录屏有闪烁但相关画布未重新绘制时，继续检查顶层合成。

```sh
QT_LOGGING_RULES='sioyek.split.render.debug=true' QT_MESSAGE_PATTERN='[%{time process} %{category}] %{message}' \
  QT_FORCE_STDERR_LOGGING=1 /Applications/sioyek.app/Contents/MacOS/sioyek 2>&1 | tee sv008-macos.log
```

日志默认关闭。启用时包含文档路径，分享前可用测试 PDF 或编辑路径。

## Regression Tests

在仓库根目录用 PowerShell 7 运行 [test-split-view-windows.ps1](scripts/test-split-view-windows.ps1)。脚本从便携运行目录复制独立测试实例，默认使用 `.perf/delivery-fixtures/paper.pdf` 与 `images.pdf`，并生成带内部链接的像素夹具。可通过 `-RuntimeDir` 与 `-FixtureDir` 指定其他路径。测试副本和截图位于构建目录的 `tmp\split-view-smoke-*`。

```powershell
pwsh -File .\scripts\test-split-view-windows.ps1 -Scale 0.5 -Samples 0
pwsh -File .\scripts\test-split-view-windows.ps1 -Scale 0.75 -Samples 4 -NativeInput
pwsh -File .\scripts\test-split-view-windows.ps1 -Scale 0.75 -Samples 4 -Sliced -PixelOnly
pwsh -File .\scripts\test-split-view-windows.ps1 -Scale 0.5 -NativeSearchOnly
pwsh -File .\scripts\test-split-view-windows.ps1 -Scale 0.5 -NativeSmartJump
pwsh -File .\scripts\test-split-view-windows.ps1 -Scale 0.75 -Samples 4 -Sliced -NativeSmartJump -SmartJumpOverview
```

上面的命令适用于记录中的原生 DPR 2 桌面。 `-Scale` 是 Qt 倍率，验证结果以应用报告的实际 DPR 为准。带 `-NativeInput` 的测试需要可交互桌面，会对验证过的目标窗口发送 Windows 键鼠事件。 `-PixelOnly` 可快速复测右栏像素及内部链接， `-Sliced` 可开启切片路径。

`-NativeSearchOnly` 需要可交互 Windows 桌面及系统 Windows PowerShell 的 UI Automation。它只对隔离窗口发送键盘输入并使用测试专用偏好关闭快速索引搜索，覆盖渲染器线程搜词。各阶段日志记录 Qt 无障碍焦点、输入值、两栏的逻辑 `active_pane`、结果归属及滚动位置。

| 类型 | 已记录结果 |
|---|---|
| 自动化，普通 DPI | [verification.log](../sioyek-build/out/split-view/verification.log)，实际 DPR 1，38 项通过。含单栏、双栏、焦点和命令分发、缩放、历史、搜索、尺寸、链接、反复开合与退出。矩形 266 × 66，预期 267 × 67 |
| 自动化，HiDPI 与真实输入 | [verification-hidpi.log](../sioyek-build/out/split-view/verification-hidpi.log)，实际 DPR 1.5，MSAA 请求值 4，54 项通过。含原生快捷键、点击和滚轮、光标锚点缩放、分隔条拖动、最大化恢复、helper window 与 Tab Portal。矩形 417 × 104，与预期一致 |
| 自动化，HiDPI 切片 | [verification-sliced.log](../sioyek-build/out/split-view/verification-sliced.log)，实际 DPR 1.5，MSAA 请求值 4，15 项通过。右栏矩形实测 425 × 106 物理像素，与预期一致，原有位置断言、内部链接及正常退出均通过 |
| 自动化，SV-007 | `1f2d41b` 在 Windows 通过八组原生键盘回归。`/` 和 `Ctrl+F` 打开框，逐键输入，Enter 提交，返回命中，`n` / `N` 跳转，Esc 清除结果及取消输入均记录焦点与活动栏。旧版在 Enter 活动栏断言失败。修复版正常退出。[旧版日志](../sioyek-build/out/split-view/sv007-regression-before.log) · [修复版日志](../sioyek-build/out/split-view/sv007-after.log) · [构建日志](../sioyek-build/out/split-view/sv007-build.log) |
| 自动化，SV-008 原生鼠标 | 两组各 32 次通过。DPR 1、MSAA 0、整页下测直接跳转。DPR 1.5、MSAA 请求值 4、切片下测默认右键预览。覆盖两侧、两种分栏方向、同文档与不同文档、联动开关及不同倍率。[直接跳转](../sioyek-build/out/split-view/sv008-mouse-dpr1.log) · [预览](../sioyek-build/out/split-view/sv008-overview-hidpi.log) |
| SV-008 构建的既有用例复跑 | 普通 DPI 38 项、HiDPI 原生输入 54 项、切片像素 15 项、SV-007 原生搜索八组通过。原有像素断言保持不变。[普通 DPI](../sioyek-build/out/split-view/sv008-ordinary.log) · [HiDPI](../sioyek-build/out/split-view/sv008-native-hidpi.log) · [切片](../sioyek-build/out/split-view/sv008-sliced.log) · [键盘搜索](../sioyek-build/out/split-view/sv008-search.log) |
| 人工验证 | 没有单独记录人工通过项。脚本注入的真实 Windows 输入计为自动化结果 |
| 尚未验证 | 书签全流程、编辑或跨文档 Portal、混合 DPI 多显示器、实际 MSAA 采样数、长时间内存行为，以及跨切片边界的连续性 |
| 历史失败 | 早期构建的右栏像素断言和精确页首链接断言失败，分别对应 SV-001、SV-004。已在 `576c54b` 复测通过 |
| 历史搜索覆盖缺口 | 常规脚本通过 IPC 执行 `search(the)`，覆盖搜索结果归属。`-NativeSearchOnly` 补上搜索输入框、真实键盘提交和提交前后活动栏断言 |

[build.log](../sioyek-build/out/split-view/build.log) 仅用于确认构建结果。渲染、输入和正常退出的结论取自对应回归日志。

## Development Log

| 日期 | 修改、决策与结果 |
|---|---|
| 2026-12-30 | 优化基线 `dcfb82c`，保留 MuPDF store 上限、MSAA 配置、切片预取和延迟释放修复 |
| 2026-12-31 | `ac8f432`、`cd04662`、`7b84484`，接入 Qt 双栏并复用本地渲染器。增加按栏取消搜索和 Qt 连接销毁处理 |
| 2027-01-01 | `576c54b`，统一视口及 DPI 换算、隔离动态 OpenGL 缓冲区、修正命令路由与页边界。最终 Windows 构建通过 DPR 1 的 38 项和 DPR 1.5 的 54 项回归 |
| 2027-01-01 | `485fc87` 建立本记录，补录 SV-001–SV-006、参考提交和可复跑的回归基线。随后使用同一构建通过 HiDPI 切片像素回归 |
| 2027-01-01 | 在 `2f87d38` 基线上登记 SV-007，梳理交互搜索、焦点及渲染回调，确认既有搜索测试覆盖缺口。现有 EXE 的定向调查受 IPC 超时阻塞，未改动功能源码 |
| 2027-01-01 | `1f2d41b` 修复 SV-007。旧 EXE 通过窗口就绪检查和测试窗口英语键盘布局复现，修复后八组通过。首轮测试脚本在布置不同 PDF 时被现有文件路由选中已打开的栏，改为交换两栏再重跑通过。全套 DPI 和渲染回归沿用 `576c54b` 的记录 |
| 2027-01-01 | macOS 静态适配。Qt Cocoa 将 3.3 请求归入 3.2 profile，现显式请求支持现有 GLSL 330 的 4.1 Core。按 Qt 的手势投递规则让每栏画布接收原生捏合，复用该栏的缩放逻辑。Cocoa 精准滚动按 Qt 事件来源识别，保留原滚动量和倍率计算。静态复核了焦点、窗口布局、DPR、共享纹理和副栏独立缓冲区。未编译或运行。 [Cocoa OpenGL 选型](https://raw.githubusercontent.com/qt/qtbase/dev/src/plugins/platforms/cocoa/qcocoaglcontext.mm) · [Qt 手势投递](https://codebrowser.dev/qt6/qtbase/src/widgets/kernel/qwidgetwindow.cpp.html) · [Cocoa 滚动事件](https://github.com/qt/qtbase/blob/dev/src/plugins/platforms/cocoa/qnsview_mouse.mm) |
| 2027-01-01 | SV-008 收敛跨栏刷新并加入可选追踪。Windows 使用现有 zlib 静态库绕开当前检出的 zlib 源码缺失，保持仓库构建配置不变。修正测试夹具取点、预览清理和窗口遮挡后，64 次原生右键及既有回归通过。macOS 仍待实机录屏和日志验证。[构建日志](../sioyek-build/out/split-view/sv008-build.log) |

## Next Steps

1. **P1** 在 macOS 按 SV-008 的验证步骤录屏并采集画布日志。根据异常帧对应的绘制和纹理记录决定后续修复点。
2. **P1** 补齐书签、同文档标注和跨文档 Portal 的回归。
3. **P1** 增加跨切片边界的像素夹具，检查缩放和分隔条拖动后的拼接连续性，保留现有像素容差。
4. **P2** 扩展搜索覆盖到增量搜索、IME 输入、打开搜索框期间显式切栏及切栏后异步结果到达。
5. **P2** 用大型扫描 PDF 做重复开合和长时运行，记录 RSS、GPU 内存、退出结果及缩放变化。区分共享缓存保留与无法释放的资源。
6. **P2** 验证物理显示器切换、触控输入和副栏关闭时的异步扩展行为。按用户需求决定是否增加跨重启布局及标签状态。

### 每轮维护流程

1. 先读本文件，再核对 `git status -sb`、`git log` 和最近验证的可执行文件。
2. 开始修改前更新「当前迭代」。记下目标、相关 ID、代码基准和验证范围。
3. 在定位根因、遇到阻塞和完成验证时分别更新记录。中断时写清未提交文件、最新构建是否可用、已通过或失败的用例，以及恢复时第一条操作。
4. 补充可复跑的回归，记录实际 DPI 和是否使用真实输入。提交经验证的修改及文档更新，保留原有历史。除非用户明确要求，本地提交保持未推送。
