---
name: context-menu-keep-hidden
description: 在 Windows 上把一个"删了/禁用了，重启后又回来"的右键菜单项永久隐藏：找出它在注册表里的 shell 动词键，加 LegacyDisable，再建一个登录后自动重新加上的计划任务（HKLM 的键以 SYSTEM 运行，自动弹 UAC 提权），可一键撤销。凡是用户说右键菜单里某一项去不掉、用 ContextMenuManager/右键管家禁用或删除后重启又出现、某软件（如 Tailscale 的 "Send with Tailscale..."、各种网盘/压缩/同步软件）每次启动都把右键菜单加回来、想清理右键菜单又怕被还原，都应使用本技能——即使用户只贴了一张右键菜单截图问"怎么去掉"。不适用于 Windows 11 新版顶层菜单里由打包应用注册的项。
---

# 右键菜单项保持隐藏

## 先说结论

菜单项"禁用/删除后重启又回来"，几乎都是因为**软件的服务或主程序每次启动都会重写这个注册表键**。ContextMenuManager 的"禁用"就是加一个 `LegacyDisable` 值，"删除"就是删键，软件一重写就都没了。

| 方法 | 结论 | 原因 |
|---|---|---|
| ContextMenuManager 禁用/删除一次 | ❌ 重启后恢复 | 软件启动时重写键，`LegacyDisable` 被清掉或键被重建 |
| 改注册表权限，拒绝 SYSTEM/管理员写入 | ⚠️ 不推荐 | 软件升级时安装程序（msiexec 以 SYSTEM 运行）写不进去，可能整个安装失败回滚 |
| 卸载/在软件设置里关 | 视软件而定 | 先查有没有官方开关；Tailscale 没有 |
| **登录后自动加 `LegacyDisable` 的计划任务** | ✅ 实测有效 | 等软件重写完再隐藏；不删键，不影响软件使用和升级，可撤销 |

代价（告诉用户）：开机登录后约 1 分钟内菜单项可能还会出现；软件在会话中途升级/重启时可能又出来，下次登录会再隐藏。

## 先判断菜单项是哪一类

1. 用脚本按显示文字或程序名查找：
   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\keep-hidden.ps1 -Find <关键字>
   ```
   脚本只搜 `HKLM\SOFTWARE\Classes` 和 `HKCU\Software\Classes` 下常见的右键菜单位置。
2. 按找到的路径分类：
   - **`...\shell\<动词>`**（键里有 `(Default)` 显示文字和 `command` 子键）：本技能的主要对象，往下走"操作步骤"。
   - **`...\shellex\ContextMenuHandlers\<名字>`**（值是一个 CLSID）：COM 外壳扩展，`LegacyDisable` 无效，见下文"shellex 处理程序"。它的显示文字在 DLL 里，按菜单文字搜不到，要按程序名/厂商名搜。
   - 搜不到、而且菜单项出现在 Windows 11 新版菜单顶层（不用点"显示更多选项"）：多半是打包应用通过 `IExplorerCommand` 注册的，本技能不覆盖，告诉用户。
3. 注意同一个动词可能在 HKLM 和 HKCU 各有一份，都要处理。

## 操作步骤（shell 动词）

脚本是 `scripts/keep-hidden.ps1`，兼容 Windows PowerShell 5.1，文件带 UTF-8 BOM。`-Key` 接受 `HKLM\`、`HKCU\`、`HKCR\` 或完整的 `HKEY_...` 写法（HKCR 会自动解析到实际所在的 HKLM 或 HKCU）。

1. **预览**（只读）：
   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\keep-hidden.ps1 -Key '<键路径>'
   ```
   会列出键的值、当前有没有 `LegacyDisable`、将要创建的任务名、运行身份、是否需要管理员。
2. **用户同意后执行**：同一条命令加 `-Apply`。
   - HKLM 的键：任务以 SYSTEM 运行。Claude Code 的 shell 通常不是管理员，脚本会自己用 `Start-Process -Verb RunAs` 提权重跑，**用户只需在 UAC 弹窗点"是"**；提权进程的输出写到 `%TEMP%\keep-hidden-*.log`，脚本会读回来显示。
   - HKCU 的键：任务以当前用户运行，不需要管理员。不能用 SYSTEM，否则写到的是 SYSTEM 自己的 HKCU。
   - 任务默认名 `KeepHidden-ContextMenu-<动词名>`，登录后 60 秒运行（`-DelaySeconds` 可改），建好后立即运行一次。
   - 看到 `LastTaskResult = 0` 和 `LegacyDisable：有` 就成功了，菜单项立刻消失，不用重启资源管理器。
3. **核验**：`-Check`（只读）。让用户重启后右键看一眼，再跑一次 `-Check`。
4. **撤销**：`-Undo`，删除计划任务并去掉 `LegacyDisable`（HKLM 同样会弹 UAC）。

## 核验时的坑

- **非管理员看不到以 SYSTEM 运行的计划任务**：`Get-ScheduledTask` 报"找不到"，`schtasks /query` 报"拒绝访问/Access is denied"。后者其实说明任务**存在**；真不存在时报"找不到指定文件/cannot find the file"。脚本的 `-Check` 已按这个规则解释。
- **判断任务有没有真正跑过**：执行前键上没有 `LegacyDisable`，执行后有了，就说明任务本身写进去了（脚本不会直接写这个值，只通过任务写）。
- 不要靠"刚改完菜单就没了"判断是否长期有效，要等一次重启/重新登录。

## shellex 处理程序（未实测）

COM 外壳扩展不能用 `LegacyDisable`。系统自带的屏蔽方法是在 `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Shell Extensions\Blocked` 下加一个字符串值，值名就是该处理程序的 CLSID（带花括号）。软件一般不会去改这个位置，所以通常一次就够；需要管理员，改完要重启资源管理器。若还会被还原，可以照本技能的思路建一个登录任务重加这个值。这条没有实测，用之前告诉用户。

## 收尾

- 不删除任何键；需要删除的文件一律移到 `_待删除\`，让用户自己删。
- 案例记录（Tailscale，2026-10-17）：键 `HKLM\SOFTWARE\Classes\*\shell\tailscale`，`(Default)` = `Send with Tailscale...`，command 为 `tailscale-ipn.exe /push "%1"`。ContextMenuManager 禁用后重启恢复；本机那次手工建的任务名为 `HideSendWithTailscale`（早于本脚本，所以不是默认命名），检查时用 `-TaskName HideSendWithTailscale`。
