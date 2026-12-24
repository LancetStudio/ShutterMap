# ShutterMap 快门地图

**定位隐私说明 · 1.2.36**　[App Store](https://apps.apple.com/cn/app/shuttermap/id6798739295) · [隐私政策 / Privacy Policy](https://lancet.studio/privacy/shuttermap/) · [English](#location-privacy)

**Lancet Studio 不收集你的位置记录。** ShutterMap 在设备上根据拍摄时间匹配照片、视频和轨迹，不会把轨迹发送到开发者的服务器。

## 轨迹保存在哪里？

在 ShutterMap 的「设置 → 保存位置」中，可以选择以下三种方式。

| 保存位置 | 位置记录的去向 |
| --- | --- |
| 本机与 iCloud（默认） | 在设备上保留记录，并在 iCloud 可用时同步到你的账户。 |
| 仅本机 | 新记录保存在当前设备，停止同步轨迹。此前已同步到 iCloud 的内容不会自动删除。 |
| 仅 iCloud | 记录上传成功后，不再保留本机副本。 |

启用 iCloud 同步时，位置记录写入你的 [CloudKit 私有数据库](https://developer.apple.com/documentation/cloudkit/ckcontainer/privateclouddatabase)。开发者无法在 Apple 开发者后台查看其中的记录。生成的 GPX 文件可保存在你的 iCloud 云盘中。

**分享前请检查文件。** ShutterMap 导出的 GPX 文件包含坐标和时间。分享写入了位置的照片或视频时，接收者也可能看到拍摄地点。

## 什么时候会访问位置和照片？

在 iPhone 上开启轨迹记录并授予相应权限后，ShutterMap 可以在后台获取位置。从「照片」选择媒体或将地点写回图库时，App 会按需请求读取或写入权限。

## 如何在 iPhone 上核对？

1. 在 iPhone 上打开「设置 → 隐私与安全性 → App 隐私报告」，启用报告。
2. 使用 ShutterMap 记录一次位置、查看轨迹地图，或选择照片进行匹配。
3. 返回报告，在「数据与传感器访问」中查看位置和照片的访问时间，在「App 网络活动」中查看 ShutterMap 联系过的域名。

[Apple 的 App 隐私报告](https://support.apple.com/zh-cn/102188)从启用后开始记录，最多显示过去 7 天的活动。报告列出联系过的域名，不显示传输内容。即使选择「仅本机」，加载 Apple 地图仍可能联网。系统备份和 iCloud 照片由设备设置单独控制。

ShutterMap 不含广告，不使用第三方分析服务。App 隐私清单声明不跟踪用户，未列出收集的数据类型。

## Location privacy

**Lancet Studio does not collect your location history.** ShutterMap matches photos and videos to your route on your device. It does not send your tracks to our servers.

Under **Settings → Storage**, the default is **This Device & iCloud**. Choose **On This Device** to stop syncing tracks. The app saves new tracks locally. Existing iCloud records are not deleted. **iCloud Only** removes the local copy after a successful upload.

Synced locations go to your private CloudKit database. Developers cannot view those records in the Apple developer portal. GPX files may be saved in your iCloud Drive. Before sharing a GPX file or geotagged media, check which locations it contains.

With your permission, ShutterMap can access your location in the background while recording on iPhone. It requests access to Photos as needed to read or update the items you select.

To check access on iPhone, enable **Settings → Privacy & Security → [App Privacy Report](https://support.apple.com/en-us/102188)**. After using ShutterMap, check when it accessed your location or photos and which domains it contacted. The report does not show the contents of network traffic. Apple Maps may use the network in any storage mode. Device backups and iCloud Photos have separate settings.

ShutterMap has no ads or third-party analytics. Its privacy manifest declares no tracking and lists no collected data types.

---

[联系 Lancet Studio](mailto:support@lancet.studio) · 反馈问题时，请勿附上真实轨迹或含有位置的照片。

本仓库仅提供隐私说明。ShutterMap 为闭源软件。

© 2026 Lancet Studio. All rights reserved.
