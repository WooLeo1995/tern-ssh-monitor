--!strict
-- SSH Monitor, window half: widget-bar meters and rich hover cards for the
-- server the focused pane is ssh'd to. It watches the focused pane's running
-- command (shell integration reports `ssh …`), keeps one `ssh` probe loop
-- connected to that target while the pane runs it, and feeds the four plugin
-- widgets from the probe's samples. The probe itself is probe.sh, sent over
-- the probe's stdin.

local BEGIN_MARK = "---sshmon-begin---"
local END_MARK = "---sshmon-end---"
local PROBE = tern.fs.read("probe.sh", 64 * 1024)

local POLL_MS = 1000
local RETRY_MS = 15000
local CONNECT_TIMEOUT_MS = 10000
local STALE_MS = 15000

local SERIES_MAX = 120
local MAX_CORE_BARS = 120
local CARD_SPAN = 40
local HISTORY_NET_FLOOR = 64 * 1024

tern.i18n.load({
	en = { refresh = "Refresh" },
	zh = { refresh = "刷新" },
	["zh-Hans"] = { refresh = "刷新" },
})

type Target = {
	key: string,
	dest: string,
	argv: { string },
}

type ProcInfo = {
	pct: number,
	name: string,
	what: string,
}

type MemProcInfo = {
	bytes: number,
	name: string,
	what: string,
}

type Sample = {
	host: string?,
	os: string?,
	chip: string?,
	cpu: number?,
	cores: number?,
	physical: number?,
	perf: number?,
	eff: number?,
	core_loads: { number }?,
	load: string?,
	uptime: number?,
	mem_used: number?,
	mem_total: number?,
	mem_free: number?,
	mem_pressure: string?,
	swap_used: number?,
	swap_total: number?,
	disk_used: number?,
	disk_total: number?,
	disk_path: string?,
	net_rx: number?,
	net_tx: number?,
	boot_rx: number?,
	boot_tx: number?,
	iface: string?,
	ip: string?,
	router: string?,
	procs: { ProcInfo },
	mprocs: { MemProcInfo },
	at: number,
}

type History = {
	cpu: { number },
	mem: { number },
	disk: { number },
	net: { number },
	rx: { number },
	tx: { number },
	net_at: { number },
	boot_rx: { number },
	boot_tx: { number },
}

type Monitor = {
	key: string,
	target: Target,
	child: any?,
	lines: { string },
	in_block: boolean,
	stderr_text: string,
	started: number,
	last_output: number,
	last_block: number,
	got_sample: boolean,
}

local targets: { [number]: Target } = {}
local samples: { [string]: Sample } = {}
local errors: { [string]: string } = {}
local histories: { [string]: History } = {}
local retry_at: { [string]: number } = {}
local active_key: string? = nil
local monitor: Monitor? = nil

local EMPTY_HISTORY: History = { cpu = {}, mem = {}, disk = {}, net = {}, rx = {}, tx = {}, net_at = {}, boot_rx = {}, boot_tx = {} }

-- Formatting and localization -----------------------------------------

local function clamp01(v: number): number
	if v ~= v then
		return 0
	end
	if v < 0 then
		return 0
	elseif v > 1 then
		return 1
	end
	return v
end

local function push(list: { number }, v: number)
	table.insert(list, v)
	while #list > SERIES_MAX do
		table.remove(list, 1)
	end
end

local function tail(src: { number }, n: number): { number }
	local out: { number } = {}
	local start = math.max(1, #src - n + 1)
	for i = start, #src do
		table.insert(out, src[i])
	end
	return out
end

local function copy_series(src: { number }): { number }
	local out: { number } = {}
	for i = 1, #src do
		out[i] = clamp01(src[i])
	end
	return out
end

-- Tern's own meter readings split a figure and unit: whole bytes under
-- 1000, one decimal under 10 and none above.
local function fmt_parts(n: number): (string, string)
	local units = { "B", "KB", "MB", "GB", "TB" }
	if n < 1000 then
		return tostring(math.floor(n)), units[1]
	end
	local v = n / 1024
	local i = 2
	while v >= 999.5 and i < #units do
		v = v / 1024
		i += 1
	end
	if v < 9.95 then
		return string.format("%.1f", v), units[i]
	end
	return string.format("%.0f", v), units[i]
end

local function fmt_size(n: number): string
	local figure, unit = fmt_parts(n)
	return figure .. " " .. unit
end

local function fmt_speed(n: number): string
	local figure, unit = fmt_parts(n)
	local per = if unit == "B" then "B/s" else unit .. "/s"
	return figure .. " " .. per
end

local function fmt_pct(share: number): string
	return string.format("%.0f%%", clamp01(share) * 100)
end

-- Formats a built-in widget-card message (`widgets.<key>`), so the plugin's
-- cards use the same wording and language as Tern's own cards.
local function tr(key: string, args: { [string]: any }?, fallback: string?): string
	local value = tern.i18n.host_t("stencil-tern", "widgets." .. key, args)
	if value ~= nil then
		return value
	end
	local text = fallback or key
	if args ~= nil then
		text = string.gsub(text, "{([%w]+)}", function(k: string): string
			local v = args[k]
			if v ~= nil then
				return tostring(v)
			end
			return "{" .. k .. "}"
		end)
	end
	return text
end

local function level_tone(share: number, warn: number, bad: number): string?
	if share >= bad then
		return "error"
	elseif share >= warn then
		return "warn"
	end
	return nil
end

local function history_peak_mean(src: { number }, n: number): (number, number, number)
	local count = math.min(#src, n)
	if count <= 0 then
		return 0, 0, 0
	end
	local peak, sum = 0, 0
	for i = #src - count + 1, #src do
		local v = src[i]
		if v > peak then
			peak = v
		end
		sum += v
	end
	return peak, sum / count, count
end

local function net_domain(h: History): number
	local peak = HISTORY_NET_FLOOR
	for _, v in ipairs(h.net) do
		if v > peak then
			peak = v
		end
	end
	if peak <= HISTORY_NET_FLOOR then
		return HISTORY_NET_FLOOR
	end
	local octave = math.ceil((math.log(peak / HISTORY_NET_FLOOR) / math.log(2)) * 4) / 4
	return HISTORY_NET_FLOOR * 2 ^ octave
end

local function fmt_duration(seconds: number): string
	local s = math.max(0, math.floor(seconds))
	if s == 0 then
		return ""
	end
	local d = math.floor(s / 86400)
	local h = math.floor((s % 86400) / 3600)
	local m = math.floor((s % 3600) / 60)
	if d > 0 then
		return tr("cards_cpu.d_h", { d = d, h = h }, "{d}d {h}h")
	elseif h > 0 then
		return tr("cards_cpu.h_m", { h = h, m = m }, "{h}h {m}m")
	end
	return tr("cards_cpu.m", { m = m }, "{m}m")
end

local function fmt_uptime_label(seconds: number?): string
	if seconds == nil or seconds <= 0 then
		return ""
	end
	return tr("cards_cpu.up", { up = fmt_duration(seconds) }, "up {up}")
end

-- Command line parsing ------------------------------------------------

local function tokenize(line: string): { string }
	local tokens: { string } = {}
	local cur = ""
	local quote: string? = nil
	local escaped = false
	local i = 1
	while i <= #line do
		local c = string.sub(line, i, i)
		if escaped then
			cur = cur .. c
			escaped = false
		elseif quote ~= nil then
			if c == quote then
				quote = nil
			elseif c == "\\" and quote == '"' then
				escaped = true
			else
				cur = cur .. c
			end
		elseif c == "'" or c == '"' then
			quote = c
		elseif c == "\\" then
			escaped = true
		elseif c == " " or c == "\t" then
			if cur ~= "" then
				table.insert(tokens, cur)
				cur = ""
			end
		else
			cur = cur .. c
		end
		i += 1
	end
	if cur ~= "" then
		table.insert(tokens, cur)
	end
	return tokens
end

local function basename(word: string): string
	return string.match(word, "([^/\\]+)$") or word
end

local WITH_ARG: { [string]: boolean } = {
	b = true,
	c = true,
	B = true,
	D = true,
	e = true,
	E = true,
	F = true,
	i = true,
	I = true,
	J = true,
	l = true,
	L = true,
	m = true,
	o = true,
	O = true,
	p = true,
	Q = true,
	R = true,
	S = true,
	w = true,
	W = true,
}

local KEEP_ARG: { [string]: boolean } = {
	b = true,
	F = true,
	i = true,
	J = true,
	l = true,
	o = true,
	p = true,
	S = true,
}

-- Parses an ssh command line into the probe invocation, or nil when the line
-- is not a plain ssh command.
local function parse_ssh(line: string): Target?
	local tokens = tokenize(line)
	local start = 1
	while start <= #tokens and string.match(tokens[start], "^[%a_][%w_]*=") do
		start += 1
	end
	if start > #tokens then
		return nil
	end
	local program = string.lower(basename(tokens[start]))
	if program == "ssh.exe" then
		program = "ssh"
	end
	if program ~= "ssh" then
		return nil
	end

	local kept: { string } = {}
	local dest: string? = nil
	local i = start + 1
	while i <= #tokens do
		local tok = tokens[i]
		if tok == "--" then
			dest = tokens[i + 1]
			break
		elseif string.sub(tok, 1, 1) == "-" and #tok >= 2 then
			local ch = string.sub(tok, 2, 2)
			if WITH_ARG[ch] then
				local value: string? = nil
				if #tok > 2 then
					value = string.sub(tok, 3)
				else
					i += 1
					value = tokens[i]
				end
				if value == nil then
					return nil
				end
				if KEEP_ARG[ch] then
					table.insert(kept, "-" .. ch)
					table.insert(kept, value)
				end
			elseif tok == "-4" or tok == "-6" then
				table.insert(kept, tok)
			end
		else
			dest = tok
			break
		end
		i += 1
	end
	if dest == nil or dest == "" or string.sub(dest, 1, 1) == "-" then
		return nil
	end

	local argv: { string } = {
		"ssh",
		"-o", "BatchMode=yes",
		"-o", "ConnectTimeout=4",
		"-o", "ClearAllForwardings=yes",
		"-o", "RequestTTY=no",
		"-o", "RemoteCommand=none",
		"-o", "ServerAliveInterval=5",
		"-o", "ServerAliveCountMax=2",
	}
	for _, arg in ipairs(kept) do
		table.insert(argv, arg)
	end
	table.insert(argv, dest)
	table.insert(argv, "sh")
	table.insert(argv, "-s")

	return {
		key = table.concat(argv, "\0"),
		dest = dest,
		argv = argv,
	}
end

-- Probe output parsing ------------------------------------------------

local function parse_numbers_csv(text: string?): { number }?
	if text == nil or text == "" then
		return nil
	end
	local out: { number } = {}
	for part in string.gmatch(text, "[^,]+") do
		local n = tonumber(part)
		if n ~= nil and n == n and n ~= math.huge and n ~= -math.huge then
			table.insert(out, n)
		end
	end
	if #out == 0 then
		return nil
	end
	return out
end

local function parse_cpu_procs(raw: { [string]: string }): { ProcInfo }
	local out: { ProcInfo } = {}
	for i = 1, 5 do
		local v = raw["proc" .. i]
		if v ~= nil then
			local pct_s, name, what = string.match(v, "^([^|]*)|([^|]*)|(.*)$")
			local pct = if pct_s ~= nil then tonumber(pct_s) else nil
			if pct ~= nil and name ~= nil and what ~= nil then
				table.insert(out, { pct = pct, name = name, what = what })
			end
		end
	end
	return out
end

local function parse_mem_procs(raw: { [string]: string }): { MemProcInfo }
	local out: { MemProcInfo } = {}
	for i = 1, 5 do
		local v = raw["mproc" .. i]
		if v ~= nil then
			local bytes_s, name, what = string.match(v, "^([^|]*)|([^|]*)|(.*)$")
			local bytes = if bytes_s ~= nil then tonumber(bytes_s) else nil
			if bytes ~= nil and name ~= nil and what ~= nil then
				table.insert(out, { bytes = bytes, name = name, what = what })
			end
		end
	end
	return out
end

local function parse_block(lines: { string }): (Sample?, string?)
	local raw: { [string]: string } = {}
	for _, line in ipairs(lines) do
		local k, v = string.match(line, "^([%a_][%w_]*)%s*=%s*(.-)%s*$")
		if k ~= nil then
			raw[k] = v
		end
	end
	local function num(k: string): number?
		local v = raw[k]
		if v == nil then
			return nil
		end
		local n = tonumber(v)
		if n == nil or n ~= n or n == math.huge or n == -math.huge then
			return nil
		end
		return n
	end
	local sample: Sample = {
		host = raw.host,
		os = raw.os,
		chip = raw.chip,
		cpu = num("cpu"),
		cores = num("cores"),
		physical = num("physical"),
		perf = num("perf"),
		eff = num("eff"),
		core_loads = parse_numbers_csv(raw.core_loads),
		load = raw.load,
		uptime = num("uptime"),
		mem_used = num("mem_used"),
		mem_total = num("mem_total"),
		mem_free = num("mem_free"),
		mem_pressure = raw.mem_pressure,
		swap_used = num("swap_used"),
		swap_total = num("swap_total"),
		disk_used = num("disk_used"),
		disk_total = num("disk_total"),
		disk_path = raw.disk_path,
		net_rx = num("net_rx"),
		net_tx = num("net_tx"),
		boot_rx = num("boot_rx"),
		boot_tx = num("boot_tx"),
		iface = raw.iface,
		ip = raw.ip,
		router = raw.router,
		procs = parse_cpu_procs(raw),
		mprocs = parse_mem_procs(raw),
		at = tern.now(),
	}
	if
		sample.cpu == nil
		and sample.mem_total == nil
		and sample.disk_total == nil
		and sample.net_rx == nil
	then
		return nil, tern.i18n.t("err_no_metrics")
	end
	return sample, nil
end

local function last_line(text: string): string
	local out = ""
	for line in string.gmatch(text, "[^\r\n]+") do
		local trimmed = string.match(line, "^%s*(.-)%s*$")
		if trimmed ~= nil and trimmed ~= "" then
			out = trimmed
		end
	end
	return out
end

local function apply_sample(mon: Monitor, sample: Sample)
	mon.got_sample = true
	samples[mon.key] = sample
	errors[mon.key] = nil
	retry_at[mon.key] = nil

	local h = histories[mon.key]
	if h == nil then
		h = { cpu = {}, mem = {}, disk = {}, net = {}, rx = {}, tx = {}, net_at = {}, boot_rx = {}, boot_tx = {} }
		histories[mon.key] = h
	end
	if sample.cpu ~= nil then
		push(h.cpu, clamp01(sample.cpu / 100))
	end
	if sample.mem_used ~= nil and sample.mem_total ~= nil and sample.mem_total > 0 then
		push(h.mem, clamp01(sample.mem_used / sample.mem_total))
	end
	if sample.disk_used ~= nil and sample.disk_total ~= nil and sample.disk_total > 0 then
		push(h.disk, clamp01(sample.disk_used / sample.disk_total))
	end
	if sample.net_rx ~= nil and sample.net_tx ~= nil then
		push(h.net, sample.net_rx + sample.net_tx)
		push(h.rx, sample.net_rx)
		push(h.tx, sample.net_tx)
		push(h.net_at, sample.at)
		push(h.boot_rx, sample.boot_rx or -1)
		push(h.boot_tx, sample.boot_tx or -1)
	end
	tern.chrome.refresh()
end

-- Monitor lifecycle ---------------------------------------------------

local function stop_monitor()
	local mon = monitor
	monitor = nil
	if mon ~= nil and mon.child ~= nil then
		pcall(function()
			mon.child:kill()
		end)
	end
end

local function on_line(mon: Monitor, line: string)
	if monitor ~= mon then
		return
	end
	mon.last_output = tern.now()
	if line == BEGIN_MARK then
		mon.in_block = true
		mon.lines = {}
	elseif line == END_MARK then
		if mon.in_block then
			local sample, err = parse_block(mon.lines)
			if sample ~= nil then
				mon.last_block = tern.now()
				apply_sample(mon, sample)
			else
				errors[mon.key] = err or tern.i18n.t("err_no_metrics")
				tern.chrome.refresh()
			end
		end
		mon.in_block = false
		mon.lines = {}
	elseif mon.in_block and #mon.lines < 64 then
		table.insert(mon.lines, line)
	end
end

local function on_stderr(mon: Monitor, line: string)
	if monitor ~= mon then
		return
	end
	local text = mon.stderr_text .. line .. "\n"
	if #text > 2048 then
		text = string.sub(text, #text - 2047)
	end
	mon.stderr_text = text
end

local function on_exit(mon: Monitor, result: SpawnExit)
	if monitor ~= mon then
		return
	end
	monitor = nil
	local msg: string
	if mon.got_sample then
		msg = tern.i18n.t("err_ssh_closed")
	elseif result.status ~= 0 then
		local detail = last_line(mon.stderr_text)
		if detail == "" then
			msg = tern.i18n.t("err_ssh_status", { status = tostring(result.status) })
		else
			msg = detail
		end
	else
		msg = tern.i18n.t("err_probe_closed")
	end
	errors[mon.key] = msg
	retry_at[mon.key] = tern.now() + RETRY_MS
	tern.chrome.refresh()
end

local function start_monitor(target: Target)
	stop_monitor()
	local now = tern.now()
	local mon: Monitor = {
		key = target.key,
		target = target,
		lines = {},
		in_block = false,
		stderr_text = "",
		started = now,
		last_output = now,
		last_block = 0,
		got_sample = false,
	}
	monitor = mon
	local ok, child = pcall(tern.process.spawn, target.argv, {
		stdout = function(line: string)
			on_line(mon, line)
		end,
		stderr = function(line: string)
			on_stderr(mon, line)
		end,
		exit = function(result: SpawnExit)
			on_exit(mon, result)
		end,
	})
	if not ok then
		if monitor == mon then
			monitor = nil
		end
		errors[target.key] = tern.i18n.t("err_start_ssh", { err = tostring(child) })
		retry_at[target.key] = now + RETRY_MS
		tern.chrome.refresh()
		return
	end
	mon.child = child
	local okw, werr = pcall(function()
		child:write(PROBE)
		child:close_stdin()
	end)
	if not okw then
		if monitor == mon then
			monitor = nil
		end
		pcall(function()
			child:kill()
		end)
		errors[target.key] = tern.i18n.t("err_start_probe", { err = tostring(werr) })
		retry_at[target.key] = now + RETRY_MS
		tern.chrome.refresh()
	end
end

local function ensure_monitor(target: Target)
	if monitor ~= nil and monitor.key == target.key then
		return
	end
	if monitor ~= nil then
		stop_monitor()
	end
	local now = tern.now()
	local wait = retry_at[target.key]
	if wait ~= nil and now < wait then
		return
	end
	start_monitor(target)
end

local function sync(cx: WindowCx)
	local focused = cx.session:focused()
	local target: Target? = nil
	if focused ~= nil then
		local info = cx.session:pane(focused)
		local line: string? = nil
		if info ~= nil and info.running ~= nil then
			line = info.running.line
		end
		if line ~= nil then
			target = parse_ssh(line)
		end
		targets[focused] = target
	end
	local key: string? = if target ~= nil then target.key else nil
	local changed = key ~= active_key
	active_key = key

	if target == nil then
		if monitor ~= nil then
			stop_monitor()
			changed = true
		end
		if changed then
			tern.chrome.refresh()
		end
		return
	end

	if monitor ~= nil and monitor.key ~= target.key then
		stop_monitor()
		changed = true
	end
	ensure_monitor(target)

	if monitor ~= nil then
		local now = tern.now()
		local since = monitor.last_output
		if monitor.got_sample and monitor.last_block > since then
			since = monitor.last_block
		end
		local limit = if monitor.got_sample then STALE_MS else CONNECT_TIMEOUT_MS
		if now - since > limit then
			local msg = if monitor.got_sample
				then tern.i18n.t("err_probe_no_updates")
				else tern.i18n.t("err_probe_timeout")
			local mkey = monitor.key
			stop_monitor()
			errors[mkey] = msg
			retry_at[mkey] = now + RETRY_MS
			changed = true
		end
	end
	if target ~= nil then
		local last = samples[target.key]
		if last ~= nil and (errors[target.key] ~= nil or tern.now() - last.at > STALE_MS) then
			changed = true
		end
	end
	if changed then
		tern.chrome.refresh()
	end
end

-- Rich widget cards ---------------------------------------------------

local function truncate_text(text: string, limit: number): string
	if #text <= limit then
		return text
	end
	local cut = limit - 3
	if cut <= 0 then
		return "…"
	end
	while cut > 0 do
		local b = string.byte(text, cut + 1)
		if b == nil or b < 0x80 or b >= 0xC0 then
			break
		end
		cut -= 1
	end
	return string.sub(text, 1, cut) .. "…"
end

local function meta_text(target: Target, extra: string?, err: string?): string
	local bits: { string } = {}
	if extra ~= nil and extra ~= "" then
		table.insert(bits, extra)
	end
	table.insert(bits, target.dest)
	local base = table.concat(bits, " · ")
	if err == nil or err == "" then
		return truncate_text(base, 200)
	end
	local suffix = " · " .. err
	if #suffix > 180 then
		suffix = " · " .. truncate_text(err, 176)
	end
	local room = 200 - #suffix
	local head = if #base > room then truncate_text(base, room) else base
	return head .. suffix
end

local function fmt_age(ms: number): string
	local sec = math.max(0, math.floor(ms / 1000))
	if sec < 60 then
		return tern.i18n.t("age_seconds", { n = sec })
	elseif sec < 3600 then
		return tern.i18n.t("age_minutes", { n = math.floor(sec / 60) })
	end
	return tern.i18n.t("age_hours", { n = math.floor(sec / 3600) })
end

local function sample_stale(sample: Sample, err: string?): (boolean, string)
	local age_ms = math.max(0, tern.now() - sample.at)
	local stale = (err ~= nil and err ~= "") or age_ms > STALE_MS
	return stale, fmt_age(age_ms)
end

local function add_meta_rows(rows: { any }, target: Target, extra: string?, sample: Sample, err: string?)
	local stale, age = sample_stale(sample, err)
	table.insert(rows, {
		id = "meta",
		text = meta_text(target, extra, err),
		tone = if stale then "muted" else nil,
	})
	if stale then
		table.insert(rows, {
			id = "stale",
			text = tern.i18n.t("stale_data", { age = age }),
			tone = "muted",
		})
	end
	return stale
end

local function foot_row(uptime: number?): any
	return {
		id = "foot",
		label = fmt_uptime_label(uptime),
		text = "",
		actions = { { id = "refresh", label = tern.i18n.t("refresh") } },
	}
end

local function state_card(target: Target, err: string?): { any }
	local rows: { any } = { { id = "meta", text = truncate_text(target.dest, 200) } }
	if err ~= nil and err ~= "" then
		table.insert(rows, {
			id = "probe-error",
			text = truncate_text(tern.i18n.t("probe_failed", { err = err }), 200),
			tone = "error",
		})
	else
		table.insert(rows, { id = "probe-pending", text = tern.i18n.t("sampling"), tone = "muted" })
	end
	table.insert(rows, foot_row(nil))
	return rows
end

local function chart_bar(value: number, title: string?, tone: string?): any
	return { value = clamp01(value), title = title, tone = tone }
end

local function tail_series(src: { number }, n: number, title: string, warn: number?, bad: number?): { any }
	local values = tail(src, n)
	local out: { any } = {}
	for i, v in ipairs(values) do
		local share = clamp01(v)
		local tone = if bad ~= nil and warn ~= nil then level_tone(share, warn, bad) else nil
		out[i] = chart_bar(share, string.format("%s %.0f%%", title, share * 100), tone)
	end
	return out
end

local function pad_points(series: { any }, n: number): { any }
	local count = #series
	if count >= n then
		return series
	end
	local out: { any } = {}
	local lead = n - count
	for i = 1, lead do
		out[i] = 0
	end
	for i = 1, count do
		out[lead + i] = series[i]
	end
	return out
end

local function cpu_card(target: Target, sample: Sample, h: History, err: string?): { any }
	local rows: { any } = {}
	local share = clamp01((sample.cpu or 0) / 100)
	local chip_or_host = if sample.chip ~= nil and sample.chip ~= ""
		then sample.chip
		elseif sample.host ~= nil and sample.host ~= ""
		then sample.host
		else ""
	add_meta_rows(rows, target, chip_or_host, sample, err)

	local load_text = ""
	if sample.load ~= nil and sample.load ~= "" then
		load_text = tr("cards_cpu.load", nil, "Load") .. " " .. sample.load
	end
	table.insert(rows, { id = "hero", label = fmt_pct(share), text = load_text })

	local cpu_points = pad_points(tail_series(h.cpu, CARD_SPAN, tr("cards_cpu.cpu", nil, "CPU"), 0.80, 0.95), CARD_SPAN)
	table.insert(rows, {
		id = "history",
		chart = { kind = "spark", series = cpu_points, min = 0, max = 1 },
	})

	local peak, mean, count = history_peak_mean(h.cpu, CARD_SPAN)
	local stats = ""
	if count > 0 then
		stats = string.format(
			"%s %.0f%%  %s %.0f%%",
			tr("cards_cpu.avg", nil, "avg"),
			mean * 100,
			tr("cards_cpu.peak", nil, "peak"),
			peak * 100
		)
	end
	table.insert(rows, {
		id = "axis",
		label = tr("cards_cpu.last_s", { value = CARD_SPAN * 2 }, "Last {value} s"),
		text = stats,
	})

	local core_count = sample.cores or (if sample.core_loads ~= nil then #sample.core_loads else 0)
	local core_heading = ""
	if core_count == 1 then
		core_heading = tr("cards_cpu.label_1_core", nil, "1 core")
	elseif core_count > 1 then
		core_heading = tr("cards_cpu.cores", { n = core_count }, "{n} cores")
	end
	local kinds = ""
	if sample.perf ~= nil and sample.eff ~= nil and sample.perf > 0 then
		kinds = tern.i18n.t("cpu_kinds", { perf = sample.perf, eff = sample.eff })
	elseif sample.physical ~= nil and sample.physical > 0 and (core_count == 0 or sample.physical < core_count) then
		kinds = tr("cards_cpu.physical_cores", { n = sample.physical }, "{n} physical")
	end
	local loads = sample.core_loads
	if loads ~= nil and #loads > 0 then
		if core_heading ~= "" or kinds ~= "" then
			table.insert(rows, { text = core_heading, label = kinds, heading = true })
		end
		local bars: { any } = {}
		local bucket = math.ceil(#loads / MAX_CORE_BARS)
		local from = 1
		while from <= #loads do
			local to = math.min(from + bucket - 1, #loads)
			local total = 0
			for i = from, to do
				total += loads[i]
			end
			local avg = total / (to - from + 1)
			local s = clamp01(avg / 100)
			local title = if from == to
				then string.format("%s %d · %.0f%%", tr("cards_cpu.cpu", nil, "CPU"), from, s * 100)
				else string.format("%s %d–%d · %.0f%%", tr("cards_cpu.cpu", nil, "CPU"), from, to, avg)
			table.insert(bars, chart_bar(s, title, level_tone(s, 0.80, 0.95)))
			from = to + 1
		end
		table.insert(rows, {
			id = "cores",
			chart = { kind = "bars", series = bars, min = 0, max = 1 },
		})
	elseif core_heading ~= "" or kinds ~= "" then
		table.insert(rows, { id = "cores-meta", label = core_heading, text = kinds })
	end

	table.insert(rows, {
		text = tr("cards_cpu.top_processes", nil, "Top processes"),
		label = tr("cards_cpu.cpu_2", nil, "% CPU"),
		heading = true,
	})
	if #sample.procs == 0 then
		table.insert(rows, {
			id = "proc-none",
			text = tr("cards_cpu.nothing_is_busy", nil, "Nothing is busy."),
			tone = "muted",
		})
	else
		for i, p in ipairs(sample.procs) do
			local label = p.name
			if p.what ~= "" then
				label = label .. "  " .. p.what
			end
			label = truncate_text(label, 200)
			table.insert(rows, {
				id = "proc-" .. tostring(i),
				label = label,
				text = string.format("%.1f%%", p.pct),
			})
		end
	end
	table.insert(rows, foot_row(sample.uptime))
	return rows
end

local function memory_card(target: Target, sample: Sample, h: History, err: string?): { any }
	local rows: { any } = {}
	local used = sample.mem_used
	local total = sample.mem_total
	if used == nil or total == nil or total <= 0 then
		return rows
	end
	local share = clamp01(used / total)
	local free = if sample.mem_free ~= nil then sample.mem_free else math.max(0, total - used)

	local pressure = ""
	if sample.mem_pressure == "normal" then
		pressure = tr("cards_memory.normal", nil, "Normal")
	elseif sample.mem_pressure == "elevated" then
		pressure = tr("cards_memory.elevated", nil, "Elevated")
	elseif sample.mem_pressure == "critical" then
		pressure = tr("cards_memory.critical", nil, "Critical")
	end
	local extra = if pressure ~= ""
		then tr("cards_memory.memory_pressure", { value = pressure }, "Memory pressure: {value}")
		else ""
	add_meta_rows(rows, target, if extra ~= "" then extra else nil, sample, err)

	local used_figure, used_unit = fmt_parts(used)
	table.insert(rows, {
		id = "hero",
		label = used_figure .. " " .. used_unit,
		text = (string.gsub(
			tr("cards_memory.of_2", { unit = "", value = fmt_size(total) }, "of {value}"),
			"^%s+",
			""
		))
			.. " · "
			.. tr("cards_memory.available", { value = fmt_size(free) }, "{value} available"),
	})
	table.insert(rows, {
		id = "mem-meter",
		label = tr("cards_memory.used", nil, "Used"),
		text = fmt_pct(share),
		meter = share,
		tone = level_tone(share, 0.85, 0.95),
	})

	local peak_share, mean_share, count = history_peak_mean(h.mem, CARD_SPAN)
	local peak_bytes = total * peak_share
	table.insert(rows, {
		text = tr("cards_memory.last_s", { value = CARD_SPAN * 2 }, "Last {value} s"),
		label = if count > 0
			then tr("cards_memory.peak", { value = fmt_size(peak_bytes) }, "Peak {value}")
			else "",
		heading = true,
	})
	table.insert(rows, {
		id = "mem-history",
		chart = {
			kind = "spark",
			series = pad_points(tail_series(h.mem, CARD_SPAN, tr("cards_memory.memory", nil, "Memory"), 0.85, 0.95), CARD_SPAN),
			min = 0,
			max = 1,
		},
	})

	local swap_text = tr("cards_memory.not_in_use", nil, "Not in use")
	if sample.swap_total ~= nil and sample.swap_total > 0 then
		swap_text = string.format(
			"%s / %s",
			fmt_size(sample.swap_used or 0),
			fmt_size(sample.swap_total)
		)
	end
	table.insert(rows, {
		id = "swap",
		label = tr("cards_memory.swap_used", nil, "Swap used"),
		text = swap_text,
	})

	table.insert(rows, {
		text = tr("cards_memory.top_apps", nil, "Top apps"),
		heading = true,
	})
	if #sample.mprocs == 0 then
		table.insert(rows, {
			id = "mem-proc-none",
			text = tr("cards_memory.reading_processes", nil, "Reading processes…"),
			tone = "muted",
		})
	else
		for i, p in ipairs(sample.mprocs) do
			local label = p.name
			if p.what ~= "" then
				label = label .. "  " .. p.what
			end
			label = truncate_text(label, 200)
			table.insert(rows, {
				id = "mem-proc-" .. tostring(i),
				label = label,
				text = fmt_size(p.bytes),
			})
		end
	end
	table.insert(rows, foot_row(sample.uptime))
	return rows
end

local function disk_card(target: Target, sample: Sample, h: History, err: string?): { any }
	local rows: { any } = {}
	local used = sample.disk_used
	local total = sample.disk_total
	if used == nil or total == nil or total <= 0 then
		return rows
	end
	local share = clamp01(used / total)
	local free = math.max(0, total - used)
	add_meta_rows(rows, target, sample.disk_path, sample, err)

	local figure, unit = fmt_parts(free)
	table.insert(rows, {
		id = "hero",
		label = figure .. " " .. unit,
		text = (string.gsub(
			tr("disk.free_2", { unit = "" }, "free"),
			"^%s+",
			""
		))
			.. " · "
			.. tr("disk.used_2", { value = string.format("%.0f", share * 100) }, "{value}% used"),
	})
	table.insert(rows, {
		id = "disk-meter",
		label = tr("disk.used", nil, "used"),
		text = string.format("%s / %s", fmt_size(used), fmt_size(total)),
		meter = share,
		tone = level_tone(share, 0.85, 0.95),
	})

	local peak, _, count = history_peak_mean(h.disk, CARD_SPAN)
	table.insert(rows, {
		text = tr("cards_memory.last_s", { value = CARD_SPAN * 2 }, "Last {value} s"),
		label = if count > 0 then fmt_pct(peak) else "",
		heading = true,
	})
	table.insert(rows, {
		id = "disk-history",
		chart = {
			kind = "spark",
			series = pad_points(tail_series(h.disk, CARD_SPAN, tern.i18n.t("disk_metric"), 0.85, 0.95), CARD_SPAN),
			min = 0,
			max = 1,
		},
	})
	table.insert(rows, foot_row(sample.uptime))
	return rows
end

local function network_card(target: Target, sample: Sample, h: History, err: string?): { any }
	local rows: { any } = {}
	local rx = sample.net_rx
	local tx = sample.net_tx
	if rx == nil or tx == nil then
		return rows
	end
	local extra_bits: { string } = {}
	if sample.ip ~= nil and sample.ip ~= "" then
		table.insert(extra_bits, sample.ip)
	end
	if sample.iface ~= nil and sample.iface ~= "" then
		table.insert(extra_bits, sample.iface)
	end
	add_meta_rows(rows, target, if #extra_bits > 0 then table.concat(extra_bits, " / ") else nil, sample, err)

	table.insert(rows, {
		id = "rx",
		label = fmt_speed(rx),
		text = tr("cards_network.download", nil, "Download"),
	})
	table.insert(rows, {
		id = "tx",
		label = fmt_speed(tx),
		text = tr("cards_network.upload", nil, "Upload"),
	})

	local last_count = math.min(#h.net, CARD_SPAN + 1)
	local last_start = #h.net - last_count + 1
	local n = math.min(#h.net, CARD_SPAN)
	local start = #h.net - n + 1
	local points: { any } = {}
	local peak_rx, peak_tx, sum_rx, sum_tx = 0, 0, 0, 0
	for i = start, #h.net do
		local rx_i = h.rx[i] or 0
		local tx_i = h.tx[i] or 0
		local total_i = rx_i + tx_i
		if rx_i > peak_rx then
			peak_rx = rx_i
		end
		if tx_i > peak_tx then
			peak_tx = tx_i
		end
		sum_rx += rx_i
		sum_tx += tx_i
		table.insert(points, {
			value = total_i,
			title = string.format("↓ %s  ↑ %s", fmt_speed(rx_i), fmt_speed(tx_i)),
		})
	end
	local last_rx_bytes = sum_rx * 2
	local last_tx_bytes = sum_tx * 2
	local last_span_s = math.max(1, n) * 2
	if last_count >= 2 then
		local rx0 = h.boot_rx[last_start] or -1
		local rx1 = h.boot_rx[#h.net] or -1
		local tx0 = h.boot_tx[last_start] or -1
		local tx1 = h.boot_tx[#h.net] or -1
		if rx0 >= 0 and rx1 >= 0 and tx0 >= 0 and tx1 >= 0 then
			local drx = rx1 - rx0
			local dtx = tx1 - tx0
			local span_ms = (h.net_at[#h.net] or 0) - (h.net_at[last_start] or 0)
			if drx >= 0 and dtx >= 0 and span_ms > 0 then
				last_rx_bytes = drx
				last_tx_bytes = dtx
				last_span_s = math.max(1, math.floor(span_ms / 1000 + 0.5))
			end
		end
	end
	local domain = net_domain(h)
	table.insert(rows, {
		id = "net-chart",
		chart = { kind = "spark", series = pad_points(points, CARD_SPAN), min = 0, max = domain },
	})

	table.insert(rows, {
		id = "net-traffic",
		text = tr("cards_network.traffic", nil, "Traffic"),
		label = tr("cards_network.down", nil, "Down") .. "  " .. tr("cards_network.up", nil, "Up"),
		heading = true,
	})
	local avg_div = math.max(1, n)
	table.insert(rows, {
		id = "net-peak",
		label = tr("cards_network.peak", nil, "Peak"),
		text = "↓ " .. fmt_speed(peak_rx) .. "  ↑ " .. fmt_speed(peak_tx),
	})
	table.insert(rows, {
		id = "net-avg",
		label = tr("cards_network.average", nil, "Average"),
		text = "↓ " .. fmt_speed(sum_rx / avg_div) .. "  ↑ " .. fmt_speed(sum_tx / avg_div),
	})
	table.insert(rows, {
		id = "net-last",
		label = tr("cards_memory.last_s", { value = last_span_s }, "Last {value} s"),
		text = "↓ " .. fmt_size(last_rx_bytes) .. "  ↑ " .. fmt_size(last_tx_bytes),
	})
	if sample.boot_rx ~= nil and sample.boot_tx ~= nil then
		table.insert(rows, {
			id = "net-boot",
			label = tr("cards_network.since_boot", nil, "Since boot"),
			text = "↓ " .. fmt_size(sample.boot_rx) .. "  ↑ " .. fmt_size(sample.boot_tx),
		})
	end

	if (sample.ip ~= nil and sample.ip ~= "") or (sample.router ~= nil and sample.router ~= "") then
		table.insert(rows, {
			text = tr("cards_network.connection", nil, "Connection"),
			heading = true,
		})
		if sample.ip ~= nil and sample.ip ~= "" then
			table.insert(rows, {
				id = "net-ip",
				label = tr("cards_network.ip_address", nil, "IP address"),
				text = sample.ip,
			})
		end
		if sample.router ~= nil and sample.router ~= "" then
			table.insert(rows, {
				id = "net-router",
				label = tr("cards_network.router", nil, "Router"),
				text = sample.router,
			})
		end
	end
	table.insert(rows, foot_row(sample.uptime))
	return rows
end

-- Widget rendering ----------------------------------------------------

local function render_metric(metric: string, pane: StatusPaneInfo?): WidgetView?
	if pane == nil then
		return nil
	end
	local target = targets[pane.pane]
	if target == nil then
		return nil
	end
	local key = target.key
	local sample = samples[key]
	local err = errors[key]
	if sample == nil then
		if err ~= nil then
			return {
				text = "?",
				tone = "error",
				title = tern.i18n.t("last_probe_failed", { err = err }),
				card = state_card(target, err),
			}
		end
		return {
			text = "…",
			tone = "muted",
			title = tern.i18n.t("sampling_title", { dest = target.dest }),
			card = state_card(target, nil),
		}
	end

	local stale, age = sample_stale(sample, err)
	local meta = target.dest
	if sample.host ~= nil and sample.host ~= "" and not string.find(target.dest, sample.host, 1, true) then
		meta = meta .. " (" .. sample.host .. ")"
	end
	if sample.os ~= nil and sample.os ~= "" then
		meta = meta .. " · " .. sample.os
	end
	if err ~= nil then
		meta = meta .. "\n" .. tern.i18n.t("last_probe_failed", { err = err })
	end
	if stale then
		meta = meta .. "\n" .. tern.i18n.t("stale_data", { age = age })
	end
	local h = histories[key] or EMPTY_HISTORY

	if metric == "cpu" then
		local cpu = sample.cpu
		if cpu == nil then
			return { text = "--", tone = "muted", title = meta .. "\n" .. tern.i18n.t("not_reported_cpu") }
		end
		local share = clamp01(cpu / 100)
		return {
			text = fmt_pct(share),
			tone = if stale then "muted" else level_tone(share, 0.80, 0.95),
			value = share,
			series = copy_series(h.cpu),
			title = meta .. string.format("\n%s %.0f%%", tr("cards_cpu.cpu", nil, "CPU"), cpu),
			card = cpu_card(target, sample, h, err),
		}
	elseif metric == "memory" then
		local used = sample.mem_used
		local total = sample.mem_total
		if used == nil or total == nil or total <= 0 then
			return { text = "--", tone = "muted", title = meta .. "\n" .. tern.i18n.t("not_reported_memory") }
		end
		local share = clamp01(used / total)
		return {
			text = fmt_pct(share),
			tone = if stale then "muted" else level_tone(share, 0.85, 0.95),
			value = share,
			series = copy_series(h.mem),
			title = meta,
			card = memory_card(target, sample, h, err),
		}
	elseif metric == "disk" then
		local used = sample.disk_used
		local total = sample.disk_total
		if used == nil or total == nil or total <= 0 then
			return { text = "--", tone = "muted", title = meta .. "\n" .. tern.i18n.t("not_reported_disk") }
		end
		local share = clamp01(used / total)
		local free = math.max(0, total - used)
		local figure, unit = fmt_parts(free)
		return {
			text = figure .. " " .. tr("disk.free_2", { unit = unit }, "{unit} free"),
			tone = if stale then "muted" else level_tone(share, 0.85, 0.95),
			value = share,
			series = copy_series(h.disk),
			title = meta,
			card = disk_card(target, sample, h, err),
		}
	elseif metric == "network" then
		local rx = sample.net_rx
		local tx = sample.net_tx
		if rx == nil or tx == nil then
			return { text = "--", tone = "muted", title = meta .. "\n" .. tern.i18n.t("not_reported_network") }
		end
		local total_now = rx + tx
		local domain = net_domain(h)
		local series: { number } = {}
		for i = 1, #h.net do
			series[i] = clamp01(h.net[i] / domain)
		end
		return {
			text = fmt_speed(total_now),
			tone = if stale then "muted" else nil,
			value = clamp01(total_now / domain),
			series = series,
			title = meta,
			card = network_card(target, sample, h, err),
		}
	end
	return nil
end

local function widget(
	id: string,
	name: string,
	description: string,
	icon: string?,
	metric: string,
	styles: { string }
)
	tern.chrome.widget(id, {
		name = name,
		description = description,
		icon = icon,
		styles = styles,
		render = function(pane: StatusPaneInfo?): WidgetView?
			return render_metric(metric, pane)
		end,
	})
end

widget("cpu", tern.i18n.t("widget_cpu_name"), tern.i18n.t("widget_cpu_desc"), "cpu", "cpu", { "graph", "bar", "ring", "text" })
widget("memory", tern.i18n.t("widget_memory_name"), tern.i18n.t("widget_memory_desc"), "ram", "memory", { "bar", "ring", "text" })
widget("disk", tern.i18n.t("widget_disk_name"), tern.i18n.t("widget_disk_desc"), "cylinder", "disk", { "text", "bar", "ring" })
widget("network", tern.i18n.t("widget_network_name"), tern.i18n.t("widget_network_desc"), nil, "network", { "graph", "text" })

-- Commands, events and timers ----------------------------------------

local function refresh_active(target: Target)
	errors[target.key] = nil
	retry_at[target.key] = nil
	stop_monitor()
	active_key = target.key
	start_monitor(target)
	tern.chrome.refresh()
end

local function focused_target(cx: WindowCx): Target?
	local focused = cx.session:focused()
	if focused == nil then
		return nil
	end
	local info = cx.session:pane(focused)
	local line: string? = nil
	if info ~= nil and info.running ~= nil then
		line = info.running.line
	end
	if line == nil then
		return nil
	end
	local target = parse_ssh(line)
	if target ~= nil then
		targets[focused] = target
	end
	return target
end

tern.command({
	id = "refresh",
	title = tern.i18n.t("cmd_title"),
	description = tern.i18n.t("cmd_desc"),
	icon = "monitor",
	group = "SSH Monitor",
	run = function(cx: WindowCx)
		local focused = cx.session:focused()
		if focused == nil then
			cx:toast("warning", tern.i18n.t("toast_no_pane"))
			return
		end
		local target = focused_target(cx)
		if target == nil then
			cx:toast("warning", tern.i18n.t("toast_no_ssh"))
			return
		end
		refresh_active(target)
	end,
})

tern.on("widget_action", function(ev, cx)
	if ev.act == "refresh" then
		local target = if monitor ~= nil then monitor.target else focused_target(cx)
		if target == nil then
			return nil
		end
		refresh_active(target)
		return true
	end
	return nil
end)

tern.on("command_started", function(ev, cx)
	local target = parse_ssh(ev.line)
	if target == nil then
		return
	end
	targets[ev.pane] = target
	errors[target.key] = nil
	retry_at[target.key] = nil
	local focused = cx.session:focused()
	if focused == ev.pane then
		active_key = target.key
		if monitor ~= nil and monitor.key ~= target.key then
			stop_monitor()
		end
		ensure_monitor(target)
	end
	tern.chrome.refresh()
end)

tern.on("command_finished", function(ev, cx)
	if targets[ev.pane] ~= nil then
		targets[ev.pane] = nil
	end
	sync(cx)
end)

tern.on("focus", function(_ev, cx)
	sync(cx)
end)

tern.on("pane_closed", function(ev, cx)
	targets[ev.pane] = nil
	sync(cx)
end)

tern.on("window_start", function(cx)
	sync(cx)
end)

tern.on("unload", function()
	stop_monitor()
end)

local function schedule_tick()
	tern.timer(POLL_MS, function(cx)
		local ok, err = pcall(sync, cx)
		if not ok then
			tern.log.warn("ssh-monitor sync failed", err)
		end
		schedule_tick()
	end)
end

schedule_tick()
