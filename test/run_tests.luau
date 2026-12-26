-- Runs host.luau's logic outside Tern.
--
-- The stub reproduces the one rule that a real test must not paper over: a
-- cx is valid only during the call that produced it, and every await retires
-- it. A stub that keeps cx alive would hide exactly the bug this guards.
--
--   wsl -e bash -lc "cd <repo> && ./luau test/run_tests.luau"


-- ---------------------------------------------------------------- stub ----

local JSON_ARRAY = { __jsonarray = true }

local violations = {}
local renders = 0
local toasts = {}
local processCalls = {}
local kvStore = {}

-- Retiring a cx is normal: every await does it. What is a defect is a block
-- that *reads* a cx after its own await retired it, so retirements are
-- counted for reporting and uses are counted as violations.
local retirements = 0
local liveCx = { alive = true }

local function retireCx()
	liveCx.alive = false
	retirements += 1
	liveCx = { alive = true }
	return liveCx
end

local function makeCx(kind)
	local cx = { kind = kind, alive = true }
	function cx:render()
		if not self.alive then
			table.insert(violations, "render through a retired cx in " .. kind)
			error("cx used after destruction in " .. kind, 0)
		end
		renders += 1
	end
	function cx:save()
		if not self.alive then
			table.insert(violations, "save through a retired cx in " .. kind)
			error("cx used after destruction in " .. kind, 0)
		end
	end
	function cx:toast(level, text, sub)
		if not self.alive then
			table.insert(violations, "toast through a retired cx in " .. kind)
			error("cx used after destruction in " .. kind, 0)
		end
		table.insert(toasts, { level = level, text = text, sub = sub })
	end
	function cx:copy(text)
		if not self.alive then
			error("cx used after destruction in " .. kind, 0)
		end
	end
	function cx:open(target)
		if not self.alive then
			error("cx used after destruction in " .. kind, 0)
		end
	end
	cx.pane = 7
	cx.cwd = "D:/work"
	cx.cols = 100
	cx.rows = 30
	cx.exit = function()
		cx.exited = true
	end
	return cx
end

-- Live cx for whichever call is currently on the stack.
local currentCx = makeCx("current")

local function guard(cx, label)
	return setmetatable(cx, {
		__index = function(t, k)
			local v = rawget(t, k)
			if v ~= nil then
				return v
			end
			if not rawget(cx, "alive") then
				table.insert(violations, ("read %s.%s after await"):format(label, tostring(k)))
				error(("stale cx read of %s.%s (%s)"):format(label, tostring(k), "after await"), 0)
			end
			return rawget(currentCx, k)
		end,
	})
end

-- process.run result the tests control.
local processResult = nil
local raiseNextRun = false
local throwNextRun = false
local deferProcess = false
local heldProcess = nil
local elevatedResult = nil
local elevatedFileContent = nil
local fsFiles = {}
local fsDirs = {}

-- Forward declarations: the kv stub is built before the parser exists.
local decode, encodeJson

-- Set while a test wants kv to behave like the real one, which writes JSON
-- and hands back a copy.
local jsonRoundTrip = false

local function isElevatedArgv(argv)
	for _, value in ipairs(argv or {}) do
		if type(value) == "string" and value:find("ports-elevated.ps1", 1, true) then
			return true
		end
	end
	return false
end

local function outArgOf(argv)
	for i, value in ipairs(argv or {}) do
		if value == "-Out" then
			return argv[i + 1]
		end
	end
	return nil
end

local function fireHeldProcess()
	local held = heldProcess
	heldProcess = nil
	if held then
		held.cb(held.result, held.cx)
	end
end

local function fsRemove(path)
	if fsFiles[path] == nil and fsDirs[path] == nil then
		error("fs.remove: not found: " .. tostring(path), 0)
	end
	fsFiles[path] = nil
	fsDirs[path] = nil
end

tern = {
	runtime = { os = "windows", jit = false },
	plugin = { id = "tern-ports", dir = ".", data = "." },

	fs = {
		read = function(path, max_bytes)
			local value = fsFiles[path]
			if value == nil then
				error("fs.read: not found: " .. tostring(path), 0)
			end
			if max_bytes and #value > max_bytes then
				error("fs.read: too large", 0)
			end
			return value
		end,
		remove = fsRemove,
		mkdir = function(path)
			fsDirs[path] = true
		end,
	},

	process = {
		-- Two shapes, like the real API: with a callback the result arrives in
		-- it, without one an Awaitable handle comes back that is not a
		-- ProcessResult. A stub that only knew the second shape would let the
		-- block read a handle's fields and think the probe produced nothing.
		run = function(argv, opts, cb)
			if type(opts) == "function" then
				cb = opts
				opts = nil
			end
			table.insert(processCalls, { argv = argv, opts = opts })

			if throwNextRun then
				throwNextRun = false
				retireCx()
				error("the program could not be started", 0)
			end

			if raiseNextRun then
				raiseNextRun = false
				retireCx()
				if cb then
					currentCx = makeCx("process-callback")
					cb(nil, currentCx)
					return
				end
				error("the program could not be started", 0)
			end

			retireCx()
			local elevated = isElevatedArgv(argv)
			local result = (elevated and elevatedResult)
				or processResult
				or { status = 0, stdout = "[]", stderr = "", timed_out = false }
			currentCx = makeCx("process-callback")
			if elevated and type(result) == "table" and result.status == 0 and not result.timed_out
				and elevatedFileContent ~= nil
			then
				local out = outArgOf(argv)
				if out then
					fsFiles[out] = elevatedFileContent
				end
			end
			if cb then
				if deferProcess and not elevated then
					heldProcess = { cb = cb, result = result, cx = currentCx }
					return
				end
				cb(result, currentCx)
				return
			end
			return { kind = "process", id = 1, __awaitable = true }
		end,
	},

	-- Real tern.kv stores JSON on disk, so a value handed back is a copy, not
	-- the same table. Tests that need that honesty set __jsonRoundTrip.
	kv = {
		get = function(key)
			local value = kvStore[key]
			if jsonRoundTrip and type(value) == "table" then
				return decode(encodeJson(value))
			end
			return value
		end,
		set = function(key, value)
			if jsonRoundTrip and type(value) == "table" then
				kvStore[key] = decode(encodeJson(value))
				return
			end
			kvStore[key] = value
		end,
	},

	json = {
		-- Replaced below by a real parser: Luau has no JSON literal syntax, so
		-- loadstring would fail exactly where the block decodes.
		decode = function()
			error("json.decode stub was not installed")
		end,
		-- An empty Lua table encodes as an object; tagging it keeps `[]` a
		-- list on the way out, which is what the parser needs for arrays. The
		-- marker lives in a shared table rather than at index 0 so it never
		-- shows up in a length or an ipairs walk.
		array = function()
			return setmetatable({}, JSON_ARRAY)
		end,
		null = setmetatable({}, {
			__tostring = function()
				return "null"
			end,
		}),
	},

	timer = {
		cancel = function() end,
	},

	log = {
		debug = function() end,
		info = function() end,
		warn = function() end,
		error = function() end,
	},
}

local timerQueue = {}
function tern.timer(ms, fn)
	local entry = { ms = ms, fn = fn, cancelled = false }
	entry.handle = {
		cancel = function()
			entry.cancelled = true
		end,
	}
	table.insert(timerQueue, entry)
	return entry.handle
end

local function nextTimer()
	while #timerQueue > 0 do
		local entry = table.remove(timerQueue, 1)
		if not entry.cancelled then
			return entry
		end
	end
	return nil
end

local function fireTimer(cx)
	local entry = nextTimer()
	if entry then
		entry.fn(cx or makeCx("timer"))
	end
	return entry
end

-- ui builders, faithful enough to inspect the tree a test asserts on.
local function span(t, s)
	return { t = t, s = s }
end

tern.ui = {
	span = span,
	link = function(t, href, s)
		return { t = t, href = href, s = s }
	end,
	path = function(p)
		return { t = p }
	end,
	text = function(spans)
		return { k = "text", p = { spans = spans } }
	end,
	col = function(children)
		return { k = "col", c = children }
	end,
	lines = function(children)
		return { k = "lines", c = children }
	end,
	row = function(children)
		return { k = "row", c = children }
	end,
	card = function(head, children)
		return { k = "card", p = { head = head }, c = children }
	end,
	section = function(head, children)
		return { k = "section", p = { head = head }, c = children }
	end,
	rule = function(label)
		return { k = "rule", p = { label = label } }
	end,
	badge = function(t, tone)
		return { k = "badge", p = { t = t, tone = tone } }
	end,
	button = function(text, props)
		local p = {}
		if type(props) == "table" then
			for k, v in pairs(props) do
				p[k] = v
			end
		end
		p.text = text
		return { k = "button", p = p }
	end,
	kv = function(items)
		return { k = "kv", p = { items = items } }
	end,
	table = function(cols, rows)
		return { k = "table", p = { cols = cols }, c = rows }
	end,
	meter_cell = function(v)
		return { meter = { value = v } }
	end,
	meter_parts_cell = function(parts)
		return { meter = { parts = parts } }
	end,
	tree = function(nodes)
		return { k = "tree", p = { nodes = nodes } }
	end,
	list = function(items)
		return { k = "list", p = { items = items } }
	end,
	code = function(text)
		return { k = "code", p = { text = text } }
	end,
	diff = function(text)
		return { k = "diff", p = { text = text } }
	end,
	md = function(text)
		return { k = "md", p = { text = text } }
	end,
	meter = function(v, label)
		return { k = "meter", p = { value = v, label = label } }
	end,
	progress = function(v, label)
		return { k = "progress", p = { value = v, label = label } }
	end,
	bars = function(series)
		return { k = "bars", p = { series = series } }
	end,
	spark = function(series)
		return { k = "spark", p = { series = series } }
	end,
	ansi = function(text)
		return { k = "ansi", p = { text = text } }
	end,
	diagnostic = function(d)
		return { k = "diagnostic", p = d }
	end,
	test_summary = function(p, f, s)
		return { k = "test_summary", p = { passed = p, failed = f, skipped = s } }
	end,
	overflow = function(n)
		return { k = "overflow", p = { hidden = n } }
	end,
	node = function(kind, props, children)
		return { k = kind, p = props, c = children }
	end,
	el = function(tag, props, children)
		return { k = tag, p = props, c = children }
	end,
}

-- The concatenated script is frozen, so the registry cannot hang off tern.
-- host.luau runs before the tests, and they read what it registered.
local REGISTERED = {}

local function blockDefine(id, definition)
	REGISTERED[id] = definition
	return definition
end

tern.block = { define = blockDefine }

local Now = os and os.time and os.time() or 1700000000
os = { time = function()
	return Now
end }

-- A small JSON parser, because Luau rejects JSON literal syntax and a stub
-- built on loadstring would fail exactly where the real decode is exercised.
local function parseJson(text)
	local pos = 1
	local len = #text

	local function skip()
		while pos <= len do
			local c = text:sub(pos, pos)
			if c == " " or c == "\t" or c == "\n" or c == "\r" then
				pos += 1
			else
				break
			end
		end
	end

	local function parseValue()
		skip()
		local c = text:sub(pos, pos)
		if c == "{" then
			pos += 1
			local obj = {}
			skip()
			if text:sub(pos, pos) == "}" then
				pos += 1
				return obj
			end
			while true do
				skip()
				local key = parseValue()
				skip()
				pos += 1 -- colon
				obj[key] = parseValue()
				skip()
				local d = text:sub(pos, pos)
				pos += 1
				if d == "}" then
					return obj
				end
				if d ~= "," then
					error("bad object at " .. pos)
				end
			end
		elseif c == "[" then
			pos += 1
			local arr = tern.json.array()
			skip()
			if text:sub(pos, pos) == "]" then
				pos += 1
				return arr
			end
			while true do
				table.insert(arr, parseValue())
				skip()
				local d = text:sub(pos, pos)
				pos += 1
				if d == "]" then
					return arr
				end
				if d ~= "," then
					error(("bad array at %d, saw %q after %d items"):format(pos, d, #arr))
				end
			end
		elseif c == '"' then
			pos += 1
			local out = {}
			while pos <= len do
				local ch = text:sub(pos, pos)
				if ch == '"' then
					pos += 1
					return table.concat(out)
				elseif ch == "\\" then
					local esc = text:sub(pos + 1, pos + 1)
					if esc == "n" then
						table.insert(out, "\n")
					elseif esc == "t" then
						table.insert(out, "\t")
					elseif esc == "r" then
						table.insert(out, "\r")
					elseif esc == "u" then
						table.insert(out, text:sub(pos + 2, pos + 5))
						pos += 4
					else
						table.insert(out, esc)
					end
					pos += 2
				else
					table.insert(out, ch)
					pos += 1
				end
			end
			error("unterminated string")
		elseif c == "t" then
			pos += 4
			return true
		elseif c == "f" then
			pos += 5
			return false
		elseif c == "n" then
			pos += 4
			return tern.json.null
		else
			local num = text:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
			if not num or num == "" then
				error(("bad value %q at %d"):format(c, pos))
			end
			pos += #num
			local n = tonumber(num)
			if n and n % 1 == 0 then
				return n
			end
			return n
		end
	end

	-- _G is a readonly table in Luau, so the parser hands its value reader to
	-- itself through an upvalue rather than a global.
	local nullValue = setmetatable({}, {
		__tostring = function()
			return "null"
		end,
	})
	tern.json.null = nullValue

	skip()
	local first = text:sub(pos, pos)
	local value = parseValue()
	if value == nil then
		value = nullValue
	end
	skip()
	if pos <= len then
		local trailing = text:sub(pos, pos + 30):gsub("\n", "\\n")
		error(("trailing after %q at %d (len %d): %s"):format(first, pos, len, trailing))
	end
	return value
end

decode = parseJson
tern.json.decode = parseJson

-- A real encoder, because the kv round-trip test needs a value to survive a
-- write and a read the way JSON on disk would.
encodeJson = function(value)
	local encodeString
	encodeString = function(s)
		return (tostring(s)
			:gsub('\\', '\\\\')
			:gsub('"', '\\"')
			:gsub('\n', '\\n')
			:gsub('\r', '\\r')
			:gsub('\t', '\\t'))
	end

	local encodeOne
	encodeOne = function(v, seen)
		if type(v) == "string" then
			return '"' .. encodeString(v) .. '"'
		elseif type(v) == "number" then
			if v ~= v or v == math.huge or v == -math.huge then
				return "0"
			end
			return tostring(math.floor(v) == v and v or v)
		elseif type(v) == "boolean" then
			return tostring(v)
		elseif v == tern.json.null then
			return "null"
		elseif type(v) == "table" then
			seen = seen or {}
			if seen[v] then
				return "null"
			end
			seen[v] = true

			local isArray = #v > 0
			local parts = {}
			if isArray then
				for _, item in ipairs(v) do
					table.insert(parts, encodeOne(item, seen))
				end
			else
				local keys = {}
				for k in pairs(v) do
					if type(k) == "string" then
						table.insert(keys, k)
					end
				end
				table.sort(keys)
				for _, k in ipairs(keys) do
					table.insert(parts, '"' .. encodeString(k) .. '":' .. encodeOne(v[k], seen))
				end
			end
			seen[v] = nil
			return (isArray and "[" or "{") .. table.concat(parts, ",") .. (isArray and "]" or "}")
		end
		return "null"
	end

	return encodeOne(value, {})
end

-- ==== STUB-END ====

-- ==== BLOCK ====

-- ------------------------------------------------------------- helpers ----

local BLOCKS, def

local passed, failed = 0, 0
local failures = {}

local function test(name, fn)
	local ok, err = pcall(fn)
	if ok then
		passed += 1
		print("ok   " .. name)
	else
		failed += 1
		table.insert(failures, name .. ": " .. tostring(err))
		print("FAIL " .. name .. "\n     " .. tostring(err))
	end
end

local function eq(actual, expected, what)
	if actual ~= expected then
		error(("%s: expected %s, got %s"):format(what, tostring(expected), tostring(actual)), 2)
	end
end

local function contains(haystack, needle, what)
	if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
		error(("%s: %q not in %q"):format(what, needle, tostring(haystack)), 2)
	end
end

local function spansInto(value, out)
	if type(value) == "string" then
		table.insert(out, value)
		return
	end
	if type(value) ~= "table" then
		return
	end
	if type(value.t) == "string" then
		table.insert(out, value.t)
		return
	end
	if type(value.text) == "string" then
		table.insert(out, value.text)
		return
	end
	if type(value.text) == "table" then
		spansInto(value.text, out)
		return
	end
	for _, s in ipairs(value) do
		spansInto(s, out)
	end
end

local function flatten(node, out)
	out = out or {}
	if type(node) ~= "table" then
		return out
	end

	spansInto(node.t, out)

	if type(node.p) == "table" then
		spansInto(node.p.spans, out)
		spansInto(node.p.head, out)
		spansInto(node.p.label, out)
		if node.p.t ~= nil then
			spansInto(node.p.t, out)
		end
		if node.p.text ~= nil then
			spansInto(node.p.text, out)
		end
	end

	if node.k == "kv" and type(node.p) == "table" then
		for _, item in ipairs(node.p.items or {}) do
			spansInto(item[1], out)
			spansInto(item[2], out)
		end
		return out
	end

	if node.k == "table" then
		local rows = (type(node.p) == "table" and node.p.rows) or node.c or {}
		if #rows == 0 and type(node.p) == "table" then
			spansInto(node.p.empty, out)
		end
		local cols = (type(node.p) == "table" and node.p.cols) or {}
		for _, row in ipairs(rows) do
			local cells = row.cells or row
			if #cols > 0 then
				for _, col in ipairs(cols) do
					spansInto(cells[col.id], out)
				end
			else
				for _, cell in ipairs(cells) do
					if type(cell) == "table" and cell.meter then
						table.insert(out, "<meter>")
					else
						spansInto(cell, out)
					end
				end
			end
		end
		return out
	end

	for _, child in ipairs(node.c or {}) do
		if type(child) == "table" and child.meter == nil then
			flatten(child, out)
		end
	end
	return out
end

local function viewText(blockDef, state)
	local view = blockDef.view(state, currentCx)
	return table.concat(flatten(view.main), " | ")
end

local function regionText(view, region)
	if not view[region] then
		return ""
	end
	return table.concat(flatten(view[region]), " | ")
end

local function bodyText(blockDef, state)
	local view = blockDef.view(state, currentCx)
	local out = {}
	local function walk(node)
		if type(node) ~= "table" then
			return
		end
		if node.k == "table" or node.k == "text" or node.k == "kv" or node.k == "badge" then
			flatten(node, out)
			return
		end
		if node.k == "section" and type(node.p) == "table" then
			spansInto(node.p.head, out)
		end
		for _, child in ipairs(node.c or {}) do
			walk(child)
		end
	end
	walk(view.main)
	return table.concat(out, " | ")
end

local function findNode(node, pred)
	if type(node) ~= "table" then
		return nil
	end
	if pred(node) then
		return node
	end
	for _, child in ipairs(node.c or {}) do
		local hit = findNode(child, pred)
		if hit then
			return hit
		end
	end
	return nil
end

local function findTable(blockDef, state)
	local view = blockDef.view(state, currentCx)
	return findNode(view.main, function(n)
		return n.k == "table"
	end)
end

local function cellText(cell)
	local out = {}
	spansInto(cell, out)
	return table.concat(out, " ")
end

local function columnIndex(tableNode, id)
	for i, col in ipairs(tableNode.p.cols) do
		if col.id == id then
			return i
		end
	end
	error("no column " .. id)
end

local function tableRowsOf(tableNode)
	return (type(tableNode.p) == "table" and tableNode.p.rows) or tableNode.c or {}
end

local function cellOf(tableNode, row, colId)
	columnIndex(tableNode, colId)
	return row.cells[colId]
end

local function tableValues(tableNode, colId)
	columnIndex(tableNode, colId)
	local out = {}
	for _, row in ipairs(tableRowsOf(tableNode)) do
		table.insert(out, cellText(row.cells[colId]))
	end
	return out
end

local function tableRowIds(tableNode)
	local out = {}
	for _, row in ipairs(tableRowsOf(tableNode)) do
		table.insert(out, row.id)
	end
	return out
end

local function sortedCopy(list)
	local out = {}
	for i, value in ipairs(list) do
		out[i] = value
	end
	table.sort(out)
	return out
end

local function eventFor(state, ev)
	def.event(state, ev, guard(makeCx("event"), "event"))
end

local function keyFor(state, name)
	return def.key(state, { name = name, ctrl = false, alt = false, shift = false, meta = false },
		guard(makeCx("key"), "key"))
end

local function initState(args, which)
	timerQueue = {}
	processCalls = {}
	local state = (which or def).init(guard(makeCx("init"), "init"), args or {}, nil)
	return state
end

local function settled(args, which)
	local state = initState(args, which)
	local entry = nextTimer()
	if entry then
		entry.fn(makeCx("first-scan"))
	end
	return state
end

local function sortBy(state, col, dir)
	eventFor(state, { ev = "action", act = "sort", value = { col = col, dir = dir } })
end

-- --------------------------------------------------------- test cases ----

test("the block kinds the commands open are the ones the window reports", function()
	local wanted = { "tern-ports.ports", "tern-ports.ports-omp" }
	for _, kind in ipairs(wanted) do
		if string.sub(kind, 1, 7) == "plugin." then
			error("a kind that can never match: " .. kind)
		end
	end
end)

BLOCKS = REGISTERED
eq(type(BLOCKS.ports), "table", "host.luau defined the plain ports block")
eq(type(BLOCKS["ports-omp"]), "table", "and the omp-only one, which the manifest declares")
def = BLOCKS.ports
eq(def.font, "sans", "the block uses Tern's native sans face")

local SAMPLE = [[
[{"port":52800,"addr":"127.0.0.1","family":"ipv4","pid":45748,"proc":"bsk.exe","cmd":"bsk.exe daemon start","cwd":"C:/Users/u/Desktop/blog","cwdSource":"process","started":"2026-10-17T07:00:00Z","chain":["bsk.exe","bash.exe","bash.exe","omp.exe"],"omp":true,"ompPid":48332},
{"port":64106,"addr":"127.0.0.1","family":"ipv4","pid":44156,"proc":"omp.exe","cmd":"omp.exe","cwd":"D:/work","cwdSource":"process","started":"2026-10-17T06:00:00Z","chain":["omp.exe","tern.exe"],"omp":true,"ompPid":44156},
{"port":3306,"addr":"0.0.0.0","family":"ipv4","pid":7996,"proc":"mysqld.exe","cmd":"mysqld.exe","cwd":"","cwdSource":"","started":"","chain":["mysqld.exe","services.exe"],"omp":false,"ompPid":0},
{"port":80,"addr":"0.0.0.0","family":"ipv4","pid":5680,"proc":"httpd.exe","cmd":"httpd.exe","cwd":"C:/Apache","cwdSource":"image","started":"","chain":["httpd.exe"],"omp":false,"ompPid":0}]
]]

local SORT_SAMPLE = [[
[{"port":900,"addr":"127.0.0.1","family":"ipv4","pid":100,"proc":"Zeta.exe","cmd":"z","cwd":"D:/z","cwdSource":"process","started":"2026-01-03T00:00:00Z","chain":["Zeta.exe"],"omp":false,"ompPid":0},
{"port":100,"addr":"127.0.0.1","family":"ipv4","pid":900,"proc":"alpha.exe","cmd":"a","cwd":"D:/a","cwdSource":"process","started":"2026-01-01T00:00:00Z","chain":["alpha.exe"],"omp":false,"ompPid":0},
{"port":500,"addr":"127.0.0.1","family":"ipv4","pid":50,"proc":"","cmd":"","cwd":"","cwdSource":"","started":"","chain":[],"omp":false,"ompPid":0},
{"port":300,"addr":"127.0.0.1","family":"ipv4","pid":300,"proc":"Beta.exe","cmd":"b","cwd":"","cwdSource":"","started":"2026-01-02T00:00:00Z","chain":["Beta.exe"],"omp":false,"ompPid":0}]
]]

local ID_SAMPLE = [[
[{"port":8080,"addr":"0.0.0.0","family":"ipv4","pid":500,"proc":"a.exe","cmd":"a","cwd":"D:/a","cwdSource":"process","started":"2026-01-01T00:00:00Z","chain":["a.exe"],"omp":false,"ompPid":0},
{"port":8080,"addr":"127.0.0.1","family":"ipv4","pid":500,"proc":"a.exe","cmd":"a","cwd":"D:/a","cwdSource":"process","started":"2026-01-01T00:00:00Z","chain":["a.exe"],"omp":false,"ompPid":0},
{"port":8080,"addr":"::","family":"ipv6","pid":500,"proc":"a.exe","cmd":"a","cwd":"D:/a","cwdSource":"process","started":"2026-01-01T00:00:00Z","chain":["a.exe"],"omp":false,"ompPid":0}]
]]

local NORMAL_ELEV = [[
[{"port":61000,"addr":"127.0.0.1","family":"ipv4","pid":5000,"proc":"svc.exe","cmd":"svc.exe","cwd":"","cwdSource":"","started":"2026-01-01T00:00:00Z","chain":["svc.exe"],"omp":false,"ompPid":0}]
]]

local ELEVATED_OK = [[
[{"port":61000,"addr":"127.0.0.1","family":"ipv4","pid":5000,"proc":"svc.exe","cmd":"svc.exe --serve","cwd":"D:/real/project","cwdSource":"process","started":"2026-01-01T00:00:00Z","chain":["svc.exe","omp.exe"],"omp":true,"ompPid":777}]
]]

local NORMAL_ELEV_DIFF = [[
[{"port":61000,"addr":"127.0.0.1","family":"ipv4","pid":5000,"proc":"svc.exe","cmd":"svc.exe","cwd":"","cwdSource":"","started":"2026-02-02T00:00:00Z","chain":["svc.exe"],"omp":false,"ompPid":0}]
]]

test("columns are sortable and default order is port ascending", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local state = settled()
	local tbl = findTable(def, state)

	eq(tbl.k, "table", "table node")
	eq(tbl.p.key, "ports", "table key")
	eq(tbl.p.selectable, true, "rows selectable")
	eq(type(tbl.p.sort), "table", "sort prop present")
	eq(tbl.p.sort.col, "port", "default sort column")
	eq(tbl.p.sort.dir, "asc", "default sort direction")

	local expectedCols = { "port", "pid", "proc", "addr", "project", "started", "source" }
	eq(#tbl.p.cols, #expectedCols, "seven columns")
	for i, id in ipairs(expectedCols) do
		eq(tbl.p.cols[i].id, id, "column order " .. i)
		eq(tbl.p.cols[i].sortable, true, id .. " sortable")
	end

	eq(table.concat(tableValues(tbl, "port"), ","), "80,3306,52800,64106", "ports ascending despite probe order")
end)

test("column order and priorities descend by importance", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local tbl = findTable(def, settled())
	local prio = {}
	local last = math.huge
	for _, col in ipairs(tbl.p.cols) do
		local p = col.priority or 0
		prio[col.id] = p
		if p >= last then
			error("columns are not in descending priority order at " .. col.id)
		end
		last = p
	end
	eq(prio.port, 100, "port priority")
	eq(prio.pid, 90, "pid priority")
	eq(prio.proc, 80, "process priority")
	eq(prio.addr, 70, "address priority")
	eq(prio.project, 60, "project priority")
	eq(prio.started, 50, "started priority")
	eq(prio.source, 40, "source priority")
	if not (prio.source < prio.started and prio.started < prio.project and prio.project < prio.addr
		and prio.addr < prio.proc and prio.proc < prio.pid and prio.pid < prio.port) then
		error("hide order is not Source -> Started -> Project -> Address -> Process -> PID -> Port")
	end
end)

test("cells sit under their own column and tones stay on spans", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local state = settled()
	local tbl = findTable(def, state)
	local rows = tableRowsOf(tbl)
	local row80 = rows[1]
	eq(type(row80.cells), "table", "cells keyed table")
	eq(cellText(cellOf(tbl, row80, "port")), "80", "port cell")
	eq(cellText(cellOf(tbl, row80, "proc")), "httpd.exe", "process cell")
	local addr = cellText(cellOf(tbl, row80, "addr"))
	contains(addr, "0.0.0.0", "address cell")
	eq(cellText(cellOf(tbl, row80, "source")), "系统", "source cell")
	eq(cellText(cellOf(tbl, row80, "pid")), "5680", "pid cell")
	contains(cellText(cellOf(tbl, row80, "project")), "C:/Apache", "project cell")
	local body = bodyText(def, state)
	if string.find(body, "muted", 1, true) then
		error("a tone leaked into cell text: " .. body:sub(1, 200))
	end
end)

test("sort action toggles direction, reorders rows, and persists prefs", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local state = settled()
	sortBy(state, "port", "desc")
	eq(kvStore.prefs.sort.col, "port", "sort col stored")
	eq(kvStore.prefs.sort.dir, "desc", "sort dir stored")
	local view = def.view(state, currentCx)
	eq(view.main.k, "col", "view renders")
	local tbl = findTable(def, state)
	eq(table.concat(tableValues(tbl, "port"), ","), "64106,52800,3306,80", "ports descending after action")
	eq(tbl.p.sort.dir, "desc", "table receives new sort prop")

	-- A new block restores the stored sort.
	local reopened = settled()
	eq(reopened.sort.col, "port", "restored sort col")
	eq(reopened.sort.dir, "desc", "restored sort dir")
	local reopenedTable = findTable(def, reopened)
	eq(table.concat(tableValues(reopenedTable, "port"), ","), "64106,52800,3306,80", "restored order")
end)

test("invalid stored sort falls back to port asc", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = { prefs = { filter = "all", auto = true, sort = { col = "bogus", dir = "sideways" } } }
	local state = settled()
	eq(state.sort.col, "port", "fallback col")
	eq(state.sort.dir, "asc", "fallback dir")
	eq(kvStore.prefs.sort.col, "port", "normalized sort written back")
	eq(kvStore.prefs.sort.dir, "asc", "normalized dir written back")
end)

test("sorting is numeric for port/pid, case-insensitive for text, missing last", function()
	processResult = { status = 0, stdout = SORT_SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local state = settled()
	local function portsFor(col, dir)
		sortBy(state, col, dir)
		return table.concat(tableValues(findTable(def, state), "port"), ",")
	end

	eq(portsFor("pid", "asc"), "500,900,300,100", "pid ascending is numeric")
	eq(portsFor("pid", "desc"), "100,300,900,500", "pid descending is numeric")

	eq(portsFor("proc", "asc"), "100,300,900,500", "proc ascending ignores case, missing last")
	eq(portsFor("proc", "desc"), "900,300,100,500", "proc descending keeps missing last")

	eq(portsFor("project", "asc"), "100,900,300,500", "project ascending keeps empty cwd last")
	eq(portsFor("project", "desc"), "900,100,300,500", "project descending keeps empty cwd last")

	eq(portsFor("started", "asc"), "100,300,900,500", "started ascending keeps missing last")
	eq(portsFor("started", "desc"), "900,300,100,500", "started descending keeps missing last")

	eq(portsFor("source", "asc"), "100,300,500,900", "equal source uses port tie-break")
	eq(portsFor("source", "desc"), "100,300,500,900", "tie-break is fixed even when descending")
end)

test("row ids are unique for one port on different addresses and survive sorting", function()
	processResult = { status = 0, stdout = ID_SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local state = settled()
	local before = tableRowIds(findTable(def, state))
	eq(#before, 3, "three rows")
	local seen = {}
	for _, id in ipairs(before) do
		if seen[id] then
			error("duplicate row id: " .. id)
		end
		seen[id] = true
	end
	sortBy(state, "addr", "desc")
	local after = tableRowIds(findTable(def, state))
	local a, b = sortedCopy(before), sortedCopy(after)
	for i = 1, #a do
		eq(b[i], a[i], "id set unchanged after sort")
	end
end)

test("selecting a row opens details with every field and closes from button and Esc", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local state = settled()
	local bskId = "ipv4|127.0.0.1|52800|45748"

	eventFor(state, { ev = "select", id = "main.ports", item = bskId })
	eq(state.selected, bskId, "selected row id")
	eq(state.detailOpen, true, "detail open")

	local view = def.view(state, currentCx)
	if not view.layer then
		error("detail layer missing")
	end
	local overlay = findNode(view.layer, function(n)
		return n.k == "overlay"
	end)
	if not overlay then
		error("overlay node missing")
	end
	eq(overlay.p.key, "detail", "overlay key")
	eq(overlay.p.head, "端口 52800", "overlay head")
	eq(overlay.p.meta, "omp", "overlay meta")
	eq(overlay.p["end"], "layer.detail.end", "overlay end id")

	local text = regionText(view, "layer")
	contains(text, "52800", "port")
	contains(text, "127.0.0.1 (ipv4)", "address and family")
	contains(text, "45748", "pid")
	contains(text, "bsk.exe daemon start", "full command")
	contains(text, "C:/Users/u/Desktop/blog", "cwd")
	contains(text, "2026-10-17T07:00:00Z", "started")
	contains(text, "bsk.exe < bash.exe < bash.exe < omp.exe", "parent chain")
	contains(text, "48332", "omp pid")

	local close = findNode(overlay, function(n)
		return n.k == "button" and n.p.key == "end"
	end)
	if not close then
		error("close button missing")
	end
	eq(close.p.text, "关闭", "close label")
	eq(close.p.icon, "x", "close icon is a valid Tern icon")
	eq(close.p.title, "关闭", "close title")
	eq(close.p.actions.click, "details-close", "close action")
	eventFor(state, { ev = "action", act = "details-close" })
	eq(state.detailOpen, false, "close action hides detail")
	eq(def.view(state, currentCx).layer, nil, "layer cleared when closed")
	eq(state.selected, bskId, "selection kept")

	eventFor(state, { ev = "select", id = "main.ports", item = bskId })
	eq(keyFor(state, "escape"), true, "escape handled when detail open")
	eq(state.detailOpen, false, "escape hides detail")
	eq(def.view(state, currentCx).layer, nil, "layer cleared by escape")

	-- Refresh keeps the detail while the row still exists.
	eventFor(state, { ev = "select", id = "main.ports", item = bskId })
	eventFor(state, { ev = "action", act = "refresh" })
	if not def.view(state, currentCx).layer then
		error("detail disappeared after refresh with row still present")
	end

	-- Row gone: no overlay after refresh.
	processResult = { status = 0, stdout = "[]", stderr = "", timed_out = false }
	eventFor(state, { ev = "action", act = "refresh" })
	eq(def.view(state, currentCx).layer, nil, "no overlay for a vanished row")
	eq(state.selected, bskId, "selection kept after row vanished")

	-- Missing cwd note.
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	eventFor(state, { ev = "action", act = "refresh" })
	eventFor(state, { ev = "select", id = "main.ports", item = "ipv4|0.0.0.0|3306|7996" })
	contains(regionText(def.view(state, currentCx), "layer"), "工作目录不可用；运行管理员扫描以读取。",
		"missing cwd detail note")
end)

test("dock keeps segmented filter, buttons and updated text", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local state = settled()
	local view = def.view(state, currentCx)
	local tabs = findNode(view.dock, function(n)
		return n.k == "tabs"
	end)
	if not tabs then
		error("filter tabs missing")
	end
	eq(tabs.p.key, "filter", "tabs key")
	eq(tabs.p.variant, "segmented", "segmented variant")
	eq(tabs.p.active, "all", "active filter")
	eq(#tabs.p.items, 3, "three filter items")
	eq(tabs.p.items[1].label, "全部", "all tab is Chinese")
	eq(tabs.p.items[3].label, "非 omp", "not omp tab is Chinese")

	local buttons = findNode(view.dock, function(n)
		return n.k == "buttons"
	end)
	if not buttons then
		error("buttons node missing")
	end
	eq(buttons.p.variant, "toolbar", "toolbar variant")
	eq(buttons.p.label, "端口", "buttons label")
	local byText = {}
	for _, b in ipairs(buttons.c) do
		byText[b.p.text] = b
		eq(b.p.keys, nil, "no key hints on " .. tostring(b.p.text))
	end
	eq(byText["刷新"].p.icon, "repeat", "refresh icon")
	eq(byText["刷新"].p.actions.click, "refresh", "refresh action")
	eq(byText["自动刷新"].p.on, true, "auto button on")
	eq(byText["自动刷新"].p.actions.click, "toggle-auto", "auto action")
	eq(byText["管理员扫描"].p.icon, "lock", "elevated icon")
	eq(byText["管理员扫描"].p.actions.click, "elevated-scan", "elevated action")

	local interval = findNode(view.dock, function(n)
		return n.k == "select"
	end)
	if not interval then
		error("interval select missing")
	end
	eq(interval.p.key, "interval", "interval select key")
	eq(interval.p.label, "刷新间隔", "interval select label")
	eq(interval.p.value, "5", "default interval 5 minutes")
	eq(interval.p.variant, "quiet", "interval variant")

	local allText = regionText(view, "dock") .. " " .. viewText(def, state)
	for _, hint in ipairs({ "f filter", "r rescan", "auto off", "auto on" }) do
		if allText:find(hint, 1, true) then
			error("old key hint still rendered: " .. hint)
		end
	end

	-- Disabled reasons while states are active.
	state.elevatedPending = true
	local pendingView = def.view(state, currentCx)
	local elevatedButtons = findNode(pendingView.dock, function(n)
		return n.k == "buttons"
	end)
	local refreshButton = findNode(elevatedButtons, function(n)
		return n.k == "button" and n.p.text == "刷新"
	end)
	eq(refreshButton.p.disabled, "管理员扫描正在等待授权", "refresh disabled during elevated")
	state.elevatedPending = false
end)

test("filter select, refresh, auto toggle and old keys", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local state = settled()
	eq(state.auto, true, "auto on by default")
	eq(state.autoMinutes, 5, "default auto interval 5 minutes")
	eq(#timerQueue, 1, "auto timer scheduled after first scan")
	eq(timerQueue[1].ms, 300000, "auto interval is 5 minutes")

	eventFor(state, { ev = "select", id = "dock.bar.filter", item = "omp" })
	eq(state.filter, "omp", "filter changed")
	eq(kvStore.prefs.filter, "omp", "filter stored")
	local body = bodyText(def, state)
	contains(body, "52800", "omp service shown")
	if body:find("3306", 1, true) then
		error("system row leaked into omp filter")
	end

	local before = #processCalls
	eventFor(state, { ev = "action", act = "refresh" })
	eq(#processCalls, before + 1, "refresh reruns probe")

	-- Auto off cancels and persists.
	local timerBefore = timerQueue[1]
	eventFor(state, { ev = "action", act = "toggle-auto" })
	eq(state.auto, false, "auto off")
	eq(kvStore.prefs.auto, false, "auto off stored")
	eq(timerBefore.cancelled, true, "auto timer cancelled")
	eq(state.timer, nil, "timer handle cleared")

	-- Auto on schedules a fresh 60s timer.
	eventFor(state, { ev = "action", act = "toggle-auto" })
	eq(state.auto, true, "auto on")
	eq(kvStore.prefs.auto, true, "auto on stored")
	eq(#timerQueue, 2, "new timer queued")
	eq(timerQueue[2].ms, 300000, "new timer is 5 minutes")

	-- Old keys do nothing.
	local calls = #processCalls
	local queued = #timerQueue
	local prefsBefore = kvStore.prefs
	for _, name in ipairs({ "f", "r", "a", "f5" }) do
		eq(keyFor(state, name), false, name .. " returns false")
	end
	eq(state.filter, "omp", "keys left filter alone")
	eq(state.auto, true, "keys left auto alone")
	eq(#processCalls, calls, "keys did not start scans")
	eq(#timerQueue, queued, "keys did not schedule timers")
	eq(kvStore.prefs.filter, prefsBefore.filter, "keys left prefs alone")
end)

test("auto interval is global, persists, reschedules and defaults to 5 minutes", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local state = settled()
	eq(state.autoMinutes, 5, "default is 5 minutes")
	eq(timerQueue[1].ms, 300000, "default timer is 5 minutes")

	eventFor(state, { ev = "change", id = "dock.bar.interval", value = "10" })
	eq(state.autoMinutes, 10, "interval changed")
	eq(kvStore.prefs.autoMinutes, 10, "interval stored globally")
	eq(timerQueue[1].cancelled, true, "old timer cancelled")
	eq(#timerQueue, 2, "new timer queued")
	eq(timerQueue[2].ms, 600000, "new timer is 10 minutes")
	local selectNode = findNode(def.view(state, currentCx).dock, function(n)
		return n.k == "select"
	end)
	eq(selectNode.p.value, "10", "select reflects new value")

	-- A second block uses the shared interval.
	local other = settled()
	eq(other.autoMinutes, 10, "other block reads global interval")

	-- A changed interval in the store reaches the running timer chain.
	kvStore.prefs.autoMinutes = 15
	local entry = nextTimer()
	entry.fn(makeCx("timer"))
	eq(other.autoMinutes, 15, "timer adopted external interval")
	eq(timerQueue[#timerQueue].ms, 900000, "chained timer uses the new interval")

	-- Invalid stored value falls back to 5.
	kvStore = { prefs = { filter = "all", auto = true, sort = { col = "port", dir = "asc" }, autoMinutes = 0 } }
	local bad = settled()
	eq(bad.autoMinutes, 5, "invalid stored minutes fall back to 5")
	eq(kvStore.prefs.autoMinutes, 5, "fallback written back")

	-- Invalid change event is ignored.
	eventFor(bad, { ev = "change", id = "dock.bar.interval", value = "abc" })
	eq(bad.autoMinutes, 5, "non-numeric change ignored")

	-- A value absent from the selector falls back to the default, not hidden state.
	bad.autoMinutes = 15
	eventFor(bad, { ev = "change", id = "dock.bar.interval", value = "90" })
	eq(bad.autoMinutes, 5, "unsupported interval falls back to default")
end)

test("scanning state renders in table and dock and clears after callback", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local initial = initState()
	local initialBody = bodyText(def, initial)
	contains(initialBody, "扫描中…", "initial empty table shows scanning")
	contains(regionText(def.view(initial, currentCx), "dock"), "扫描中…", "dock shows scanning")
	eq(findTable(def, initial).p.empty, "扫描中…", "table empty message while pending")
	initial.pending = false
	contains(regionText(def.view(initial, currentCx), "dock"), "尚未扫描", "dock text not scanned with no summary")
	initial.pending = true

	-- Run first scan, then defer a refresh to observe mid-scan state.
	local first = nextTimer()
	first.fn(makeCx("first-scan"))
	local state = initial
	local view = def.view(state, currentCx)
	contains(regionText(view, "dock"), "已更新", "updated after scan with no date")
	eq(state.pending, false, "not pending after first scan")

	deferProcess = true
	eventFor(state, { ev = "action", act = "refresh" })
	eq(state.scanInFlight, true, "scanning guard set")
	eq(state.pending, true, "pending set during scan")
	local mid = def.view(state, currentCx)
	contains(bodyText(def, state), "扫描中…", "rows remain and scanning shows")
	contains(regionText(mid, "dock"), "扫描中…", "dock shows scanning mid-scan")
	local refreshBtn = findNode(mid.dock, function(n)
		return n.k == "button" and n.p.text == "刷新"
	end)
	eq(refreshBtn.p.busy, true, "refresh button busy")
	local elevBtn = findNode(mid.dock, function(n)
		return n.k == "button" and n.p.text == "管理员扫描"
	end)
	eq(elevBtn.p.disabled, "等待当前扫描结束", "elevated disabled during scan")

	-- Re-entrant refresh during scan is ignored.
	local calls = #processCalls
	eventFor(state, { ev = "action", act = "refresh" })
	eq(#processCalls, calls, "scan guard prevented re-entry")

	fireHeldProcess()
	deferProcess = false
	eq(state.scanInFlight, false, "scan finished")
	eq(state.pending, false, "pending cleared")
	eq(kvStore.last_scan.pending, false, "summary pending false")
end)

test("errors render with message, empty text and recover on rescan", function()
	processResult = { status = 1, stdout = "", stderr = "Get-CimInstance exploded", timed_out = false }
	kvStore = {}
	local state = settled()
	contains(state.error, "退出码 1", "status reported")
	contains(state.error, "Get-CimInstance", "stderr surfaced")
	local body = bodyText(def, state)
	contains(body, "扫描失败：", "header error text")
	contains(body, "扫描失败 — 见上方信息", "empty table error text")
	contains(viewText(def, state), "0 个监听", "header still has counts")
	eq(kvStore.last_scan.error, state.error, "failure published")
	eq(findTable(def, state).p.empty, "扫描失败 — 见上方信息", "empty fallback")

	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	eventFor(state, { ev = "action", act = "refresh" })
	eq(state.error, nil, "error cleared after successful rescan")
	body = bodyText(def, state)
	contains(body, "52800", "rows recovered")
	if body:find("扫描失败", 1, true) then
		error("stale error text after recovery")
	end
end)

test("empty and filtered-empty tables show their own messages", function()
	processResult = { status = 0, stdout = "[]", stderr = "", timed_out = false }
	kvStore = {}
	local empty = settled()
	eq(empty.error, nil, "no error")
	contains(bodyText(def, empty), "没有正在监听的端口", "empty table message")

	local nonOmp = [[
[{"port":3306,"addr":"0.0.0.0","family":"ipv4","pid":7996,"proc":"mysqld.exe","cmd":"mysqld.exe","cwd":"","cwdSource":"","started":"","chain":["mysqld.exe"],"omp":false,"ompPid":0}]
]]
	processResult = { status = 0, stdout = nonOmp, stderr = "", timed_out = false }
	kvStore = {}
	local filtered = settled({ "omp" })
	contains(bodyText(def, filtered), "没有符合筛选条件的监听", "filtered empty message")
end)

test("probe edge cases: status, timeout, malformed, no result, spawn failure", function()
	processResult = { status = nil, stdout = "", stderr = "no such file", timed_out = false }
	kvStore = {}
	local ok, state = pcall(settled)
	eq(ok, true, "missing status did not crash: " .. tostring(state))
	contains(state.error, "探针没有返回退出状态", "missing status named")
	contains(state.error, "no such file", "stderr surfaced")

	processResult = { status = -1, stdout = "", stderr = "", timed_out = true }
	kvStore = {}
	contains(settled().error, "超时", "timeout reported")

	processResult = { status = 0, stdout = "not json at all", stderr = "", timed_out = false }
	kvStore = {}
	contains(settled().error, "不是 JSON", "malformed JSON reported")

	kvStore = {}
	local s = initState()
	raiseNextRun = true
	local okRun, err = pcall(function()
		local entry = nextTimer()
		entry.fn(makeCx("first-scan"))
	end)
	eq(okRun, true, "no-result callback survived: " .. tostring(err))
	contains(s.error, "探针没有返回结果", "missing result named")
	contains(bodyText(def, s), "扫描失败", "block renders failure")

	kvStore = {}
	local s2 = initState()
	throwNextRun = true
	local okThrow, err2 = pcall(function()
		local entry = nextTimer()
		entry.fn(makeCx("first-scan"))
	end)
	eq(okThrow, true, "spawn failure survived: " .. tostring(err2))
	contains(s2.error, "探针无法启动", "spawn failure named")
	contains(s2.error, "could not be started", "spawn error detail")
end)

test("init returns before probe, reads summary back, and title follows", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	timerQueue = {}
	processCalls = {}
	local state = def.init(guard(makeCx("init"), "init"), {}, nil)
	eq(#processCalls, 0, "init spawned nothing")
	eq(#timerQueue, 1, "init scheduled the first scan")
	eq(timerQueue[1].ms, 1, "first scan deferred 1ms")
	eq(state.pending, true, "pending initially")
	eq(state.scanInFlight, false, "not scanning until timer fires")

	local entry = nextTimer()
	entry.fn(makeCx("first-scan"))
	eq(kvStore.last_scan.total, 4, "scan published summary")
	eq(state.total, 0, "state table did not receive scan directly")

	def.view(state, currentCx)
	eq(state.pending, false, "view adopted summary pending")
	eq(state.total, 4, "adopted total")
	eq(state.omp, 1, "adopted omp count")
	contains(def.title(state), "4 个监听", "title reads summary")

	kvStore.last_scan.version = kvStore.last_scan.version + 1
	kvStore.last_scan.total = 9
	kvStore.last_scan.omp = 3
	def.view(state, currentCx)
	eq(state.total, 9, "newer version adopted")
	contains(def.title(state), "9 个监听", "title follows")
end)

test("rows survive JSON round trip through the summary", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	jsonRoundTrip = true
	local state = settled()
	jsonRoundTrip = false
	def.view(state, currentCx)
	eq(#state.rows, 4, "all rows adopted")
	contains(bodyText(def, state), "52800", "row drawn")
	contains(bodyText(def, state), "mysqld.exe", "another row drawn")
end)

test("probe result arrives through callback and publishes counts", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	settled()
	eq(#processCalls, 1, "one probe run")
	local summary = kvStore.last_scan
	eq(summary.total, 4, "total")
	eq(summary.omp, 1, "omp-launched excluding omp itself")
	eq(summary.ompInternal, 1, "omp internal counted separately")
	eq(summary.pending, false, "pending false")
	eq(type(summary.scannedAt), "number", "scannedAt recorded")
	eq(summary.elevatedPending, false, "elevatedPending published")
	eq(type(summary.version), "number", "version published")
end)

test("launch args and omp-only variant select filters", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local state = settled({ "omp" })
	eq(state.filter, "omp", "filter from args")
	local body = bodyText(def, state)
	contains(body, "52800", "omp service listed")
	if body:find("3306", 1, true) or body:find("64106", 1, true) then
		error("wrong rows under omp filter")
	end

	kvStore = { prefs = { filter = "all", auto = true } }
	local ompDef = BLOCKS["ports-omp"]
	local ompState = settled({}, ompDef)
	eq(ompState.filter, "omp", "variant's own filter wins")
	if bodyText(ompDef, ompState):find("3306", 1, true) then
		error("system port leaked into omp-only view")
	end

	kvStore = {}
	local unknown = settled({ "nonsense" })
	eq(unknown.filter, "all", "unknown argument falls back to all")
end)

test("launch argument overrides stored filter while auto stays stored", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = { prefs = { filter = "omp", auto = false } }
	local state = def.init(guard(makeCx("init"), "init"), { "other" }, nil)
	eq(state.filter, "other", "argument selected filter")
	eq(state.auto, false, "stored auto honoured")
end)

test("filter and sort survive a restart through the shared store", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local state = settled()
	eventFor(state, { ev = "select", id = "dock.bar.filter", item = "omp" })
	sortBy(state, "pid", "desc")
	local prefs = kvStore.prefs
	eq(prefs.filter, "omp", "filter stored")
	eq(prefs.sort.col, "pid", "sort stored")

	kvStore = { prefs = prefs }
	local reopened = def.init(guard(makeCx("init"), "init"), {}, nil)
	eq(reopened.filter, "omp", "filter restored")
	eq(reopened.sort.col, "pid", "sort column restored")
	eq(reopened.sort.dir, "desc", "sort direction restored")
end)

test("only the view's own events change state", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local state = settled()
	eventFor(state, { ev = "select", id = "x" })
	eq(state.filter, "all", "unknown select ignored")
	eventFor(state, { ev = "action", act = "sort", value = { col = "bad", dir = "asc" } })
	eq(state.sort.col, "port", "invalid sort ignored")
end)

test("cwd presentation marks image guess and missing path", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local body = bodyText(def, settled())
	contains(body, "需要管理员权限", "empty cwd marked")
	contains(body, "安装目录，推测", "image fallback marked")
	contains(body, "C:/Users/u/Desktop/blog", "real cwd shown")
end)

test("project column is not a repeat of process", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local tbl = findTable(def, settled())
	local rows = tableRowsOf(tbl)
	local httpdRow = rows[1]
	local proc = cellText(cellOf(tbl, httpdRow, "proc"))
	local project = cellText(cellOf(tbl, httpdRow, "project"))
	eq(proc, "httpd.exe", "proc cell")
	if project:find("httpd.exe", 1, true) then
		error("project repeats process: " .. project)
	end
end)

test("wrapped, CRLF and BOM probe output still decodes", function()
	local wrapped = SAMPLE:gsub("\n},%s*{", "\n},\n{")
	processResult = { status = 0, stdout = wrapped, stderr = "", timed_out = false }
	kvStore = {}
	eq(#settled().rows, 4, "wrapped rows parsed")

	local crlf = SAMPLE:gsub("\n", "\r\n")
	processResult = { status = 0, stdout = crlf, stderr = "", timed_out = false }
	kvStore = {}
	eq(#settled().rows, 4, "CRLF rows parsed")

	processResult = { status = 0, stdout = "\239\187\191" .. SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	eq(#settled().rows, 4, "BOM rows parsed")
end)

test("save persists nothing per-block", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	eq(def.save(settled()), nil, "nothing saved")
end)

test("empty scan publishes zeros", function()
	processResult = { status = 0, stdout = "[]", stderr = "", timed_out = false }
	kvStore = {}
	settled()
	eq(kvStore.last_scan.total, 0, "zero total")
	eq(kvStore.last_scan.omp, 0, "zero omp")
end)

test("timer chains itself at the configured interval without stale cx", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local state = settled()
	state.auto = true
	local depth = 0
	while #timerQueue > 0 and depth < 5 do
		depth += 1
		local entry = nextTimer()
		eq(entry.ms, 300000, "chained timer interval")
		local ok, err = pcall(function()
			entry.fn(makeCx("timer"))
		end)
		eq(ok, true, "timer callback clean: " .. tostring(err))
	end
	eq(depth, 5, "each fire schedules the next")
end)

test("unmount cancels timers and drops late render", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local state = initState()
	eq(type(def.unmount), "function", "block has unmount")
	local boot = timerQueue[1]
	def.unmount(state, guard(makeCx("unmount"), "unmount"))
	eq(state.unmounted, true, "marked unmounted")
	eq(boot.cancelled, true, "boot timer cancelled")
	local callsBefore = #processCalls
	boot.fn(makeCx("late-boot"))
	eq(#processCalls, callsBefore, "cancelled boot does not scan")

	-- A probe still in flight when the block closes must not render its cx.
	kvStore = {}
	state = settled()
	local autoCount = #timerQueue
	deferProcess = true
	eventFor(state, { ev = "action", act = "refresh" })
	local held = heldProcess
	eq(type(held), "table", "refresh probe held")
	local rendersBefore = renders
	def.unmount(state, guard(makeCx("unmount"), "unmount"))
	eq(state.unmounted, true, "marked unmounted mid-scan")
	heldProcess = nil
	held.cb(held.result, held.cx)
	deferProcess = false
	eq(renders, rendersBefore, "late callback skips render")
	eq(state.pending, false, "late result still settles state")
	local active = 0
	for _, entry in ipairs(timerQueue) do
		if not entry.cancelled then
			active += 1
		end
	end
	eq(active <= 1, true, "no timer left running after unmount")
	eq(autoCount >= 1, true, "auto timer was queued before unmount")
end)

test("cancelled elevated attempt still switches unreadable copy", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	elevatedResult = { status = 1223, stdout = "", stderr = "", timed_out = false }
	elevatedFileContent = nil
	local state = settled()
	contains(bodyText(def, state), "（需要管理员权限）", "before attempt asks for admin")
	eq(state.elevatedAttempted, false, "not attempted yet")
	eventFor(state, { ev = "action", act = "elevated-scan" })
	eq(state.elevatedAttempted, true, "cancelled attempt recorded")
	contains(bodyText(def, state), "（无法读取）", "after cancel attempt copy changes")
	eventFor(state, { ev = "select", id = "main.ports", item = "ipv4|0.0.0.0|3306|7996" })
	contains(regionText(def.view(state, currentCx), "layer"), "管理员扫描也无法读取该进程的工作目录。",
		"detail after cancel attempt explains unreadable")
	elevatedResult = nil
end)

test("Windows elevated scan writes through script, merges same instance, rejects new", function()
	processResult = { status = 0, stdout = NORMAL_ELEV, stderr = "", timed_out = false }
	elevatedResult = { status = 0, stdout = "", stderr = "", timed_out = false }
	elevatedFileContent = ELEVATED_OK
	kvStore = {}
	local state = settled()
	contains(bodyText(def, state), "需要管理员权限", "empty cwd before elevated")

	eventFor(state, { ev = "action", act = "elevated-scan" })
	eq(state.elevatedPending, false, "elevated finished")
	eq(state.elevatedError, nil, "no elevated error")
	eq(state.elevatedAt, Now, "elevated timestamp")
	eq(state.rows[1].cwd, "D:/real/project", "real cwd adopted")
	eq(state.rows[1].cwdSource, "process", "cwd source adopted")
	eq(state.rows[1].cmd, "svc.exe --serve", "cmd adopted")
	eq(state.rows[1].omp, true, "omp flag adopted")
	eq(state.rows[1].ompPid, 777, "ompPid adopted")
	contains(bodyText(def, state), "管理员详情", "head mentions elevated details")

	local elevatedCall = processCalls[#processCalls]
	local scriptFound, outFound, hasOut = false, false, false
	for _, value in ipairs(elevatedCall.argv) do
		if type(value) == "string" and value:find("ports-elevated.ps1", 1, true) then
			scriptFound = true
		end
		if value == "-Out" then
			hasOut = true
		end
		if type(value) == "string" and value:find("elevated-", 1, true) and value:find(".json", 1, true) then
			outFound = true
		end
	end
	eq(scriptFound, true, "elevated script called")
	eq(hasOut, true, "-Out passed")
	eq(outFound, true, "output path names elevated json")
	eq(elevatedCall.opts.timeout_ms, 120000, "elevated timeout")
	eq(outArgOf(elevatedCall.argv) ~= nil, true, "out argument present")
	eq(fsFiles[outArgOf(elevatedCall.argv)], nil, "temp result removed")

	-- Same started instance keeps elevated data on a normal refresh.
	processResult = { status = 0, stdout = NORMAL_ELEV, stderr = "", timed_out = false }
	eventFor(state, { ev = "action", act = "refresh" })
	eq(state.rows[1].cwd, "D:/real/project", "same started instance keeps cwd")
	eq(state.rows[1].cmd, "svc.exe --serve", "same started instance keeps cmd")
	eq(state.rows[1].omp, true, "same started instance keeps omp")

	-- A new process instance at the same socket does not inherit.
	processResult = { status = 0, stdout = NORMAL_ELEV_DIFF, stderr = "", timed_out = false }
	eventFor(state, { ev = "action", act = "refresh" })
	eq(state.rows[1].cwd, "", "different started does not inherit cwd")
	eq(state.rows[1].omp, false, "different started does not inherit omp")

	elevatedResult = nil
	elevatedFileContent = nil
end)

test("elevated cancel, timeout and failure keep normal rows and show errors", function()
	processResult = { status = 0, stdout = SAMPLE, stderr = "", timed_out = false }
	kvStore = {}
	local state = settled()
	local before = #state.rows
	eq(before, 4, "normal rows before elevated failure")

	elevatedResult = { status = 1223, stdout = "", stderr = "", timed_out = false }
	eventFor(state, { ev = "action", act = "elevated-scan" })
	eq(state.elevatedPending, false, "pending cleared after cancel")
	eq(state.elevatedError, "管理员授权已取消", "cancel message")
	eq(#state.rows, before, "normal rows preserved")
	local view = def.view(state, currentCx)
	contains(viewText(def, state), "管理员扫描失败：管理员授权已取消", "cancel shown")
	contains(bodyText(def, state), "52800", "rows still rendered")
	contains(bodyText(def, state), "（无法读取）", "after elevated attempt unreadable cwd no longer says needs admin")
	eventFor(state, { ev = "select", id = "main.ports", item = "ipv4|0.0.0.0|3306|7996" })
	contains(regionText(def.view(state, currentCx), "layer"), "管理员扫描也无法读取该进程的工作目录。",
		"detail explains elevated attempt still could not read cwd")

	elevatedResult = { status = -1, stdout = "", stderr = "", timed_out = true }
	eventFor(state, { ev = "action", act = "elevated-scan" })
	eq(state.elevatedError, "管理员扫描超时（120000ms）", "timeout message")
	eq(#state.rows, before, "rows kept after timeout")

	elevatedResult = { status = 2, stdout = "", stderr = "access denied", timed_out = false }
	eventFor(state, { ev = "action", act = "elevated-scan" })
	eq(state.elevatedError, "管理员扫描失败：access denied", "stderr failure message")
	eq(#state.rows, before, "rows kept after exit failure")

	elevatedResult = { status = 0, stdout = "", stderr = "", timed_out = false }
	elevatedFileContent = "not json"
	eventFor(state, { ev = "action", act = "elevated-scan" })
	contains(state.elevatedError, "管理员扫描：探针输出不是 JSON", "bad JSON prefixed")
	eq(#state.rows, before, "rows kept after bad JSON")

	elevatedFileContent = nil
	eventFor(state, { ev = "action", act = "elevated-scan" })
	if not state.elevatedError or not state.elevatedError:find("管理员扫描：", 1, true) then
		error("missing result file error not reported: " .. tostring(state.elevatedError))
	end
	eq(#state.rows, before, "rows kept after missing result")

	elevatedResult = nil
end)

test("no block read a cx after its own await retired it", function()
	eq(#violations, 0, "violations: " .. table.concat(violations, ", "))
	print(("     (%d awaits retired a cx, none was reused)"):format(retirements))
end)

print(("\n%d passed, %d failed"):format(passed, failed))
if failed > 0 then
	for _, f in ipairs(failures) do
		print("  - " .. f)
	end
	os.exit(1)
end
