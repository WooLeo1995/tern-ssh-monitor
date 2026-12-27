# SSH Monitor（Tern 插件）

[English](README.md) | 中文

聚焦一个正在运行 `ssh` 的 Tern 窗格时，在当前窗口底部的 widget bar 直接显示该远端服务器的系统监控，悬停可打开富详情卡片。插件还会在 SSH 监控生效期间自动隐藏内置的 `CPU` / `内存` / `磁盘` / `网络` 本机监控，ssh 结束后自动恢复。

## 功能

- **自动识别 SSH**：监听 shell integration 上报的命令，识别聚焦窗格里的普通 `ssh [参数] [user@]host`。
- **四个 widget 监控**：`ssh-monitor/cpu`、`ssh-monitor/memory`、`ssh-monitor/disk`、`ssh-monitor/network`，阈值、配色、文案与 Tern 内置 meter 对齐，并通过 Tern 的 `stencil-tern` 词条自动切换中 / 英文。
- **富详情卡片**（使用 Tern 的结构化 widget card API）：
  - **SSH CPU**：当前使用率、负载、80 秒趋势、平均 / 峰值、核心数与性能核 / 能效核、逐核柱状图（Linux 目标）、CPU 占用最高的进程、运行时长和“刷新”按钮。
  - **SSH Memory**：内存压力、已用 / 总量 / 可用、使用率 meter、80 秒趋势、Swap、内存占用最高的进程（按 RSS）、运行时长和“刷新”。
  - **SSH Disk**：主目录所在卷可用空间、已用百分比、meter、使用率趋势、运行时长和“刷新”。
  - **SSH Network**：下载 / 上传速率、流量趋势图、峰值 / 平均 / 最近窗口 / 自开机累计、IP / 网卡 / 网关、运行时长和“刷新”。
- **不干扰当前窗格**：采样通过另一条独立的常驻 `ssh` 探测连接完成，不会向你的 SSH 会话输入内容。
- **结束 ssh 自动恢复本机监控**：非 ssh 状态下插件 widget 隐藏，内置的本机 meter 照常显示。
- **手动刷新**：命令面板 **SSH Monitor: Refresh**，或任意卡片上的 **刷新** 按钮，会重新连接探测。

## 安装

```sh
tern plugin install github.com/WooLeo1995/tern-ssh-monitor
```

或者开发时 clone 后 link：

```sh
git clone https://github.com/WooLeo1995/tern-ssh-monitor.git
tern plugin link ./tern-ssh-monitor
```

安装后在命令面板执行 **Edit widgets…**，添加：

- `SSH CPU`
- `SSH Memory`
- `SSH Disk`
- `SSH Network`

可以同时保留内置的 `CPU`、`内存`、`磁盘`、`网络` widget：当对应的 SSH widget 有数据时内置项会自动隐藏，ssh 结束后恢复。

## 使用

1. 聚焦一个启用了 shell integration 的窗格，执行 `ssh user@host`。
2. widget bar 会显示该目标的 4 个 SSH 监控项。
3. 悬停任意监控项查看完整详情卡；点击卡片里的 **刷新** 可重启探测连接。
4. 退出 ssh 后，SSH 监控项隐藏，内置本机监控恢复。
5. 如需强制重连，可使用命令面板的 **SSH Monitor: Refresh**。

## 工作原理

`window.luau` 监听命令事件并轮询聚焦窗格的当前命令。检测到 `ssh` 后，会启动第二条独立连接：

```text
ssh -o BatchMode=yes -o ConnectTimeout=4 -o ClearAllForwardings=yes \
    -o RequestTTY=no -o RemoteCommand=none -o ServerAliveInterval=5 \
    -o ServerAliveCountMax=2 <保留的 ssh 参数> user@host sh -s
```

随后把 `probe.sh` 从 stdin 发送到远端。脚本约每 2 秒采样一次并输出一个 `key=value` 块。Linux 分支读取 `/proc`（`/proc/stat` 的总体与逐核 CPU、`/proc/net/dev`、`/proc/meminfo`、`/proc/loadavg`、`/proc/uptime`、`/proc/net/route`）；macOS/BSD 分支使用 `sysctl`、`vm_stat`、`top`、`netstat`、`route`、`ipconfig`、`df`；进程列表使用 `ps` + `sort` + `awk`。

## 依赖与限制

- 需要支持插件 widget card 和 CSS `:has` 的 Tern（基于 Tern 1.0.4 开发）。
- 探测连接使用 `BatchMode=yes`，因此目标服务器需要 **密钥 / ssh-agent 免密登录**，或已有可复用的 `ControlMaster` 连接。仅密码登录的服务器不影响你窗格里的正常 ssh，但探测会失败并显示 `host ?`；配置免密或连接复用后即可。目标主机指纹需要已信任。
- 只能识别 shell integration 上报的普通 `ssh` 命令；`sudo ssh`、tmux 内执行或包在别名里的命令可能识别不到。
- 远端需要 POSIX `sh` 和上述标准工具；不支持 Windows 远端。
- **Linux 目标**：支持逐核 CPU、CPU / 内存占用最高进程、Swap、磁盘、网络计数与默认路由；不采集内存压力（该指标仅 macOS）。
- **macOS / BSD 目标**：采集芯片型号、核心数（含性能核 / 能效核拆分）、内存压力、Swap、磁盘、网络和进程列表；macOS 没有普通用户可直接调用的逐核 CPU 命令行接口，因此核心区域显示数量和类型，不显示逐核柱状图。
- 插件卡片 API 限制：不支持逐进程应用图标、内置的分段内存条和内置平滑 SVG 折线，因此这里用密集柱状趋势和通用 meter 近似，并尽量复刻内置卡片的排版与颜色。
- 卡片的 **刷新** 按钮用于重连探测，不会打开 Tern 内置的任务管理器块——因为普通 ssh 场景下任务管理器只会显示本机，不是远端目标。

## 文件结构

| 文件 | 说明 |
| --- | --- |
| `plugin.toml` | 插件清单（`id = "ssh-monitor"`、窗口入口、样式表） |
| `window.luau` | SSH 命令识别、探测生命周期、4 个 widget 与富卡片 |
| `probe.sh` | 通过探测连接 stdin 发送的远端 POSIX sh 采样脚本 |
| `styles.css` | SSH 监控生效时隐藏内置 meter；富卡片样式 |
| `tests/` | `tern plugin test` 测试场景 |

## 开发 / 测试

```sh
sh -n probe.sh
tern plugin test .
```

## 许可

MIT
