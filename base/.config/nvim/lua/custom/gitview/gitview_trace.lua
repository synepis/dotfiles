-- Records what keeps Neovim busy while you use gitview. It changes nothing in gitview.
--
--   :luafile gitview_trace.lua    starts recording
--   :luafile gitview_trace.lua    again: stops, writes the log and opens it
--
-- The keys you press are only recorded while gitview's tab is in front of you.

local log_path = vim.fs.joinpath(vim.fn.stdpath("cache"), "gitview_trace.log")
local slow_ms = 12 -- anything that blocks Neovim for longer is in the log
local max_blocks = 25 -- how many of those get details, the slowest first

local function now()
	return vim.uv.hrtime() / 1e6
end

local function is_gitview_open()
	for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
		if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)):find("gitview://commits", 1, true) then
			return true
		end
	end
	return false
end

-- Start -----------------------------------------------------------------------

local function start()
	local trace = {
		started_at = now(),
		is_active = is_gitview_open(),
		events = {}, -- { at = ms, text = "key j" }
		blocks = {}, -- { from = ms, to = ms }
		samples = {}, -- { at = ms, count = 1, stack = "..." }
		redraws = {}, -- { from = ms, to = ms, wins = 5 }
		system = vim.system,
		group = vim.api.nvim_create_augroup("gitview_trace", { clear = true }),
		namespace = vim.api.nvim_create_namespace("gitview_trace"),
	}
	_G.gitview_trace = trace

	local function add(text)
		table.insert(trace.events, { at = now(), text = text })
	end

	-- A timer that should run every 4 ms. If it's late, Neovim was busy. Scheduled, so
	-- it's also late when Neovim waits for git.
	local last = now()
	trace.timer = vim.uv.new_timer()
	trace.timer:start(0, 4, vim.schedule_wrap(function()
		local time = now()
		if time - last > slow_ms then
			table.insert(trace.blocks, { from = last, to = time })
		end
		last = time
	end))

	-- LuaJIT's own profiler: every 2 ms, which Lua function is running?
	local has_profiler, profiler = pcall(require, "jit.profile")
	if has_profiler then
		trace.profiler = profiler
		profiler.start("li2", function(thread, count)
			local stack = profiler.dumpstack(thread, "l f\n", 12)
			table.insert(trace.samples, { at = now(), count = count, stack = stack })
		end)
	end

	vim.on_key(function(_, typed)
		if trace.is_active and typed and typed ~= "" and vim.api.nvim_get_mode().mode ~= "c" then
			add("key " .. vim.fn.keytrans(typed))
		end
	end, trace.namespace)

	vim.system = function(command, ...)
		local from = now()
		local process = trace.system(command, ...)
		local text = table.concat(command, " "):gsub("%-%-literal%-pathspecs %-%-no%-optional%-locks ", ""):sub(1, 90)
		add(("starting took %.1f ms: %s"):format(now() - from, text))
		local wait = process.wait
		process.wait = function(...)
			from = now()
			local result = wait(...)
			add(("waited %.1f ms for: %s"):format(now() - from, text))
			return result
		end
		return process
	end

	vim.api.nvim_create_autocmd({ "FileType", "LspAttach", "BufReadPost", "WinResized", "FocusGained", "TabEnter" }, {
		group = trace.group,
		callback = function(args)
			trace.is_active = is_gitview_open()
			local name = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(args.buf), ":t")
			add(("%s %s %s"):format(args.event, args.event == "FileType" and args.match or "", name))
		end,
	})
	vim.api.nvim_create_autocmd({ "WinEnter", "TabLeave", "WinClosed" }, {
		group = trace.group,
		callback = vim.schedule_wrap(function()
			trace.is_active = is_gitview_open()
		end),
	})

	local redraw
	vim.api.nvim_set_decoration_provider(trace.namespace, {
		on_start = function()
			redraw = { from = now(), wins = 0 }
		end,
		on_win = function()
			redraw.wins = redraw.wins + 1
			return false
		end,
		on_end = function()
			if redraw then
				redraw.to = now()
				table.insert(trace.redraws, redraw)
			end
		end,
	})
	vim.notify("gitview_trace: recording. Use gitview until it stutters, then run this file again.")
end

-- Stop ------------------------------------------------------------------------

local function describe_setup()
	local lines = {}
	local function add(...)
		table.insert(lines, ("  " .. select(1, ...)):format(select(2, ...)))
	end
	add("Neovim %s, terminal %s, %dx%d", tostring(vim.version()), vim.env.TERM or "?", vim.o.columns, vim.o.lines)
	add("Lua memory: %d MB", collectgarbage("count") / 1024)
	add("diffopt=%s", vim.o.diffopt)
	add("LSP clients running: %s", vim.iter(vim.lsp.get_clients()):map(function(client)
		return client.name
	end):join(", "))
	for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
		local buf = vim.api.nvim_win_get_buf(win)
		add(
			"%s: %d lines, filetype=%s syntax=%s treesitter=%s foldmethod=%s lsp=%d",
			vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ":t"),
			vim.api.nvim_buf_line_count(buf),
			vim.bo[buf].filetype,
			vim.bo[buf].syntax,
			tostring(vim.treesitter.highlighter.active[buf] ~= nil),
			vim.wo[win].foldmethod,
			#vim.lsp.get_clients({ bufnr = buf })
		)
	end
	-- Whose autocommands run when a diff is shown.
	local groups = {}
	for _, event in ipairs({ "CursorMoved", "WinEnter", "BufEnter", "BufWinEnter", "FileType", "WinScrolled", "OptionSet" }) do
		local names = {}
		for _, autocmd in ipairs(vim.api.nvim_get_autocmds({ event = event })) do
			names[autocmd.group_name or "(no group)"] = true
		end
		table.insert(groups, ("  %s: %s"):format(event, table.concat(vim.tbl_keys(names), ", ")))
	end
	return vim.list_extend(vim.list_extend(lines, { "", "AUTOCOMMANDS" }), groups)
end

-- Which functions were running between two moments, the most frequent first.
local function get_stacks(trace, from, to)
	local by_stack, total = {}, 0
	for _, sample in ipairs(trace.samples) do
		if sample.at >= from and sample.at <= to + 1 then
			-- Lua only notices the profiler when it runs. If that's this file, Neovim itself
			-- was busy before that: drawing, diffing, syntax or waiting.
			local stack = sample.stack:find("gitview_trace.lua", 1, true) and "(Neovim itself, not Lua)" or sample.stack
			by_stack[stack] = (by_stack[stack] or 0) + sample.count
			total = total + sample.count
		end
	end
	local stacks = vim.tbl_keys(by_stack)
	table.sort(stacks, function(a, b)
		return by_stack[a] > by_stack[b]
	end)
	return stacks, by_stack, total
end

local function write_log(trace, setup)
	local lines = { "gitview trace", "", "SETUP" }
	vim.list_extend(lines, setup)
	local function add(text, ...)
		table.insert(lines, select("#", ...) > 0 and text:format(...) or text)
	end
	local start_time = trace.started_at

	local redraw_total, redraw_worst = 0, 0
	for _, redraw in ipairs(trace.redraws) do
		redraw_total = redraw_total + redraw.to - redraw.from
		redraw_worst = math.max(redraw_worst, redraw.to - redraw.from)
	end
	add("")
	add("SUMMARY")
	add("  recorded %.1f s, %d events, profiler: %s", (now() - start_time) / 1000, #trace.events, tostring(trace.profiler ~= nil))
	add("  redraws: %d, average %.1f ms, longest %.1f ms", #trace.redraws, redraw_total / math.max(#trace.redraws, 1), redraw_worst)
	for _, limits in ipairs({ { slow_ms, 25 }, { 25, 50 }, { 50, 100 }, { 100, math.huge } }) do
		local count = #vim.tbl_filter(function(block)
			local time = block.to - block.from
			return time >= limits[1] and time < limits[2]
		end, trace.blocks)
		add("  blocked for %d ms or more%s: %d times", limits[1], limits[2] < math.huge and (" (under %d)"):format(limits[2]) or "", count)
	end

	local slowest = vim.list_slice(trace.blocks)
	table.sort(slowest, function(a, b)
		return a.to - a.from > b.to - b.from
	end)
	add("")
	add("SLOWEST MOMENTS")
	for i = 1, math.min(max_blocks, #slowest) do
		local block = slowest[i]
		add("")
		add("#%d  at %.0f ms, blocked for %.0f ms", i, block.from - start_time, block.to - block.from)
		for _, event in ipairs(trace.events) do
			if event.at > block.from - 60 and event.at <= block.to + 1 then
				add("    %+5.0f ms  %s", event.at - block.from, event.text)
			end
		end
		for _, redraw in ipairs(trace.redraws) do
			if redraw.from >= block.from and redraw.from <= block.to and redraw.to - redraw.from > 2 then
				add("    %+5.0f ms  redraw of %d windows took %.1f ms", redraw.from - block.from, redraw.wins, redraw.to - redraw.from)
			end
		end
		local stacks, by_stack, total = get_stacks(trace, block.from, block.to)
		for j = 1, math.min(4, #stacks) do
			add("    %3.0f%% of the time in:", 100 * by_stack[stacks[j]] / total)
			for line in vim.gsplit(vim.trim(stacks[j]), "\n") do
				add("           " .. vim.trim(line))
			end
		end
	end

	-- The order of everything, for flicker that isn't caused by something slow.
	add("")
	add("LAST 150 EVENTS")
	local all = vim.list_slice(trace.events)
	for _, redraw in ipairs(trace.redraws) do
		table.insert(all, { at = redraw.from, text = ("  redraw, %d windows, %.1f ms"):format(redraw.wins, redraw.to - redraw.from) })
	end
	for _, block in ipairs(trace.blocks) do
		table.insert(all, { at = block.from, text = ("  BLOCKED for %.0f ms"):format(block.to - block.from) })
	end
	table.sort(all, function(a, b)
		return a.at < b.at
	end)
	for i = math.max(1, #all - 149), #all do
		add("%8.0f  %s", all[i].at - start_time, all[i].text)
	end

	-- Shorter, and doesn't show your user name.
	for i, line in ipairs(lines) do
		lines[i] = line:gsub("\n", "\\n"):gsub(vim.pesc(vim.env.HOME or "\0"), "~")
	end
	vim.fn.mkdir(vim.fs.dirname(log_path), "p")
	vim.fn.writefile(lines, log_path)
end

local function stop()
	local trace = _G.gitview_trace
	_G.gitview_trace = nil
	trace.is_active = false
	trace.timer:stop()
	trace.timer:close()
	if trace.profiler then
		trace.profiler.stop()
	end
	vim.on_key(nil, trace.namespace)
	vim.system = trace.system
	vim.api.nvim_del_augroup_by_id(trace.group)
	vim.api.nvim_set_decoration_provider(trace.namespace, {})
	write_log(trace, describe_setup())
	vim.cmd("tabedit " .. vim.fn.fnameescape(log_path))
	vim.notify("gitview_trace: stopped, the log is in " .. log_path)
end

if _G.gitview_trace then
	stop()
else
	start()
end
