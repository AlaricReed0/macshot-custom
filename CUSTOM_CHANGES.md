# MacShot 定制版功能与体验说明书（基于 sw33tLie/macshot，GPL-3.0）

本项目基于 `sw33tLie/macshot`（GPL-3.0）进行深度定制，保留原有录屏/GIF 与截图翻译入口，编译时开启 `OFFLINE` 条件剥离云端上传代码，统一命名为 **MacShot**（Bundle ID: `com.alaricreed.macshot`）。

---

## 1. 应用命名、固定签名与 Sparkle 应用内更新
- **统一命名**：产品名 `MacShot.app`（`MacShot.dmg`），Bundle ID 固定为 `com.alaricreed.macshot`。
- **免二次授权机制**：CI 使用 10 年期固定自签名证书（`MacShot Self-Signed`）进行逐层签名，后续通过应用内更新覆盖安装后，macOS TCC 自动保留「屏幕录制」与「辅助功能」权限。
- **Sparkle 应用内更新**：接入独立 `appcast` 分支（`https://raw.githubusercontent.com/AlaricReed0/macshot-custom/appcast/appcast.xml`）与 EdDSA 签名校验，点击菜单栏 **「检查更新...」** 即可自动检测、下载、校验并重启升级。

## 2. 全局与选区快捷键（对齐 iShot / Snipaste 习惯）
- **全局热键**（[HotkeyManager.swift](macshot/Services/HotkeyManager.swift)）：
  - `F1`：区域截图（不再要求组合键）。
  - 全局 `pinFromClipboard` 默认留空，避免抢占选区大头针的 `F3`。
- **选区标注与动作单键**（[ToolShortcutManager.swift](macshot/Services/ToolShortcutManager.swift)、[OverlayView.swift](macshot/UI/Overlay/OverlayView.swift)）：
  - `1` 矩形、`2` 椭圆、`3` 直线、`4` 箭头、`5` 铅笔、`6` 马赛克、`7` 文本、`8` 步骤标注、`9` 高亮
  - `F3`：截图选区时**大头针原位固定**（Pin）
  - `O`：本地 OCR & 二维码识别
  - `S`：滚动长截图
  - `Enter` 存入剪贴板、`Space` 保存文件

## 3. 贴图与自身窗口截图
- **原位固定**（[PinWindowController.swift](macshot/UI/Windows/PinWindowController.swift)）：默认行为由屏幕居中改为 `.captureLocation`（原位固定），双屏场景下在对应屏幕原选区位置悬浮。
- **贴图增强**：支持双击左键关闭贴图；菜单栏新增 **「隐藏 / 显示所有贴图」**。
- **自身窗口可截图**（[AppDelegate.swift](macshot/AppDelegate.swift)）：移除截图前的 `stashBackgroundWindows()`，打开 MacShot 设置窗口、OCR 窗口、贴图窗口时可直接对其截图。

## 4. 本地高精度 OCR 管道与结果窗
- **2x 预处理**（[VisionOCR+Routing.swift](macshot/Services/VisionOCR+Routing.swift)）：小尺寸/低像素选区自动进行 2x Lanczos 上采样与轻度锐化后送入 Apple `Vision`。
- **结果窗增强**（[OCRResultController.swift](macshot/UI/Windows/OCRResultController.swift)、[VisionOCR.swift](macshot/Services/VisionOCR.swift)）：底部新增 **「取消换行」「强制英文标点」「置顶」** 持久化开关；静默拷贝模式同步生效。

## 5. 「截图晾衣架」与「历史存档」分离
- **可视化设置**（[SettingsWindowController.swift](macshot/UI/Windows/SettingsWindowController.swift) →「设置 → 捕获 → 截图晾衣架」）：
  - **触发方式**：屏幕左/右外边缘悬停（或按住 `⌥` 贴顶）、屏幕顶部居中悬停、仅左边缘、仅右边缘、仅快捷键 `⌘⇧H`。
  - **触发区域长度**：`10% – 80%` 滑块调节；**悬停延迟**：`0.05s / 0.12s / 0.25s`。
  - **最多展示数量**：`1 – 50` 张（默认 `15` 张）。
- **多屏精准弹出与防拼缝**（[ShelfTriggerMonitor.swift](macshot/Services/ShelfTriggerMonitor.swift)、[HistoryOverlayController.swift](macshot/UI/Windows/HistoryOverlayController.swift)）：自动跳过主副屏相邻内部拼缝，在触发鼠标所在的对应屏幕顶部滑出。
- **清空晾衣架 ≠ 删除原图**：
  - 晾衣架视图点清空，仅清空当前晾衣架队列，底层原图完整保留在历史存档中；
  - 右键区分 **「从晾衣架移出（保留原图）」** 与 **「彻底删除文件」**；
  - 左上角提供 **「历史存档 / 返回晾衣架」** 与 **「存档目录」** 快捷入口；
  - 支持双击（或 `⌘`+单击）粘贴、以及 **「全部粘贴」**（带辅助功能权限校验与 0.38s/张稳定间隔）。

## 6. 滚动长截图（手动 + 指引方向自动滚动 + 跨边界修复）
- **多屏 Overlay 排除顺序修复**（[AppDelegate.swift](macshot/AppDelegate.swift)、[ScrollCaptureController.swift](macshot/Capture/ScrollCaptureController.swift)）：固定优先排除当前屏幕的 `OverlayWindow`，避免副屏截到遮罩层。
- **微信等窗口超边界支持**：选区接近或超出目标窗口边缘时，按最大重叠面积定位目标窗口，并将滚轮光标定位在选区与窗口内容区的交集中心。
- **显式方向指引 + 强锁轴**（[ScrollCaptureStitcher.swift](macshot/Capture/ScrollCaptureStitcher.swift)、[ScrollCaptureHUDView.swift](macshot/UI/Overlay/ScrollCaptureHUDView.swift)）：
  - 开启自动滚动后，HUD 明确提示 **「请按 ↑↓←→ 或轻滑滚轮指引滚动方向」**，不再盲目默认向上乱滚；
  - 收到指引后调用 `forceAxis` 强锁竖向或横向（杜绝竖向微信聊天被横着拼接），并支持在自动滚动过程中按 `↑↓←→` 实时调整方向。
