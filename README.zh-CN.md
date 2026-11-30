# Mac Finder Archive

[English](README.md) · 简体中文

**保留文件，腾出 Mac 本地空间。** 在 Finder 中右键选择暂时不用的文件夹，把文件按原文件名和子目录归档到百度网盘或 Google Drive。每个源文件夹只使用一个网盘。云端独立副本通过校验后，你就可以释放这些文件占用的本地空间。

双击文件替身，就能把单个文件取回原位置。即使后来移除了本地文件夹，仍可以从 Finder 的「百度归档」或「Google归档」浏览云端归档。整夹恢复时可以指定目标位置，重建原有目录结构。换 Mac 后，重新连接同一个归档库，就能按需恢复文件夹。

![Mac Finder Archive · 在 Finder 归档与按需取回](assets/cover.png)

这是独立的 macOS 应用，无需安装 Zotero。Dock 中的「归档」用于管理两个网盘。Finder 侧栏分别显示「百度归档」和「Google归档」。

后台程序和 File Provider 已在运行 macOS 15.8.3 的 Intel Mac 上通过本地签名校验。File Provider 使用 macOS 15.2 SDK 构建。前身版本也已在 Intel Mac 上实测归档、Finder 浏览和按需取回。

## 安装

### Intel 免编译预览版

在运行 macOS 15 或更新版本的 Intel Mac 上，解压 [Intel 预览版](https://github.com/AbnerAI/mac-finder-archive/releases)，按包里的 `INSTALL.txt` 安装两个已编译的应用，再准备 Python 和百度授权。预览版使用临时签名，首次可能需要在「隐私与安全性」分别放行两个应用。另一台 Mac 上的安装和启用文件提供程序流程尚待验证。

### 从源码构建

#### 1. 准备环境

- **Intel Mac，macOS 15 或更新版本。** Apple 芯片上的完整流程尚未验证。
- **Python 3.9 或更新版本。** 应用依次查找 `/usr/local/bin/python3`、`/opt/homebrew/bin/python3` 和 `/usr/bin/python3`。如果终端能执行 `python3`、应用却提示找不到，请核对 Python 的安装路径和版本。[Python 的 macOS 安装说明](https://docs.python.org/3/using/mac.html)
- **Apple 命令行工具及 macOS 15 或更新版本的 SDK。** 运行 `xcrun --sdk macosx --show-sdk-version` 检查工具链。可用 `xcode-select --install` 安装命令行工具，或通过 `DEVELOPER_DIR` 指定含有所需 SDK 的 Xcode。[Apple 命令行工具安装说明](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools)
- **所选网盘的工具。** 百度使用官方 Intel 版 `bdpan` 3.9.0。Google 使用 Colab CLI 和 Google Drive 桌面客户端。

#### 2. 安装并授权 bdpan

下载并解压指定的 Intel 版本。压缩包内的可执行文件是 `bdpan/bdpan`。保留解压目录，连接归档库时需要选中这个文件。[百度官方 bdpan 3.9.0 Intel 下载](https://issuecdn.baidupcs.com/issue/netdisk/ai-bdpan/mac-intel/3.9.0/bdpan-3.9.0-darwin-amd64.tar.gz)

下载并解压 `baidu-drive-v1.7.8.zip`，使用其中的官方授权脚本。在解压后含有 `VERSION` 和 `scripts` 的目录打开终端，把下面的 `bdpan_dir` 改为含有 `bdpan` 可执行文件的目录的完整路径。[百度官方发布页](https://github.com/baidu-netdisk/bdpan-storage/releases/tag/baidu-drive%2Fv1.7.8)

```bash
bdpan_dir="/absolute/path/to/extracted/bdpan"
shasum -a 256 "$bdpan_dir/bdpan"
```

SHA‑256 输出与 `470092e8eeae2cf232348c28b2e4da043510d7134fa41b6fdf521ab6d0917a8f` 一致后继续。请用同一个可执行文件检查版本、授权和连接归档库。临时设置的 `PATH` 只对这一条授权命令生效。

```bash
"$bdpan_dir/bdpan" version --no-check-update
PATH="$bdpan_dir:$PATH" bash scripts/login.sh
```

如果脚本提示需要确认，阅读百度的授权说明后，运行 `PATH="$bdpan_dir:$PATH" bash scripts/login.sh --confirmed`。用自己的百度账号打开脚本返回的官方页面完成授权，然后继续连接归档库。[百度官方授权说明](https://github.com/baidu-netdisk/bdpan-storage/blob/68cf5c7ba3246036ca350af96d4123de459c22b3/skills/baidu-drive/reference/authentication.md)

#### 3. 构建并安装应用

从 GitHub 下载或克隆源码，在项目根目录运行以下命令。

```bash
python3 -B build-folders.py --output dist
python3 -B build-provider.py --local-trial --output-dir dist
```

用 Finder 把 `dist` 下的 **归档.app** 和后台组件 **百度文件夹归档.app** 拖入当前用户的 `~/Applications`。在同一目录按需安装 **百度归档.app** 和 **Google归档.app**，保留文件名供 Finder 侧栏使用。把 **归档.app** 拖到 Dock，就能从一个入口管理两个网盘。如果 `dist` 已有构建产物，请改用新的输出目录。替换后台组件前，先暂停任务或等任务结束，再退出旧版。

两项构建均使用本机签名，适合在生成它们的 Mac 上使用。跨机器的公证安装包尚未验证。若 macOS 阻止打开，请核实应用来自刚才的本机构建，再按 Apple 的单应用放行说明处理。[Apple 的打开应用说明](https://support.apple.com/en-us/102445)

#### 4. 连接归档库

1. 从 Dock 或当前用户的 `~/Applications` 打开 **归档**，点击「连接归档库…」。
2. 百度请选择已授权的 `bdpan` 可执行文件。Google Drive 按下方步骤连接。新建归档库时将编号留空，连接原有库时填入那个库的编号。
3. 点「在 Finder 中打开归档」。如果系统提示启用扩展，打开「系统设置 → 通用 → 登录项与扩展 → 文件提供程序」，点信息按钮并启用「百度归档」「Google归档」或两者，再点一次「在 Finder 中打开归档」。之后可从 Finder 侧栏的「位置」访问。[Apple 的扩展设置说明](https://support.apple.com/en-gb/guide/mac-help/mtusr003/mac)

#### 用 Colab CLI 连接 Google Drive

1. 登录 Google Drive 桌面客户端，在「My Drive」根目录建名为 **Mac Finder Archive** 的普通文件夹。保持桌面客户端连接，用于核验、浏览和下载。[Google Drive 桌面版安装说明](https://support.google.com/drive/answer/10838124)
2. 安装官方 Colab CLI。在终端启动并挂载一个普通 CPU 会话。按提示在浏览器完成授权，再回终端按回车。Colab 和 Mac 的 Drive 客户端需登录同一账号。[Colab CLI 文档](https://github.com/googlecolab/google-colab-cli)

   ```bash
   colab new -s mac-finder-archive
   colab drivemount -s mac-finder-archive
   ```

3. 在应用里打开「连接归档库… → Google Drive」，填入会话名。上传时保持 Colab 会话和 Drive 挂载可用。会话到期后可用同名新建。读取已有归档使用已经连接的桌面 Drive 和归档库编号。
4. 可选配置 rclone 的 Google Drive 远端并填入远端名。服务器 SHA-256 与文件大小可用时直接校验，否则从桌面 Drive 独立回读核验。[rclone 的 Google Drive 配置](https://rclone.org/drive/)

Google 上传采用分批和最多四路并行。「My Drive → Mac Finder Archive → 我的文件夹 → 归档库编号 → 原件」下可以直接按原名和子目录查看文件。暂停会等当前批次到达安全停点。继续时复用已经核验一致的文件。

## 使用

在 Finder 中右键文件夹，从「服务」选择「百度归档」或「Google归档」。核对来源和网盘位置后确认，程序会在云端内容和清单校验通过后释放本地文件，并在原位置留下替身。需要保留本机原件时，从菜单栏打开归档管理窗口，选择「归档并保留原件…」。

- **每个文件夹绑定一个网盘。** 后续归档使用同一个网盘的服务。程序也会检查父子目录，避免同一目录树的重叠部分存到两个网盘。
- **浏览和单文件取回。** 从 Finder 侧栏打开对应的归档库。展开目录只读取清单。要恢复某个文件供本地编辑，双击原文件夹里的同名替身。该文件会在校验后恢复到原位置。
- **再次归档。** 新增或修改的文件会在「原件 → 补充归档」下形成新版本。再次选择释放时，已经关闭且与归档一致的原文件可重新换成替身。
- **进度和失败。** 菜单栏「归档」及归档管理窗口可查看进度和错误，失败任务可从管理窗口重试。关闭窗口后任务仍可在后台运行。浏览归档或按需取回时保持主程序运行。
- **独立队列。** 百度和 Google Drive 可以同时各归档一个文件夹。归档管理窗口和菜单栏分别提供两边的暂停和继续按钮。进度窗口的按钮作用于当前显示的网盘。任务到达安全停点后，队列保持暂停，重新打开应用也一样。继续时会核验并复用已上传的文件。若旧版队列处于暂停状态，升级后两个队列都会保持暂停。
- **跳过的项目。** 点文件、Finder 隐藏项、Office 锁文件及常见缓存或临时文件留在原目录。遇到无法安全还原的属性、冲突文件或不支持的文件类型时，程序会提示并保留原件。

释放前会下载必要的云端内容并核对 SHA‑256。

如果归档来源是双向同步目录，同步客户端也可能上传本地删除或文件替身的变更。请从确认窗口检查独立归档的位置，先确认能从那里找回原件。

## 恢复文件夹与换机

1. 记下管理窗口显示的网盘和「归档库编号」。编号定位归档库，网盘账号通过各自的工具授权。
2. 在另一台 Mac 上安装主程序和原网盘对应的 Finder 应用，准备网盘工具并登录同一账号。在「连接归档库…」选择原网盘，填入原编号。
3. 点「恢复文件夹…」，选中归档，检查目标路径并确认。选择的位置对应旧的归档根目录。普通文件夹默认使用它的上一级。例如原来归档桌面上的 `资料`，现在选择新桌面会恢复到新桌面下的 `资料`。使用「同步盘根目录…」登记来源后，则按原同步根的相对路径恢复。

在百度网盘网页或客户端也能浏览原件，路径为 `我的应用数据/bdpan/MacArchiveLab/我的文件夹/<归档库编号>/原件/`。归档管理窗口可复制所选任务的网盘路径。

## 技术框架

![Mac Finder Archive 技术框架](assets/architecture.svg)

Finder 服务把选中的文件夹交给菜单栏应用，应用按已选网盘使用 `bdpan` 或 Colab CLI 上传。释放本地空间前，应用先核验云端副本。File Provider 浏览时读取各归档库的清单，打开文件时按需取回内容。换机后，选择原网盘、连接原归档库编号，再选择恢复根目录即可重建原来的目录关系。

## 常见问题

- **右键看不到「服务」条目。** 先打开 **归档**，再确认选中了本机文件夹。也可以从归档管理窗口提交任务。
- **看不到 Finder 侧栏位置。** 检查主程序和对应网盘的 Finder 应用都在当前用户的 `~/Applications`，并在系统设置中启用其扩展，再从管理窗口点「在 Finder 中打开归档」。
- **百度工具校验失败或授权失效。** 校验失败时检查版本、架构和摘要。授权失效时在本机重新完成百度官方授权，再重试任务。[百度官方授权说明](https://github.com/baidu-netdisk/bdpan-storage/blob/68cf5c7ba3246036ca350af96d4123de459c22b3/skills/baidu-drive/reference/authentication.md)
- **百度初始化应用目录时报 20013。** 从 0.6.16 起，程序会先核对云端目标，确认文件尚未写入才重试上传。已有同名文件通过校验后会直接复用。如果百度持续返回这一错误，归档会停下并保留本地原件。
- **Google 上传提示会话或挂载不可用。** 用所填的会话名重新连接 Colab 并挂载 Drive，然后继续或重试该任务。浏览和恢复已有归档可以通过已连接的桌面 Drive 进行。
- **目标已有同名文件。** 恢复操作会保留冲突项。可以选择另一个恢复位置，再自行比对内容。

百度账号凭据由 bdpan 在本机管理。应用的库编号、连接设置、传输队列和归档缓存会在运行时生成，请保留在本机。提交问题时可附系统版本、架构、应用版本和已去除私密信息的错误文字。

## 许可证

[MIT](LICENSE)
