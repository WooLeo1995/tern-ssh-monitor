# SSH Monitor

[中文说明](README.zh-CN.md) | English

A Tern plugin that monitors the remote server behind your focused `ssh` pane
right in the widget bar. While a pane is running `ssh`, four SSH widgets show
CPU, memory, disk and network for that target; hovering one opens a rich
status card. Tern's own local `cpu` / `memory` / `disk` / `network` widgets
hide while the matching SSH widget has data, and return when `ssh` ends.

## Features

- **Automatic SSH detection** — watches shell integration for plain
  `ssh [options] [user@]host` commands in the focused pane.
- **Four widget-bar meters** — `ssh-monitor/cpu`, `ssh-monitor/memory`,
  `ssh-monitor/disk`, `ssh-monitor/network`, matching Tern's built-in meter
  colors, thresholds and localized text (English / 中文 through Tern's
  `stencil-tern` catalogs).
- **Rich hover cards** — built from Tern's structured widget-card API:
  - **SSH CPU**: usage, load average, 80-second graph, average/peak, core
    count and kinds, per-core bars (Linux targets), top processes by CPU,
    uptime and a Refresh button.
  - **SSH Memory**: memory pressure, used/total/available, meter, 80-second
    graph, swap, top processes by RSS, uptime and Refresh.
  - **SSH Disk**: home-volume free space, used percentage, meter, usage
    trend, uptime and Refresh.
  - **SSH Network**: download/upload rates, traffic graph, peak/average,
    last-window and since-boot totals, IP/interface/router, uptime and Refresh.
- **Leaves your pane alone** — sampling runs over a separate persistent `ssh`
  probe connection; it does not type into or disturb the pane's SSH session.
- **Automatic fallback to local meters** — no SSH running means the plugin
  widgets render nothing and the built-in meters are visible as before.
- **Manual refresh** — palette command **SSH Monitor: Refresh** or the
  **Refresh** button on any card reconnects the probe.

## Install

```sh
tern plugin install github.com/WooLeo1995/tern-ssh-monitor
```

Or clone and link for development:

```sh
git clone https://github.com/WooLeo1995/tern-ssh-monitor.git
tern plugin link ./tern-ssh-monitor
```

Then open the palette and run **Edit widgets…**, and add:

- `SSH CPU`
- `SSH Memory`
- `SSH Disk`
- `SSH Network`

You may keep the built-in `CPU`, `Memory`, `Disk` and `Network` widgets in the
bar too; they are hidden automatically while the corresponding SSH widget is
showing, and come back when SSH ends.

## Usage

1. Focus a pane with shell integration and run `ssh user@host`.
2. The four SSH widgets appear in the widget bar with that target's readings.
3. Hover any widget to see its full card; click **Refresh** to restart the
   probe connection.
4. When `ssh` exits, the SSH widgets blank out and the built-in local meters
   return.
5. Use the palette command **SSH Monitor: Refresh** to force a reconnect if
   you changed network or authentication state.

## How it works

`window.luau` listens to command events and polls the focused pane for the
running `ssh` command. When it sees one, it spawns a second `ssh` connection:

```text
ssh -o BatchMode=yes -o ConnectTimeout=4 -o ClearAllForwardings=yes \
    -o RequestTTY=no -o RemoteCommand=none -o ServerAliveInterval=5 \
    -o ServerAliveCountMax=2 <your kept ssh args> user@host sh -s
```

`probe.sh` is sent over stdin. It samples roughly every 2 seconds and prints
one `key=value` block. Linux reads `/proc` (`/proc/stat` for aggregate and
per-core CPU, `/proc/net/dev`, `/proc/meminfo`, `/proc/loadavg`, `/proc/uptime`,
`/proc/net/route`). macOS/BSD uses `sysctl`, `vm_stat`, `top`, `netstat`,
`route`, `ipconfig` and `df`. Process lists use `ps` + `sort` + `awk`.

## Requirements and limits

- Tern with plugin widget cards and CSS `:has` support (developed against
  Tern 1.0.4).
- The probe is a separate non-interactive SSH connection using
  `BatchMode=yes`: it needs **key / ssh-agent authentication** or an existing
  `ControlMaster` session. Password-only hosts still work for your pane's own
  login, but the probe will show an error (`host ?`) until key auth or a
  multiplexed connection is available. Host keys must already be trusted.
- Plain `ssh` commands reported by shell integration are recognized. Commands
  hidden behind `sudo ssh`, tmux, or a shell alias may not be detected.
- Remote host needs POSIX `sh` and standard tools. Windows remotes are not
  supported.
- **Linux targets**: per-core CPU bars, CPU/memory top-process lists, swap,
  memory pressure is not exposed (macOS only), network counters and default
  route are collected.
- **macOS / BSD targets**: chip name, core counts (including performance /
  efficiency split), memory pressure, swap, disk, network and process lists
  are collected. Per-core CPU bars are not available from standard non-root
  shell tools on macOS, so the cores section shows counts/kinds without the
  per-core grid.
- Widget-card API limits: per-process app icons, the built-in segmented memory
  breakdown bar and smooth SVG sparklines are not available to plugin cards;
  this plugin uses dense bar charts and generic meters styled to match the
  built-in cards.
- The card's **Refresh** button reconnects the probe. Unlike Tern's built-in
  **Task manager** button, it does not open a local task-manager block (that
  would show the local Mac, not the SSH target).

## Files

| File | Purpose |
| --- | --- |
| `plugin.toml` | Plugin manifest (`id = "ssh-monitor"`, window half, stylesheet) |
| `window.luau` | SSH command watcher, probe lifecycle, widgets and rich cards |
| `probe.sh` | Remote POSIX-sh sampler sent over the probe's stdin |
| `styles.css` | Hides built-in meters while SSH meters show; card styling |
| `tests/` | `tern plugin test` scenarios |

## Development / test

```sh
sh -n probe.sh
tern plugin test .
```

## License

MIT
