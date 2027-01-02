# 拾流 1.9.1 (75) · 独立测试候选，不是正式版

仅供审阅后手动验证。测试 IPA 不签名、不部署、不建 Release，不包含证书、描述文件、Apple ID、Cookie 或用户备份。此流程不购买签名/构建服务；只有所有者已确认此公共仓库的 runner 与产物在免费范围内才调度，不确定则不运行。不要为验证改动默认分支、打开收费 runner 或卸载现有应用。

- **安装身份延续**：主包 `com.raysec.tide.compat`，分享 `.share`，实时活动 `.activity`；`tide-compat://`；记录 UTI `app.raysec.tide.records` 仅作为 Alternate 打开、保留 Files 分享及原处读取。主程序、分享使用各自独立容器，不增加 App Group、Keychain Group 或其他签名能力。原正式版私有数据不可直接访问。覆盖同一已签名测试应用还要求设备注册/签名方与已装版本兼容；本流程不签名、不保证可安装。
- **源码边界**：仅从指定公开仓库 `raycsec/Tide-iOS` 的 `feature/tide75-unified-restore` 运行已登记的 **Package a built Tide IPA** 工作流。仓库所有者先检查完整差异；候选必须是基线 `710c1448985fb1614ba7b4b4b486d2ab3d665cf7` 的单一直接子提交。选择该分支，必填参数 **build** 使用以下其一，并以刚审阅的实际 **40 位 SHA** 替代占位符。新 dispatch 的第一次尝试才有效；push 不运行此候选。不要将任务放到 main。旧 74 流程不变。
  - `unified75:<SHA>`：Xcode 27.3 (27C47)、iPhoneOS 27.3；从该 SHA 的 Git archive 生成隔离项目，而不是从旧变体产品提交获取应用。核对所有非身份变换的 Git blob、现有 CI/设备构建/隐私/元数据/dSYM/三组件检查，再用新增 Swift 合成测试验证列表、归档及 Cookie。最后重开未签名 IPA 核对身份、版本、路由、Files、三语名称及真机平台。**UI 状态为 not-run。**
  - `unified75-ui:<SHA>`：同上，另外需要该 runner 已注册 iOS Simulator 27.3 (24C64)、arm64、iPhone 18 Pro。全新临时模拟器，仅在其 Documents 写入一份合成记录；真实 UI 预览/取消/合并混合历史、收藏、下载；在日常「下载」检查唯一快照，重复同文件导入新增 0；真实导出，退出重开、再合并导出物后仍只有原快照。读取真实 xcresult 的测试用例、通过/跳过计数、UDID 及系统版本。缺少指定运行时/失败/未执行都不是通过；不下载 runtime 或用别的版本顶替。本 UI 场景不含登录或 Cookie；偏好 Cookie 的合成/冲突等在独立模型测试中验证，不等于已验证实际用户 Cookie、钥匙串迁移或真实设备。
- **证据边界**：只接受匹配运行 SHA 的 `Candidate.json`、`SHA256SUMS`、`Build.txt`、`UI-evidence.json`。候选仅保留 Actions 测试产物 3 天；没有网络发布。runner 或免费额度不可用时停止。即使新 UI 通过也不是系统 Files 冷入口的八项原始验收，旧报告的两个系统 Files 冷入口失败项未在此重跑，不能改记通过；不代表真机、升级或登录凭据迁移已验证。
