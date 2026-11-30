"""Build the archive launcher, Finder service and cloud bridge."""
import argparse
from pathlib import Path
import os
import platform
import plistlib
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parent
APP_ICON = ROOT / "assets" / "app-icon.icns"
NAME = "百度文件夹归档"
LAUNCHER_NAME = "归档"


def copy_bridge_resources(resources):
    for module in ("bridge", "bdpan_queue", "colab_batch", "google_colab", "folder_backend", "folder_archive", "folder_restore",
                   "release_local", "release_visible", "file_metadata", "cloud_proofs", "file_entries", "fetch_original",
                   "resident_original", "rearchive", "supplement_archive", "link_targets"):
        shutil.copy2(ROOT / (module + ".py"), resources / (module + ".py"))


def build_bundle(app, info, sources, cache):
    contents = app / "Contents"
    binaries = contents / "MacOS"
    resources = contents / "Resources"
    binaries.mkdir(parents=True)
    resources.mkdir()
    info.update(CFBundlePackageType="APPL", CFBundleIconFile=APP_ICON.name,
                LSMinimumSystemVersion="15.0", NSHighResolutionCapable=True)
    with (contents / "Info.plist").open("wb") as stream:
        plistlib.dump(info, stream)
    shutil.copy2(APP_ICON, resources / APP_ICON.name)
    if info.get("LSBackgroundOnly"):
        copy_bridge_resources(resources)
    machine = platform.machine()
    minimum = "11.0" if machine == "arm64" else "10.15"
    subprocess.run(["xcrun", "swiftc", "-O", "-module-cache-path",
                    os.environ.get("CLANG_MODULE_CACHE_PATH", str(cache)),
                    "-target", f"{machine}-apple-macosx{minimum}", *sources,
                    "-o", binaries / info["CFBundleExecutable"]], check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", app], check=True)
    subprocess.run(["codesign", "--verify", "--strict", app], check=True)


def worker_info():
    services = [dict(NSMenuItem={"default": label}, NSMessage=method, NSPortName="BaiduSelectedFolders",
                     NSRequiredContext={}, NSSendTypes=["public.file-url"], NSTimeout="30000")
                for label, method in [("百度归档", "archiveSelectedFolderToBaidu"),
                                      ("Google归档", "archiveSelectedFolderToGoogle")]]
    usage = "归档你选择的文件夹，或按你确认的操作在校验后移除原件或恢复文件。"
    info = dict(CFBundleIdentifier="com.localtest.BaiduSelectedFolders", CFBundleExecutable="BaiduSelectedFolders",
                CFBundleName="BaiduSelectedFolders", CFBundleDisplayName="百度归档",
                CFBundleVersion="27", CFBundleShortVersionString="0.6.21",
                NSServices=services, LSBackgroundOnly=True,
                NSDesktopFolderUsageDescription=usage, NSDocumentsFolderUsageDescription=usage,
                NSDownloadsFolderUsageDescription=usage)
    ticket_type = "com.localtest.BaiduSelectedFolders.fetch-ticket"
    info["UTExportedTypeDeclarations"] = [dict(UTTypeIdentifier=ticket_type,
        UTTypeDescription="百度归档文件取回入口", UTTypeConformsTo=["public.data"],
        UTTypeTagSpecification={"public.filename-extension": ["baidufetch"]})]
    info["CFBundleDocumentTypes"] = [dict(CFBundleTypeName="百度归档文件取回入口",
        CFBundleTypeRole="Viewer", LSHandlerRank="Owner", LSItemContentTypes=[ticket_type],
        CFBundleTypeExtensions=["baidufetch"])]
    return info


def build(output, launcher_only=False):
    output.mkdir(parents=True, exist_ok=True)
    launcher = output / (LAUNCHER_NAME + ".app")
    worker = output / (NAME + ".app")
    targets = [launcher] if launcher_only else [worker, launcher]
    if any(target.exists() or target.is_symlink() for target in targets):
        raise SystemExit("输出位置已存在，请选择新的输出目录。")
    with tempfile.TemporaryDirectory() as scratch:
        work = Path(scratch)
        cache = work / "cache"
        if not launcher_only:
            build_bundle(work / worker.name, worker_info(), sorted((ROOT / "FolderApp").glob("*.swift")), cache)
        launcher_info = dict(CFBundleIdentifier="com.localtest.BaiduSelectedFolders.Launcher",
                             CFBundleExecutable="ArchiveLauncher", CFBundleName=LAUNCHER_NAME,
                             CFBundleDisplayName=LAUNCHER_NAME, CFBundleVersion="1",
                             CFBundleShortVersionString="1.0")
        build_bundle(work / launcher.name, launcher_info, sorted((ROOT / "Launcher").glob("*.swift")), cache)
        for target in targets:
            shutil.copytree(work / target.name, target, symlinks=True)
            print(target)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "dist")
    parser.add_argument("--launcher-only", action="store_true", help="仅构建用于打开管理窗口的归档应用。")
    args = parser.parse_args()
    build(args.output, args.launcher_only)
