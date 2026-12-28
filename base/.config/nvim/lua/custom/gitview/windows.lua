-- The sizes of our windows, and closing them.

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

-- Edited files that aren't in the buffer list would be easy to forget about, and
-- the diff doesn't list the files it shows.
local function list_unsaved_files()
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.bo[buf].modified and vim.bo[buf].buftype == "" then
			vim.bo[buf].buflisted = true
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
