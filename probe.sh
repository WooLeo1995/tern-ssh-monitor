#!/bin/sh
# SSH monitor probe: prints one key=value block every couple of seconds while
# it runs.
#
# Sent to the remote host as stdin to `sh -s`. Linux reads /proc; macOS/BSD
# falls back to sysctl, vm_stat, top and netstat. Pure POSIX sh and standard
# tools, no Python or bash required.

BEGIN_MARK="---sshmon-begin---"
END_MARK="---sshmon-end---"

LC_ALL=C
export LC_ALL

# One `procN=<cpu%>|<name>|<what>` line per busiest process.
emit_cpu_procs() {
	ps -A -o %cpu= -o args= 2>/dev/null | sort -nr | head -5 | awk '
		NF {
			pct = $1
			line = $0
			sub(/^[ \t]*[0-9.]+[ \t]+/, "", line)
			if (line == "") next
			n = split(line, a, /[ \t]+/)
			name = a[1]
			sub(/.*\//, "", name)
			what = ""
			for (i = 2; i <= n; i++) {
				if (a[i] ~ /^-/ || a[i] ~ /^[0-9.]+$/) continue
				what = a[i]
				sub(/.*\//, "", what)
				break
			}
			gsub(/\|/, "/", name)
			gsub(/\|/, "/", what)
			if (length(name) > 40) name = substr(name, 1, 40)
			if (length(what) > 48) what = substr(what, 1, 48)
			printf "proc%d=%s|%s|%s\n", ++k, pct, name, what
			if (k == 5) exit
		}
	'
}

# One `mprocN=<bytes>|<name>|<what>` line per largest process by RSS.
emit_mem_procs() {
	ps -A -o rss= -o args= 2>/dev/null | sort -nr | head -5 | awk '
		NF {
			rss = $1
			line = $0
			sub(/^[ \t]*[0-9]+[ \t]+/, "", line)
			if (line == "") next
			n = split(line, a, /[ \t]+/)
			name = a[1]
			sub(/.*\//, "", name)
			what = ""
			for (i = 2; i <= n; i++) {
				if (a[i] ~ /^-/ || a[i] ~ /^[0-9.]+$/) continue
				what = a[i]
				sub(/.*\//, "", what)
				break
			}
			gsub(/\|/, "/", name)
			gsub(/\|/, "/", what)
			if (length(name) > 40) name = substr(name, 1, 40)
			if (length(what) > 48) what = substr(what, 1, 48)
			printf "mproc%d=%.0f|%s|%s\n", ++k, rss * 1024, name, what
			if (k == 5) exit
		}
	'
}

# `K`/`M`/`G`/`T` suffix to bytes, for vm.swapusage.
bytes_of() {
	s=$1
	u=$(printf '%s' "$s" | sed 's/[0-9.]//g')
	v=$(printf '%s' "$s" | sed 's/[^0-9.].*//')
	case "$u" in
		K|k) m=1024 ;;
		M|m) m=1048576 ;;
		G|g) m=1073741824 ;;
		T|t) m=1099511627776 ;;
		*) m=1 ;;
	esac
	awk -v v="$v" -v m="$m" 'BEGIN { printf "%.0f", v * m }'
}

sample() {
	host=""
	os=""
	chip=""
	cpu=""
	cores=""
	physical=""
	perf=""
	eff=""
	core_loads=""
	load=""
	uptime=""
	mem_used=""
	mem_total=""
	mem_free=""
	mem_pressure=""
	swap_used=""
	swap_total=""
	disk_used=""
	disk_total=""
	disk_path=""
	net_rx=""
	net_tx=""
	iface=""
	ip=""
	router=""
	boot_rx=""
	boot_tx=""

	os=$(uname -s 2>/dev/null)
	host=$(uname -n 2>/dev/null || hostname 2>/dev/null)
	disk_dir="${HOME:-/}"
	[ -d "$disk_dir" ] || disk_dir=/
	disk_path=$disk_dir

	if [ -r /proc/stat ] && [ -r /proc/meminfo ]; then
		# Linux: 1-second deltas for CPU (all and per-core) and network.
		chip=$(awk -F: '/^model name|^Hardware|^Processor/ {
			v = $2
			gsub(/^[ \t]+|[ \t]+$/, "", v)
			if (v != "") { print v; exit }
		}' /proc/cpuinfo 2>/dev/null)

		stat1=$(awk '/^cpu[0-9]* /' /proc/stat 2>/dev/null)
		net1=$(awk 'NR > 2 { gsub(/:/, " "); if ($1 == "lo") next; rx += $2; tx += $10 } END { printf "%.0f %.0f", rx + 0, tx + 0 }' /proc/net/dev 2>/dev/null)
		sleep 1
		stat2=$(awk '/^cpu[0-9]* /' /proc/stat 2>/dev/null)
		net2=$(awk 'NR > 2 { gsub(/:/, " "); if ($1 == "lo") next; rx += $2; tx += $10 } END { printf "%.0f %.0f", rx + 0, tx + 0 }' /proc/net/dev 2>/dev/null)

		calc=$(printf '%s\n@@\n%s\n' "$stat1" "$stat2" | awk '
			$0 == "@@" { phase = 1; next }
			{
				name = $1
				t = 0
				for (i = 2; i <= 9; i++) t += $i
				idle = $5 + $6
				if (phase == 0) {
					t1[name] = t
					i1[name] = idle
					order[++n] = name
				} else {
					t2[name] = t
					i2[name] = idle
				}
			}
			END {
				if (("cpu" in t1) && ("cpu" in t2)) {
					dt = t2["cpu"] - t1["cpu"]
					p = 0
					if (dt > 0) p = 100 * (dt - (i2["cpu"] - i1["cpu"])) / dt
					if (p < 0) p = 0
					if (p > 100) p = 100
					printf "%.1f\n", p
				} else {
					print ""
				}
				csv = ""
				for (j = 1; j <= n; j++) {
					nm = order[j]
					if (nm == "cpu" || !(nm in t2)) continue
					dt = t2[nm] - t1[nm]
					p = 0
					if (dt > 0) p = 100 * (dt - (i2[nm] - i1[nm])) / dt
					if (p < 0) p = 0
					if (p > 100) p = 100
					csv = csv (csv == "" ? "" : ",") sprintf("%.0f", p)
				}
				print csv
			}
		')
		cpu=$(printf '%s\n' "$calc" | sed -n '1p')
		core_loads=$(printf '%s\n' "$calc" | sed -n '2p')

		set -- $net1
		rx1=${1:-0}
		tx1=${2:-0}
		set -- $net2
		rx2=${1:-0}
		tx2=${2:-0}
		boot_rx=$rx1
		boot_tx=$tx1
		net_rx=$(awk -v a="$rx1" -v b="$rx2" 'BEGIN { d = b - a; if (d < 0) d = 0; printf "%.0f", d }')
		net_tx=$(awk -v a="$tx1" -v b="$tx2" 'BEGIN { d = b - a; if (d < 0) d = 0; printf "%.0f", d }')

		mem=$(awk '
			/^MemTotal:/ { t = $2 }
			/^MemAvailable:/ { a = $2 }
			/^MemFree:/ { f = $2 }
			/^Buffers:/ { b = $2 }
			/^Cached:/ { c = $2 }
			END {
				if (a == "") a = f + b + c
				u = t - a
				if (u < 0) u = 0
				free = t - u
				if (free < 0) free = 0
				printf "%.0f %.0f %.0f", u * 1024, t * 1024, free * 1024
			}
		' /proc/meminfo 2>/dev/null)
		set -- $mem
		mem_used=${1:-}
		mem_total=${2:-}
		mem_free=${3:-}

		swap=$(awk '
			/^SwapTotal:/ { t = $2 }
			/^SwapFree:/ { f = $2 }
			END {
				u = t - f
				if (u < 0) u = 0
				printf "%.0f %.0f", u * 1024, t * 1024
			}
		' /proc/meminfo 2>/dev/null)
		set -- $swap
		swap_used=${1:-}
		swap_total=${2:-}

		disk=$(df -Pk "$disk_dir" 2>/dev/null | awk 'NR == 2 { printf "%.0f %.0f", $3 * 1024, $2 * 1024 }')
		set -- $disk
		disk_used=${1:-}
		disk_total=${2:-}

		cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null || awk '/^processor/ { n++ } END { print n + 0 }' /proc/cpuinfo 2>/dev/null)
		physical=$(awk -F: '
			/^physical id/ { p = $2; gsub(/[ \t]/, "", p) }
			/^core id/ { c = $2; gsub(/[ \t]/, "", c); seen[p ":" c] = 1 }
			END { n = 0; for (k in seen) n++; print n }
		' /proc/cpuinfo 2>/dev/null)
		if [ -z "$physical" ] || [ "$physical" -le 0 ]; then
			physical=$cores
		fi
		load=$(awk '{ print $1, $2, $3 }' /proc/loadavg 2>/dev/null)
		uptime=$(awk '{ printf "%.0f", $1 }' /proc/uptime 2>/dev/null)
		iface=$(awk 'NR > 1 && $2 == "00000000" { print $1; exit }' /proc/net/route 2>/dev/null)
		if [ -n "$iface" ]; then
			router=$(awk 'NR > 1 && $2 == "00000000" {
				g = tolower($3)
				out = ""
				for (i = 0; i < 4; i++) {
					b = substr(g, 7 - i * 2, 2)
					val = 0
					for (j = 1; j <= 2; j++) {
						c = substr(b, j, 1)
						idx = index("0123456789abcdef", c)
						if (idx > 0) val = val * 16 + (idx - 1)
					}
					out = (i == 0 ? val : out "." val)
				}
				print out
				exit
			}' /proc/net/route 2>/dev/null)
			if [ -z "$router" ]; then
				router=$(ip route show default 2>/dev/null | awk '/default via/ { print $3; exit }')
			fi
			ip=$(ip -4 -o addr show dev "$iface" 2>/dev/null | awk '{ split($4, a, "/"); print a[1]; exit }')
			if [ -z "$ip" ]; then
				ip=$(hostname -I 2>/dev/null | awk '{ print $1 }')
			fi
		fi
	else
		# macOS and BSDs: sysctl/vm_stat/top/netstat.
		chip=$(sysctl -n machdep.cpu.brand_string 2>/dev/null)
		cores=$(sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null)
		physical=$(sysctl -n hw.physicalcpu 2>/dev/null)
		perf=$(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null)
		eff=$(sysctl -n hw.perflevel1.physicalcpu 2>/dev/null)
		load=$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' | awk '{ print $1, $2, $3 }')
		boot=$(sysctl -n kern.boottime 2>/dev/null | sed -n 's/.*{ sec = \([0-9][0-9]*\).*/\1/p')
		now=$(date +%s 2>/dev/null)
		if [ -n "$boot" ] && [ -n "$now" ]; then
			uptime=$((now - boot))
		fi

		total=$(sysctl -n hw.memsize 2>/dev/null)
		page=$(sysctl -n hw.pagesize 2>/dev/null)
		if [ -n "$total" ] && [ -n "$page" ]; then
			pages=$(vm_stat 2>/dev/null | awk '
				/Pages active:/ { gsub(/[^0-9]/, "", $3); a = $3 }
				/Pages wired down:/ { gsub(/[^0-9]/, "", $4); w = $4 }
				/Pages occupied by compressor:/ { gsub(/[^0-9]/, "", $5); c = $5 }
				END { printf "%.0f", a + w + c }
			')
			mem_used=$(awk -v p="$pages" -v s="$page" 'BEGIN { printf "%.0f", p * s }')
			mem_total=$total
			mem_free=$(awk -v t="$total" -v u="$mem_used" 'BEGIN { f = t - u; if (f < 0) f = 0; printf "%.0f", f }')
		fi

		swap_raw=$(sysctl -n vm.swapusage 2>/dev/null)
		if [ -n "$swap_raw" ]; then
			swap_tok=$(printf '%s\n' "$swap_raw" | awk '{ for (i = 1; i <= NF; i++) { if ($i == "total") t = $(i + 2); else if ($i == "used") u = $(i + 2) } if (t != "") print t, u }')
			set -- $swap_tok
			if [ -n "${1:-}" ]; then
				swap_total=$(bytes_of "$1")
				swap_used=$(bytes_of "${2:-}")
			fi
		fi

		level=$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null)
		case "$level" in
			1) mem_pressure=normal ;;
			2|3) mem_pressure=elevated ;;
			4) mem_pressure=critical ;;
		esac

		netstat_sum() {
			netstat -ibn 2>/dev/null | awk '
				$3 ~ /^<Link/ && $1 != "lo0" {
					if (NF >= 11) { rx += $7; tx += $10 } else { rx += $6; tx += $9 }
				}
				END { printf "%.0f %.0f", rx + 0, tx + 0 }
			'
		}
		net1=$(netstat_sum)
		cpu=$(top -l 2 -n 1 -s 1 2>/dev/null | awk -F'[ ,]+' '
			/CPU usage:/ {
				for (i = 1; i <= NF; i++)
					if ($i ~ /idle$/) {
						v = $(i - 1)
						gsub(/[^0-9.]/, "", v)
						if (v ~ /[0-9]/) idle = v
					}
			}
			END {
				if (idle != "") {
					p = 100 - idle
					if (p < 0) p = 0
					if (p > 100) p = 100
					printf "%.1f", p
				}
			}
		')
		net2=$(netstat_sum)
		set -- $net1
		rx1=${1:-0}
		tx1=${2:-0}
		set -- $net2
		rx2=${1:-0}
		tx2=${2:-0}
		boot_rx=$rx1
		boot_tx=$tx1
		net_rx=$(awk -v a="$rx1" -v b="$rx2" 'BEGIN { d = b - a; if (d < 0) d = 0; printf "%.0f", d }')
		net_tx=$(awk -v a="$tx1" -v b="$tx2" 'BEGIN { d = b - a; if (d < 0) d = 0; printf "%.0f", d }')

		disk=$(df -Pk "$disk_dir" 2>/dev/null | awk 'NR == 2 { printf "%.0f %.0f", $3 * 1024, $2 * 1024 }')
		set -- $disk
		disk_used=${1:-}
		disk_total=${2:-}

		iface=$(route -n get default 2>/dev/null | awk '/interface:/ { print $2; exit }')
		router=$(route -n get default 2>/dev/null | awk '/gateway:/ { print $2; exit }')
		if [ -n "$iface" ]; then
			ip=$(ipconfig getifaddr "$iface" 2>/dev/null)
		fi
	fi

	[ -n "$host" ] && printf 'host=%s\n' "$host"
	[ -n "$os" ] && printf 'os=%s\n' "$os"
	[ -n "$chip" ] && printf 'chip=%s\n' "$chip"
	[ -n "$cpu" ] && printf 'cpu=%s\n' "$cpu"
	[ -n "$cores" ] && printf 'cores=%s\n' "$cores"
	[ -n "$physical" ] && printf 'physical=%s\n' "$physical"
	[ -n "$perf" ] && printf 'perf=%s\n' "$perf"
	[ -n "$eff" ] && printf 'eff=%s\n' "$eff"
	[ -n "$core_loads" ] && printf 'core_loads=%s\n' "$core_loads"
	[ -n "$load" ] && printf 'load=%s\n' "$load"
	[ -n "$uptime" ] && printf 'uptime=%s\n' "$uptime"
	[ -n "$mem_used" ] && [ -n "$mem_total" ] && printf 'mem_used=%s\nmem_total=%s\n' "$mem_used" "$mem_total"
	[ -n "$mem_free" ] && printf 'mem_free=%s\n' "$mem_free"
	[ -n "$mem_pressure" ] && printf 'mem_pressure=%s\n' "$mem_pressure"
	[ -n "$swap_total" ] && [ -n "$swap_used" ] && printf 'swap_used=%s\nswap_total=%s\n' "$swap_used" "$swap_total"
	[ -n "$disk_used" ] && [ -n "$disk_total" ] && printf 'disk_used=%s\ndisk_total=%s\n' "$disk_used" "$disk_total"
	[ -n "$disk_path" ] && printf 'disk_path=%s\n' "$disk_path"
	[ -n "$net_rx" ] && [ -n "$net_tx" ] && printf 'net_rx=%s\nnet_tx=%s\n' "$net_rx" "$net_tx"
	[ -n "$boot_rx" ] && [ -n "$boot_tx" ] && printf 'boot_rx=%s\nboot_tx=%s\n' "$boot_rx" "$boot_tx"
	[ -n "$iface" ] && printf 'iface=%s\n' "$iface"
	[ -n "$ip" ] && printf 'ip=%s\n' "$ip"
	[ -n "$router" ] && printf 'router=%s\n' "$router"
	emit_cpu_procs
	emit_mem_procs
	return 0
}

while :; do
	start=$(date +%s 2>/dev/null)
	printf '%s\n' "$BEGIN_MARK"
	sample
	printf '%s\n' "$END_MARK"
	if [ -n "$start" ]; then
		end=$(date +%s 2>/dev/null)
		elapsed=$((end - start))
		rest=$((2 - elapsed))
		[ "$rest" -gt 0 ] && sleep "$rest"
	else
		sleep 2
	fi
done
