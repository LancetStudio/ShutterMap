# ShutterMap 安全与发布规则

## 发布渠道边界

- **GitHub 开源渠道（`SHUTTERMAP_CHANNEL=github`）**：公开源码遵循 `GPL-3.0-only`，默认不包含签名 Team ID、私有发布配置或 StoreKit 付费弹窗。
- **App Store 官方渠道（`SHUTTERMAP_CHANNEL=appstore`）**：仅由 Lancet Studio 在本机通过未入库的 `Config/LocalSigning.xcconfig` 配置签名与官方发布标识后，经 Release Archive 上传 App Store / TestFlight。
- 严禁向公开仓库提交私钥（`.p8`/`.p12`/`.pem`/`.key`）、本地签名覆写文件（`Config/LocalSigning.xcconfig`）、自动化发布配置或运营敏感材料。

## 安全问题报告

请将漏洞或疑似安全问题发送到 `support@lancet.studio`，不要在公开 Issue 中披露未修复漏洞。报告应包含受影响版本、平台与复现步骤；请勿附带任何个人位置轨迹或照片数据。

## 官方 App Store 每次正式发布前

1. 使用 Release Archive（`SHUTTERMAP_CHANNEL=appstore`），不从 DerivedData 或 Debug 目录取包。
2. 运行 `SHUTTERMAP_CHANNEL=appstore zsh Scripts/verify-release-security.sh`；如有导出的 `.app`，将路径作为参数再次运行。
3. 检查正式包中没有 `.swift`、`.storekit`、私钥或测试资源。
4. 确认 Release 未启用 `get-task-allow`，推送和 iCloud 使用 Production 环境。
5. 在 App Store Sandbox / TestFlight 验证购买、恢复购买、离线留存与退款撤销边界。

## 授权留存与正版体验原则

官方 App Store 版的永久购买授权仅接受 StoreKit 验证通过、Bundle ID 与商品 ID 匹配、类型为非消耗型且未撤销的交易，并在验证后写入本机不可同步、ThisDeviceOnly Keychain（绑定排除备份的随机安装 ID），不依赖自建激活服务器，不收集 Apple 账户或付款信息。正常重启、离线、升级与切换商店账户不干扰正版用户连续使用；仅显式点击“恢复购买”时调用 `AppStore.sync()`。
