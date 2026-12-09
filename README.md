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
| **多屏布局自动记忆 & 恢复** | 按物理显示器组合自动保存/恢复全部窗口精确位置；优先用系统显示器 UUID 识别，缺失时回退硬件指纹；支持竖屏、混搭分辨率与任意排列；菜单里的 **Restore Previous Layout** 可恢复当前屏幕组合的上一份历史布局 |
| **Snap Bar 拖拽分屏** | 拖拽窗口时屏幕顶部自动弹出布局条，松手吸附 **Full / Padded (80%) / ½ / ⅓ / ¼**；竖屏自动切换纵向分割，相邻窗口保留 6pt 智能间隙 |
| **Caffeinate 防息屏** | 菜单栏可选择 1h / 2h / 4h 防止息屏，或选择 **∞** 持续到点击 **Stop** 或退出 Zcreen |
| **低磁盘空间警示** | Home 所在本地卷可用空间严格低于 **10%** 时显示容量警示（仅提示，不扫盘、不清理） |
| **一键日志反馈** | 菜单点击 `Feedback`（或连续点击左上角 Zcreen 图标 5 次）打包近两天日志生成邮件草稿，确认后才发送 |

---

## 工程亮点与可靠性设计

- **纯 Swift 零第三方依赖**：基于 Swift Package Manager 构建（SwiftUI + AppKit + Accessibility API），直接编译 `arm64 + x86_64` Universal Binary 并经 Apple Developer ID 签名与 Apple Notarization 公证发布。
- **休眠/重配置防脏写保护**：屏幕插拔与唤醒瞬间常伴随窗口漏报；Zcreen 采用多轮恢复重试与不完整恢复守卫，防止过渡态覆盖有效快照；对无响应 App 自动启用 `unresponsiveUntil` 退避，避免单个卡死进程拖慢主线程 AX 枚举。
- **严格验签的原子自动更新**：`UpdateInstaller` 在替换 `.app` 前校验 Bundle ID 与当前应用的 Developer ID 签名团队（`SecRequirement` + `SecStaticCodeCheckValidity` 全架构严格校验），staging 校验通过后才原子切换，失败自动回滚。
- **可测性优先**：核心编排、坐标换算、窗口匹配、重试恢复、电源/磁盘监控与更新器均通过依赖注入解耦，配备 **23 个回归测试文件** 并在 `macos-15` CI 上持续验证。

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

| 布局 | 说明 |
|------|------|
| **Full** | 全屏 |
| **Padded** | 80% 居中，四周留白 |
| **½** | 左右分屏，拖到对应侧选择 |
| **⅓** | 三等分：左 / 中 / 右 |
| **¼** | 四象限：左上 / 右上 / 左下 / 右下 |

### 自动更新与日志反馈

- **自动更新**：每 24 小时检查更新，也可以点击 **Check for Updates** 手动检查。安装前核验新包与当前应用的 Bundle ID 和 Developer ID 签名团队，暂存完成后才替换应用；替换或打开失败自动回滚，仅保留上一版于同目录隐藏的 `.ZcreenUpdate-*/Previous.app` 中。临时签名的源码构建需手动更新。
- **日志与反馈**：点击菜单栏 `Feedback` 或连续点击面板左上角 Zcreen 图标 **5 次**（间隔 ≤ 2 秒）可打开反馈窗口，附带近两天日志（≤ 4 MB，超限时保留最新内容）生成邮件草稿；若无本地邮件账户可点 `Open Package` 获取 ZIP 手动发送。原始日志位于 `~/Library/Logs/Zcreen/zcreen-YYYYMMDD.log`，配置与快照目录位于 `~/.config/zcreen`（可通过菜单中的 **Logs**、**Config File** 或 **Snapshots** 打开）。日志可能包含应用名和窗口标题。生成新反馈包时会清理超过 7 天的旧反馈包。

### 常见问题

| 问题 | 解决 |
|------|------|
| 需要辅助功能权限 | 系统设置 → 隐私与安全性 → 辅助功能 → 添加 Zcreen |
| 重新构建后权限失效 | 本地重编产生新签名，需在辅助功能列表中重新勾选 |
| Snap Bar 不弹出 | 确认辅助功能权限已授予并重启应用 |

</details>

## License

[MIT](./LICENSE)
