-- Ports block: lists the machine's listening TCP ports and marks which of
-- them an omp process started.
--
-- The ancestry comes from the probe, not from a heuristic here. A row whose
-- chain lost an intermediate parent reports omp=false, and the filter says
-- "unattributed" rather than claiming the row is not omp-launched.

local IS_WINDOWS = tern.runtime.os == "windows"

local PROBE = if IS_WINDOWS
	then {
		"powershell.exe",
		"-NoProfile",
		"-NonInteractive",
		"-ExecutionPolicy",
		"Bypass",
		"-File",
		tern.plugin.dir .. "\\scripts\\ports.ps1",
	}
	else { "sh", tern.plugin.dir .. "/scripts/ports.sh" }

local PROBE_TIMEOUT_MS = 20000
local DEFAULT_AUTO_MINUTES = 5
local REFRESH_OPTION_MINUTES = { 1, 5, 10, 15, 30, 60 }
local ELEVATED_TIMEOUT_MS = 120000
local ELEVATION_CANCELLED_EXIT = 1223

-- Both halves read and write this one key in tern.kv; the window half's status
-- segment has no other way to see what the block found.
local KV_KEY = "last_scan"

-- The filter, auto flag and sort order, which an event handler cannot store in
-- the state table it was handed.
local PREF_KEY = "prefs"

local FILTER_ALL = "all"
local FILTER_OMP = "omp"
local FILTER_OTHER = "other"
local FILTERS = {
	[FILTER_ALL] = true,
	[FILTER_OMP] = true,
	[FILTER_OTHER] = true,
}

local DEFAULT_SORT = { col = "port", dir = "asc" }

-- Header order is importance order left to right; priorities descend in the
-- same order so the rightmost field is the first Tern drops on a narrow pane.
-- Sort metadata lives on the same descriptor so no id is switched on twice.
local COLUMNS = {
	{ id = "port", head = "端口", align = "end", mono = true, priority = 100, grow = 2, truncate = "end", kind = "number", field = "port" },
	{ id = "pid", head = "PID", align = "end", mono = true, priority = 90, grow = 2, truncate = "end", kind = "number", field = "pid" },
	{ id = "proc", head = "进程", align = "start", mono = false, priority = 80, grow = 4, truncate = "end", kind = "text", field = "proc", empty = true },
	{ id = "addr", head = "地址", align = "start", mono = true, priority = 70, grow = 4, truncate = "middle", kind = "text", field = "addr" },
	{ id = "project", head = "项目 / CWD", align = "start", mono = false, priority = 60, grow = 3, truncate = "middle", kind = "text", field = "cwd", empty = true },
	{ id = "started", head = "启动时间", align = "start", mono = true, priority = 50, grow = 0, truncate = "end", kind = "text", field = "started", empty = true },
	{ id = "source", head = "来源", align = "start", mono = false, priority = 40, grow = 0, truncate = "end", kind = "text", source = true },
}

local COLUMN_BY_ID = {}
for _, col in ipairs(COLUMNS) do
	COLUMN_BY_ID[col.id] = col
end

-- Elevated scan results live only in memory: a reload or daemon restart
-- forgets them and the user clicks the button again.
local elevatedRows = {}
local elevatedSeq = 0

local function nowSeconds()
	if os and os.time then
		return os.time()
	end
	return 0
end

local function clockOf(ts)
	if not (os and os.date and type(ts) == "number" and ts > 0) then
		return nil
	end
	local ok, value = pcall(os.date, "%H:%M", ts)
	if ok and type(value) == "string" then
		return value
	end
	return nil
end

local function normalizeFilter(value)
	if FILTERS[value] then
		return value
	end
	return FILTER_ALL
end

local function normalizeMinutes(value)
	if type(value) == "number" then
		for _, minutes in ipairs(REFRESH_OPTION_MINUTES) do
			if value == minutes then
				return minutes
			end
		end
	end
	return DEFAULT_AUTO_MINUTES
end

local function normalizeSort(sort)
	if type(sort) == "table" and type(sort.col) == "string" and COLUMN_BY_ID[sort.col]
		and (sort.dir == "asc" or sort.dir == "desc")
	then
		return { col = sort.col, dir = sort.dir }
	end
	return { col = DEFAULT_SORT.col, dir = DEFAULT_SORT.dir }
end

local function readPrefs()
	local prefs = tern.kv.get(PREF_KEY)
	if type(prefs) ~= "table" then
		prefs = {}
	end
	local auto = prefs.auto
	if type(auto) ~= "boolean" then
		auto = true
	end
	return {
		filter = normalizeFilter(prefs.filter),
		auto = auto,
		sort = normalizeSort(prefs.sort),
		autoMinutes = normalizeMinutes(prefs.autoMinutes),
	}
end

local function writePrefs(prefs)
	tern.kv.set(PREF_KEY, {
		filter = prefs.filter,
		auto = prefs.auto,
		sort = { col = prefs.sort.col, dir = prefs.sort.dir },
		autoMinutes = prefs.autoMinutes,
	})
end

--!strict
local function stripBom(text)
	return (text:gsub("^\239\187\191", ""))
end

-- netstat and ss hard-wrap long rows, which lands a newline inside the JSON
-- array. The probe emits one document, so rejoining the wrapped rows is safe.
local function unwrap(text)
	return (text:gsub("\r\n", "\n"):gsub("\n%s*\n", "\n"))
end

local function parse(text)
	local raw = unwrap(stripBom(text))
	if raw == "" then
		return nil, "探针没有输出"
	end
	local ok, value = pcall(tern.json.decode, raw)
	if not ok then
		return nil, "探针输出不是 JSON：" .. tostring(value):sub(1, 200)
	end
	if type(value) ~= "table" then
		return nil, "探针没有返回数据"
	end
	-- One row decodes to an object keyed by field name; no key means no rows.
	if value.port == nil and value[1] == nil then
		return {}, nil
	end
	return value, nil
end

local function describe(detail)
	if #detail > 300 then
		return detail:sub(1, 300) .. "..."
	end
	return detail
end

-- tern.process.run has two shapes: without a callback it returns an
-- Awaitable, which in a plugin VM is not a value to read but a handle to wait
-- on. A block is host-side, so the callback form is the one that hands back a
-- ProcessResult. Spawn failures raise, so the call is wrapped and turned into
-- a scan error rather than breaking the block.
local function interpretResult(result, opts)
	if type(result) ~= "table" then
		return nil, opts.no_result
	end
	local stdout = type(result.stdout) == "string" and result.stdout or ""
	local stderr = type(result.stderr) == "string" and result.stderr or ""
	if result.timed_out then
		return nil, opts.timeout_fmt:format(opts.timeout_ms)
	end
	local detail = stderr
	if not opts.stderr_only and #detail == 0 then
		detail = stdout
	end
	local status = result.status
	if type(status) ~= "number" then
		return nil, opts.no_status .. (#detail > 0 and ("：" .. describe(detail)) or "")
	end
	if status ~= 0 then
		if opts.fail_prefix and #detail > 0 then
			return nil, opts.fail_prefix .. describe(detail), status
		end
		local suffix = if not opts.fail_prefix and #detail > 0 then "：" .. describe(detail) else ""
		return nil, opts.exit_fmt:format(status) .. suffix, status
	end
	return { status = status, stdout = stdout, stderr = stderr }, nil
end

local PROBE_RESULT_OPTS = {
	timeout_ms = PROBE_TIMEOUT_MS,
	timeout_fmt = "探针在 %dms 后超时",
	no_result = "探针没有返回结果",
	no_status = "探针没有返回退出状态",
	exit_fmt = "探针退出码 %d",
}

local function collect(done)
	local ok, err = pcall(tern.process.run, PROBE, { timeout_ms = PROBE_TIMEOUT_MS }, function(result, _cx)
		local data, errorText = interpretResult(result, PROBE_RESULT_OPTS)
		if errorText then
			done({}, errorText)
			return
		end
		local rows, parseErr = parse(data.stdout)
		done(rows or {}, parseErr)
	end)
	if not ok then
		done({}, "探针无法启动：" .. describe(tostring(err)))
	end
end

local function rowId(row)
	return ("%s|%s|%s|%s"):format(
		tostring(row.family or ""),
		tostring(row.addr or ""),
		tostring(row.port or ""),
		tostring(row.pid or "")
	)
end

local function isOmpSelf(row)
	return row.omp == true and row.proc == "omp.exe"
end

-- Three views, because the two questions are different: what did my agents
-- start, and what else on this machine do I maintain. "not omp" keeps
-- databases and tool servers, which are services too.
local function matches(row, filter)
	if filter == FILTER_OMP then
		return row.omp == true and not isOmpSelf(row)
	elseif filter == FILTER_OTHER then
		return row.omp ~= true
	end
	return true
end

local function sourceLabel(row)
	if isOmpSelf(row) then
		return "omp 内部"
	elseif row.omp == true then
		return "omp"
	end
	return "系统"
end

local function ancestryOf(row)
	if type(row.chain) ~= "table" then
		return ""
	end
	return table.concat(row.chain, " < ")
end

local function addrOf(row)
	if row.family == "ipv6" then
		return ("[%s]"):format(tostring(row.addr))
	end
	return tostring(row.addr)
end

-- Rows are identified by socket plus process, not by port alone: the same
-- port on IPv4 and IPv6 (or two addresses) is two rows.
local function mergeElevated(rows)
	for _, row in ipairs(rows) do
		local cached = elevatedRows[rowId(row)]
		if cached then
			local sameInstance = not (
				type(row.started) == "string" and row.started ~= ""
				and type(cached.started) == "string" and cached.started ~= ""
				and row.started ~= cached.started
			)
			if sameInstance then
				if cached.cwdSource == "process" and type(cached.cwd) == "string" and cached.cwd ~= "" then
					row.cwd = cached.cwd
					row.cwdSource = cached.cwdSource
				end
				if type(cached.cmd) == "string" and cached.cmd ~= "" then
					row.cmd = cached.cmd
				end
				if type(cached.started) == "string" and cached.started ~= "" then
					row.started = cached.started
				end
				if type(cached.chain) == "table" then
					row.chain = cached.chain
				end
				if type(cached.omp) == "boolean" then
					row.omp = cached.omp
				end
				if type(cached.ompPid) == "number" then
					row.ompPid = cached.ompPid
				end
			end
		end
	end
	return rows
end

-- Both plugin halves share tern.kv, so the counts land where the window
-- half's status segment can read them. The version lets that half notice a
-- change without diffing the counts.
local function publishSummary(state)
	local total, omp, ompInternal = 0, 0, 0
	for _, row in ipairs(state.rows or {}) do
		total += 1
		if isOmpSelf(row) then
			ompInternal += 1
		elseif row.omp == true then
			omp += 1
		end
	end

	local previous = tern.kv.get(KV_KEY)
	local version = (type(previous) == "table" and previous.version or 0) + 1

	tern.kv.set(KV_KEY, {
		total = total,
		omp = omp,
		ompInternal = ompInternal,
		error = state.error,
		rows = state.rows,
		version = version,
		at = nowSeconds(),
		scannedAt = state.scannedAt,
		pending = state.pending,
		elevatedPending = state.elevatedPending,
		elevatedError = state.elevatedError,
		elevatedAt = state.elevatedAt,
		elevatedAttempted = state.elevatedAttempted == true,
	})
end

-- The probe is asynchronous, so a scan resolves later. Rows stay visible while
-- the scan runs and until its result arrives.
local function safeRender(state, cx)
	if state.unmounted or not cx then
		return
	end
	cx:render()
end

local function scan(state, cx)
	if state.unmounted or state.scanInFlight or state.elevatedPending then
		return
	end
	state.scanInFlight = true
	state.pending = true
	state.error = nil
	publishSummary(state)

	collect(function(rows, err)
		state.scanInFlight = false
		state.pending = false
		state.scannedAt = nowSeconds()
		if err then
			state.rows = {}
			state.error = err
		else
			state.rows = mergeElevated(rows)
			state.error = nil
		end
		publishSummary(state)
		safeRender(state, cx)
	end)
end

local function stopTimer(state)
	if state.timer then
		state.timer:cancel()
		state.timer = nil
	end
end

local function refreshTimer(state, cx)
	if state.unmounted then
		return
	end
	-- tern.timer is one-shot; a repeat has to chain itself. Each fire re-reads
	-- the shared prefs so a changed interval or toggle reaches every block.
	state.timer = tern.timer(state.autoMinutes * 60000, function()
		state.timer = nil
		if state.unmounted then
			return
		end
		local prefs = readPrefs()
		if not prefs.auto then
			state.auto = false
			return
		end
		state.autoMinutes = prefs.autoMinutes
		scan(state, cx)
		refreshTimer(state, cx)
	end)
end

local function toggleAuto(state, cx)
	local auto = not state.auto
	state.auto = auto
	writePrefs(state)
	if auto then
		refreshTimer(state, cx)
	else
		stopTimer(state)
	end
end

local ELEVATED_RESULT_OPTS = {
	timeout_ms = ELEVATED_TIMEOUT_MS,
	timeout_fmt = "管理员扫描超时（%dms）",
	no_result = "管理员扫描没有返回结果",
	no_status = "管理员扫描没有返回退出状态",
	fail_prefix = "管理员扫描失败：",
	exit_fmt = "管理员扫描失败（退出码 %d）",
	stderr_only = true,
}

local function startElevated(state, cx)
	if not IS_WINDOWS or state.unmounted or state.elevatedPending or state.scanInFlight then
		return
	end
	state.elevatedPending = true
	state.elevatedError = nil
	state.elevatedAttempted = true
	publishSummary(state)

	elevatedSeq += 1
	local out = ("%s\\elevated-%s-%s-%s.json"):format(
		tern.plugin.data,
		tostring(cx.pane),
		tostring(nowSeconds()),
		tostring(elevatedSeq)
	)
	local errFile = out .. ".err"
	local wrapperFile = out .. ".wrapper.ps1"
	pcall(tern.fs.mkdir, tern.plugin.data)
	pcall(tern.fs.remove, out)
	pcall(tern.fs.remove, errFile)
	pcall(tern.fs.remove, wrapperFile)

	local argv = {
		"powershell.exe",
		"-NoProfile",
		"-NonInteractive",
		"-ExecutionPolicy",
		"Bypass",
		"-File",
		tern.plugin.dir .. "\\scripts\\ports-elevated.ps1",
		"-Out",
		out,
	}

	local finished = false
	local function finish(rows, err)
		if finished then
			return
		end
		finished = true
		state.elevatedPending = false
		pcall(tern.fs.remove, out)
		pcall(tern.fs.remove, errFile)
		pcall(tern.fs.remove, wrapperFile)
		if err then
			state.elevatedError = err
		else
			local cache = {}
			for _, row in ipairs(rows) do
				cache[rowId(row)] = row
			end
			elevatedRows = cache
			local at = nowSeconds()
			state.rows = rows
			state.error = nil
			state.pending = false
			state.scannedAt = at
			state.elevatedAt = at
			state.elevatedError = nil
		end
		publishSummary(state)
		safeRender(state, cx)
	end

	local ok, runErr = pcall(tern.process.run, argv, { timeout_ms = ELEVATED_TIMEOUT_MS }, function(result, _resCx)
		if type(result) == "table" and not result.timed_out and result.status == ELEVATION_CANCELLED_EXIT then
			finish(nil, "管理员授权已取消")
			return
		end
		local data, errorText = interpretResult(result, ELEVATED_RESULT_OPTS)
		if errorText then
			finish(nil, errorText)
			return
		end

		local readOk, content = pcall(tern.fs.read, out, 1024 * 1024)
		if not readOk then
			finish(nil, "管理员扫描：" .. describe(tostring(content)))
			return
		end
		local rows, parseErr = parse(type(content) == "string" and content or "")
		if parseErr then
			finish(nil, "管理员扫描：" .. parseErr)
			return
		end
		finish(rows, nil)
	end)
	if not ok then
		finish(nil, "管理员扫描失败：" .. describe(tostring(runErr)))
	end
end

local function sortValue(row, col)
	if col.source then
		return sourceLabel(row)
	end
	return row[col.field]
end

local function isMissingValue(row, col)
	if not col.empty then
		return false
	end
	local value = sortValue(row, col)
	return type(value) ~= "string" or value == ""
end

local function sortKey(row, col)
	local value = sortValue(row, col)
	if col.kind == "number" then
		return tonumber(value) or 0
	end
	return string.lower(tostring(value or ""))
end

local function compareRows(a, b, col, dir)
	local ma, mb = isMissingValue(a, col), isMissingValue(b, col)
	if ma ~= mb then
		-- Missing values sit last in either direction.
		return not ma
	end
	if not ma then
		local av, bv = sortKey(a, col), sortKey(b, col)
		if av ~= bv then
			if dir == "asc" then
				return av < bv
			end
			return av > bv
		end
	end
	-- table.sort is unstable; equal keys still need a fixed order.
	local ap, bp = tonumber(a.port) or 0, tonumber(b.port) or 0
	if ap ~= bp then
		return ap < bp
	end
	local ai, bi = tonumber(a.pid) or 0, tonumber(b.pid) or 0
	if ai ~= bi then
		return ai < bi
	end
	local aa, ba = addrOf(a), addrOf(b)
	if aa ~= ba then
		return aa < ba
	end
	return rowId(a) < rowId(b)
end

local function sortedRows(state)
	local out = {}
	for _, row in ipairs(state.rows or {}) do
		if matches(row, state.filter) then
			table.insert(out, row)
		end
	end
	local sort = state.sort
	local column = COLUMN_BY_ID[sort.col] or COLUMN_BY_ID[DEFAULT_SORT.col]
	table.sort(out, function(a, b)
		return compareRows(a, b, column, sort.dir)
	end)
	return out
end

local function emptyText(state)
	if state.error then
		return "扫描失败 — 见上方信息"
	elseif state.pending then
		return "扫描中…"
	elseif #(state.rows or {}) == 0 then
		return "没有正在监听的端口"
	end
	return "没有符合筛选条件的监听"
end

-- One matrix feeds both the table cell and the detail note, so the two never
-- disagree about whether an elevated attempt has already been made.
local function cwdDisplay(row, elevatedTried)
	local cwd = type(row.cwd) == "string" and row.cwd or ""
	local source = type(row.cwdSource) == "string" and row.cwdSource or ""
	if cwd ~= "" then
		if source == "image" then
			local note = if elevatedTried
				then "工作目录由可执行文件所在目录推测；管理员扫描也未能读取真实 CWD。"
				else "工作目录由可执行文件所在目录推测；运行管理员扫描可获取真实 CWD。"
			return cwd, "（安装目录，推测）", note
		end
		return cwd, "", nil
	end
	if IS_WINDOWS then
		if elevatedTried then
			return "-", "（无法读取）", "工作目录不可用；管理员扫描也无法读取该进程的工作目录。"
		end
		return "-", "（需要管理员权限）", "工作目录不可用；运行管理员扫描以读取。"
	end
	return "-", "", "工作目录不可用。"
end

local function projectCell(row, elevatedTried)
	local cwd, suffix = cwdDisplay(row, elevatedTried)
	local spans = { cwd }
	if suffix ~= "" then
		table.insert(spans, tern.ui.span(suffix, "muted"))
	end
	return { text = spans, title = cwd .. suffix }
end

local function headNode(state)
	local total = state.total or 0
	local omp = state.omp or 0
	local ompInternal = state.ompInternal or 0
	local children = { tern.ui.text({ ("%d 个监听"):format(total) }) }
	if omp > 0 then
		table.insert(children, tern.ui.badge(("%d 个 omp"):format(omp), "success"))
	end
	if ompInternal > 0 then
		table.insert(children, tern.ui.badge(("%d 个内部"):format(ompInternal), "muted"))
	end
	if state.pending then
		table.insert(children, tern.ui.text({ tern.ui.span("扫描中…", "muted") }))
	end
	if state.elevatedAt then
		local at = clockOf(state.elevatedAt)
		local label = if at then "管理员详情 " .. at else "管理员详情"
		table.insert(children, tern.ui.text({ tern.ui.span(label, "muted") }))
	end
	return tern.ui.node("row", { key = "head", gap = "sm", wrap = true, align = "center" }, children)
end

local function tableView(state)
	local rows = sortedRows(state)
	local cols = {}
	for _, col in ipairs(COLUMNS) do
		table.insert(cols, {
			id = col.id,
			head = col.head,
			align = col.align,
			mono = col.mono,
			priority = col.priority,
			grow = col.grow,
			truncate = col.truncate,
			sortable = true,
		})
	end

	local tableRows = {}
	for _, row in ipairs(rows) do
		local byId = {
			port = { tern.ui.span(tostring(row.port), "key") },
			proc = (type(row.proc) == "string" and row.proc ~= "") and row.proc or "（已退出）",
			addr = { tern.ui.span(addrOf(row), "muted") },
			source = { tern.ui.span(sourceLabel(row), "muted") },
			pid = { tern.ui.span(tostring(row.pid), "muted") },
			project = projectCell(row, state.elevatedAttempted == true),
			started = (type(row.started) == "string" and row.started ~= "") and row.started or "—",
		}
		local cells = {}
		for _, col in ipairs(COLUMNS) do
			cells[col.id] = byId[col.id]
		end
		table.insert(tableRows, { id = rowId(row), cells = cells })
	end

	return tern.ui.node("table", {
		key = "ports",
		cols = cols,
		rows = tableRows,
		selectable = true,
		selected = state.selected,
		sort = { col = state.sort.col, dir = state.sort.dir },
		empty = emptyText(state),
	})
end

local function intervalOptions()
	local out = {}
	for _, minutes in ipairs(REFRESH_OPTION_MINUTES) do
		table.insert(out, {
			value = tostring(minutes),
			label = ("%d 分钟"):format(minutes),
		})
	end
	return out
end

local function dockView(state)
	local updatedAt = if state.scannedAt then clockOf(state.scannedAt) else nil
	local updated = if state.pending
		then "扫描中…"
		elseif updatedAt
			then "更新于 " .. updatedAt
			elseif state.scannedAt
				then "已更新"
				else "尚未扫描"

	local filterTabs = tern.ui.node("tabs", {
		key = "filter",
		variant = "segmented",
		active = state.filter,
		items = {
			{ id = "all", label = "全部" },
			{ id = "omp", label = "omp" },
			{ id = "other", label = "非 omp" },
		},
	})

	local buttons = {
		tern.ui.button("刷新", {
			icon = "repeat",
			busy = state.pending,
			disabled = (state.elevatedPending and not state.pending) and "管理员扫描正在等待授权" or nil,
			actions = { click = "refresh" },
		}),
		tern.ui.button("自动刷新", {
			on = state.auto,
			actions = { click = "toggle-auto" },
		}),
	}
	if IS_WINDOWS then
		table.insert(buttons, tern.ui.button("管理员扫描", {
			icon = "lock",
			busy = state.elevatedPending,
			disabled = (state.pending and not state.elevatedPending) and "等待当前扫描结束" or nil,
			actions = { click = "elevated-scan" },
		}))
	end

	local actions = tern.ui.node("buttons", {
		key = "actions",
		variant = "toolbar",
		label = "端口",
	}, buttons)

	local interval = tern.ui.node("select", {
		key = "interval",
		variant = "quiet",
		label = "刷新间隔",
		title = "自动刷新间隔（全局生效）",
		value = tostring(state.autoMinutes),
		options = intervalOptions(),
	})

	local bar = tern.ui.node("row", { key = "bar", gap = "sm", align = "center", wrap = true }, {
		filterTabs,
		actions,
		interval,
		tern.ui.node("text", { key = "updated", spans = { tern.ui.span(updated, "muted") } }),
	})
	return tern.ui.col({ bar })
end

local function detailNote(row, elevatedTried)
	local _, _, note = cwdDisplay(row, elevatedTried)
	return note
end

local function detailOverlay(row, elevatedTried)
	local cwd = type(row.cwd) == "string" and row.cwd or ""
	local cmd = type(row.cmd) == "string" and row.cmd or ""
	local started = type(row.started) == "string" and row.started or ""
	local procName = type(row.proc) == "string" and row.proc or ""
	local chain = ancestryOf(row)
	local ompPid = type(row.ompPid) == "number" and row.ompPid ~= 0 and tostring(row.ompPid) or "—"

	local items = {
		{ "端口", tostring(row.port) },
		{ "地址", ("%s (%s)"):format(addrOf(row), tostring(row.family or "")) },
		{ "PID", tostring(row.pid) },
		{ "进程", procName ~= "" and procName or "—" },
		{ "来源", sourceLabel(row) },
		{ "启动时间", started ~= "" and started or "—" },
		{ "项目 / CWD", cwd ~= "" and { tern.ui.span(cwd, "path") } or "—" },
		{ "命令", cmd ~= "" and { tern.ui.span(cmd, "code") } or "—" },
		{ "父进程链", chain ~= "" and chain or "—" },
		{ "omp PID", ompPid },
	}
	local kids = {
		tern.ui.button("关闭", {
			key = "end",
			icon = "x",
			size = "sm",
			variant = "quiet",
			title = "关闭",
			aria = "关闭",
			actions = { click = "details-close" },
		}),
		tern.ui.kv(items),
	}
	local note = detailNote(row, elevatedTried)
	if note then
		table.insert(kids, tern.ui.text({ tern.ui.span(note, "muted") }))
	end

	return tern.ui.node("overlay", {
		key = "detail",
		icon = "md-lan-connect",
		head = "端口 " .. tostring(row.port),
		meta = sourceLabel(row),
		side = "right",
		variant = "inset",
		size = "md",
		["end"] = "layer.detail.end",
	}, kids)
end

local function findRow(rows, id)
	for _, row in ipairs(rows or {}) do
		if rowId(row) == id then
			return row
		end
	end
	return nil
end

-- The manifest declares one kind per view, and cx:new_block only finds kinds
-- the manifest declares, so the omp-only view needs its own kind here rather
-- than an argument to the plain one. Both share this definition: the only
-- difference is the filter init starts on.
local function definePorts(initialFilter)
	return {
		font = "sans",

		init = function(cx, args, _saved)
			-- An argument wins, then the kind's own filter, then the stored
			-- one: the omp-only kind has to land on its filter whatever the
			-- last session left behind, or opening it shows the plain view.
			local stored = tern.kv.get(PREF_KEY)
			local prefs = readPrefs()
			local filter = args and args[1] or nil
			if filter == nil then
				filter = initialFilter or prefs.filter
			end
			prefs.filter = normalizeFilter(filter)
			filter = prefs.filter

			if type(stored) ~= "table"
				or stored.filter ~= filter
				or stored.auto ~= prefs.auto
				or type(stored.sort) ~= "table"
				or stored.sort.col ~= prefs.sort.col
				or stored.sort.dir ~= prefs.sort.dir
				or stored.autoMinutes ~= prefs.autoMinutes
			then
				writePrefs(prefs)
			end

			-- init returns synchronously and the probe is a two-second child
			-- process, so the scan runs from a timer rather than inline.
			-- The callback cannot hand its rows back to the state table Tern
			-- copied from init, so every result goes through tern.kv and view
			-- reads it back, which is the one path both halves share.
			local initCx = cx
			local state = {
				rows = {},
				filter = filter,
				auto = prefs.auto,
				autoMinutes = prefs.autoMinutes,
				sort = { col = prefs.sort.col, dir = prefs.sort.dir },
				error = nil,
				pending = true,
				scanInFlight = false,
				selected = nil,
				detailOpen = false,
				elevatedPending = false,
				elevatedError = nil,
				elevatedAt = nil,
				elevatedAttempted = false,
				scannedAt = nil,
				total = 0,
				omp = 0,
				ompInternal = 0,
				version = -1,
				timer = nil,
				bootTimer = nil,
				unmounted = false,
			}

			state.bootTimer = tern.timer(1, function()
				state.bootTimer = nil
				if state.unmounted then
					return
				end
				scan(state, initCx)
				if state.auto then
					refreshTimer(state, initCx)
				end
			end)

			return state
		end,

		view = function(state, _cx)
			local summary = tern.kv.get(KV_KEY)
			local prefs = readPrefs()
			state.filter = prefs.filter
			state.auto = prefs.auto
			state.autoMinutes = prefs.autoMinutes
			state.sort = prefs.sort

			if type(summary) == "table" and (summary.version or -1) ~= state.version then
				state.version = summary.version
				state.total = summary.total
				state.omp = summary.omp
				state.ompInternal = summary.ompInternal
				state.error = summary.error
				if type(summary.rows) == "table" then
					state.rows = summary.rows
				end
				state.pending = summary.pending == true
				state.scannedAt = summary.scannedAt
				state.elevatedPending = summary.elevatedPending == true
				state.elevatedError = summary.elevatedError
				state.elevatedAt = summary.elevatedAt
				state.elevatedAttempted = summary.elevatedAttempted == true or summary.elevatedAt ~= nil
			end

			local mainChildren = { headNode(state) }
			if state.error then
				table.insert(mainChildren, tern.ui.text({ "扫描失败：" .. tostring(state.error) }))
			end
			if state.elevatedError then
				table.insert(mainChildren, tern.ui.text({ "管理员扫描失败：" .. tostring(state.elevatedError) }))
			end
			table.insert(mainChildren, tableView(state))

			local layer = nil
			if state.detailOpen and state.selected then
				local row = findRow(state.rows, state.selected)
				if row then
					layer = tern.ui.col({ detailOverlay(row, state.elevatedAttempted == true) })
				end
			end

			return {
				main = tern.ui.col(mainChildren),
				dock = dockView(state),
				layer = layer,
			}
		end,

		title = function(state)
			return ("端口  %d 个监听 · %d 个 omp"):format(state.total or 0, state.omp or 0)
		end,

		key = function(state, key, _cx)
			if key.name == "escape" and state.detailOpen then
				state.detailOpen = false
				return true
			end
			return false
		end,

		event = function(state, ev, cx)
			if ev.ev == "change" and ev.id == "dock.bar.interval" then
				local minutes = normalizeMinutes(tonumber(ev.value))
				if minutes ~= state.autoMinutes then
					state.autoMinutes = minutes
					writePrefs(state)
					if state.auto then
						stopTimer(state)
						refreshTimer(state, cx)
					end
				end
				return
			end
			if ev.ev == "select" then
				if ev.id == "main.ports" then
					state.selected = ev.item
					state.detailOpen = true
				elseif ev.id == "dock.bar.filter" and type(ev.item) == "string" then
					if FILTERS[ev.item] then
						state.filter = ev.item
						writePrefs(state)
					end
				end
				return
			end
			if ev.ev ~= "action" then
				return
			end
			local act = ev.act
			if act == "refresh" then
				scan(state, cx)
			elseif act == "toggle-auto" then
				toggleAuto(state, cx)
			elseif act == "elevated-scan" then
				startElevated(state, cx)
			elseif act == "details-close" then
				state.detailOpen = false
			elseif act == "sort" then
				local value = ev.value
				if type(value) == "table" and type(value.col) == "string" and COLUMN_BY_ID[value.col]
					and (value.dir == "asc" or value.dir == "desc")
				then
					state.sort = { col = value.col, dir = value.dir }
					writePrefs(state)
				end
			end
		end,

		unmount = function(state, _cx)
			state.unmounted = true
			if state.bootTimer then
				state.bootTimer:cancel()
				state.bootTimer = nil
			end
			stopTimer(state)
		end,

		resize = function(_state, _cols, _rows, _cx)
			-- Tern re-renders on resize by itself; nothing to do but stay valid.
			return
		end,

		save = function(_state)
			return nil
		end,
	}
end

-- The plain view: whatever filter was last in use.
tern.block.define("ports", definePorts(nil))

-- The omp-only view.
tern.block.define("ports-omp", definePorts(FILTER_OMP))
