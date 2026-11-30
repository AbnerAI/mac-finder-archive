"""Build the Finder service and its cloud bridge without changing an installed app."""
import argparse
from pathlib import Path
import os
import platform
import plistlib
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parent
NAME = "百度文件夹归档"


def copy_bridge_resources(resources):
    for module in ("bridge", "bdpan_queue", "colab_batch", "google_colab", "folder_backend", "folder_archive", "folder_restore",
                   "release_local", "release_visible", "file_metadata", "cloud_proofs", "file_entries", "fetch_original",
                   "resident_original", "rearchive", "supplement_archive", "link_targets"):
        shutil.copy2(ROOT / (module + ".py"), resources / (module + ".py"))


def build(output):
    output.mkdir(parents=True, exist_ok=True)
    target = output / (NAME + ".app")
    if target.exists() or target.is_symlink():
        raise SystemExit("输出位置已存在，请选择新的输出目录。")
    with tempfile.TemporaryDirectory() as scratch:
        work = Path(scratch)
        app = work / target.name
        contents = app / "Contents"
        binaries = contents / "MacOS"
        resources = contents / "Resources"
        binaries.mkdir(parents=True)
        resources.mkdir()
        services = [dict(NSMenuItem={"default": label}, NSMessage=method, NSPortName="BaiduSelectedFolders",
                         NSRequiredContext={}, NSSendTypes=["public.file-url"], NSTimeout="30000")
                    for label, method in [("百度归档", "archiveSelectedFolderToBaidu"),
                                          ("Google归档", "archiveSelectedFolderToGoogle")]]
        usage = "归档你选择的文件夹，或按你确认的操作在校验后移除原件或恢复文件。"
        info = dict(CFBundleIdentifier="com.localtest.BaiduSelectedFolders", CFBundleExecutable="BaiduSelectedFolders",
                    CFBundleName="BaiduSelectedFolders", CFBundleDisplayName="百度归档", CFBundlePackageType="APPL",
                    CFBundleVersion="25", CFBundleShortVersionString="0.6.20", LSMinimumSystemVersion="15.0",
                    NSServices=services, NSHighResolutionCapable=True, LSBackgroundOnly=True,
                    NSDesktopFolderUsageDescription=usage, NSDocumentsFolderUsageDescription=usage,
                    NSDownloadsFolderUsageDescription=usage)
        ticket_type = "com.localtest.BaiduSelectedFolders.fetch-ticket"
        info["UTExportedTypeDeclarations"] = [dict(UTTypeIdentifier=ticket_type,
            UTTypeDescription="百度归档文件取回入口", UTTypeConformsTo=["public.data"],
            UTTypeTagSpecification={"public.filename-extension": ["baidufetch"]})]
        info["CFBundleDocumentTypes"] = [dict(CFBundleTypeName="百度归档文件取回入口",
            CFBundleTypeRole="Viewer", LSHandlerRank="Owner", LSItemContentTypes=[ticket_type],
            CFBundleTypeExtensions=["baidufetch"])]
        with (contents / "Info.plist").open("wb") as stream:
            plistlib.dump(info, stream)
        copy_bridge_resources(resources)
        minimum = "11.0" if platform.machine() == "arm64" else "10.15"
        subprocess.run(["xcrun", "swiftc", "-O", "-module-cache-path",
                        os.environ.get("CLANG_MODULE_CACHE_PATH", str(work / "cache")),
                        "-target", f"{platform.machine()}-apple-macosx{minimum}", *sorted((ROOT / "FolderApp").glob("*.swift")),
                        "-o", binaries / "BaiduSelectedFolders"], check=True)
        subprocess.run(["codesign", "--force", "--sign", "-", app], check=True)
        subprocess.run(["codesign", "--verify", "--strict", app], check=True)
        shutil.copytree(app, target, symlinks=True)
    print(target)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "dist")
    build(parser.parse_args().output)
