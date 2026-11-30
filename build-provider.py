"""Build the read-only Finder File Provider for macOS 15 or later."""

import argparse
import os
from pathlib import Path
import platform
import plistlib
import shutil
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parent
APP_ICON = ROOT / "assets" / "app-icon.icns"
HOSTS = {
    "baidu": ("百度归档", "com.localtest.MacArchiveLab.Finder.LocalTrial", "baidu"),
    "google": ("Google归档", "com.localtest.MacArchiveLab.Finder.GoogleTrial", "googleDrive"),
}
HOST_EXECUTABLE = "MacArchiveFolderLabLocal"
PROVIDER_EXECUTABLE = "MacArchiveProvider"
MINIMUM = "15.0"
VERSION = "1.0"
BUILD = "10"
HOST_BUILD = "12"


def read_plist(path):
    with path.open("rb") as stream:
        return plistlib.load(stream)


def write_plist(path, data):
    with path.open("wb") as stream:
        plistlib.dump(data, stream)


def write_bundles(host, provider, name, bundle_id, service):
    common = {
        "CFBundleDisplayName": name,
        "CFBundleShortVersionString": VERSION,
        "CFBundleVersion": BUILD,
        "LSMinimumSystemVersion": MINIMUM,
        "NSAppTransportSecurity": {"NSAllowsLocalNetworking": True},
        "BaiduFileMetadata": 1,
        "ArchiveFinderHostVersion": 2,
        "ArchiveFinderProvider": service,
    }
    host_plist = read_plist(ROOT / "Host" / "Info.plist")
    host_plist.update(common, CFBundleIdentifier=bundle_id, CFBundleName=name,
                      CFBundleExecutable=HOST_EXECUTABLE, CFBundleVersion=HOST_BUILD,
                      CFBundleIconFile=APP_ICON.name, BaiduFolderProtocolVersion=2, BaiduFolderSymlinks=True,
                      BaiduFolderAliases=True)
    write_plist(host / "Info.plist", host_plist)

    provider_plist = read_plist(ROOT / "Extension" / "Info.plist")
    provider_plist.update(common, CFBundleIdentifier=bundle_id + ".Provider", CFBundleName=name,
                          CFBundleExecutable=PROVIDER_EXECUTABLE)
    # These are the explicit metadata names the provider may pass to Finder.
    key = "NSExtensionFileProviderAdditionalSyncableExtendedAttributes"
    syncable = ["com.apple.quarantine", "com.apple.metadata:kMDItemWhereFroms",
                "com.apple.metadata:kMDItemDownloadedDate", "com.apple.metadata:kMDItemComment"]
    provider_plist[key] = syncable
    extension = provider_plist["NSExtension"]
    extension[key] = syncable
    extension.setdefault("NSExtensionAttributes", {})[key] = syncable
    write_plist(provider / "Info.plist", provider_plist)


def target_sdk(args):
    if bool(args.sdk) != bool(args.swiftc):
        raise ValueError("--sdk 和 --swiftc 需要一起指定。")
    if args.sdk:
        sdk = args.sdk.resolve()
        version = str(read_plist(sdk / "SDKSettings.plist")["Version"])
        # The Swift toolchain dispatches through the swiftc symlink by name.
        compiler = [str(args.swiftc.absolute())]
    else:
        xcrun = ["xcrun", "--sdk", "macosx"]
        sdk = Path(subprocess.check_output([*xcrun, "--show-sdk-path"], text=True).strip())
        version = subprocess.check_output([*xcrun, "--show-sdk-version"], text=True).strip()
        compiler = [*xcrun, "swiftc"]
    if int(version.split(".")[0]) < int(MINIMUM.split(".")[0]):
        raise ValueError(f"当前 macOS SDK 为 {version}，需要 macOS {MINIMUM} 或更新的 SDK。"
                         "可用 DEVELOPER_DIR 指向包含该 SDK 的 Xcode。")
    return sdk, compiler


def build(args):
    if platform.system() != "Darwin":
        raise ValueError("构建 Finder 扩展需要 macOS 和 Apple 开发工具。")

    sdk, compiler = target_sdk(args)
    output_dir = args.output_dir.resolve()
    if not args.check_build:
        output_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=None if args.check_build else output_dir) as scratch:
        work = Path(scratch)
        compile_args = [*compiler, "-O", "-swift-version", "5", "-sdk", sdk,
                        "-target", f"{platform.machine()}-apple-macos{MINIMUM}",
                        "-module-cache-path", os.environ.get("CLANG_MODULE_CACHE_PATH", str(work / "module-cache"))]
        shared = sorted((ROOT / "Shared").glob("*.swift"))
        subprocess.run([*compile_args, "-application-extension", "-parse-as-library",
                        "-module-name", PROVIDER_EXECUTABLE, "-Xlinker", "-e", "-Xlinker", "_NSExtensionMain",
                        *shared, ROOT / "Extension" / "FileProviderExtension.swift",
                        "-o", work / PROVIDER_EXECUTABLE], check=True)
        subprocess.run([*compile_args, "-module-name", "MacArchiveHost",
                        *shared, ROOT / "ProviderHost" / "LibraryRegistration.swift", ROOT / "Host" / "main.swift",
                        ROOT / "Launcher" / "ArchiveManagerLaunch.swift",
                        "-o", work / HOST_EXECUTABLE], check=True)
        if args.check_build:
            print("Finder 扩展与宿主程序已编译并链接。")
            return

        services = HOSTS if args.provider == "both" else [args.provider]
        for service in services:
            name, bundle_id, provider_key = HOSTS[service]
            app = work / (name + ".app")
            host = app / "Contents"
            extension = host / "PlugIns" / (PROVIDER_EXECUTABLE + ".appex")
            provider = extension / "Contents"
            for contents, executable in ((host, HOST_EXECUTABLE), (provider, PROVIDER_EXECUTABLE)):
                (contents / "MacOS").mkdir(parents=True)
                shutil.copy2(work / executable, contents / "MacOS" / executable)
            resources = host / "Resources"
            resources.mkdir()
            shutil.copy2(APP_ICON, resources / APP_ICON.name)
            write_bundles(host, provider, name, bundle_id, provider_key)
            for bundle in (extension, app):
                subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none",
                                "--entitlements", ROOT / "Extension" / "Extension.entitlements", bundle], check=True)
                subprocess.run(["codesign", "--verify", "--strict", bundle], check=True)

            output = output_dir / app.name
            previous = work / (service + "-previous.app")
            if output.exists() or output.is_symlink():
                if output.is_symlink() or read_plist(output / "Contents" / "Info.plist").get("CFBundleIdentifier") != bundle_id:
                    raise ValueError(f"构建目录中已有其他文件，已保留：{output}")
                os.rename(output, previous)
            try:
                os.rename(app, output)
            except OSError:
                if previous.exists():
                    os.rename(previous, output)
                raise
            print(output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sdk", type=Path, help="选用指定的 Apple macOS SDK。")
    parser.add_argument("--swiftc", type=Path, help="与指定 SDK 配套的 Apple swiftc。")
    parser.add_argument("--output-dir", type=Path, default=ROOT / "dist", help="保存 Finder 扩展的构建目录。")
    parser.add_argument("--check-build", action="store_true", help="仅编译与链接。")
    parser.add_argument("--provider", choices=["baidu", "google", "both"], default="both",
                        help="构建百度、Google 或两个独立的 Finder 提供程序。")
    parser.add_argument("--local-trial", action="store_true", help="为本机生成临时签名的应用，默认构建方式。")
    try:
        build(parser.parse_args())
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))
