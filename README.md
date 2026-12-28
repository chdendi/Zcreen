**中文** · [English](./README_EN.md)

# Zcreen

Zcreen 是一款 macOS 菜单栏窗口管理工具，支持拖动分屏。它会记住每组显示器上的窗口位置和大小，重新接入时自动恢复。

**[下载最新版 DMG](https://github.com/chdendi/Zcreen/releases/latest)** · macOS 13+ · Apple Silicon / Intel · 已签名并公证

[![拖动终端窗口到 Snap Bar 的右半格，松手后窗口占据右半屏](./docs/img/snap-bar.gif)](./docs/img/snap-bar.mp4)

**Snap Bar** · 拖动窗口标题栏，将指针移到屏幕顶部的布局格。看到预览后松手即可分屏。按 Esc 或在格外松手可取消。

支持铺满可用区域、居中留白（80%）、二等分、三等分和四象限。竖屏可上下分屏。

## 快速开始

1. 打开 DMG，将 Zcreen 拖入「应用程序」并启动。
2. 在「系统设置 → 隐私与安全性 → 辅助功能」中允许 Zcreen 控制窗口。
3. 排好窗口，点击菜单栏中的 Zcreen → **Save Layout**。面板顶部会显示保存时间。
4. 移开一个窗口，随即点击 **Restore**，检查窗口是否回到原位。

默认开启 **Auto-restore on screen change**。要随系统登录启动，请开启 **Launch at Login**。

## 布局管理

| 操作 | 功能 |
| --- | --- |
| **Save Layout** | 保存当前显示器组合的布局。自动保存仍会更新这份记录。 |
| **Restore** | 恢复当前组合最近保存的布局。已关闭的应用需手动打开。 |
| **Undo** | 撤销最近一次吸附、布局恢复或规则移动，跳过之后手动移动的窗口。 |
| **Previous** | 恢复上一个不同的布局版本。 |
| **History** | 按缩略图、时间和窗口数选择旧版本，点击 **Restore** 恢复。 |

**自动恢复**优先使用当前组合的记录。缺少某个窗口时，Zcreen 会从其他组合由新到旧查找，沿用它在同一台已连接显示器上的相对位置和大小。手动恢复只使用所选布局。

**Undo** 只移动窗口。切换显示器、休眠或手动保存成功后，撤销记录会清空。要切换保存版本，请用 **History**。

## 应用规则

点击 **Config File**，为应用指定目标显示器。保存后自动加载配置。添加有效规则后，菜单会显示 **Rules…**。点击预览匹配结果，再点 **Apply Rules**。

开启 **Auto-apply on app launch** 后，应用启动时会自动应用匹配的规则。

<details>
<summary>让 Chrome 在外接显示器上打开</summary>

将 `U2723QE` 换成菜单中能唯一识别目标显示器的名称片段。已有配置时，将示例条目合并到对应数组。

```json
{
  "version": 1,
  "screens": [
    { "alias": "desk", "nameContains": "U2723QE" }
  ],
  "rules": [
    { "app": { "bundleId": "com.google.Chrome" }, "targetScreen": "desk" }
  ]
}
```

应用标识或名称任一匹配即可。按配置顺序，第一条目标屏在线的匹配规则决定窗口去向。

要在双屏、三屏下使用不同规则，参见[完整配置示例](./config-example.json)中的 `profileOverrides`。每种屏幕数量只能定义一个配置方案。

</details>

## 其他功能

- **Caffeinate** 可让显示器保持唤醒 1、2 或 4 小时。选择 **∞** 后，点击 **Stop** 或退出 Zcreen 即可结束。
- **低磁盘空间提醒** 仅在个人主目录所在本地卷的可用空间低于 10% 时显示，不扫描或清理文件。
- **Check for Updates** 可手动检查更新。安装前会校验版本、应用标识和签名团队。

<details>
<summary>常见问题</summary>

- **Snap Bar 没有出现？** 确认菜单中的 **Snap Bar** 已开启，并检查辅助功能权限。本地重新编译后可能需要重新授权。
- **刚唤醒或换屏时无法保存？** 等显示器列表稳定后，再点 **Save Layout**。
- **窗口没有恢复？** 查看面板结果。`unmatched` 表示未找到匹配窗口，`in closed apps` 表示应用未运行。打开对应窗口并取消最小化后重试。
- **显示 `unconfirmed`？** 点击 **Retry Unconfirmed** 复查落点。Zcreen 会跳过你后来移动过的窗口。
- **更新失败？** 查看 **Logs**。如果应用旁有 `.ZcreenUpdate-*/Previous.app`，请保留这份恢复副本。临时签名的本地构建需手动下载更新。

</details>

<details>
<summary>本地数据与反馈</summary>

配置与快照保存在 `~/.config/zcreen/`。点击 **Snapshots** 打开快照目录。快照含窗口标题，分享前请检查内容。

点击 **Logs** 查看 `~/Library/Logs/Zcreen/`。**Feedback** 会生成邮件草稿，发送前可自行检查。日志默认不附带。勾选后最多附带近两天的 4 MiB 日志，可能含应用名、显示器信息和旧版记录的窗口标题。没有邮件客户端时，用 **Open Package** 取回 ZIP。

</details>

## 从源码构建

使用 Swift 5.9 或更高版本。基于 SwiftUI 和 AppKit，无第三方依赖。

```bash
git clone https://github.com/chdendi/Zcreen.git
cd Zcreen
swift test
make install
open ~/Applications/Zcreen.app
```

`make install` 会替换 `~/Applications` 下已有的 Zcreen。修改界面或应用入口后，在 macOS 桌面会话中运行 `make smoke-ui`。

[布局恢复原理](./docs/architecture/layout-restoration-reference.md) · [持续集成](https://github.com/chdendi/Zcreen/actions/workflows/test.yml) · [MIT 许可证](./LICENSE)
