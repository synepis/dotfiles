-- The sizes of our windows, closing them, and opening files outside of them.

local state = require("custom.gitview.state")
local util = require("custom.gitview.util")
local run = require("custom.gitview.run")
local lists = require("custom.gitview.lists")

local M = {}

-- Makes the lists half as wide as the screen, or as wide as they were before.
function M.toggle_wide_lists()
	if state.narrow_width then
		state.lists_width, state.narrow_width = state.narrow_width, nil
	else
		state.narrow_width = vim.api.nvim_win_get_width(state.files.win)
		state.lists_width = math.floor(vim.o.columns / 2)
	end
	M.restore_sizes()
end

-- Gives the panes the sizes you last gave them.
function M.restore_sizes()
	vim.api.nvim_win_set_width(state.files.win, state.lists_width)
	vim.cmd("wincmd =") -- evens out the diff, the lists have a fixed size

	-- From top to bottom, so each list trades lines with the one below it. That only
	-- works without 'winfixheight', with it Neovim may pick another window.
	local files, commits, branches = state.files.win, state.commits.win, state.branches.win
	local total = 0
	for _, win in ipairs({ files, commits, branches }) do
		total = total + vim.api.nvim_win_get_height(win)
	end
	vim.wo[commits].winfixheight, vim.wo[branches].winfixheight = false, false
	vim.api.nvim_win_set_height(files, math.max(1, total - state.commits.height - state.branches.height))
	vim.api.nvim_win_set_height(commits, state.commits.height)
	vim.wo[commits].winfixheight, vim.wo[branches].winfixheight = true, true

	for _, list in ipairs(lists.get_lists()) do
		lists.scroll_to_top(list)
	end
end

-- Finds a window for a regular file outside our tabpage, or nil.
local function find_window_elsewhere()
	local tabs = vim.api.nvim_list_tabpages()
	-- Start with the tabpage you were in before this one.
	local previous_tab = tabs[vim.fn.tabpagenr("#")]
	if previous_tab then
		table.insert(tabs, 1, previous_tab)
	end

	for _, tab in ipairs(tabs) do
		if tab ~= state.tab then
			local wins = vim.api.nvim_tabpage_list_wins(tab)
			table.insert(wins, 1, vim.api.nvim_tabpage_get_win(tab))
			for _, win in ipairs(wins) do
				local is_float = vim.api.nvim_win_get_config(win).relative ~= ""
				local is_regular = vim.bo[vim.api.nvim_win_get_buf(win)].buftype == ""
				if is_regular and not is_float and not vim.wo[win].winfixbuf then
					return win
				end
			end
		end
	end
end

-- Shows a buffer in another tabpage and returns the window it's in, without going there.
-- cursor is optional.
function M.show_elsewhere(buf, cursor)
	local win = find_window_elsewhere()
	if win then
		vim.api.nvim_win_call(win, function()
			vim.cmd("normal! m'") -- so <C-o> goes back to where you were
		end)
		vim.api.nvim_win_set_buf(win, buf)
	else
		vim.api.nvim_set_current_win(state.right.win)
		vim.cmd("tab split")
		vim.cmd("diffoff")
		vim.cmd("setlocal winbar<") -- the split copied our title
		win = vim.api.nvim_get_current_win()
		vim.api.nvim_win_set_buf(win, buf)
		vim.api.nvim_set_current_tabpage(state.tab)
	end

	if cursor then
		-- It can be from another version of the file, with more lines.
		local line = math.min(cursor[1], vim.api.nvim_buf_line_count(buf))
		vim.api.nvim_win_set_cursor(win, { line, cursor[2] })
	end
	vim.api.nvim_win_call(win, function()
		vim.cmd("normal! zvzz")
	end)
	return win
end

-- Goes to the real file in another tabpage: the selected one, or the one in the diff. From
-- the diff also to the same line.
function M.open_file()
	local file, cursor = lists.get_selected(state.files), nil
	if not lists.get_current_list() then
		file = state.shown_file
		-- Neovim keeps the cursors of the panes on the same line, and this one is the closest
		-- to the real file.
		cursor = vim.api.nvim_win_get_cursor(state.merged.side and state.merged.win or state.right.win)
	end
	if not file then
		return
	elseif file.files then
		util.warn("this is a directory, select a file to open")
		return
	end
	local path = vim.fs.joinpath(state.root, file.path)
	local stat = vim.uv.fs_stat(path)
	if not stat or stat.type ~= "file" then
		util.warn(stat and "this isn't a file" or "this file doesn't exist anymore")
		return
	end

	local buf = vim.fn.bufadd(path)
	vim.bo[buf].buflisted = true -- the preview doesn't do that
	-- You may already have it open somewhere.
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		if vim.api.nvim_win_get_tabpage(win) ~= state.tab then
			if cursor then
				vim.api.nvim_win_set_cursor(win, { math.min(cursor[1], vim.api.nvim_buf_line_count(buf)), cursor[2] })
			end
			vim.api.nvim_set_current_win(win)
			return
		end
	end
	vim.api.nvim_set_current_win(M.show_elsewhere(buf, cursor))
end

-- Edited files that aren't in the buffer list would be easy to forget about, and
-- the diff doesn't list the files it shows.
local function list_unsaved_files()
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.bo[buf].modified and vim.bo[buf].buftype == "" then
			vim.bo[buf].buflisted = true
		end
	end
end

-- Remembers where you are, see state.place.
local function remember_place()
	if not util.is_open(state.files.win) then
		return
	end
	local file, shown = lists.get_selected(state.files), state.shown_file
	state.place = { root = state.root, file_id = file and file.id, shown_id = shown and shown.id }
	for _, name in ipairs({ "left", "right", "merged" }) do
		if state[name].win == vim.api.nvim_get_current_win() then
			state.place.pane, state.place.cursor = name, vim.api.nvim_win_get_cursor(0)
		end
	end
end

-- Closes the view, wherever you are in it.
function M.close_ui()
	if not state.tab or not vim.api.nvim_tabpage_is_valid(state.tab) then
		return
	end
	if #vim.api.nvim_list_tabpages() == 1 then
		util.warn("can't close the last tabpage")
		return
	end
	remember_place()
	list_unsaved_files()
	run.stop_helpers()
	local tab_number = vim.api.nvim_tabpage_get_number(state.tab)
	if state.tab == vim.api.nvim_get_current_tabpage() then
		vim.cmd("silent! tabnext #") -- go back to where we came from
	end
	vim.cmd("tabclose " .. tab_number)
	state.tab = nil
end

-- Closes a tabpage, even if it's the only one.
local function force_close_tab(tab)
	if #vim.api.nvim_list_tabpages() == 1 then
		vim.cmd("tabnew")
	end
	vim.cmd("tabclose! " .. vim.api.nvim_tabpage_get_number(tab))
end

-- Closes the view before Neovim quits, so it doesn't end up in a saved session.
-- If your config saves the session before we get here, remove_leftovers() helps.
function M.close_before_exit()
	if state.tab and vim.api.nvim_tabpage_is_valid(state.tab) then
		if state.tab == vim.api.nvim_get_current_tabpage() then
			vim.cmd("silent! tabnext #") -- the session should open where you came from
		end
		force_close_tab(state.tab)
		state.tab = nil
	end
end

-- If a session was saved while the view was open, loading it brings back our
-- windows, but empty. Removes those.
function M.remove_leftovers()
	local function is_ours(buf)
		return vim.startswith(vim.api.nvim_buf_get_name(buf), "gitview://")
	end
	for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
		local bufs = vim.tbl_map(vim.api.nvim_win_get_buf, vim.api.nvim_tabpage_list_wins(tab))
		if tab ~= state.tab and vim.iter(bufs):any(is_ours) then
			force_close_tab(tab)
			for _, buf in ipairs(bufs) do
				-- What's left of a diff pane that was empty.
				if vim.api.nvim_buf_get_name(buf) == "" and #vim.fn.win_findbuf(buf) == 0 then
					vim.api.nvim_buf_delete(buf, {})
				end
			end
		end
	end
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if is_ours(buf) and #vim.fn.win_findbuf(buf) == 0 then
			vim.api.nvim_buf_delete(buf, { force = true })
		end
	end
end

return M
