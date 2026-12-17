<div align="right">

**中文** | [English](./README_EN.md)

</div>

<h1 align="center">Zcreen</h1>

<p align="center">
  <strong>插上显示器，窗口自动回到上次的位置。</strong><br/>
  零第三方依赖的原生 Swift macOS 菜单栏多屏窗口管理工具。
</p>

<p align="center">
  <a href="https://github.com/chdendi/Zcreen/actions/workflows/test.yml">
    <img src="https://github.com/chdendi/Zcreen/actions/workflows/test.yml/badge.svg" alt="Tests">
  </a>
  <a href="https://github.com/chdendi/Zcreen/releases/latest">
    <img src="https://img.shields.io/github/v/release/chdendi/Zcreen?style=flat&color=blue" alt="Latest Release">
  </a>
  <img src="https://img.shields.io/badge/platform-macOS%2013%2B%20(Universal)-lightgrey?style=flat" alt="Platform">
  <img src="https://img.shields.io/badge/dependencies-0-2ea44f?style=flat" alt="Zero Dependencies">
  <a href="./LICENSE">
    <img src="https://img.shields.io/badge/license-MIT-green?style=flat" alt="License: MIT">
  </a>
</p>

<p align="center">
  <a href="https://github.com/chdendi/Zcreen/releases/latest"><strong>⬇️ 下载最新版 DMG（Apple 签名公证 · Apple Silicon & Intel）</strong></a>
</p>

<!-- 📸 建议补充两张实拍素材（放到 docs/img/ 后取消下方注释）：
<p align="center">
  <img src="docs/img/snap-bar-demo.gif" alt="Zcreen Snap Bar 拖拽吸附演示" width="760" />
</p>
<p align="center">
  <img src="docs/img/menu-bar-panel.png" alt="Zcreen 菜单栏面板截图" width="420" />
</p>
-->

---

## 核心能力

| 能力 | 说明 |
|------|------|
| **多屏布局记忆与恢复** | 按物理显示器组合保存窗口位置，支持竖屏、不同分辨率和上下排列 |
| **历史与撤销** | 用 **History** 预览并恢复旧布局，或用 **Undo** 撤回最近一次排窗 |
| **应用规则** | 从 **Rules…** 查看目标屏幕和当前匹配的应用，再决定是否应用 |
| **Snap Bar 拖拽分屏** | 拖拽窗口时屏幕顶部自动弹出布局条，松手吸附 **Full / Padded (80%) / ½ / ⅓ / ¼**；竖屏自动切换纵向分割，相邻窗口保留 6pt 智能间隙 |
| **Caffeinate 防息屏** | 菜单栏可选择 1h / 2h / 4h 防止息屏，或选择 **∞** 持续到点击 **Stop** 或退出 Zcreen |
| **低磁盘空间警示** | Home 所在本地卷可用空间严格低于 **10%** 时显示容量警示（仅提示，不扫盘、不清理） |
| **一键日志反馈** | 菜单点击 `Feedback`（或连续点击左上角 Zcreen 图标 5 次）生成邮件草稿，日志默认不附带，由你检查后自行发送 |

---

## 工程亮点与可靠性设计

- **纯 Swift 零第三方依赖**：基于 Swift Package Manager 构建（SwiftUI + AppKit + Accessibility API），直接编译 `arm64 + x86_64` Universal Binary 并经 Apple Developer ID 签名与 Apple Notarization 公证发布。
- **休眠/重配置防脏写保护**：屏幕插拔与唤醒瞬间常伴随窗口漏报；Zcreen 采用多轮恢复重试与不完整恢复守卫，防止过渡态覆盖有效快照；对无响应 App 自动启用 `unresponsiveUntil` 退避，避免单个卡死进程拖慢主线程 AX 枚举。
- **严格验签的原子自动更新**：`UpdateInstaller` 在替换 `.app` 前校验 Bundle ID 与当前应用的 Developer ID 签名团队（`SecRequirement` + `SecStaticCodeCheckValidity` 全架构严格校验），暂存校验通过后才交换应用，并等待新版确认启动。
- **可测性优先**：核心编排、坐标换算、窗口匹配、重试恢复、电源/磁盘监控与更新器均通过依赖注入解耦，在 `macos-15` CI 上持续验证。

```mermaid
flowchart LR
    EVT["显示器插拔 / 休眠唤醒<br/>(ScreenDetector + PowerStateMonitor)"]
    ORCH["Orchestrator<br/>防抖 · 重配置守卫 · 定时快照"]
    WM["WindowManager (AXUIElement)<br/>无响应 App 退避 · 完整度检测"]
    MATCH["WindowMatcher + CoordinateConverter<br/>UUID / 硬件指纹 + 跨屏坐标换算"]
    STORE["LayoutSnapshotStore<br/>按屏幕组合持久化快照"]
    UPD["AutoUpdater + UpdateInstaller<br/>SecRequirement 严格验签原子替换"]

    EVT --> ORCH
    ORCH --> WM --> MATCH --> STORE
    ORCH -.-> UPD
```

---

## 安装与使用

### 直接下载（推荐）

从 [GitHub Releases](https://github.com/chdendi/Zcreen/releases/latest) 下载已公证 DMG → 拖入 `Applications` → 启动并授予「辅助功能」权限即可。

### 保存、恢复与撤销

- 自动切换屏幕组合时，先恢复当前组合的记录。没有对应记录的窗口（包括首次使用该组合时），会从其他组合由新到旧查找，按仍连接的同一台显示器上的相对位置和大小排布。应用规则仍决定目标屏。手动 **Restore** 和历史恢复只使用所选组合。
- 点击 **Save Layout** 保存当前屏幕组合的布局。保存成功后，之前的恢复与规则重试会停止。屏幕切换、休眠或唤醒尚未稳定时请稍后再试。
- **Restore** 恢复当前记录。面板分别显示已确认、未确认、未匹配和应用未运行的窗口数，规则移动请求另计。**Retry Unconfirmed** 只复查有原窗口身份的未确认项。窗口已被挪动时会跳过。Zcreen 不会代你启动已关闭的应用。
- **Undo** 撤销本次运行中最近一次吸附、布局恢复或规则移动（包括应用启动时的自动排窗）。仅在原窗口未最小化、当前位置与实际落点相差不超过 2pt 时执行。没有移动窗口的操作会保留上一次撤销记录。屏幕变化、休眠或手动保存会清空撤销记录。
- **Previous** 直接恢复前一个不同的版本。**History** 显示当前屏幕组合的历史缩略图、保存时间和窗口数。选择旧版本会先归档当前记录。撤销只移动窗口，切换保存版本请使用历史。
- 首次打开 **Config File** 只创建含版本号的空配置。可参照 [配置示例](./config-example.json) 添加规则。按顺序使用第一条目标屏在线的匹配规则，应用标识和名称任一命中即可。相同屏幕数量只能配置一个 profile。手动 **Restore** 遇到空记录不会移动窗口，可打开 **Rules…** 预览后选择 **Apply Rules**。

### 源码构建

```bash
git clone https://github.com/chdendi/Zcreen.git && cd Zcreen
make install
```

- **系统要求**：macOS 13+（Ventura），Apple Silicon 或 Intel，辅助功能权限。
- **测试命令**：`swift test`

---

<details>
<summary><strong>Snap Bar 布局说明、自动更新细节与常见问题（点击展开）</strong></summary>

### Snap Bar 布局

拖动窗口标题栏，悬停在布局格上可预览落点。松手时以指针所在格为准。按 Esc 或在格外松手可取消吸附。

| 布局 | 说明 |
|------|------|
| **Full** | 全屏 |
| **Padded** | 80% 居中，四周留白 |
| **½** | 左右分屏，拖到对应侧选择 |
| **⅓** | 三等分：左 / 中 / 右 |
| **¼** | 四象限：左上 / 右上 / 左下 / 右下 |

### 自动更新与日志反馈

- **自动更新** 每次成功检查后间隔 24 小时，失败后从 1 分钟起逐步延长到 1 小时。可以点击 **Check for Updates** 手动检查。安装前会重新核验目标版本、Bundle ID 和签名团队。临时签名的源码构建需手动下载。
- **更新恢复** 在同一卷上交换应用，新版确认启动后将上一版留在应用旁的 `.ZcreenUpdate-*/Previous.app`。如果新版启动失败且已停止，安装器会核验后尝试恢复原版。若无法确认进程已退出或原包身份，会保留现场并记录错误。此时请保留隐藏目录内的恢复副本，查看 **Logs**。从旧版升级到本版时仍由旧版安装器执行。
- **反馈** 打开 **Feedback**，或连续点击左上角图标 5 次（间隔不超过 2 秒）。日志需要主动勾选，最多附带近两天的 4 MiB 日志。应用名、显示器信息及旧版记录的窗口标题可能出现在日志中。可在邮件草稿中检查附件，没有邮件客户端时用 **Open Package** 取回 ZIP。新建反馈包时会清理超过 7 天的旧反馈包。
- **文件位置** 日志位于 `~/Library/Logs/Zcreen/`，配置与快照位于 `~/.config/zcreen/`。快照包含窗口标题，请谨慎分享。

### 常见问题

| 问题 | 解决 |
|------|------|
| 需要辅助功能权限 | 系统设置 → 隐私与安全性 → 辅助功能 → 添加 Zcreen |
| 重新构建后权限失效 | 本地重编产生新签名，需在辅助功能列表中重新勾选 |
| Snap Bar 不弹出 | 确认辅助功能权限已授予并重启应用 |

</details>

## License

[MIT](./LICENSE)
