# macshot-custom 定制说明（基于 sw33tLie/macshot，GPL-3.0）

本项目基于 `sw33tLie/macshot`（GPL-3.0）进行路径 A2 深度定制，保留原有录屏/GIF 与截图翻译入口，并通过 GitHub Actions 云端构建 `macshot Offline`（编译期剥离云端上传）。

## 核心定制点

1. **云端免 Xcode 自动化打包**
   - Workflow: `.github/workflows/custom-offline-build.yml`
   - 推送至 `main` 或手动触发即自动使用 `OFFLINE` 条件编译、Ad-hoc 签名并产出 `MacShot-Offline-Custom.dmg` 与 `macshot-Offline-Custom.app.zip`。

2. **本地高精度 OCR 管道与结果窗增强**
   - [VisionOCR+Routing.swift](macshot/Services/VisionOCR+Routing.swift): 对小尺寸/低像素选区自动进行 2x Lanczos 上采样与轻度锐化预处理，提升 Apple Vision 对小号中文与浅色 UI 的识别精度。
   - [VisionOCR.swift](macshot/Services/VisionOCR.swift): 新增 `OCRTextPostprocessor`，支持智能段落合并（取消换行）与全角标点转英文半角标点。
   - [OCRResultController.swift](macshot/UI/Windows/OCRResultController.swift): 底部新增「取消换行」「强制英文标点」「置顶」开关（持久化记住状态）；[AppDelegate.swift](macshot/AppDelegate.swift) 的静默复制模式同步应用上述后处理。

3. **iShot 风格快捷键与贴图增强**
   - [ToolShortcutManager.swift](macshot/Services/ToolShortcutManager.swift): 默认标注单键对齐为 `1` 矩形、`2` 椭圆、`3` 直线、`4` 箭头、`5` 铅笔、`6` 马赛克、`7` 文本、`8` 步骤标注、`9` 高亮、`T` 贴图、`O` OCR、`S` 滚动截图。
   - [PinWindowController.swift](macshot/UI/Windows/PinWindowController.swift) & [AppDelegate.swift](macshot/AppDelegate.swift): 支持双击鼠标左键关闭贴图，菜单栏新增「隐藏 / 显示所有贴图」。

4. **截图晾衣架完整体（边缘悬停 + 双击粘贴 + 全部粘贴）**
   - [ShelfTriggerMonitor.swift](macshot/Services/ShelfTriggerMonitor.swift): 默认启用屏幕左/右边缘中段（垂直 30%–70% 区间）悬停 0.22s 展开晾衣架，并支持按住 `⌥ Option` 贴顶展开（避开顶部菜单栏与浏览器标签页误触）。
   - [HistoryOverlayController.swift](macshot/UI/Windows/HistoryOverlayController.swift): 支持双击（或 `⌘`+单击）直接复制并向原前台应用发送 `⌘V` 粘贴；顶部新增「全部粘贴」（最近最多 20 张依次粘贴）与「统一卡片 / 原比例」切换开关。
