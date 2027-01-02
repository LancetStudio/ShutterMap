<div align="center">

# ShutterMap

**Native SwiftUI location logger & lossless photo/video/RAW geotagger for iPhone, iPad, and Mac**  
**原生定位轨迹记录与照片 / 视频 / RAW 无损地理标记工具**

[![CI](https://github.com/LancetStudio/ShutterMap/actions/workflows/ci.yml/badge.svg)](https://github.com/LancetStudio/ShutterMap/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/LancetStudio/ShutterMap?color=3478F6)](https://github.com/LancetStudio/ShutterMap/releases/latest)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Platforms](https://img.shields.io/badge/Platforms-iPhone%20%7C%20iPad%20%7C%20Mac-111827)](https://lancet.studio/product/shuttermap/)

[Website · 官网](https://lancet.studio/product/shuttermap/) · [App Store](https://apps.apple.com/cn/app/shuttermap/id6798739295) · [Releases · 下载](https://github.com/LancetStudio/ShutterMap/releases) · [Privacy · 隐私政策](https://lancet.studio/privacy/shuttermap/) · [Support · 支持](mailto:support@lancet.studio)

<br />

<img src="https://lancet.studio/assets/images/shuttermap/shuttermap-mac-en.webp" alt="ShutterMap on macOS" width="92%" />

</div>

<details name="lang">
<summary><strong>简体中文（点击原地切换）</strong></summary>

**Apache-2.0 开源 · 原生 SwiftUI（iPhone / iPad / Mac）· 定位数据完全留在用户设备与个人 iCloud 私有库**

ShutterMap（快门地图）是适用于 iPhone、iPad 和 Mac 的原生 SwiftUI 摄影定位与轨迹匹配应用。iPhone 负责低功耗后台记录地点与生成 GPX，iPad 和 Mac 可通过用户自己的 iCloud 私有库查看同步轨迹或直接导入外部 GPX，并依据拍摄时间无损写入 JPEG、HEIC/HEIF、MOV/MP4/M4V 与 RAW 旁车 XMP 的 GPS 与作者/版权元数据。

## 定位隐私与自查

**Lancet Studio 不收集你的位置记录。** ShutterMap 在设备上根据拍摄时间匹配照片、视频和轨迹，不会把轨迹发送到开发者的服务器，不含广告，不使用第三方统计分析服务。

在「设置 → 保存位置」中可自由选择：

| 保存位置 | 位置记录的去向 |
| --- | --- |
| 本机与 iCloud（默认） | 在设备上保留记录，并在 iCloud 可用时同步到你的个人账户。 |
| 仅本机 | 新记录仅保存在当前设备，停止同步轨迹。此前已同步到 iCloud 的内容不会自动删除。 |
| 仅 iCloud | 记录上传成功后，不再保留本机副本。 |

启用 iCloud 同步时，位置记录写入用户自己的 [CloudKit 私有数据库](https://developer.apple.com/documentation/cloudkit/ckcontainer/privateclouddatabase)，开发者无法在 Apple 开发者后台查看其中的记录。用户可通过 iPhone「设置 → 隐私与安全性 → App 隐私报告」核对网络域名与传感器访问记录，也可直接审计本仓库全部源码。

## 核心功能

- **低功耗后台定位与连续记录**：iPhone 支持基于 Core Location 的全天候低功耗定位、定时定位（概略位置维持后台会话并按间隔补采精确点并更新 GPX）与连续高精度记录。
- **跨设备 iCloud 私有同步与 GPX 导入导出**：按天在 Apple 地图查看轨迹折线、起终点与标准 GPX 导出；iPad 与 Mac 支持直接导入外部 GPX。
- **照片无损写回与 RAW 原件保护**：通过 ImageIO 无损源复制写入 GPS、作者、邮箱、网址与版权，不重编码图像；支持常见 RAW（含哈苏 `.3FR`/`.FFF`、DNG、CR2/CR3、NEF、ARW、RAF、ORF、RW2 等），RAW 原文件永不改写（Apple 照片仅更新图库位置，文件系统生成同名 `.xmp` 旁车文件）。
- **视频不转码位置写入与回读校验**：MOV 写入 ISO 6709 坐标，MP4/M4V 写入容器位置元数据，音视频零转码；替换前自动回读校验 GPS、时长、轨道、编码与样本长度，校验失败保留原文件。

## 下载与版本渠道

- **GitHub 开源社区版（默认 `SHUTTERMAP_CHANNEL=github`）**：`main` 分支源码基于 Apache License 2.0（`Apache-2.0`）开源，免费开放全部功能，无试用期限制、不链接 StoreKit；使用公开默认命名空间 `org.shuttermap.ShutterMap`，可在 [Releases](https://github.com/LancetStudio/ShutterMap/releases) 下载 macOS 通用无签名 DMG 并核对 `SHA256SUMS.txt`（各历史版本的具体协议以对应 Release 标注为准）。
- **App Store 官方发行版**：由 Lancet Studio 正式签名上架 [App Store](https://apps.apple.com/cn/app/shuttermap/id6798739295)（支持 iPhone、iPad 与 Mac），提供官方自动更新、开箱即用的 Apple iCloud 私有云同步与 14 天全功能免费试用（不自动续费）+ 一次性永久买断，支持恢复购买。

## 从源码构建与测试

### 1. 直接打开或命令行无签名编译（GitHub 开源渠道）

使用 Xcode 26 或更新版本打开 `ShutterMap.xcodeproj`（默认 `SHUTTERMAP_CHANNEL=github`），或运行：

```sh
# 构建 macOS Release（无签名）
xcodebuild -project ShutterMap.xcodeproj -scheme ShutterMap \
  -configuration Release -destination 'platform=macOS' \
  SHUTTERMAP_CHANNEL=github CODE_SIGNING_ALLOWED=NO build

# 构建 iOS Simulator（无签名）
xcodebuild -project ShutterMap.xcodeproj -scheme ShutterMap \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  SHUTTERMAP_CHANNEL=github CODE_SIGNING_ALLOWED=NO build
```

### 2. 配置个人签名与自建 iCloud 容器（可选）

若要在真机运行并启用你自己的 iCloud 同步：

```sh
cp Config/LocalSigning.xcconfig.example Config/LocalSigning.xcconfig
```

1. 在 `Config/LocalSigning.xcconfig`（已加入 `.gitignore`，不会提交到公开仓库）中修改 `*_github` 键（`SHUTTERMAP_TEAM_github`、`SHUTTERMAP_BUNDLE_ID_github`），即可保持默认 `github` 免费开源渠道并以你的个人团队签名运行（无需开启 `appstore` 内购渠道）。
2. 在 Apple Developer 后台为你的 App ID 关联 `iCloud.<你的 Bundle ID>` 容器；如需使用 iCloud Drive 文档目录，请复制 `Config/Info.plist` / `Config/Info-macOS.plist` 到 `Config/Local/`，将其中静态 `NSUbiquitousContainers` 字典键同步改为 `iCloud.<你的 Bundle ID>`，并在 `LocalSigning.xcconfig` 中指向副本路径。
3. 在 CloudKit Console 的新容器开发环境导入 `Config/ShutterMap-CloudKit.ckdb`，确认 `LocationPoint` 字段及私有 `MetadataProfile` 的 `payload` 加密字节字段权限后部署到生产环境。

### 3. Mac 宿主回归测试

在已配置 Apple Development 证书的 Mac 上运行完整宿主测试：

```sh
zsh Scripts/run-macos-tests.sh
```

可按需筛选测试套（如 `-only-testing:ShutterMapTests/GPXAuditRegressionTests`）。

## 许可证与商标声明

[Apache License, Version 2.0 (`Apache-2.0`)](LICENSE) · [NOTICE](NOTICE) · [SECURITY.md](SECURITY.md)

- **商标与品牌边界（Apache-2.0 第 6 条）**：`Apache-2.0` **仅开源源代码**，**不授予**使用 **Lancet Studio** 名称与 Logo、**ShutterMap** 产品名、官方应用图标、商店截图及官方 Bundle ID 的许可；第三方编译、分叉或再分发须替换品牌标识并保留版权声明，详见 [TRADEMARKS.md](TRADEMARKS.md)。
- **参与贡献与商店发行**：Copyright © 2026–2027 Lancet Studio。欢迎直接提交 Pull Request 参与共建（依据 Apache-2.0 第 5 条自动授权，**无需签署书面 CLA**），合入的贡献可同时惠及 GitHub 开源版与官方 App Store 版，详见 [CONTRIBUTING.md](CONTRIBUTING.md)。
- 第三方数据与公式致谢详见 [ThirdPartyNotices.txt](ShutterMap/Resources/ThirdPartyNotices.txt)（`MapDisplayRegions.json` 衍生数据库遵循 ODbL 1.0，不影响本应用源码许可证）。

</details>

<details name="lang" open>
<summary><strong>English</strong></summary>

**Apache-2.0 Licensed · Native SwiftUI (iPhone / iPad / Mac) · Location records stay strictly on your device and personal private iCloud database**

ShutterMap is a native SwiftUI location logger and geotagging workbench for iPhone, iPad, and Mac. Your iPhone logs low-power background tracks and generates GPX files, while iPad and Mac view synced tracks via your personal iCloud private database or import external GPX files to losslessly write GPS and author/copyright metadata into JPEG, HEIC/HEIF, MOV/MP4/M4V, and RAW sidecar XMP files by capture timestamp.

## Location Privacy & Self-Audit

**Lancet Studio does not collect your location history.** ShutterMap matches photos, videos, and tracks strictly on-device. It never sends tracks to developer servers and contains no ads or third-party analytics.

In **Settings → Storage**, you can choose where records live:

| Storage Mode | Where Location Records Go |
| --- | --- |
| On-Device & iCloud (Default) | Stored on your device and synced to your personal iCloud account when available. |
| On-Device Only | New records stay strictly on the current device; iCloud sync stops without auto-deleting earlier synced records. |
| iCloud Only | Local copies are removed after upload succeeds. |

When iCloud sync is enabled, records are written to your own [CloudKit Private Database](https://developer.apple.com/documentation/cloudkit/ckcontainer/privateclouddatabase), which the developer cannot inspect from Apple's console. You can verify network domains and sensor access anytime via **Settings → Privacy & Security → App Privacy Report** on iPhone, or audit the full source code in this repository.

## Key Features

- **Low-Power Background & Continuous Logging**: Core Location all-day low-power logging, scheduled sampling (maintaining background session with coarse updates while periodically capturing accurate fixes into GPX), and continuous high-accuracy recording on iPhone.
- **Private iCloud Sync & GPX Import/Export**: Browse daily tracks, polylines, and start/end markers on Apple Maps; export standard GPX; import external GPX directly on iPad and Mac.
- **Lossless Photo Geotagging & RAW Protection**: Uses ImageIO lossless source copy to write GPS, author, email, website, and copyright without re-encoding pixels. Supports common RAW formats (including Hasselblad `.3FR`/`.FFF`, DNG, CR2/CR3, NEF, ARW, RAF, ORF, RW2, etc.) without ever modifying original RAW files (updates library location in Apple Photos, or writes companion `.xmp` sidecars on disk).
- **Zero-Transcode Video Geotagging with Read-Back Verification**: Writes ISO 6709 coordinates to MOV and container location metadata to MP4/M4V with zero audio/video re-encoding; verifies GPS, duration, tracks, codecs, and sample lengths before replacing files, keeping the original intact on any verification failure.

## Download & Channels

- **GitHub Open-Source Build (default `SHUTTERMAP_CHANNEL=github`)**: Source on `main` is licensed under `Apache-2.0`, free with all features unlocked, no trial, and zero `StoreKit` linkage (bundle ID `org.shuttermap.ShutterMap`). Prebuilt unsigned universal macOS DMGs and `SHA256SUMS.txt` are available on [Releases](https://github.com/LancetStudio/ShutterMap/releases) (each historical release notes its applicable license).
- **Official App Store Edition**: Signed and distributed by Lancet Studio on the [App Store](https://apps.apple.com/cn/app/shuttermap/id6798739295) for iPhone, iPad, and Mac, with automatic updates, out-of-the-box private iCloud sync, a 14-day full-feature free trial (no auto-renewal), one-time lifetime purchase, and Restore Purchases.

## Build & Test from Source

### 1. Unsigned Build (GitHub Open-Source Channel)

Open `ShutterMap.xcodeproj` in Xcode 26 or later (defaults to `SHUTTERMAP_CHANNEL=github`), or run:

```sh
# Build macOS Release (unsigned)
xcodebuild -project ShutterMap.xcodeproj -scheme ShutterMap \
  -configuration Release -destination 'platform=macOS' \
  SHUTTERMAP_CHANNEL=github CODE_SIGNING_ALLOWED=NO build

# Build iOS Simulator (unsigned)
xcodebuild -project ShutterMap.xcodeproj -scheme ShutterMap \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  SHUTTERMAP_CHANNEL=github CODE_SIGNING_ALLOWED=NO build
```

### 2. Personal Signing & Your Own iCloud Container (Optional)

To run on a physical device with your own iCloud sync:

```sh
cp Config/LocalSigning.xcconfig.example Config/LocalSigning.xcconfig
```

1. Edit the `*_github` keys (`SHUTTERMAP_TEAM_github`, `SHUTTERMAP_BUNDLE_ID_github`) in `Config/LocalSigning.xcconfig` (gitignored) to stay on the free `github` channel with your own team signing.
2. Associate `iCloud.<your-bundle-id>` with your App ID in Apple Developer. If you also want iCloud Drive folder access, copy `Config/Info.plist` / `Config/Info-macOS.plist` into `Config/Local/`, update the static `NSUbiquitousContainers` keys to `iCloud.<your-bundle-id>`, and point `LocalSigning.xcconfig` to those copies.
3. Import `Config/ShutterMap-CloudKit.ckdb` into your container's Development environment in CloudKit Console, verify `LocationPoint` fields and private `MetadataProfile` encrypted `payload` permissions, and deploy to Production.

### 3. macOS Host Regression Tests

On a Mac configured with an Apple Development certificate:

```sh
zsh Scripts/run-macos-tests.sh
```

You can filter suites as needed (for example `-only-testing:ShutterMapTests/GPXAuditRegressionTests`).

## License & Trademarks

[Apache License, Version 2.0 (`Apache-2.0`)](LICENSE) · [NOTICE](NOTICE) · [SECURITY.md](SECURITY.md)

- **Trademarks & Brand Assets (Apache-2.0 § 6)**: `Apache-2.0` applies **only to the source code**. It does **not** grant permission to use the **Lancet Studio** name/logo, **ShutterMap** product name, official app icons, screenshots, or official bundle identifiers. Third-party builds, forks, or redistributions must rebrand and retain required notices — see [TRADEMARKS.md](TRADEMARKS.md).
- **App Store Releases & Contributions**: Copyright © 2026–2027 Lancet Studio. Pull requests are warmly welcomed under `Apache-2.0` (no CLA required); accepted contributions may be included in both the GitHub open-source edition and official App Store releases — see [CONTRIBUTING.md](CONTRIBUTING.md).
- Third-party notices and attributions are listed in [ThirdPartyNotices.txt](ShutterMap/Resources/ThirdPartyNotices.txt) (`MapDisplayRegions.json` derived data is licensed under ODbL 1.0 and does not affect the application source license).

</details>
