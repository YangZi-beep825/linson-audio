import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.request


ROOT = Path(__file__).resolve().parent.parent
PACKAGE = "io.github.linson.audio"
RELEASE = "https://github.com/YangZi-beep825/linson-audio/releases/download/v1.3.0/"
LIMIT = 30 * 1024 * 1024


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def read_process(command, timeout=30):
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True, errors="replace", timeout=timeout)
    require(result.returncode == 0, "命令失败，请检查工具、系统授权及设备连接：" + Path(command[0]).name)
    return result.stdout.strip()


def fetch(destination, item):
    if not destination.is_file():
        destination.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=destination.parent) as folder:
            temporary = Path(folder) / item["file"]
            with urllib.request.urlopen(RELEASE + item["file"], timeout=45) as response:
                require(response.url.startswith("https://"), "仅支持 HTTPS")
                with temporary.open("xb") as output:
                    while True:
                        chunk = response.read(65536)
                        if not chunk:
                            break
                        require(output.tell() + len(chunk) <= item["bytes"], "安装包超长")
                        output.write(chunk)
            verify(temporary, item)
            with temporary.open("rb") as source, destination.open("xb") as output:
                shutil.copyfileobj(source, output)
    verify(destination, item)


def verify(path, item):
    require(not path.is_symlink() and path.stat().st_size == item["bytes"] <= LIMIT, "安装包大小或路径不符")
    require(hashlib.sha256(path.read_bytes()).hexdigest() == item["sha256"], "SHA-256 不符，禁止安装")


def main():
    parser = argparse.ArgumentParser(description="校验并可选安装凌臣录音，默认只下载")
    parser.add_argument("variant", choices=["domestic", "phone", "wear"])
    parser.add_argument("--dir", type=Path, default=Path.cwd() / "downloads")
    parser.add_argument("--serial", help="已明确授权的 adb 设备序列号")
    parser.add_argument("--install", action="store_true")
    parser.add_argument("--verify-only", action="store_true", help="只校验本地已有文件")
    options = parser.parse_args()
    require(not options.install or options.serial, "安装必须明确指定 --serial")
    require(not (options.install and options.verify_only), "只校验模式不允许安装")
    release = json.loads((ROOT / "release.json").read_text(encoding="utf-8"))
    item = release["android"][options.variant]
    require(item["file"] == "Linson-1.3.0-" + options.variant + ".apk", "清单文件名错误")
    destination = options.dir / item["file"]
    require(not destination.is_symlink(), "拒绝符号链接")
    if options.verify_only:
        verify(destination, item)
    else:
        fetch(destination, item)
    print("SHA-256 匹配：", destination)
    print("发布证书 SHA-256：", release["certificate_sha256"])
    verifier = shutil.which("apksigner")
    if verifier:
        details = read_process([verifier, "verify", "--print-certs", str(destination.absolute())])
        identities = re.findall(r"certificate SHA-256 digest:\s*([A-Fa-f0-9]{64})", details)
        require([value.lower() for value in identities] == [release["certificate_sha256"]], "签名不符")
        print("发布签名匹配")
    if not options.install:
        return
    require(shutil.which("adb") is not None, "请安装 Android SDK Platform-Tools")
    adb = ["adb", "-s", options.serial]
    require(read_process(adb + ["get-state"]) == "device", "设备未授权或离线")
    sdk = int(read_process(adb + ["shell", "getprop", "ro.build.version.sdk"]))
    features = read_process(adb + ["shell", "pm", "list", "features"]).splitlines()
    require(sdk >= item["min_sdk"], "系统版本过低")
    require(("feature:android.hardware.type.watch" in features) == (options.variant == "wear"),
            "手机和手表的安装包不可混用")
    require("feature:android.hardware.microphone" in features, "设备未声明麦克风")
    verify(destination, item)
    result = read_process(adb + ["install", "-r", str(destination.absolute())], timeout=180)
    require("Success" in result.splitlines(), "未确认安装成功；不可自动卸载原版")
    installed = read_process(adb + ["shell", "pm", "path", PACKAGE])
    details = read_process(adb + ["shell", "dumpsys", "package", PACKAGE])
    require(installed.startswith("package:") and re.search(r"\bversionCode=13001\b", details)
            and re.search(r"\bversionName=1\.3\.0\b", details), "未读回预期版本")
    print("已核对设备上的 1.3.0 (13001)，录音、授权和同步请单独验证。")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        sys.exit("未完成：" + type(error).__name__)
