# Custom Sioyek 使用与构建

生产分支为 `custom/optimized`。解压 Windows 部署目录后即可运行其中的 `sioyek.exe`。已有的用户配置、数据库和标注可继续使用。更新现有安装时，先备份自己的数据，再按原安装方式更新程序及随附资源，保留用户文件。

## 配置

在 Sioyek 中运行 `prefs_user` 命令可找到正在使用的用户配置。把需要的设置放入 `prefs_user.config`。如果有多份配置，可用 `prefs_user_all` 查看查找位置。保存后退出当前 Sioyek 实例并重新启动，两项设置都在启动时生效。

```text
msaa_samples 0
mupdf_store_size_mib 16
```

| 配置项 | 默认值 | 合法值与作用 |
| --- | ---: | --- |
| `msaa_samples` | 0 | 支持 0、2、4。提高值可改善 Sioyek 原生手写边缘，也会增加图形缓冲用量。MuPDF 的 PDF 文字、插图栅格化及原生显示比例使用原有设置。 |
| `mupdf_store_size_mib` | 16 | 支持 1 到 1024 的整数 MiB，可填 16、64、128 或 256。它是 MuPDF 共享资源缓存上限，缓存按需增长。 |

无效的配置行会报告文件、行号和内容，继续使用先前读取到的合法值。旧配置省略这两项时沿用默认值。

## 从源码构建

从独立的干净检出开始，使用仓库原有的构建脚本。

```sh
git switch custom/optimized
git submodule update --init --recursive
```

- **Windows x64。** 在 Visual Studio 的 x64 开发者命令行中使用同架构的 Qt 和 MSVC。让 `qmake`、`windeployqt`、`nmake`、`msbuild`、Git 的 Unix 命令和 7-Zip 在 `PATH` 上，从干净检出运行 `build_windows.bat`。脚本构建 MuPDF 和 zlib，再通过原有 qmake 项目生成 Release 与部署目录。交付构建使用 Qt 6.8.2、MSVC v145 及现有依赖库。
- **macOS。** 安装与机器架构一致的 Qt 6 和命令行构建工具。原有 CI 使用 Qt 6.7.2，并通过 Homebrew 安装 `freeglut mesa harfbuzz`。确认对应 Qt 的 `qmake` 与 `macdeployqt` 在 `PATH` 上，在独立检出中运行 `MAKE_PARALLEL=$(sysctl -n hw.logicalcpu) bash ./build_mac.sh`，产物位于 `build/`。Apple Silicon 上使用原生 arm64 的 Qt 和构建工具。该生产提交的实际交付验证在 Windows 上完成。
