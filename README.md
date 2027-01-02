# ShutterMap｜快门地图

开发者：Lancet Studio｜官网：`https://lancet.studio`｜支持：`support@lancet.studio`｜[App Store](https://apps.apple.com/cn/app/shuttermap/id6798739295)｜[隐私政策](https://lancet.studio/privacy/shuttermap/)

**GPLv3 开源 · 原生 SwiftUI（iPhone / iPad / Mac）· 定位数据完全留在用户设备与个人 iCloud 私有库**

ShutterMap 是适用于 iPhone、iPad 和 Mac 的原生 SwiftUI 摄影定位与轨迹匹配应用。iPhone 负责低功耗后台记录地点与生成 GPX，iPad 和 Mac 可通过用户自己的 iCloud 私有库查看同步轨迹或直接导入外部 GPX，并依据拍摄时间无损写入 JPEG、HEIC/HEIF、MOV/MP4/M4V 与 RAW 旁车 XMP 的 GPS 与作者/版权元数据。

---

## 定位隐私与自查

**Lancet Studio 不收集你的位置记录。** ShutterMap 在设备上根据拍摄时间匹配照片、视频和轨迹，不会把轨迹发送到开发者的服务器，不含广告，不使用第三方统计分析服务。

在「设置 → 保存位置」中可自由选择：

| 保存位置 | 位置记录的去向 |
| --- | --- |
| 本机与 iCloud（默认） | 在设备上保留记录，并在 iCloud 可用时同步到你的个人账户。 |
| 仅本机 | 新记录仅保存在当前设备，停止同步轨迹。此前已同步到 iCloud 的内容不会自动删除。 |
| 仅 iCloud | 记录上传成功后，不再保留本机副本。 |

启用 iCloud 同步时，位置记录写入用户自己的 [CloudKit 私有数据库](https://developer.apple.com/documentation/cloudkit/ckcontainer/privateclouddatabase)，开发者无法在 Apple 开发者后台查看其中的记录。用户可通过 iPhone「设置 → 隐私与安全性 → App 隐私报告」核对网络域名与传感器访问记录，也可直接审计本仓库全部源码。

---

## 核心功能

- **低功耗后台定位与连续记录**：iPhone 支持基于 Core Location 的全天候低功耗定位、定时定位（概略位置维持后台会话并按间隔补采精确点并更新 GPX）与连续高精度记录。
- **跨设备 iCloud 私有同步与 GPX 导入导出**：按天在 Apple 地图查看轨迹折线、起终点与标准 GPX 导出；iPad 与 Mac 支持直接导入外部 GPX。
- **照片无损写回与 RAW 原件保护**：通过 ImageIO 无损源复制写入 GPS、作者、邮箱、网址与版权，不重编码图像；支持常见 RAW（含哈苏 `.3FR`/`.FFF`、DNG、CR2/CR3、NEF、ARW、RAF、ORF、RW2 等），RAW 原文件永不改写（Apple 照片仅更新图库位置，文件系统生成同名 `.xmp` 旁车文件）。
- **视频不转码位置写入与回读校验**：MOV 写入 ISO 6709 坐标，MP4/M4V 写入容器位置元数据，音视频零转码；替换前自动回读校验 GPS、时长、轨道、编码与样本长度，校验失败保留原文件。

---

## 版本渠道说明

- **GitHub 开源社区版（默认 `SHUTTERMAP_CHANNEL=github`）**：基于 GNU GPLv3 开源，免费开放全部功能，无试用期限制、不触发 StoreKit 付费弹窗；使用公开默认命名空间 `org.shuttermap.ShutterMap`，可直接由源码编译与测试。
  - [下载 ShutterMap 1.2.39（macOS 通用无签名 DMG）](https://github.com/LancetStudio/ShutterMap/releases/download/v1.2.39/ShutterMap-1.2.39-macOS-universal-unsigned.dmg) · [SHA-256 校验值](https://github.com/LancetStudio/ShutterMap/releases/download/v1.2.39/SHA256SUMS.txt)
- **App Store 官方发行版**：由唯一著作权人 Lancet Studio 正式签名上架 iPhone、iPad 与 Mac，提供官方自动更新、开箱即用的 Apple iCloud 私有云同步与 14 天全功能免费试用（不自动续费）+ 一次性永久买断，支持恢复购买。

---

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

---

## 许可证与商标声明 / License & Trademarks

[GNU General Public License v3.0 (`GPL-3.0-only`)](LICENSE)

- **商标与品牌边界（GPLv3 第 7(e) 条）**：`GPL-3.0-only` **仅开源源代码**，**不授予**使用 **Lancet Studio** 名称与 Logo、**ShutterMap** 产品名、官方应用图标、商店截图及官方 Bundle ID 的许可；第三方编译、分叉或再分发须替换品牌标识，详见 [TRADEMARKS.md](TRADEMARKS.md)。
- **商店版与外部贡献**：Copyright © 2026–2027 Lancet Studio。Official App Store releases are distributed separately by Lancet Studio as sole copyright holder. External pull requests containing copyrightable code will not be merged into official App Store commercial releases without a separate written Contributor License Agreement (CLA) — see [CONTRIBUTING.md](CONTRIBUTING.md).

第三方数据与公式致谢详见 [ThirdPartyNotices.txt](ShutterMap/Resources/ThirdPartyNotices.txt)（`MapDisplayRegions.json` 衍生数据库遵循 ODbL 1.0，不影响本应用源码许可证）。
