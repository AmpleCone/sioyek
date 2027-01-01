# Virtual Tabs：Sioyek 文档分组插件

独立维护虚拟 Tab、单层分组和访问历史，复用 Sioyek 的原生 selector 与 `goto_tab`。不修改 C++、PDF 渲染、缓存、注释和阅读位置数据库。

## 环境与文件

- 需要支持 `new_async_js_command`、`show_custom_options`、`show_text_prompt` 和 JS API 的 **Sioyek development**。本实现按仓库提交 `236ce771` 的接口编写，不保证旧版 2.0 发布包可用。
- Python **3.9 或更新版本**，只使用标准库；无需 pip、PyMuPDF、Qt Python 包或 Node.js。
- 面向 Windows、Linux 和 macOS。运行时代码使用 Python 文件操作、SQLite 和回环 HTTP，不调用 PowerShell、注册表、命名管道或平台专用文件锁。macOS/Linux 尚需在真实 Sioyek 中验证。

| 文件 | 用途 |
| --- | --- |
| `virtual_tabs.js` | 原生 selector、分组导航、快捷切换和取消处理 |
| `virtual_tabs.py` | 本地存储服务、SQLite 事务、配置生成及停止服务 |
| `test_virtual_tabs.py` | 存储、HTTP、并发与配置启动测试 |
| `test_virtual_tabs.js` | 模拟 Sioyek UI，连接真实 Python/SQLite 服务的交互测试 |

## 安装

在仓库根目录执行（某些系统命令为 `python`）：

```sh
python3 plugin/virtual_tabs.py configure
```

这只在 `plugin/generated/` 生成配置和带有数据目录的 JS 副本，**不会修改你的 Sioyek 用户配置**。生成内容含本机绝对路径；移动插件后需要重新生成。

1. 将 `plugin/generated/prefs_user.config` 的内容追加到实际使用的 `prefs_user.config`。
2. 将 `plugin/generated/keys_user.config` 中需要的键位追加到 `keys_user.config`，先检查是否与自己的绑定冲突。
3. 重新启动 Sioyek，先打开一个 PDF，再执行 `_tabs` 或按 `gT`。

可以使用 Sioyek 的命令搜索直接执行下表的命令，无需使用示例键位。自定义命令名以下划线开头。

如果运行 Sioyek 的环境找不到 Python，生成器默认使用运行它的 Python 绝对路径；也可以指定：

```sh
python3 plugin/virtual_tabs.py configure --python /absolute/path/to/python3
```

可指定存储位置或配置输出位置：

```sh
python3 plugin/virtual_tabs.py configure --data-dir /path/to/virtual-tabs-data --output /path/to/generated-config
```

路径可以包含空格和中文。生成的 `_vt_start` 使用编码过的 Python 启动片段，适配 Sioyek 外部命令的空格解析方式；不经过操作系统 shell。不要手动解码后替换成未经转义的长命令。Python 路径和脚本路径属于配置，PDF 路径不会进入启动代码。

更新插件源码后，再次执行同样的 `configure`，刷新生成的 JS；如果生成位置没变，已有用户配置无需重复追加。Sioyek 会在载入配置时读取 JS，更新后应重启。

## 使用

| 命令 | 示例键位 | 行为 |
| --- | --- | --- |
| `_tabs` | `gT` | 分组 → 文档；包含 All documents、Ungrouped 和返回分组项 |
| `_tab_add` | `gA` | 添加或重新加入当前文档 |
| `_tab_manage` | `gM` | 选择任意活动文档，再选择打开、移动分组或移除 |
| `_tab_remove` | `gX` | 移除当前虚拟 Tab；有其他项时先切换，再移除 |
| `_tab_next` | `]t` | 按全局添加顺序循环切换到下一个文档 |
| `_tab_prev` | `[t` | 切换到上一个文档 |
| `_tab_group_create` | `gC` | 输入名称创建分组，空输入／Escape 取消 |
| `_tab_group_move` | `gV` | 将当前文档移到分组或 Ungrouped |
| `_tab_group_delete` | `gD` | 选择并删除分组，成员转为 Ungrouped |
| `_tab_history` | `gH` | 最近 200 个文档的历史，可重新打开被移除的文档 |

推荐流程：打开文档 → `_tab_add` → `_tab_group_create` → `_tab_group_move` → `_tabs`。

每次调用插件命令时，会登记此前没有记录过的当前文档。已主动移除的文档不会因当前 PDF 仍显示而自动重新加入；使用 `_tab_add` 或从历史中打开才能恢复。

selector 使用原生搜索和 Enter 选择。Escape 取消当前插件操作；文档列表中的 Back 返回分组列表。显示文本带序号，重名 PDF、分组和特殊名称不会造成选择混淆。`|` 和控制字符只在显示文本中替换，数据库保存原始名称／路径。

**不要使用 selector 默认的 Delete 键来持久化移除。** 原生 `show_custom_options` 没有向插件返回删除事件，Delete 只会暂时隐藏菜单项。请使用 `_tab_remove`，或 `_tab_manage` → Remove virtual tab。

## 移除和分组的语义

- 每个文档最多属于一个分组，不支持嵌套分组。
- 分组可以为空；组名去除首尾空格后必须唯一，长度为 1–200 字符。
- 删除分组保留活动文档与历史。
- 移除虚拟 Tab 保留历史及原分组；从历史重新打开会恢复归属。
- 移除当前项时，如果下一文档不存在或无法打开，保留当前虚拟 Tab，并在状态栏提示失败。
- 移除最后一个虚拟 Tab 后，当前 PDF 仍显示。插件列表保持为空。
- 移除不删除 PDF 文件，也不关闭其他窗口或卸载 Sioyek 的原生缓存。原生 `goto_tab` 列表可能继续包含它。
- 同一数据目录的列表在窗口之间共享。切换文档复用 `goto_tab`：文档在其他窗口中显示时激活该窗口。
- 以规范化绝对路径标识文档；移动／重命名 PDF 不会自动迁移旧路径。历史中的旧项保留，可重新添加新路径。

## 数据与使用记录

默认数据目录为 `~/.sioyek-virtual-tabs/`，也可在生成配置时用 `--data-dir` 指定。生成的 JS 与服务使用同一个目录。`SIOYEK_VT_DATA_DIR` 环境变量只影响未显式传入数据目录时的配置生成默认值；修改环境变量后请重新生成。

| 文件 | 内容 |
| --- | --- |
| `tabs.sqlite3` | 分组、文档路径、活动状态、首次加入时间、最近访问时间、访问次数 |
| `bridge.json` | 当前服务的临时端口、随机访问令牌和协议版本；正常退出时删除 |
| `service.sqlite3` | 防止同一目录启动多个服务的进程锁；异常退出后 OS 自动释放锁 |

活动列表和历史保存在同一个独立 SQLite 文件中，不访问 Sioyek 的 `local.db`、`shared.db` 或 `last_document_path.txt`。分组／移除／访问记录的更新使用参数化 SQL 和事务；失败不覆盖原有数据。文档列表保持首次添加顺序，历史按最近访问排序。

访问次数记录的是**插件观察到的窗口文档变化或已移除文档的重新加入**，重复查询相同文档不增加次数。不记录阅读时长、页码、缩放或每一次按键。Sioyek 仍自行恢复阅读位置。

插件没有后台文档采样。通过其他原生命令或外部程序打开的 PDF，只有下次调用插件时才被观察；因此这份历史不是所有阅读事件的完整日志。窗口 ID 在 Sioyek 重启后可能复用，访问次数是辅助统计。

要备份，先停止服务，再复制 `tabs.sqlite3`。文件路径属于所在机器；把数据库复制到其他系统不会自动把盘符路径转换成挂载路径。

## 服务与性能

JavaScript 在 Sioyek 的异步引擎中运行，原生 selector 保持可响应。Python 服务只负责元数据；第一次调用自动启动，之后复用同一个进程，不为每次选择启动 Python，也不扫描磁盘、预加载 PDF 或持续查询 Sioyek。

使用本机 `127.0.0.1` 的随机端口，随机令牌在本地文件中传递；拒绝不匹配的 Host、令牌及带浏览器 Origin 的请求。这里的 HTTP 不访问互联网，也不暴露远程控制 PDF 的接口。没有引入第三方服务依赖。

服务空闲 30 分钟自动退出，下次调用自动重启。等待原生 selector 输入期间不因空闲退出。服务每次最多允许一个插件交互，避免多个异步命令争用 Sioyek 的 `pending_command_instance`；请完成或取消当前菜单后再调用下一条插件命令。原生菜单默认使用子串搜索，未提供插件侧模糊匹配开关。

按需列出活动文档；历史菜单最多返回 200 条。历史记录保留在数据库中，长期使用不会把整个历史加载到 selector。

手动停止或从 Sioyek 异常退出后遗留的交互状态恢复：

```sh
python3 plugin/virtual_tabs.py stop
# 使用自定义目录时：
python3 plugin/virtual_tabs.py stop --data-dir /path/to/virtual-tabs-data
```

下一次调用插件自动启动服务。该命令保留数据库。若服务已崩溃，旧 `bridge.json` 会在下次启动时被替换。直接运行以下命令可在终端查看启动错误：

```sh
python3 plugin/virtual_tabs.py serve
```

## 验证与限制

在仓库根目录运行：

```sh
python3 -m unittest discover -s plugin -p 'test_*.py' -v
```

Python 测试不需要 Sioyek。若系统有 Node.js，测试还会运行 `test_virtual_tabs.js`，以模拟原生 UI 连接真实服务，覆盖创建／移动／删除分组、切换、取消、特殊字符路径、失败时保留 Tab、最后一项移除和历史恢复。Node.js 只用于开发验证，运行插件不需要它。

测试中的 PDF 打开与 selector 由模拟 API 提供；尚未完成真实 Qt/Sioyek GUI 端到端验收。手动验收建议：两个 PDF 加入不同分组，按组切换，取消菜单，移除当前项，删除分组，重启后确认恢复，再用中文及空格路径重复操作。

当前 JS 命令继承 Sioyek 的默认“需要文档”条件，因此首次使用及全部窗口无文档时，需先打开 PDF。没有修改原生 `goto_tab` 的展示或关闭语义，也不自动监听所有原生打开事件。
