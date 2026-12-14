import argparse
import json
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile


PROJECT = Path(__file__).resolve().parent.parent / "apple"
PARTS = {
    ".": "",
    "PlugIns/JottoLiveActivity.appex": ".liveactivity",
    "Watch/JottoWatch.app": ".watchkitapp",
    "Watch/JottoWatch.app/PlugIns/JottoWatchWidgets.appex": ".watchkitapp.widgets",
}


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def validate(app, identity, signed):
    for folder, suffix in PARTS.items():
        bundle = app / folder
        info = plistlib.loads((bundle / "Info.plist").read_bytes())
        require(info["CFBundleIdentifier"] == identity + suffix, "组件标识不匹配：" + folder)
        require(info["CFBundleVersion"] == "24" and info["CFBundleShortVersionString"] == "1.3.0",
                "组件版本不匹配：" + folder)
        require((bundle / info["CFBundleExecutable"]).is_file(), "组件可执行文件缺失：" + folder)
        if suffix == ".watchkitapp":
            require(info["WKCompanionAppBundleIdentifier"] == identity, "手机与手表未正确关联")
        if signed:
            require((bundle / "embedded.mobileprovision").is_file(), "描述文件缺失：" + folder)
            subprocess.run(["codesign", "--verify", "--strict", str(bundle)], check=True)
    print("四个组件标识、版本和可执行文件已核对。")


def device_action(device, action):
    with tempfile.TemporaryDirectory() as directory:
        report = Path(directory) / "result.json"
        subprocess.run(["xcrun", "devicectl", "device", *action, "--device", device,
                        "--json-output", str(report), "--timeout", "120"], check=True,
                       stdout=subprocess.DEVNULL, timeout=145)
        return json.loads(report.read_text())["result"]


def install(device, app, bundle):
    listing = ["info", "apps", "--bundle-id", bundle]
    existing = device_action(device, listing)["apps"]
    require(not existing, "发现同标识应用；此脚本只做首次安装，不自动覆盖或卸载。")
    device_action(device, ["install", "app", str(app)])
    matches = device_action(device, listing)["apps"]
    require(len(matches) == 1 and matches[0]["bundleIdentifier"] == bundle
            and matches[0]["bundleVersion"] == "24" and matches[0]["version"] == "1.3.0",
            "安装后版本未确认；请先查看设备，不要重复安装。")
    print("已读回 1.3.0 (24)：", bundle)


def main():
    parser = argparse.ArgumentParser(description="在接收者自己的 Mac 上运行；默认仅编译，不连接设备。")
    parser.add_argument("--team")
    parser.add_argument("--suffix", help="自己选定并保持不变的小写字母与数字组合")
    parser.add_argument("--iphone", help="已受信任的 iPhone 设备 ID")
    parser.add_argument("--watch", help="已配对手表的设备 ID")
    parser.add_argument("--install", action="store_true")
    parser.add_argument("--allow-registration", action="store_true")
    parser.add_argument("--check-app", type=Path, help="只核对未签名的 .app 结构")
    options = parser.parse_args()
    identity = "io.github.yangzi-beep825.linson.audio"
    if options.suffix:
        require(re.fullmatch("[a-z][a-z0-9]{5,23}", options.suffix), "后缀须为 6–24 位，以小写字母开头")
        identity = "io.linson.recorder." + options.suffix
    if options.check_app:
        require(not options.install, "不能安装外部应用包")
        validate(options.check_app, identity, False)
        return
    flags = ["CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO"]
    destination = "generic/platform=iOS"
    if options.install:
        require(options.allow_registration and options.suffix and options.team
                and re.fullmatch("[A-Z0-9]{10}", options.team), "须经本人确认团队、后缀和开发设备注册")
        require(options.iphone and re.fullmatch("[0-9A-Fa-f-]{20,50}", options.iphone),
                "请提供连接到当前 Mac 的 iPhone 标识")
        if options.watch:
            require(re.fullmatch("[0-9A-Fa-f-]{20,50}", options.watch)
                    and options.watch != options.iphone, "请提供正确的配对手表标识")
        flags = ["-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration",
                 "DEVELOPMENT_TEAM=" + options.team, "CODE_SIGN_STYLE=Automatic"]
        destination = "platform=iOS,id=" + options.iphone
    with tempfile.TemporaryDirectory(prefix="linson-") as directory:
        subprocess.run(["xcodebuild", "-project", "Jotto.xcodeproj", "-scheme", "Jotto",
                        "-configuration", "Release", "-destination", destination, "-jobs", "2",
                        "-derivedDataPath", directory, "JOTTO_APP_BUNDLE_ID=" + identity,
                        "COMPILER_INDEX_STORE_ENABLE=NO", *flags, "build"], cwd=PROJECT, check=True)
        app = Path(directory) / "Build/Products/Release-iphoneos/Jotto.app"
        validate(app, identity, options.install)
        if not options.install:
            print("仅编译验证，未进行签名或安装。")
            return
        install(options.iphone, app, identity)
        if options.watch:
            watch_id = identity + ".watchkitapp"
            found = device_action(options.watch, ["info", "apps", "--bundle-id", watch_id])["apps"]
            if not found:
                install(options.watch, app / "Watch/JottoWatch.app", watch_id)
            else:
                require(len(found) == 1 and found[0]["bundleIdentifier"] == watch_id
                        and found[0]["bundleVersion"] == "24" and found[0]["version"] == "1.3.0",
                        "手表上的应用版本不同，不覆盖。")
                print("已读回配对手表 1.3.0 (24)。")


if __name__ == "__main__":
    main()
