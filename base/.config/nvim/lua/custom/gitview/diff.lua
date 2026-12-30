-- Shows two or three versions of a file next to each other. Which versions is up to
-- file_view.lua and conflicts.lua.
--
-- What to show in a window is described by a "side", which is either
--   { path = "a.lua", label = "HEAD", text = "..." }  a version stored in git, or
--   { path = "a.lua", label = "working", working_file = "/repo/a.lua" }  the real file
-- The label is shown above the window.
-- A stored version is read-only, unless it has a function on_change: that's for the staged
-- version, where changing the buffer changes what's staged. See make_editable().

local config = require("custom.gitview.config")
local state = require("custom.gitview.state")
local util = require("custom.gitview.util")
local lists = require("custom.gitview.lists")

local M = {}

function M.get_panes()
	return { state.left, state.right, state.merged }
end

-- False if a pane was closed.
function M.are_panes_open()
	return util.is_open(state.left.win) and util.is_open(state.right.win) and util.is_open(state.merged.win) == (state.merged.side ~= nil)
end

-- False if a pane was closed, or something else was opened in it.
function M.is_diff_intact()
	if not M.are_panes_open() then
		return false
	end
	for _, pane in ipairs(M.get_panes()) do
		if util.is_open(pane.win) and vim.api.nvim_win_get_buf(pane.win) ~= pane.buf then
			return false
		end
	end
	return true
end

-- Opens the panes that aren't open, and closes "merged" if it isn't needed.
local function ensure_diff_windows(needs_merged)
	local left, right, merged = state.left, state.right, state.merged
	local function open(position)
		return vim.api.nvim_open_win(0, false, position)
	end
	local function close(pane)
		if util.is_open(pane.win) then
			vim.api.nvim_win_close(pane.win, true)
		end
		pane.win = nil
	end

	if not needs_merged then
		close(merged)
	elseif not util.is_open(merged.win) then
		close(left) -- so that splitting the right pane gives us the full width
	end

	if not util.is_open(right.win) then
		if util.is_open(left.win) then
			right.win = open({ split = "right", win = left.win })
		elseif util.is_open(merged.win) then
			right.win = open({ split = "above", win = merged.win })
		else
			right.win = open({ split = "right", win = -1 }) -- -1: split the whole tabpage
		end
	end
	if needs_merged and not util.is_open(merged.win) then
		merged.win = open({ split = "below", win = right.win })
	end
	if not util.is_open(left.win) then
		left.win = open({ split = "left", win = right.win })
	end
end

-- Puts an empty buffer in a window and returns it. This wipes our old one,
-- which frees its name.
-- Runs a function without autocommands. Other plugins shouldn't do anything for a diff
-- that's only a preview: with several of them, that takes longer than the diff itself.
local function without_autocommands(action)
	local old, was_changing = vim.o.eventignore, state.is_changing_windows
	vim.o.eventignore, state.is_changing_windows = "all", true
	local ok, result = pcall(action)
	vim.o.eventignore, state.is_changing_windows = old, was_changing
	if not ok then
		error(result, 0)
	end
	return result
end

-- Sets how the next buffer in a window gets its folds. With "expr" or "syntax" Neovim
-- would work them out for the whole file, only for diff mode to replace them. "global"
-- leaves the folds of the buffer that's there now alone.
local function set_next_foldmethod(win, foldmethod)
	vim.api.nvim_set_option_value("foldmethod", foldmethod, { win = win, scope = "global" })
end

local function clear_window(win)
	set_next_foldmethod(win, "manual")
	local blank = vim.api.nvim_create_buf(false, true)
	vim.bo[blank].bufhidden = "wipe"
	vim.api.nvim_win_set_buf(win, blank)
	return blank
end

function M.clear_diff()
	without_autocommands(function()
		ensure_diff_windows(false)
		vim.cmd("diffoff!")
		state.left.buf = clear_window(state.left.win)
		state.right.buf = clear_window(state.right.win)
	end)
	state.left.side, state.right.side, state.merged.side = nil, nil, nil
	state.shown_file = nil
	state.hooks.after_diff()
end

-- Loads the real file and returns its buffer.
function M.load_working_file(path)
	-- bufadd() doesn't list the buffer, so browsing won't fill the tabline.
	local buf = vim.fn.bufadd(path)
	-- If the file has a swap file, Neovim warns you and loads it, but also raises an
	-- error, which would leave us with half a diff.
	local ok, message = pcall(vim.fn.bufload, buf)
	if not ok and not vim.api.nvim_buf_is_loaded(buf) then
		error(message)
	end
	return buf
end

function M.get_side_title(side)
	return ("%s (%s)"):format(vim.fs.basename(side.path), side.label)
end

-- Shows a side in a window and returns its buffer.
local function show_side(win, side)
	if side.working_file then
		local buf = M.load_working_file(side.working_file)
		set_next_foldmethod(win, state.foldmethod) -- your own file, so your own setting
		vim.api.nvim_win_set_buf(win, buf)
		lists.set_winbar(win, M.get_side_title(side))
		return buf
	end

	local buf = vim.api.nvim_create_buf(false, true)
	local lines, fileformat = util.split_text(side.text)
	vim.bo[buf].undolevels = -1 -- so "u" can't undo filling the buffer
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].undolevels = vim.go.undolevels
	vim.bo[buf].fileformat = fileformat
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].modified = false
	if side.on_change then
		M.make_editable(buf, side.on_change)
	else
		vim.bo[buf].modifiable = false
	end
	set_next_foldmethod(win, "manual")
	vim.api.nvim_win_set_buf(win, buf)
	lists.set_winbar(win, M.get_side_title(side))
	-- The label goes last so it's still visible when only the filename is shown.
	vim.api.nvim_buf_set_name(buf, ("gitview://%s (%s)"):format(side.path, side.label))
	vim.defer_fn(function()
		if not vim.api.nvim_buf_is_valid(buf) then
			return -- you've moved on
		end
		-- Highlight it as if it were the file at path.
		local filetype = vim.filetype.match({ filename = side.path, buf = buf }) or ""
		if filetype == "help" then
			-- For help files Neovim also looks for code examples you can run. In a long
			-- one that takes 0.1 s, and we only need the colours.
			vim.treesitter.start(buf, "vimdoc")
		else
			vim.bo[buf].filetype = filetype
		end
	end, config.highlight_delay_ms)
	return buf
end

-- Puts all panes at the top. Otherwise a window with your real file starts where you last were
-- in it, and the others don't. What's the same is folded, so you see the first change there.
local function go_to_top()
	for _, pane in ipairs(M.get_panes()) do
		if util.is_open(pane.win) then
			vim.api.nvim_win_call(pane.win, function()
				-- If the other version starts with extra lines, there's a gap above the first line.
				local gap = math.min(vim.fn.diff_filler(1), vim.api.nvim_win_get_height(pane.win) - 1)
				vim.fn.winrestview({ lnum = 1, col = 0, topline = 1, topfill = gap })
			end)
		end
	end
end

-- Scrolls the other panes to the same place as this one. The same line numbers aren't enough:
-- there can be more lines above it in one version than in the other. Neovim can work that
-- out, but it only does it after a normal command in a window that you've just switched to. So
-- this gives it one, first in a list and then in the diff. <Esc> does nothing.
local function align_panes(main_win)
	local old_scrollopt = vim.o.scrollopt
	vim.o.scrollopt = "ver,jump"
	for _, win in ipairs({ state.files.win, main_win }) do
		if util.is_open(win) then
			vim.api.nvim_win_call(win, function()
				vim.cmd("silent! normal! \27")
			end)
		end
	end
	vim.o.scrollopt = old_scrollopt

	-- It gets one case wrong: lines were added at the very top, so the other version has a gap
	-- before its first line. Then we work out how much of that gap is still in view.
	local rows_above = vim.api.nvim_win_call(main_win, function()
		local view, gap = vim.fn.winsaveview(), vim.fn.diff_filler(1)
		return view.topline == 1 and gap - view.topfill or gap + view.topline - 1
	end)
	for _, pane in ipairs(M.get_panes()) do
		if util.is_open(pane.win) and pane.win ~= main_win then
			vim.api.nvim_win_call(pane.win, function()
				local gap = vim.fn.diff_filler(1) - rows_above
				if gap > 0 then
					local height = vim.api.nvim_win_get_height(pane.win)
					vim.fn.winrestview({ lnum = 1, topline = 1, topfill = math.min(gap, height - 1) })
				end
			end)
		end
	end
end

-- Shows sides next to each other: { left = ..., right = ..., merged = ... },
-- merged is optional. A side that's already shown is left alone, so a refresh
-- doesn't disturb the file you're editing.
local function replace_sides(sides, is_diff)
	local intact = M.is_diff_intact()
	local changed = {}
	for _, name in ipairs({ "left", "right", "merged" }) do
		if not intact or not vim.deep_equal(sides[name], state[name].side) then
			table.insert(changed, name)
		end
	end
	if #changed == 0 then
		return
	end

	ensure_diff_windows(sides.merged ~= nil)
	-- The pane you work in. If it stays, so do its folds and scroll position.
	local main_name = sides.merged and "merged" or "right"
	local main_changed = vim.list_contains(changed, main_name)
	if main_changed then
		vim.cmd("diffoff!")
	end

	-- Clear first: both.lua (staged) may be moving from one side to the other.
	for _, name in ipairs(changed) do
		if sides[name] then
			clear_window(state[name].win)
		end
	end
	for _, name in ipairs(changed) do
		state[name].side = sides[name]
		state[name].buf = sides[name] and show_side(state[name].win, sides[name])
	end
	if not is_diff then
		return
	end

	for name in pairs(sides) do
		if main_changed or vim.list_contains(changed, name) then
			vim.api.nvim_win_call(state[name].win, vim.cmd.diffthis)
		end
	end
	if main_changed then
		go_to_top()
		return
	end

	local main_win = state[main_name].win
	for _, name in ipairs(changed) do
		-- A new side has closed folds, so make them the same as in the main pane again.
		local win = state[name].win
		vim.wo[win][0].foldlevel = vim.wo[main_win].foldlevel
		vim.wo[win][0].foldenable = vim.wo[main_win].foldenable
	end
	align_panes(main_win)
end

function M.show_sides(sides, is_diff)
	-- Your own files do need their autocommands, that's how they get their filetype.
	for _, side in pairs(sides) do
		if side.working_file then
			M.load_working_file(side.working_file)
		end
	end
	without_autocommands(function()
		replace_sides(sides, is_diff)
	end)
end

-- For files we can't diff: shows the reason instead.
function M.show_message(file, message)
	local left = { path = file.path, label = "empty", text = "" }
	local right = { path = file.path, label = "no diff", text = message }
	M.show_sides({ left = left, right = right }, false)
end

-- Makes a stored version editable. on_change(buf) is called after every change, and with :w.
function M.make_editable(buf, on_change)
	-- "acwrite": :w calls our BufWriteCmd instead of writing a file.
	vim.bo[buf].buftype = "acwrite"
	vim.api.nvim_create_autocmd({ "BufWriteCmd", "InsertLeave" }, {
		buffer = buf,
		callback = function()
			on_change(buf)
		end,
	})

	local is_scheduled = false
	vim.api.nvim_buf_attach(buf, false, {
		on_lines = function()
			if is_scheduled then
				return -- one command can change several places
			end
			is_scheduled = true
			vim.schedule(function()
				is_scheduled = false
				-- While you're typing we wait for InsertLeave.
				if vim.api.nvim_get_mode().mode:sub(1, 1) ~= "i" then
					on_change(buf)
				end
			end)
		end,
	})
end

return M
