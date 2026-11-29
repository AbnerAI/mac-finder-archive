# Mac Finder Archive

English · [简体中文](README.zh-CN.md)

**Keep your files and reclaim space on your Mac.** Right-click a local folder you don't need right now in Finder to create an independent archive on Baidu Netdisk. The archive preserves its filenames and subfolders. Once the cloud copy is verified, you can free the space those files use on your Mac.

Double-click a placeholder to restore a single file to its original path. You can still browse the archive in Finder if you later remove the local folder. To restore a whole folder on this Mac or a new one, choose a destination and the app recreates the original directory structure. On a new Mac, reconnect to the same archive library first.

![Mac Finder Archive · Archive and restore files from Finder](assets/cover.png)

Mac Finder Archive runs independently of Zotero. Its Finder location is named **百度归档**.

Both apps were built from this source and passed local signature verification on an Intel Mac with macOS 15.8.3. The File Provider was built with the macOS 15.2 SDK. The predecessor’s archiving, Finder browsing and on-demand retrieval were also tested on Intel.

## Installation

### Prebuilt Intel preview

On an Intel Mac with macOS 15 or later, unzip the [Intel preview](https://github.com/AbnerAI/mac-finder-archive/releases/tag/v0.6.16-intel-preview) and follow the included `INSTALL.txt`. Both apps are already built. Set up Python and authorize Baidu Netdisk as described in the guide. The preview uses ad hoc signatures, so macOS may ask you to approve each app in Privacy & Security. Installation and File Provider activation on a second Mac have yet to be verified.

### Build from source

#### 1. Check the requirements

- **macOS 15 or later on Intel.** The full workflow on Apple silicon has yet to be verified.
- **Python 3.9 or later.** The app looks for `/usr/local/bin/python3`, `/opt/homebrew/bin/python3` and `/usr/bin/python3`, in that order. If Python runs in Terminal and the app cannot find it, check the install path and version. [Python on macOS](https://docs.python.org/3/using/mac.html)
- **Apple build tools with the macOS 15 SDK or later.** Check with `xcrun --sdk macosx --show-sdk-version`. Install the Command Line Tools with `xcode-select --install`, or set `DEVELOPER_DIR` to a compatible Xcode installation. [Apple’s Command Line Tools instructions](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools)
- **Baidu’s bdpan 3.9.0 CLI for Intel macOS (`darwin-amd64`).** Baidu supplies the CLI separately.

#### 2. Install and authorize bdpan

Download and extract the exact Intel build. The archive contains the executable at `bdpan/bdpan`. Keep the extracted folder where you can find it when connecting the app. [Baidu’s bdpan 3.9.0 Intel download](https://issuecdn.baidupcs.com/issue/netdisk/ai-bdpan/mac-intel/3.9.0/bdpan-3.9.0-darwin-amd64.tar.gz)

Download and extract `baidu-drive-v1.7.8.zip` for the official login script. Open Terminal in the extracted folder containing `VERSION` and `scripts`. Set `bdpan_dir` to the full path of the extracted CLI directory, the one that contains the executable `bdpan`. [Baidu’s release page](https://github.com/baidu-netdisk/bdpan-storage/releases/tag/baidu-drive%2Fv1.7.8)

```bash
bdpan_dir="/absolute/path/to/extracted/bdpan"
shasum -a 256 "$bdpan_dir/bdpan"
```

Continue when the SHA-256 output matches `470092e8eeae2cf232348c28b2e4da043510d7134fa41b6fdf521ab6d0917a8f`. Use the same executable for version checking, authorization and connecting the library. The inline `PATH` setting applies only to the login command.

```bash
"$bdpan_dir/bdpan" version --no-check-update
PATH="$bdpan_dir:$PATH" bash scripts/login.sh
```

If the script asks for confirmation, read Baidu’s authorization instructions, then run `PATH="$bdpan_dir:$PATH" bash scripts/login.sh --confirmed`. Sign in to your own Baidu account on the official page returned by the script, then connect the archive library in the app. [Baidu’s authorization instructions](https://github.com/baidu-netdisk/bdpan-storage/blob/68cf5c7ba3246036ca350af96d4123de459c22b3/skills/baidu-drive/reference/authentication.md)

#### 3. Build and install the apps

Download or clone this repository from GitHub. From the repository root, run these commands.

```bash
python3 -B build-folders.py --output dist
python3 -B build-provider.py --local-trial --output-dir dist
```

In Finder, move **百度文件夹归档.app** and **百度归档.app** from `dist` to your user’s `~/Applications` folder. Create that folder if needed and keep both app filenames. If these bundles already exist in `dist`, build into a fresh output directory. When upgrading, let any transfers finish and quit the older main app from its menu bar menu before replacing the bundles.

The commands apply local ad hoc signatures for use on the Mac that built the apps. A notarized package for distribution has yet to be verified. If macOS blocks the app from opening, confirm that it came from your local build and follow Apple’s instructions for approving that specific app. [Apple’s instructions for opening apps](https://support.apple.com/en-us/102445)

#### 4. Connect the archive library

1. Open **百度文件夹归档.app**. In the menu bar, choose **归档 → 打开归档管理窗口** (Archive → Open Archive Manager), then click **连接归档库…** (Connect Archive Library).
2. Select the authorized `bdpan` executable. Leave the library ID blank to create a library, or enter your existing library’s ID to reconnect it.
3. Click **在 Finder 中打开归档** (Open Archive in Finder). If macOS asks you to enable the extension, open **System Settings → General → Login Items & Extensions → File Providers**, click the info button and enable **百度归档**. Then click **在 Finder 中打开归档** again. You can then open **百度归档** under **Locations** in Finder’s sidebar. [Apple’s extension settings guide](https://support.apple.com/en-gb/guide/mac-help/mtusr003/mac)

## Usage

In Finder, right-click a folder and choose an action from **Services**. You can also open the manager from the **归档** menu in the menu bar.

| Finder service | What happens |
| --- | --- |
| **归档文件夹到百度网盘** (Archive Folder to Baidu Netdisk) | Archives supported items and keeps the originals on your Mac. The **归档并保留原件…** button in the manager does the same. |
| **归档并释放本地空间** (Archive and Free Local Space) | Asks you to confirm the source and archive location. After the cloud contents and manifest pass verification, the app replaces verified originals with placeholders at their original paths. |

- **Browse and restore a single file.** Open **百度归档** in Finder’s sidebar to browse. Expanding a folder reads the manifest. To restore a file for local editing, double-click the placeholder of the same name in the original folder. The app verifies the download and restores it to that path.
- **Archive again.** New or edited files are added as new versions under **原件 → 补充归档** (Originals → Additional Archives). When you free space again, files you have closed that still match the archive can be replaced with placeholders again.
- **View progress or retry.** The **归档** menu and Archive Manager show progress and errors. Retry failed jobs from the manager. Closing the window leaves the app running in the background. Keep the app running for archive browsing and on-demand retrieval.
- **Skipped items.** Dotfiles, Finder-hidden items, Office lock files, and common temporary and cache files stay in the source folder. Unsupported file types, attributes the app cannot restore safely, and file conflicts prompt an error and preserve the originals.

Before freeing space, the app reads back cloud contents as needed and checks SHA-256.

If the source is in a two-way sync folder, the sync client may propagate local deletions or placeholders. Check the independent archive destination shown in the confirmation and verify that you can recover files from it before freeing space.

## Restore a folder or move to a new Mac

1. Save the **归档库编号** (archive library ID) shown in the manager. The ID locates your library. Baidu handles account authorization separately.
2. On another Mac, install both apps and the compatible `bdpan` CLI. Authorize the same Baidu account, then enter the existing ID in **连接归档库…** (Connect Archive Library).
3. Click **恢复文件夹…** (Restore Folder). Select an archive, choose a destination for the original archive root, and review the resulting path before confirming. Ordinary folders use their parent as the root. For example, if you archived `Reference` from your old Desktop, select your new Desktop to restore its `Reference` folder there. If you registered a sync root using **同步盘根目录…** (Sync Folder Root), the app restores the folder relative to that root.

You can also browse the originals on the Baidu Netdisk website or in its client at `我的应用数据/bdpan/MacArchiveLab/我的文件夹/<library-id>/原件/`. The Archive Manager can copy the Baidu path for a selected job.

## Architecture

![Mac Finder Archive architecture](assets/architecture.svg)

Finder Services submit a folder to the menu bar app, which uses `bdpan` to transfer it to the archive library. The app verifies the cloud copy before releasing local files. File Provider reads the catalog for browsing and fetches file contents on demand. On another Mac, the library ID reconnects that catalog and a chosen root determines where to restore the original directory structure.

## Troubleshooting

- **The Services item is missing.** Open the main app from `~/Applications` and verify that Finder has selected a local folder. You can also start the job from the Archive Manager.
- **The Finder location is missing.** Check that both apps are in your user’s `~/Applications`, enable the extension in System Settings, then click **在 Finder 中打开归档** again in the manager.
- **The CLI fails verification or needs authorization.** Check the version, architecture and SHA-256 if the binary fails verification. If its authorization has expired, use the Baidu login flow on this Mac again, then retry the job. [Baidu’s authorization instructions](https://github.com/baidu-netdisk/bdpan-storage/blob/68cf5c7ba3246036ca350af96d4123de459c22b3/skills/baidu-drive/reference/authentication.md)
- **Baidu reports error 20013 while initializing its app folder.** The app checks the destination and retries an interrupted upload if it confirms that the file is absent. Matching cloud files are verified and reused. If Baidu keeps returning the error, the archive remains incomplete and local originals are preserved.
- **A file with the same name already exists at the destination.** Restore preserves conflicting items. Choose another destination if you want to compare the contents yourself.

Baidu credentials are managed locally by `bdpan`. Keep the generated library ID, connection settings, transfer queue, and cache on your Mac. For issue reports, share your macOS version, processor architecture, app version, and error text with personal details removed.

## License

[MIT](LICENSE)
