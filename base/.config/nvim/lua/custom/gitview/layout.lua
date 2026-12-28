-- Opens the windows, and keeps them the way they are.
--
-- Neovim can't forbid closing a window or opening a file in it, so we put
-- things back right after it happened.

local config = require("custom.gitview.config")
local state = require("custom.gitview.state")
local util = require("custom.gitview.util")
local git = require("custom.gitview.git")
local lists = require("custom.gitview.lists")
local diff = require("custom.gitview.diff")
local file_view = require("custom.gitview.file_view")
local panes = require("custom.gitview.panes")
local windows = require("custom.gitview.windows")
local keys = require("custom.gitview.keys")

local M = {}

local function open_list(list, position, selected_id)
	-- Unlisted scratch buffer, deleted once its window closes.
	list.buf = vim.api.nvim_create_buf(false, true)
	vim.bo[list.buf].bufhidden = "wipe"
	-- The name lets us recognise it in a saved session, see windows.remove_leftovers().
	vim.api.nvim_buf_set_name(list.buf, "gitview://" .. list.name)

	keys.update_keys(list)

	list.win = vim.api.nvim_open_win(list.buf, false, position)
	list.shown = nil -- the new buffer is still empty
	local options = vim.wo[list.win][0] -- [0]: only for this buffer in this window
	options.number = false
	options.relativenumber = false
	options.signcolumn = "no"
	options.wrap = false
	options.foldmethod = "manual"
	options.cursorline = false -- see lists.highlight_selected()
	if vim.o.laststatus ~= 3 then
		-- Neovim can't hide the status line of one window, so draw a separator there.
		-- With laststatus=3 there's one for the whole screen, that one is yours.
		options.statusline = "%#WinSeparator#%{repeat('─', winwidth(0))}"
	end
	options.winfixwidth = true
	options.winfixheight = list ~= state.files
	options.winfixbuf = true

	list.render()
	if not lists.select_item(list, selected_id) then
		lists.select_closest(list, false)
	end

	vim.api.nvim_create_autocmd("CursorMoved", {
		buffer = list.buf,
		callback = function()
			lists.skip_titles(list)
			panes.preview_selected(list)
		end,
	})
end

-- Opens the lists that aren't open: files at the top, then commits, then branches.
local function ensure_lists()
	local files, commits, branches = state.files, state.commits, state.branches
	if not util.is_open(files.win) then
		local position = { split = "left", win = -1, width = state.lists_width }
		for _, below in ipairs({ branches, commits }) do
			if util.is_open(below.win) then
				position = { split = "above", win = below.win }
			end
		end
		open_list(files, position, state.shown_file and state.shown_file.id)
	end

	if not commits.height then
		-- The first time: half for the files, the rest mostly for commits.
		local total = vim.api.nvim_win_get_height(files.win)
		commits.height = math.floor(total * 0.3)
		branches.height = math.floor(total * 0.2)
	end
	if not util.is_open(commits.win) then
		open_list(commits, { split = "below", win = files.win }, state.commit.id)
	end
	if not util.is_open(branches.win) then
		open_list(branches, { split = "below", win = commits.win }, state.branch and state.branch.id)
	end
end

function M.open_ui()
	state.root = vim.fs.root(0, ".git")
	if not state.root then
		util.warn("not in a git repository")
		return
	end

	state.foldmethod = vim.wo.foldmethod
	-- "tab split" reuses the current buffer, "tabnew" would create an empty one.
	vim.cmd("tab split")
	state.tab = vim.api.nvim_get_current_tabpage()
	state.right.win = vim.api.nvim_get_current_win()
	state.left.win, state.merged.win = nil, nil
	state.left.side, state.right.side, state.merged.side = nil, nil, nil
	state.shown_file, state.conflict_view = nil, nil
	state.is_text_mode = false
	state.branches.tab, state.branches.selected_ids = "local", {}
	state.commits.tab = "branch"
	state.commit_limit = config.first_commit_limit
	state.branch = git.get_current_branch()
	state.commit = state.uncommitted
	state.filters = {}

	ensure_lists()
	vim.api.nvim_set_current_win(state.files.win)
	panes.show_selected(state.files)
	windows.restore_sizes()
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

-- Takes the buffer that was opened in one of our windows and shows it in
-- another tabpage, at the same position. Returns the window it's in now.
local function move_elsewhere(our_win)
	local buf = vim.api.nvim_win_get_buf(our_win)
	local cursor = vim.api.nvim_win_get_cursor(our_win)

	local win = find_window_elsewhere()
	if win then
		vim.api.nvim_win_call(win, function()
			vim.cmd("normal! m'") -- so <C-o> goes back to where you were
		end)
		vim.api.nvim_win_set_buf(win, buf)
	else
		vim.api.nvim_set_current_win(our_win)
		vim.cmd("tab split")
		vim.cmd("diffoff")
		vim.cmd("setlocal winbar<") -- the split copied our title
		win = vim.api.nvim_get_current_win()
		vim.api.nvim_set_current_tabpage(state.tab)
	end

	vim.api.nvim_win_set_cursor(win, cursor)
	vim.api.nvim_win_call(win, function()
		vim.cmd("normal! zvzz")
	end)
	return win
end

function M.restore_layout()
	local in_our_tab = state.tab == vim.api.nvim_get_current_tabpage()
	if not in_our_tab or state.is_changing_windows or vim.fn.getcmdwintype() ~= "" then
		return
	end

	local lists_open = util.is_open(state.files.win) and util.is_open(state.commits.win) and util.is_open(state.branches.win)
	local all_open = lists_open and diff.are_panes_open()
	if all_open and diff.is_diff_intact() then
		state.lists_width = vim.api.nvim_win_get_width(state.files.win)
		state.commits.height = vim.api.nvim_win_get_height(state.commits.win)
		state.branches.height = vim.api.nvim_win_get_height(state.branches.win)
		return
	end

	-- Was another file opened in the diff? Then that's where you want to go.
	local new_win = nil
	for _, pane in ipairs(diff.get_panes()) do
		if util.is_open(pane.win) and vim.api.nvim_win_get_buf(pane.win) ~= pane.buf then
			-- Unless you deleted the working file's buffer, and Neovim or a plugin
			-- just picked another one to fill the window.
			local is_working_file = pane.side and pane.side.working_file
			if not is_working_file or vim.api.nvim_buf_is_loaded(pane.buf) then
				new_win = move_elsewhere(pane.win)
			end
		end
	end

	ensure_lists()
	if state.shown_file then
		file_view.show_file(state.shown_file)
	else
		diff.clear_diff()
	end
	if not all_open then
		windows.restore_sizes()
	end

	vim.api.nvim_set_current_win(new_win or state.active_list.win)
end

-- Runs when something may have changed behind our back.
function M.auto_refresh()
	local in_our_tab = state.tab == vim.api.nvim_get_current_tabpage()
	if not in_our_tab or state.is_changing_windows or vim.fn.getcmdwintype() ~= "" then
		return
	end
	M.restore_layout() -- a window may have been closed from another tabpage
	panes.refresh()
end

return M
