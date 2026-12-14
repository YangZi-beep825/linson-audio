# 安装与验证

先用系统设置核实设备和系统版本。不要向 AI 提交 Apple 密码、验证码、私钥、配对文件或录音内容。AI 不能代替设备持有人确认系统权限。

## 固定版本

```sh
git clone --depth 1 --branch v1.3.0 https://github.com/YangZi-beep825/linson-audio.git
cd linson-audio
```

也可从 [GitHub Release](https://github.com/YangZi-beep825/linson-audio/releases/tag/v1.3.0) 下载对应文件，或将同一版本的原样 APK 与 SHA256SUMS 放在公司的 HTTPS 服务器。不要重新打包。发布证书 SHA-256：

```text
f81cbc76844d7009cec710977e872d74519ab371e6164f41102ee9247080dc1f
```

## Android

不知道是否有 Google 服务时用 `domestic`。需要 Google Wear OS 配对时用 `phone` 和 `wear`，手机和手表分别安装。首次点「授权」授予麦克风和通知权限，再点「开始」才录音。通用版不提供 Wear OS 传输。

Python 3.10+，默认只下载和校验。若已安装 SDK Build Tools，请将 apksigner 加入 PATH，脚本还会校验发布证书。手动安装使用系统安装器，不要绕过风控或关闭安全检查。AI 使用 ADB 时需要已授权的设备和 Android SDK Platform-Tools。

```sh
python3 tools/android.py domestic
python3 tools/android.py domestic --verify-only
adb devices -l
python3 tools/android.py domestic --serial YOUR_PHONE_SERIAL --install
```

将示例的占位符替换为本人的序列号。配对版改用以下两行，不能不指定设备，也不能默认给所有连接的设备安装：

```sh
python3 tools/android.py phone --serial YOUR_PHONE_SERIAL --install
python3 tools/android.py wear --serial YOUR_WATCH_SERIAL --install
```

离线或公司镜像：将未改名的目标文件放在本地目录，加 `--dir 目录`。本地文件存在时脚本优先核验，不覆盖摘要不符的文件。手机和手表各有独立安装权限；无线调试仅在本人完成系统配对后可用。录音中、待同步或待备份时暂缓更新。

## Apple

免费方式仍需一台**接收者可用的 Mac**，并非下载 IPA 直接安装。请在 Xcode 设置里用自己的 Apple 账号登录并选个人团队。iPhone 与手表先在系统中配好对，各自连接、解锁、信任电脑，并按苹果系统提示开启开发者模式。使用支持设备系统的 Xcode 26 或更新版本。请在 Xcode 里验证两个设备可见。

1. 打开 `apple/Jotto.xcodeproj`，在项目 Build Settings 将 `JOTTO_APP_BUNDLE_ID` 改为自有且唯一的反向域名，末尾不要使用 .watchkitapp；保留四个目标间的派生关系。后续更新保持相同标识和团队。
2. 为 Jotto、JottoLiveActivity、JottoWatch、JottoWatchWidgets 四目标选择同一 Team 和自动签名。运行 Jotto 到本人的 iPhone，随后检查手表是否真正安装。若未安装，在 Xcode 选 JottoWatch 与配对手表后运行，单独确认。
3. 或用脚本，先查设备。在本人明确允许 Xcode 注册设备及应用标识后，再运行后两条之一。后缀必须 6–24 个小写字母或数字，以字母开头并自行保存。脚本针对首次安装，已存在同标识时不覆盖；它不是续签服务。

```sh
xcrun devicectl list devices
python3 tools/apple.py --team TEAM_ID --suffix YOUR_SUFFIX --iphone PHONE_UDID --install --allow-registration
python3 tools/apple.py --team TEAM_ID --suffix YOUR_SUFFIX --iphone PHONE_UDID --watch WATCH_UDID --install --allow-registration
```

个人团队的描述文件通常 7 天到期，免费方案受账号、设备和标识数量限制。若签名提示撤销或替换证书，请停止，不要让 AI 自动处理。此仓库不包含 SideStore、VPN 配置、个人签名包或到期自动续签。

公司服务器本身不能把个人签名变成内部分发签名。符合条件的组织可评估 [Apple 企业内部分发](https://support.apple.com/en-is/guide/deployment/depce7cefc4d/web)，这需要专门资质、受控访问和清单，不是公开 GitHub 的 IPA。普通测试可用 [TestFlight](https://testflight.apple.com/)，或针对[已注册设备](https://developer.apple.com/help/account/provisioning-profiles/create-an-ad-hoc-provisioning-profile/)准备专用包。未申请或发布以上渠道；免费账号限制见 [Apple 开发者账号说明](https://developer.apple.com/help/account/basics/about-your-developer-account)。

## 最小验收

- 无录音进行时确认应用可以从停止状态启动。让设备持有人手动录一段无敏感内容的语音，暂停、继续、锁屏、停录。核对时长且播放有声。
- 手表另录一条。手机收到同一条并能播放、手表确认后才能报同步成功；在 Wear OS 上看到“等待手机确认”只代表排队。配对原理见 [Wear OS 数据层](https://developer.android.com/training/wearables/data/overview)。
- NAS 和转写分别显式配置并核验。出现问题保留本机音频，勿卸载、清数据或撤销证书。
