# 拾流的 App 群组

主应用和分享扩展通过同一个容器交接下载。分享窗口在系统接手传输后关闭，不发送启动或进度通知。实时活动通过 ActivityKit 接收数据，无需这个容器。

| 目标 | Bundle ID | 权限声明 |
| --- | --- | --- |
| 拾流 | `app.raysec.tide` | `Tide.entitlements` |
| 用拾流下载 | `app.raysec.tide.share` | `TideShare.entitlements` |
| 拾流进度 | `app.raysec.tide.activity` | 无 App 群组 |

## 在 Feather 中核对

1. 打开当前证书的详情，查看描述文件中的授权。检查 `com.apple.security.application-groups` 数组是否包含 `group.app.raysec.tide`。签名团队必须已在 Apple 开发者后台注册该群组并分配给主应用和分享扩展。两项签名都需匹配各自的 Bundle ID 和有效描述文件。
2. GitHub Actions 的 `Tide-unsigned` 是未签名原包。`Tide-Resign` 包含单独的 `Tide-Resign.ipa`，构建机使用本地临时签名写入了两项目标的权限声明，便于重签工具读取。两个版本都需要用自己的有效签名才能安装。保留两个扩展。
3. `Tide-AppGroup.plist` 和两份 `.entitlements` 都是群组声明，内容相同。「高级 → 自定义 → 授权（BETA）」可选取这些格式。它们不包含团队和应用身份，不能当作完整的签名授权直接覆盖。Feather 2.10.1 选取自定义文件会禁用自动合并，其合并逻辑也不逐一匹配扩展。工具不能配置各目标时，请用支持独立描述文件的签名流程，或在 Xcode 中为两个目标分别启用 App Groups。
4. 安装后在「设置 → 权限管理 → 分享扩展」核对主应用的容器状态，再从其他应用分享链接试一次。分享窗口的实际交接情况取决于扩展自身的授权。相册权限单独由系统管理。

没有该群组权限时，请保持分享窗口打开直到保存完成。需要后台传输时，在分享窗口的说明按钮里选择「复制原链接」，自行打开拾流粘贴并重新选择。允许通知只会开启下载完成或出错提醒。

[Apple 的 App Groups 说明](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.application-groups) · [描述文件和签名权限](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles) · [Feather 的文件选择器](https://github.com/claration/Feather/blob/v2.10.1/Feather/Views/Signing/SigningEntitlementsView.swift) · [Feather 的合并逻辑](https://github.com/claration/Feather/blob/v2.10.1/Feather/Utilities/Handlers/SigningHandler.swift)
