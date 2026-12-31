# Awake

[English](README.md) | [日本語](README.ja.md) | **简体中文**

一款 macOS 菜单栏应用：在 AI 编程代理运行期间防止 Mac 睡眠，合上盖子也能继续工作。

![Platform](https://img.shields.io/badge/platform-macOS%2026%2B-black)
![Latest release](https://img.shields.io/github/v/release/PMGWork/awake)
![License](https://img.shields.io/badge/license-MIT-blue)

## 功能

- **跟随代理保持唤醒** — 通过 Codex、Claude Code、Antigravity、OpenCode 各自的 Hook 事件进行检测，不轮询进程。
- **独立开关** — 可同时启用代理、下载和渲染条件，并结合指定时长或不限时的手动防止睡眠。
- **散热** — 除了防止睡眠期间合盖时的自动散热外，还支持在任何显示环境下使用的手动散热（Apple Silicon）。合盖并连接外接显示器时，自动散热会将风扇控制交给 macOS。也可以在 Blender、Adobe After Effects、Adobe Media Encoder 和 Houdini 渲染时自动散热。
- **电池保护** — 在设定的电量（关闭／5～25%，默认 20%）自动停止防止睡眠和自动散热，并把风扇恢复为自动控制。低于该电量时不会自动启动，但仍可手动启动。
- **屏幕控制** — 开启「保持屏幕常亮」后，会话期间，有可用显示器时会保持屏幕开启，并阻止屏幕保护程序和自动锁定。仍可手动锁定 Mac。
- **合盖低电量模式** — 会话期间合盖时可开启 macOS 低电量模式，结束后恢复原来的设置（可选）。
- **通知** — 自动停止或保护机制失败时发出通知。
- **应用内更新** — 检查 GitHub Releases，并在应用内下载安装新版本（Sparkle，带 EdDSA 签名验证）。无需账号。

## 系统要求

- macOS 26（Tahoe）或更高版本，支持 macOS 27（Golden Gate）（macOS 27 本身仅支持 Apple Silicon）
- 合盖散热的风扇控制面向 Apple Silicon（其他功能也可在运行 macOS 26 的 Intel Mac 上使用）
- 应用界面支持英语和日语

## 安装

1. 从[最新版本](https://github.com/PMGWork/awake/releases/latest)下载 `Awake-x.y.z.zip`（每个版本还附带可直接拖入 Applications 的 `Awake-x.y.z.dmg`）
2. 解压后把 `Awake.app` 移动到 `/Applications`
3. 构建未经过公证（notarization），首次启动需要绕过一次 Gatekeeper：
   - 先尝试打开一次 `Awake.app` 并关闭警告，然后前往**系统设置 → 隐私与安全性**，滚动到**安全性**并点按 **仍要打开**，或
   - 清除 quarantine 属性：`xattr -r -d com.apple.quarantine /Applications/Awake.app`
   - 使用 DMG 时同样需要这些许可：打开磁盘映像时的提示没有「打开」按钮，请在**系统设置 → 隐私与安全性**中允许，复制到 `/Applications` 后再允许应用

Awake 只在菜单栏运行（不会显示在 Dock 中）。

测试版会在[版本列表](https://github.com/PMGWork/awake/releases)中标记为 **Pre-release**（例如 `v0.6.0-beta.1`）。在 **设置 → 一般 → 接收测试版更新** 中启用测试版更新后，应用内更新检查会包含测试版（默认关闭）。测试版更新源也包含稳定版，因此对应的稳定版发布后可以更新到该稳定版。关闭此设置会停止接收后续测试版更新，不会降级已安装的版本。也可以按照上述步骤手动安装。

## 使用方法

- **左键**点按菜单栏图标打开菜单，**右键**点按开始或停止手动防止睡眠。手动防止睡眠时杯中填充橙色，自动触发时填充单色（白／黑）；散热运行时右上角显示蓝色圆点。
- 自动防止睡眠：每个条件都有独立的 ON/OFF 开关。可同时开启这三个条件；任一自动条件或手动会话有效时保持唤醒。橙色圆点表示该条件正在防止睡眠。悬停可查看说明或等待／防止睡眠状态；详情仅在条件有效时显示。
  - *代理运行时* — 已链接的代理存在活动会话时保持唤醒。在「设置 → 防止睡眠 → 代理结束后保持唤醒时间」中，可设置最后一个代理结束后继续保持唤醒的时间（默认3分钟，可选关闭／1／2／3／5／10分钟）。代理重新运行时取消倒计时；关闭该条件会立即停止代理带来的防止睡眠。达到电池停止阈值时，所有防止睡眠均停止。保留此前保存的时长。
  - *下载中* — 监视指定文件夹（默认 `~/Downloads`）中未完成的下载
  - *渲染中* — 当监视的应用（Blender、Adobe After Effects、Adobe Media Encoder 或 Houdini）正在渲染时保持唤醒。在「设置 → 监视」中配置监视的应用与集成。
- 手动防止睡眠：选择预设（∞ 表示不限时／15 分／30 分／1 小时／2 小时，保存选择），然后独立开始或停止。定时结束后，已开启的自动条件继续工作。
- 迁移保留此前选中的自动条件及暂停状态；其他条件在手动开启前保持关闭。
- 设置
  - **一般** — 语言（跟随系统、英语或日语）、登录时启动、通知、更新
  - **防止睡眠** — 保持屏幕常亮、合盖运行、合盖低电量模式、电池停止阈值
  - **监视**可分别开启或关闭各代理和渲染应用的监视，还可选择下载文件夹。开启未链接的代理或 Blender 时会提示确认链接。对于 After Effects，也可以选择仅监视 `aerender`。
  - **散热** — 自动与手动散热各自的风扇速度、自动散热的「仅在接通电源时」选项
  - **权限** — 安装、更新或删除共享辅助工具

## 命令行

应用内置 `awake` 命令。将 Awake.app 移至 `/Applications` 后，一次性添加到 PATH：

```sh
mkdir -p "$HOME/.local/bin"
ln -s /Applications/Awake.app/Contents/Helpers/awake "$HOME/.local/bin/awake"
```

请确保 `~/.local/bin` 位于 PATH 中。如果已存在同名命令，请选择其他位置，不要覆盖。同一位置的应用更新后，链接仍然有效。删除该符号链接即可卸载命令。

```sh
awake start                 # 使用当前所选手动模式启动
awake start --duration 30m  # 启动30分钟
awake stop                  # 仅停止手动防止睡眠
awake stop --all            # 停止手动防止睡眠并关闭全部自动条件
awake status                # 显示状态、模式、剩余秒数及睡眠保护运行状态
awake status --json         # JSON 状态（定时结束时间使用 ISO 8601）
awake --help
```

命令会在需要时于后台启动其所属应用，并控制菜单栏中的同一会话。未指定 `--mode` 或 `--duration` 时，`start` 使用当前所选手动模式启动；`start --duration` 选择定时模式并保存时长。再次执行 `start` 会重置手动定时器，保留自动条件。时长支持正整数加 `s`、`m` 或 `h`，最多7天。`stop` 仅停止手动防止睡眠；`stop --all` 还会关闭全部自动条件。散热仍独立运行。CLI 启动遵循与手动启动相同的规则，包括低电量时的手动覆盖。硬件操作仍需现有授权。状态包含实际睡眠保护运行状态；即使会话处于活动状态，保护仍可能降级或失败。成功时退出码为0；输入无效、连接失败或操作被拒绝时为非0。需要应用本体及已登录的 macOS GUI 会话。

操作命令仅显示一行结果。输入错误也保持简短；使用 `awake --help` 查看完整帮助。使用 `status` 查看详情，或使用 `status --json` 获取脚本用输出。

也支持模式选择、自动开关和散热控制：

```sh
awake auto agent on
awake auto download off
awake auto render on
awake mode timer --duration 1h
awake start --mode indefinitely
awake cooling start --mode indefinitely
awake cooling start --duration 10m
awake cooling auto awake on
awake cooling auto render on
awake cooling speed automatic 75
awake cooling speed manual 60
awake cooling stop
awake cooling stop --all
awake cooling status --json
```

手动防止睡眠和手动散热模式接受 `indefinitely`（无限期）和 `timer`（定时）。`awake mode` 和 `awake cooling mode` 不带值时显示当前状态。`status --json` 中的 `mode` 表示所选手动模式（`indefinitely` 或 `timer`），`cooling.mode` 表示所选手动散热模式。选择 `timer` 或 `indefinitely` 仅停止此前的手动会话并等待启动。选择 `timer` 时，`awake start --mode timer` 和 `awake cooling start` 会使用保存的时长。`awake auto <agent|download|render> <on|off>` 与 `awake cooling auto <awake|render> <on|off>` 可在不影响手动会话及其他条件的情况下独立切换各自动条件。`cooling stop` 仅停止手动散热；`cooling stop --all` 还会关闭两个自动散热开关。指定时长意味着 `timer`，与 `indefinitely` 同时使用会被拒绝。

散热时长与应用预设一致：`5m`、`10m`、`15m` 或 `30m`；自动散热可选择 `50`、`75` 或 `100`，手动散热可选择 `40`、`50`、`60`、`75`、`80` 或 `100`（百分比）。启动散热、启用自动散热或更改速度需要已安装的辅助工具；CLI 不会安装工具或请求授权。电池保护、合盖及外接显示器规则仍然适用。启动被拒绝时保留当前模式和定时器。`status` 包含嵌套的 `cooling` 状态：`armed` 表示自动或手动散热已启用，`active` 表示当前策略要求散热，`fanControl` 表示控制器已应用的模式（`auto` 或百分比，并非实测转速）。风扇控制是异步的，请再次查看 `status` 以确认结果或错误。`waitingForActivity` 表示自动条件已开启且防止睡眠正在等待活动。`manualActive`、`agentMonitoringEnabled`、`downloadMonitoringEnabled`、`renderMonitoringEnabled`、`agentActive`、`downloadActive` 和 `renderActive` 分别报告独立控制与运行状态。`automaticEnabled`／`automaticActive`、`renderEnabled`／`renderActive` 与 `manualArmed`／`manualActive` 分别报告自动、渲染与手动散热状态。散热与防止睡眠保持独立。

## 代理集成

Awake 会把内置的 `AwakeHookBridge` 命令（安装在 `~/Library/Application Support/Awake/bin`）写入各代理自身的配置文件。

| 提供方 | 配置文件 |
| --- | --- |
| Codex | `~/.codex/hooks.json` |
| Claude Code | `~/.claude/settings.json` |
| Antigravity | `~/.gemini/config/hooks.json` |
| OpenCode | `~/.config/opencode/opencode.json`（或 `opencode.jsonc`），以及 `~/Library/Application Support/Awake/integrations/opencode` 中的插件 |

- 只添加或删除 Awake 自己的条目（带有 `--owner pmgwork.awake`）。
- 首次修改配置文件前，Awake 会在同一目录下创建 `<文件名>.awake-backup` 备份。如果配置文件是符号链接，Awake 会保留链接并更新目标文件。
- 在「设置 → 监视」中点击代理右侧圆圈内的 **…** 并选择**解除链接**，Awake 只会删除自己的条目并停止监视该代理。其他代理和手动定时器不受影响。同一菜单还提供**重新安装**和**测试**。测试会检查必需的 Hook 或插件配置，并确认能否收到事件。如果显示「需要修复」，请选择「修复」。
- 监视使用文件系统变更通知和会话缓存，降低空闲时的 CPU 占用。暂停或关闭监视后会停止监听。
- 一旦确认代理已完成任务或中断运行，Awake 就会立即将该会话从运行列表中移除。如果无法确认，且收到工具完成通知后 15 分钟内未收到同一会话的后续通知，Awake 也会将其移除。如果没有其他代理在运行，设定的「代理结束后保持唤醒时间」从此时开始计算。
- 为已链接的代理选择「重新安装」时，监视开关会保持原来的状态。
- 如果已在旧版本中链接 Antigravity 或 OpenCode，请在「设置 → 监视」中点击相应代理旁的「…」，选择「重新安装」，以更新报告工具开始与完成状态的钩子或插件。
- 如果已链接通过原生安装程序安装的 Claude Code 2.1.335 或更高版本，请在「设置 → 监视」中点击 Claude Code 旁的「…」，选择「重新安装」以添加 `Interrupt` 钩子。
- 会话事件以 JSON 形式保存在 `~/Library/Application Support/Awake/agent-sessions/v1`（权限 0700）。会话结束后保留每个会话的最新事件，以阻止延迟的旧事件使会话重新变为活动状态，并在新一轮开始时覆盖。

## 散热

自动散热跟随防止睡眠，可与手动散热同时启用。选择时长不会关闭自动散热。手动运行期间优先使用手动风扇速度；停止或定时结束后，条件满足时自动散热继续运行。使用「防止睡眠期间」开关控制自动散热。手动散热先选择时长（∞／5 分／10 分／15 分／30 分），然后在下方滑块上点按 **40%、60%、80% 或 100%**，或拖到相应位置后松开即可启动。调整速度不会重置计时器。滑回 **Auto** 只会停止手动散热。通过设置或 CLI 选择 50% 或 75% 后，手动散热期间滑块也会显示该值。可在「设置 → 散热」中分别设置**自动散热**（防止睡眠期间、渲染时）与**手动散热**（不限时、指定时长）的风扇速度。新安装时两者默认为 100%，已有的风扇速度设置会迁移到两者。散热停止或暂停时，由 macOS 控制风扇。

| 模式 | 行为 |
|---|---|
| 不限时 | 风扇持续运转，直到手动停止散热 |
| 指定时长 | 5／10／15／30 分钟后将风扇交还给 macOS |
| 防止睡眠期间 | 跟随所有防止睡眠模式，仅在合盖时运行。防止睡眠定时30分钟，散热也运行30分钟。通过开关启用或关闭，与手动散热独立（默认开启） |
| 渲染时 | 支持的应用渲染时散热，无论是否合盖（见下文）。运行时菜单会显示正在渲染的应用。可在「设置 → 监视」中分别开启或关闭各应用。使用自动散热的风扇速度，达到电池停止阈值时停止（默认关闭） |

- 在「设置 → 权限」中查看权限状态，并安装或更新。合盖运行与风扇控制共用同一个管理员权限辅助工具。该工具随 Awake 一起提供，安装时无需 Xcode 或 Command Line Tools。
- 安装或更新辅助工具 `/Library/PrivilegedHelperTools/pmgwork.awake.smc`（`root:admin`，setuid root）需要管理员授权。命令行和自动散热不会安装辅助工具，也不会要求输入管理员密码。
- 辅助工具会监视 Awake 进程，并在 Awake 退出或崩溃时将风扇切回自动控制。如果无法确认已恢复自动控制，辅助工具会保留原目标转速并报告错误。
- 开启「合盖运行」后，辅助工具会在合盖期间打开 macOS 的 `disablesleep` 设置，防止拔下电源适配器或外接显示器后 Mac 进入睡眠。打开盖子或停止防止睡眠后，Awake 会关闭由它开启的设置。如果无法确认合盖保护是否生效，菜单会显示警告，也可在命令行中查看 `sleepPreventionHealth`。如果无法恢复正常睡眠或低电量模式设置，Awake 会在下次启动时重试，并保留警告直到恢复成功。
- 电池电量达到停止阈值时自动散热也会停止，并发送通知。在电量恢复或接上电源适配器之前无法恢复。「不限时」和「指定时长」的散热由你手动开始，因此会继续运行。「不限时」和「指定时长」的散热不会在重新启动后保留。
- 「防止睡眠期间」选项：「仅在连接电源时」。自动散热仅在合盖时运行，包括代理结束后保持唤醒的时间；防止睡眠停止时散热也停止。保留以前自动散热模式及暂停状态。
- 合盖并连接外接显示器时，自动散热会将风扇控制交给 macOS，而手动散热会继续运行。此状态下 Awake 也不会启用低电量模式。退出此状态后，如果仍在防止睡眠，自动散热会恢复。
- 要删除辅助工具，请在「设置 → 权限」中使用「删除…」。Awake 会停止当前会话，将风扇恢复为自动控制，然后删除共享辅助工具并关闭合盖运行与散热。

## 隐私

- Awake 通过 `~/Library/Application Support/Awake` 下的本地 Hook 事件检测代理活动。在等待 Codex、Claude Code 或 Antigravity 的结束通知时，Awake 会读取 Hook 指定的会话记录末尾最多 64 KiB 的内容来判断是否已结束。对于 Codex，Awake 会核对轮次 ID。对于 Claude Code，Awake 只检查同一会话主对话中最新消息的时间和结束原因。对于 Antigravity，Awake 会检查最后一步的状态及是否还有待调用的工具。
- 如果 Codex 钩子未提供会话记录路径，且连续 15 分钟没有新通知后会话仍显示为运行中，Awake 会以只读方式打开本地日志数据库（`logs_2.sqlite`）。只有通过轮次 ID 确认对应线程已在同一服务器进程中结束时，才会将该会话从运行列表中移除。
- 在等待 OpenCode v2 的结束通知时，Awake 会以只读方式打开本地 `opencode.db`，检查相应会话的结束时间和结果，不读取会话正文。
- Awake 不会保存或发送会话正文，也不会读取已停用监视的代理的会话记录或数据库。代理监视不会轮询进程列表，也不会扫描项目或文档文件。
- 下载检测只查看所选文件夹中的文件名（`.download`、`.crdownload`、`.part` 等，跳过隐藏文件）和修改时间。此类文件仅在最近 10 分钟内有更新时才计入，因此中断的下载和解压后残留的文件不会阻止 Mac 睡眠。
- 渲染检测仅在「渲染时」开启时运行，每 3 秒检查一次正在运行的进程，不会向外发送任何内容。
  - 渲染专用进程运行时立即开始散热，退出约 10 秒后停止：`aerender`（Adobe After Effects）、`husk` 和 `mantra`（Houdini，包括从窗口启动的渲染），以及带 `-b` 和 `-f`／`-a` 启动的 Blender。
  - Blender 不会向外部报告从窗口启动的渲染。在「设置 → 监视」中首次开启 Blender 时，Awake 会先请求确认，再将 `awake_render_monitor.py` 添加到 `~/Library/Application Support/Blender` 下各个现有版本的 `scripts/startup` 中。链接后请重启 Blender。渲染期间，该脚本会在 `~/Library/Application Support/Awake/render-sessions` 中创建以 Blender 进程 ID 命名的文件。关闭监视会保留链接。点按 Blender 右侧圆圈内的 **…** 可重新安装或解除链接，之后请重启 Blender。解除链接只会删除 Awake 创建的脚本。安装并启动新版 Blender 后，可通过**修复**为该版本添加脚本。
  - 开启 Adobe After Effects 监视后，无需链接即可检测 `aerender`。如需同时监视从应用窗口启动的渲染，请在开启监视时的确认对话框中选择**链接**，或在「设置 → 监视」中点击 Adobe After Effects 右侧圆圈内的 **…** 并选择**链接**。允许 macOS 自动化访问，并在 Adobe After Effects 中启用 **Allow Scripts to Write Files and Access Network**。Awake 为每个运行中的 AE 实例加载仅在当前会话中使用的脚本，根据渲染队列项目状态控制散热，不保存项目。暂停、停止、错误或完成后，散热会在约 10 秒后停止。关闭监视或选择**解除链接**会删除会话文件。回调会等到 AE 不再渲染或暂停后恢复。修改权限后可选择**重新连接**。Awake 重启后会保留关联设置。如果连接时渲染已经开始，可能要等 AE 恢复响应后才能检测。
  - 除 Media Encoder 外，只检测渲染专用进程和 Blender／Adobe After Effects 的渲染通知，不包括预览和编辑过程，也不根据 CPU 负载推测状态。Awake 读取可执行文件名、Blender 的启动参数及已关联应用的渲染通知。
  - Adobe Media Encoder 根据自身进程及子进程的持续 CPU 或 GPU 负载判断。CPU 达到一个核心的负载或 GPU 时间达到20%并持续约10秒后开始散热；CPU 低于半个核心且 GPU 时间低于10%并持续约30秒后停止。此方式根据负载推测，因此导入或分析也可能触发。无法取得 GPU 数据时仅使用 CPU，不使用整台 Mac 的 GPU 负载。不需要链接脚本或管理员授权。
- 没有分析、遥测或账号。网络请求仅限于读取 `raw.githubusercontent.com` 上的更新源，以及在你同意更新后从 GitHub Releases 下载更新。不会发送匿名系统分析数据。

## 从源码构建

需要 Xcode 16 或更高版本。发布构建使用 Xcode 27 与 macOS 27 SDK，以采用 macOS 26/27 的外观与行为变化。唯一的第三方依赖是用于应用内更新的 [Sparkle](https://sparkle-project.org)（通过 Swift Package Manager 获取）。

```sh
git clone https://github.com/PMGWork/awake.git
cd awake
open awake.xcodeproj
```

也可以在命令行构建：

```sh
xcodebuild -project awake.xcodeproj -scheme awake -configuration Debug build
```

单元测试请在 Xcode 中执行 **Product ▸ Test**（目标 `awakeTests`）。应用目标使用文件系统同步分组，因此 `awake/` 下新增的文件会被自动识别。

发布（分发）流程记录在 `docs/DISTRIBUTION.md`。

## 项目结构

| 路径 | 内容 |
| --- | --- |
| `awake/` | 应用源码（Models、Services、State、Views、本地化） |
| `AwakeHookBridge/` | 由代理 Hook 调用的命令行工具 |
| `awakeTests/` | 单元测试 |
| `docs/` | 发布说明与设计文档 |
| `scripts/` | 打包与数据重置脚本 |

## 常见问题

| 现象 | 处理方法 |
| --- | --- |
| 首次启动被 macOS 阻止 | 系统设置 → 隐私与安全性 → **仍要打开**，或清除 quarantine 属性（见「安装」） |
| 应用内更新失败 | 从最新版本下载并手动重新安装 |
| 无法使用风扇控制 | 设置 → 权限 → **安装**／**更新** |
| 更新后散热或合盖运行停止 | 需要更新硬件辅助工具：在菜单或 设置 → 权限 中点击 **更新…** |
| 检测不到代理 | 在设置 → 监视 中**链接**，然后执行**测试** |

## 许可证

MIT 许可证。详见 [LICENSE](LICENSE)。

Copyright (c) 2026 PMGWork
