# KimiCodeBar 领域词汇表

## 账号与凭证

### Kimi 账号（KimiAccount）

一个 Kimi 账号 = 一份凭证（`AccountCredential`：OAuth token 对，或 API Key）+ 用户别名 + 可选的账号唯一标识 + 提供方（`AccountProvider`，目前只有 `kimi`）。Bar 在「设置 → 账号管理」中统一管理全部账号，添加时由用户选择授权登录（浏览器 OAuth）或 API Key 登录。

凭证文件（`~/Library/Application Support/KimiCodeBar/credentials.json`，DEV 版为 `KimiCodeBarDev/credentials.json`，两边账号池完全隔离）只认新格式（provider + credential 结构）；旧版单 token 格式按无账号处理，不做迁移，用户升级后重新登录即可。

**扩展路径**：未来接入其它提供方（如 DeepSeek 余额监测）时，给 `AccountProvider` 加 case，在 `refreshAllAccounts` 的刷新任务组里按 provider 分派对应的查询服务，设置页与面板卡片按 provider 渲染即可。

### 加油包余额（自动显示）

加油包按账号归属，面板中是否展示完全由接口返回的开通状态自动决定：`BoosterWallet.isEnabled`（官方后台已开通加油包）为真时，对应账号才显示加油包余额（单账号出独立卡片，多账号在账号卡片内出一行）；未开通则不占位，无任何手动开关。

### 主账号（Primary Account）

Bar 面板中用于展示配额的账号。只影响 Bar 自己的 UI 展示。已有功能：账号列表中「设为主账号」。

### 凭证隔离原则

对 Kimi 账号，Bar 的授权、刷新、删除只操作 Bar 自己的凭证文件（`~/Library/Application Support/KimiCodeBar/credentials.json`，DEV 版为 `KimiCodeBarDev/credentials.json`），不读写 `~/.kimi-code/credentials/kimi-code.json` 等 Kimi Code 客户端登录凭证，避免 refresh_token 服务端轮换导致互相失效。Codex、WorkBuddy 等其他平台按其各自的适配器只读或切换本机登录态。

### 面板显示（isVisible）

`KimiAccount.isVisible` 控制该账号是否在主面板卡片列表中展示（默认 `true`，持久化在 Bar 的 `credentials.json`）。隐藏只影响主面板展示，在「设置 → 账号管理」中仍保留并可随时重新开启；面板只按可见账号的数量和平台决定单账号大卡片、折叠卡包或紧凑卡片。

### 本机消耗量持续累加原则

「Kimi Code 本机消耗量」卡片基于本地 `wire.jsonl` 的 `usage.record` 增量扫描并持久化到账本（`scan-state.json`）持续累加。已计入 `daysByKey` 的历史 Token **只增不减**：源会话文件日后被删除或清理时不扣减历史消耗，以反映用户尽可能真实的累计消耗；清理 `offsets` 只是释放文件偏移索引，不得删除对应日用量（仅在检测到文件截断/重建异常时做整体全量重建）。
