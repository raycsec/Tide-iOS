# 拾流 1.9.1 (74) 本机目录实验版 · 不是正式预发布
**通过的入口**：设置 → 记录备份与恢复 → 从本机备份导入 → 浏览拾流文件夹。无需把备份搬进固定子目录。验证覆盖 iOS 27.3 / 24C64 / arm64 模拟器上的真实导出、根目录/子目录、取消、合并、重启后去重及原件保持不变。**这个测试不等于已在你的 iPhone 验收。**

**尚未通过**：在系统 Files 首次从「我的 iPhone」进入「拾流」选择备份。8 个原验收里 6 项通过、2 项失败：冷启动打开原件、真实导出后经系统 Files 重选，均未进入目录；同设备的独立 Files 对照也未看到目标行。本机浏览走独立路径，不是系统 Files 已修复的证明。旧正式版本不替换。

This test-only artifact, if explicitly built, is unsigned, for registered-device testing with ordinary authorized developer signing. It is **not** an installer, public prerelease or validation of signing/installation. See the adjacent exact SHA256SUMS and Native-evidence.json. Public unsigned Actions artifacts are retained for seven days. No signed assets, credentials, user backups or releases are uploaded.

## Maintainer workflow (dormant)
Both variants require explicit workflow_dispatch on the unique reviewed branch. A push alone does nothing. No default branch modification or signing secrets. Reuse the existing `package.yml` workflow's required string input `build`.
- Exact source: `9e007563ef2e4acc61b3a30bb39d1339e3d97cd8`; evidence: run `53299653524`, artifact `Tide-record-import-273-1`, SHA256 `0096003d1c65865f7e04a80888ee7b199789dabee759b95c2ae6df52a9e8b217`. Missing/expired/mismatched evidence blocks either operation.
- `provider-compare:<exact-source>:53299653524`: one clean iOS 27.3 / 24C64 simulator. Preserve the failing original first, check standalone Files for that same backup after an original failure, then observe whether Apple's Files can see the independent publisher's own literal Publisher.txt using the same container navigation. Record before/after filesystem identities for both apps' simulator containers and synthetic marker digests; no raw paths, device secrets or writes to existing test markers. This distinguishes a general app-folder navigation problem from a recipient-specific one, but does not by itself establish a cause. No original failure is waived; no aggregate acceptance or IPA.
- `test-ipa:<exact-source>:53299653524`: separate, explicitly approved device artifact only. Check out that exact previous revision a second time, build with the unmodified original Release build script and its source checks; verify IPA structure, versions, three arm64 iPhoneOS executables/absence of signatures, CRC and SHA. No main writes, publish action, signing, OTA updates or release acceptance.
