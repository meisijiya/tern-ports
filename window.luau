-- Ports window half: the palette commands, the shortcuts and the status
-- segment.
--
-- The scan itself lives in the host half, inside the block, which writes its
-- counts to tern.kv. This half reads that summary so the status line can
-- answer "is anything of mine listening" without probing again, and opens the
-- block on demand.

local PLUGIN = "tern-ports"
-- The kinds cx:new_block finds, which cx.session:block_types() reports as
-- <plugin>.<manifest block id> with no "plugin." prefix. The doc's
-- `"plugin.kind"` is the data-surface spelling the DOM uses, not what the
-- call takes, and a prefixed kind silently matches nothing.
local BLOCK_KIND = ("%s.ports"):format(PLUGIN)
local BLOCK_KIND_OMP = ("%s.ports-omp"):format(PLUGIN)

-- The block's last summary: { total, omp, ompInternal, version, at }.
local KV_KEY = "last_scan"

-- The action the segment's click runs, and the only place the name is built.
local OPEN_ACTION = ("plugin.%s.open"):format(PLUGIN)

-- Chrome caches formatter results per input, and the status formatter's input
-- is the focused pane, not our kv. So a changed summary needs an explicit
-- refresh; polling is the only way to notice one, and a poll that finds no
-- change costs a cached kv read and nothing else.
local POLL_MS = 5000
local SUMMARY_TTL_SECONDS = 90

local function readSummary()
	local value = tern.kv.get(KV_KEY)
	if type(value) ~= "table" then
		return nil
	end
	local at = value.at or 0
	if at > 0 and os and os.time and (os.time() - at) > SUMMARY_TTL_SECONDS then
		return nil
	end
	return value
end

local function versionOf(summary)
	return summary and summary.version or -1
end

-- The segment and the widget share one reading: counts omp-launched services
-- and stays silent when there are none. A scan that failed reports itself
-- instead of showing a stale zero.
local function currentStatus()
	local summary = readSummary()
	if not summary then
		return nil
	end
	if summary.error then
		return {
			text = "端口 ?",
			icon = "warn",
			tone = "error",
			command = OPEN_ACTION,
		}
	end

	local total = summary.total or 0
	local omp = summary.omp or 0
	if total == 0 then
		return nil
	end
	if omp == 0 then
		return {
			text = ("%d 个端口"):format(total),
			icon = "broadcast",
			tone = "muted",
			command = OPEN_ACTION,
		}
	end
	return {
		text = ("%d 个 omp"):format(omp),
		icon = "app-omp",
		tone = "success",
		command = OPEN_ACTION,
	}
end

local function statusFor()
	local status = currentStatus()
	if not status then
		return nil
	end
	return { status }
end

local function widgetFor()
	local status = currentStatus()
	if not status then
		return nil
	end
	return {
		text = status.text,
		icon = status.icon,
		tone = status.tone,
		command = status.command,
		title = "打开 Ports",
	}
end

-- One-shot timers chained by hand: tern.timer has no interval.
local function poll(seen)
	local summary = readSummary()
	local current = versionOf(summary)
	if current ~= seen then
		-- Called from the timer, never from a formatter, which raises.
		tern.chrome.refresh()
	end
	tern.timer(POLL_MS, function()
		poll(current)
	end)
end

tern.on("window_start", function(_cx)
	-- No chords here: cmd+shift+p and cmd+shift+o were already bound, and a
	-- shortcut that shadows another plugin's binding is worse than none. The
	-- palette and the block's controls reach everything in this plugin.
	--
	-- The failure mode worth naming: cx:new_block returns nil, with no toast,
	-- when the plugin on the current host is not Ready. That is what a command
	-- firing before the plugin finished loading looks like, and it was silent,
	-- so a dead click looked like a missing feature. Both commands say so now.
	local function openBlock(cmdCx, kind, label)
		local pane = cmdCx:new_block(kind)
		if pane == nil then
			cmdCx:toast(
				"error",
				label .. " did not open",
				"no ready plugin on this host — reload with 'tern plugin reload'"
			)
		end
		return pane
	end

	tern.command({
		id = "open",
		title = "Ports",
		icon = "broadcast",
		run = function(cmdCx)
			return openBlock(cmdCx, BLOCK_KIND, "Ports")
		end,
	})

	tern.command({
		id = "open-omp",
		title = "Ports (omp-launched only)",
		icon = "app-omp",
		run = function(cmdCx)
			return openBlock(cmdCx, BLOCK_KIND_OMP, "Ports (omp-launched only)")
		end,
	})

	tern.chrome.status(function()
		return statusFor()
	end)

	-- Status segments only appear in the built-in "Plugin segments" widget.
	-- Offer a dedicated widget too so it shows in Edit widgets as tern-ports/ports.
	tern.chrome.widget("ports", {
		name = "端口",
		description = "监听端口数量；omp 启动的服务单独计数",
		icon = "broadcast",
		styles = { "text" },
		render = function()
			return widgetFor()
		end,
	})

	poll(-1)
end)

return {
	summary = readSummary,
	blockKind = BLOCK_KIND,
	ompBlockKind = BLOCK_KIND_OMP,
}
