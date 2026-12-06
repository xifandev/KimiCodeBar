# KimiCodeBar 交互规范

## 代码提交规范

- 完成修改后，尤其是改动较多、涉及关键功能 / UI 重构 / bug 修复时，Agent 应直接执行 `git commit` 到本地，无需询问用户确认；**但不自动 `git push`，推送由用户控制**。
- 本地提交保持密集是为了随时能快速回滚。提交后告知未推送提交数（`git log @{u}..HEAD --oneline | wc -l`），累积到 10 个及以上时主动建议「是否推送到 GitHub？」，用户同意或明确说「推一下」后才执行 `git push`。
- 暂存时只加与本次修改相关的改动，不要把工作区中无关的未提交改动一并提交。
- Commit message 使用中文，标题和正文都用中文，避免中英文混用。

## 平台规范优先

实现任何涉及系统组件、框架 API 或平台特定行为的功能前，先阅读对应系统的官方文档 / Human Interface Guidelines / API Reference，确认推荐用法。

> 案例：主题切换不要对 `MenuBarExtra` 内容视图使用 `.preferredColorScheme()`，这会触发 SwiftUI 运行时警告 `Publishing changes from within view updates is not allowed`。应通过 `NSApplication.shared.appearance` 控制应用整体外观，让 `NSColor` 动态配色自动适配。

## 渠道图标规范

新增渠道 / 服务平台时，面板与设置页显示的品牌图标按以下顺序取材：

1. **优先取该平台官网的官方图标**，不要自己手绘近似图形。官网必然提供 favicon / apple-touch-icon / logo 资源：
   - 先抓首页 HTML 里的 `<link rel="icon" | "shortcut icon" | "apple-touch-icon" href="...">`，这些是官方明确声明的图标资源。
   - 常见兜底路径：`/favicon.ico`、`/apple-touch-icon.png`、`/assets/logo/*.png`。
2. **深浅模式都要可见**：纯黑 / 纯白单色图标在深色或浅色面板上会看不见，优先挑彩色渐变或带底色的版本（如 `apple-touch-icon`）。挑不到时再考虑给单色图标加品牌色底板。
3. **必须做圆角处理**：官网图标多为直角矩形，直接用会与本 App 的圆角卡片语言冲突，显得生硬。处理方式见下方脚本。
4. 落到 `macOS/KimiCodeBar/Assets.xcassets/<provider>-logo.imageset/`，文件名统一 `<provider>-logo.png`，`Contents.json` 用 1x/2x/3x 三档（只提供 1x 文件即可，Xcode 自动放大）。

> 案例：MiniMax Code 首版用手绘近似图形，观感粗糙；AStudio 的星星图形与「积分」语义混淆。均已换成官网图标（`agent.minimax.cn/assets/logo/apple-touch_v2.png`、`agent.xfyun.cn/agentbuilder/agent-icon.ico`）。

### 图标处理脚本（下载 + 转 PNG + 圆角）

ICO 格式 Xcode 不直接支持，需先转 PNG；直角图标统一加圆角（半径约为边长的 22%，对齐 iOS 图标观感）：

```bash
# 1. 下载（先用 curl -s <首页> | grep -oiE '<link[^>]*icon[^>]*>' 找官方声明的地址）
curl -sL -o /tmp/raw-icon "<图标 URL>"

# 2. 转 PNG + 缩放到 256（sips 为 macOS 自带）
sips -s format png -z 256 256 /tmp/raw-icon --out /tmp/icon-256.png

# 3. 加圆角（保留透明通道，四角裁成圆弧）
python3 - <<'PY'
from PIL import Image, ImageDraw
src, dst, size, ratio = '/tmp/icon-256.png', '<imageset>/<provider>-logo.png', 256, 0.22
im = Image.open(src).convert('RGBA').resize((size, size), Image.LANCZOS)
mask = Image.new('L', (size * 4, size * 4), 0)          # 4 倍超采样抗锯齿
ImageDraw.Draw(mask).rounded_rectangle(
    (0, 0, size * 4 - 1, size * 4 - 1), radius=int(size * 4 * ratio), fill=255)
im.putalpha(mask.resize((size, size), Image.LANCZOS))
im.save(dst)
PY
```

处理后用 `Read` 工具看一眼成品确认圆角与底色符合预期，再接入 `AccountProvider.logoImageName`。

## Kimi CLI 命令参考

涉及 `kimi` 命令的改动前，必须先查阅官方文档确认命令的真实行为与参数，不要凭猜测实现：

- 命令参考：https://moonshotai.github.io/kimi-code/zh/reference/kimi-command.html
- 本地服务还会挂载 `GET /openapi.json`（REST 路由文档）与 `GET /asyncapi.json`（WebSocket 协议文档），需要接口细节时优先从运行中的实例拉取。

## 构建验证规范

- 写完代码后只做临时编译验证（`xcodebuild build` 确认编译通过）。
- Debug/Release 已分叉（独立 Bundle ID、Debug 带 DEV 角标），本地产物与正式安装版完全隔离，**不需要清理临时构建产物**。
- 不需要运行测试，也不做自动化 UI 验证——界面效果由维护者实际查看确认，构建通过不代表视觉验证。
- **构建 Dev 版（Debug）前先检测并退出正在运行的 Dev 进程**：`pgrep -x "KimiCodeBar Dev"` 命中时，先 `osascript -e 'tell application "KimiCodeBar Dev" to quit'` 优雅退出并确认进程消失，再执行构建；优雅退出无效时才 `pkill -x "KimiCodeBar Dev"`（Dev 为本地调试进程，凭据已实时落盘，退出不丢数据）。原因：macOS 下构建不会替换内存中的旧进程，再点 Launchpad/图标只会激活旧进程，维护者会误以为新代码没生效。
- **Dev 版构建完成后自动启动新产物**：`open` DerivedData 下 `Build/Products/Debug/KimiCodeBar Dev.app` 的实际路径，免去维护者手动打开。上一条已确保旧进程退出，故启动的必然是新二进制；启动后 App 驻留菜单栏，维护者点菜单栏图标打开面板即可。
- **代码没变就不重复构建**：工作区干净且所有源文件修改时间早于产物主二进制链接时间（`stat` 查看 `Contents/MacOS/` 下主可执行文件）时，现有产物即最新代码，直接让维护者启动即可。Dev 版悬停 DEV 角标的气泡会显示编译时间，可供维护者核对运行的是哪次构建。

## 可点击元素反馈规范

所有可点击的 UI 元素必须同时满足：

1. **鼠标悬停时显示手型光标（pointingHand）**
   - 使用自定义 `.cursor(.pointingHand)` 扩展实现。
   - 即使是系统原生按钮（如 `.borderedProminent`）也需要显式添加。

2. **鼠标悬停时提供高亮反馈**
   - 改变背景色或前景色，让用户明确感知元素可点击。
   - 推荐：背景从 `Color.white.opacity(0.08)` 提升到 `Color.white.opacity(0.14)`，前景从 `.kimiTextSecondary` 提升到 `.kimiTextPrimary`。
   - 使用 `@State private var isHoveredXXX` 配合 `.onHover { isHoveredXXX = $0 }` 实现。

新增可点击元素时检查：

- [ ] 是否添加了 `.cursor(.pointingHand)`？
- [ ] 是否添加了 `@State isHovered` 状态？
- [ ] 是否在 `.onHover` 中改变背景/前景色？
- [ ] 禁用状态下是否移除了手型光标并降低视觉权重？

## 本地化规范（中 / 英双语）

App 支持应用内语言切换（跟随系统 / 中文 / English），机制见 `macOS/KimiCodeBar/LanguageManager.swift`：

- **中文字面量即本地化 key**，英文翻译维护在 `macOS/KimiCodeBar/Localizable.xcstrings`（String Catalog，编译进 `en.lproj`）。查不到译文时回退中文，界面不会出空白。
- 新增用户可见文案时：
  - `Text("中文")` 一律写成 `LText("中文")`（自观察包装，语言切换自动重渲染）。
  - String 类型场景（组件 title 参数、枚举 displayName 等）用 `languageManager.tr("中文")`（View 内需有 `@StateObject private var languageManager = LanguageManager.shared`）或静态 `LanguageManager.tr("中文")`。
  - 插值用 `%@`（多个用 `%1$@`/`%2$@`），字面量 `%` 写 `%%`。
  - 同时在 `Localizable.xcstrings` 补上 `en` 翻译，术语与已有条目保持一致（如 加油包 Booster Pack、归档 Archive）。
- 品牌名（Kimi / KimiCodeBar / Kimi Web）、菜单栏图形样式的 `7D`/`5H`/`月` 标注不做本地化。

## 版本号管理

- App 版本读取 `macOS/KimiCodeBar/Info.plist` 的 `CFBundleShortVersionString`，代码中通过 `Bundle.main.infoDictionary?["CFBundleShortVersionString"]` 读取。
- `Info.plist` 中的 `CFBundleShortVersionString` 已改为引用 `$(MARKETING_VERSION)`，`CFBundleVersion` 已改为引用 `$(CURRENT_PROJECT_VERSION)`。
- 发版前修改 `macOS/KimiCodeBar.xcodeproj/project.pbxproj`，将 `MARKETING_VERSION` 与 `CURRENT_PROJECT_VERSION` 设为**统一的版本号**，例如都改为 `1.3.1`。Sparkle 自动更新会按该版本号判断是否需要更新，因此每次发版必须严格递增。
- GitHub Release tag 使用 `v{VERSION}` 格式，例如 `v1.0.0`。
- App 内「查看更新」跳转到 `https://github.com/xifandev/KimiCodeBar/releases/`。

## Release Notes 规范

- 不依赖 GitHub 自动生成的 Release Notes。
- 每个版本整理 3~5 条核心更新点，由维护者复制到 GitHub Release body。
- 一句话一条，不写细节堆砌，不写「修复了若干 bug」这类空话。
- **只写用户可见、可感知的更新点**：如功能新增、UI 交互优化、bug 修复。不写仓库内部维护项，如 CI 流程调整、文件命名规范、版本号管理方式等。

### 示例（v1.1.1）

```markdown
## v1.1.1 更新内容

- 集成 Sparkle 自动更新框架（测试版），支持后台静默下载与 GitHub Releases 手动下载兜底。
- 适配 Kimi Code 0.28，Kimi Web 状态检测改为本地端口探测，启停逻辑同步更新。
- 优化底部版本卡片交互：悬停高亮、手型光标，点击直达 CLI 更新日志与 App Release。
- 修复加油包未启用时余额误显示估算金额的问题。
- 新增英文 README，官网支持中英文切换。
```

## 发版流程

Agent 执行发版时，按以下顺序操作：

1. **更新版本号**：修改 `macOS/KimiCodeBar.xcodeproj/project.pbxproj`，将 `MARKETING_VERSION` 与 `CURRENT_PROJECT_VERSION` 设为统一的新版本号（例如 `1.3.6`）。
2. **更新更新日志**：修改 `CHANGELOG.md`，在顶部写入 `## v{VERSION} 更新内容` 及 3~5 条核心更新点（格式见「Release Notes 规范」）。
3. **提交并打 tag**：`git add` 相关文件，`git commit`，然后 `git tag v{VERSION}`，`git push origin main v{VERSION}`。
4. **监控 GitHub Actions**：确认 `Build and Release` workflow 全部步骤成功。
5. **验证产物**：下载 DMG 与 Sparkle zip，执行 `codesign -vvv --deep --strict`、`spctl -a -t exec -vv`、`xcrun stapler validate` 确认通过。
6. **清理旧版本**：删除不再需要的历史 Release 与 tag（仅保留最新版本及必要历史版本）。
