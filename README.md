# 凌臣录音 · Linson Audio 1.3.0

在手机或手表上主动开始、暂停、继续和保存录音。**这是预览版**。没有内置公司账号、私有服务器或通用苹果签名。第一次使用请先录一条无敏感内容的语音，再核实回放和备份。

## 选一个安装入口

| 设备 | 下载或安装 | 说明 |
| --- | --- | --- |
| 国产安卓手机、无 Google 服务的安卓手机 | [通用版 APK](https://github.com/YangZi-beep825/linson-audio/releases/download/v1.3.0/Linson-1.3.0-domestic.apk) | Android 9+，不依赖 Google Play 服务；本地录音、播放、导出、可选转写与 NAS |
| 有 Google Play 服务，需搭配 Wear OS | [配对版手机 APK](https://github.com/YangZi-beep825/linson-audio/releases/download/v1.3.0/Linson-1.3.0-phone.apk) | Android 9+，另含 Wear OS 数据通道 |
| Wear OS 3 及以上 | [手表 APK](https://github.com/YangZi-beep825/linson-audio/releases/download/v1.3.0/Linson-1.3.0-wear.apk) | 可独立录音和播放。同步需要配对版手机、双方可用的 Google 服务及兼容配对 |
| iPhone、Apple Watch | [苹果源码和安装说明](INSTALL.md#apple) | iOS 26+、watchOS 26+。接收者用自己的 Mac 和 Xcode 签名，不经过开发者的 Mac |

两个手机 APK 的包名、版本、签名相同，**只选一个**。覆盖安装前请先导出重要录音，不能以卸载、清数据解决签名冲突。普通手机可从发布页下载 APK 并按系统提示安装；ADB 不是必需条件。手表需在手表本身安装，不能把手机版发给手表。华为、荣耀、小米、OPPO、vivo 等请先确认具体机型的系统能运行标准 Android APK。**纯鸿蒙、非 Wear OS 的封闭手表和手环不在支持范围内**。

### 让自己的 AI 帮忙

> 请从 https://github.com/YangZi-beep825/linson-audio 获取 v1.3.0，先看 INSTALL.md、PRIVACY.md 和 release.json。确认我的设备型号和系统，用对应脚本校验安装包，再征得我对目标设备的同意后安装。不要卸载、清数据、关闭安全设置或读取我的密钥。完成后回报版本；录音、回放、跨端同步分别验证。

[安装操作](INSTALL.md) · [验收与局限](VALIDATION.md) · [数据处理](PRIVACY.md) · [NAS 接口](NAS.md) · [全部版本文件](https://github.com/YangZi-beep825/linson-audio/releases/tag/v1.3.0)

## 从源码构建

- Android：JDK 17、Gradle 8.9、Android SDK Platform 35 和 Build Tools 34/35。进入 `android`，执行 `gradle :app:assembleRelease :app:lintDomesticRelease :app:lintPhoneRelease :app:lintWearRelease`。输出在 `app/build/outputs/apk`，源码构建产物未签名。自行分发须使用自己的开发密钥，两个配对端签名必须相同，不能覆盖本仓库签名版本。
- Apple：macOS 上安装兼容目标系统的 Xcode，首次使用先在本地完成初始化。运行 `python3 tools/apple.py` 只验证编译和四个组件，不注册设备。仓库自带 Xcode 工程，不需要 XcodeGen。
- 版本标签固定为 `v1.3.0`。清单内的摘要对应作者发布的 APK，不对应重新编译或重新签名后的文件。

## 许可和来源

Apple 客户端基于 [jotto](https://github.com/neethanwu/jotto)，保留原项目 [LICENSE](LICENSE)、[NOTICE](NOTICE) 及 [Apache 2.0](apple/Apps/iOS/Apache-2.0.txt)。此衍生版自 2026-12-14 起以凌臣录音的名称和独立图标提供，修改包含中文界面、录音中断恢复、NAS 备份、配对状态和安装配置。上游名称、字标和图标不在上游开源授权之内。Android 是独立 Java 客户端，未把 Apple 二进制或私有服务打包进去；配对版和表端使用 [Google Play services Wearable](https://developers.google.com/android/guides/overview)。第三方组件遵守各自许可。
