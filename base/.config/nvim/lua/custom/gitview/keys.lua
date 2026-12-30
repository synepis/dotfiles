-- The keys, the menu that shows them, and the two modes.
--
-- There are two modes, for the lists and the diff together. In navigation mode, single keys
-- do things. In text mode they're normal buffers, for moving around in the text, copying
-- from it, and editing the diff.
--   i        navigation -> text mode. In the lists it also goes back, in the diff it's
--            Neovim's own "insert" then.
--   <Esc>    text -> navigation mode. In the navigation mode of the diff: back to the list.

local state = require("custom.gitview.state")
local util = require("custom.gitview.util")
local git = require("custom.gitview.git")
local lists = require("custom.gitview.lists")
local diff = require("custom.gitview.diff")
local file_view = require("custom.gitview.file_view")
local panes = require("custom.gitview.panes")
local filters = require("custom.gitview.filters")
local windows = require("custom.gitview.windows")
local actions = require("custom.gitview.actions")

local M = {}

-- Moves to the next list (step = 1) or the previous one (step = -1).
local function move_to_list(step)
	local all = lists.get_lists()
	for i, list in ipairs(all) do
		if list == lists.get_current_list() then
			local next_index = (i - 1 + step) % #all + 1 -- wraps around
			vim.api.nvim_set_current_win(all[next_index].win)
			return
		end
	end
end

-- Finds the remote version of a local branch in the list, or the local one of a remote branch.
local function find_other_version(list, branch)
	local by_name
	for line = 1, vim.api.nvim_buf_line_count(list.buf) do
		local other = list.items[line]
		if other and not other.is_special and not branch.is_special then
			local local_branch, remote_branch = branch, other
			if list.tab == "local" then
				local_branch, remote_branch = other, branch
			end
			if local_branch.upstream == remote_branch.id then
				return other
			elseif local_branch.name == remote_branch.name:match("^[^/]+/(.*)") then
				by_name = by_name or other -- it doesn't follow it, but it's probably what you want
			end
		end
	end
	return by_name
end

-- Switches between local and remote branches. Goes to the other version of the selected
-- branch if there is one, otherwise to what you had selected there the last time.
local function switch_branches_tab()
	local list = state.branches
	local selected = lists.get_selected(list)
	if selected then
		-- For the branch you're on we remember nothing: if you've switched to another
		-- one by the time you come back, that's the one to select.
		list.selected_ids[list.tab] = not selected.is_current and selected.id or nil
	end

	local new_tab = list.tab == "local" and "remote" or "local"
	list.tab = new_tab
	lists.render_from_top(list)
	if list.tab ~= new_tab then
		util.notify("there are no remote branches")
	end

	local other = selected and list.tab == new_tab and find_other_version(list, selected)
	local new_id = other and other.id or list.selected_ids[list.tab]
	if not lists.select_item(list, new_id) and list.tab == "local" then
		local current = git.get_current_branch()
		lists.select_item(list, current and current.id)
	end
	lists.scroll_to_top(list)
	panes.show_selected(list)
end

-- Switches between the commits of one branch and the graph of all of them. Stays on the
-- same commit if it's in both.
local function switch_commits_tab()
	local list = state.commits
	if list.hides_tabs then
		return
	end
	local selected = lists.get_selected(list)
	list.tab = list.tab == "branch" and "graph" or "branch"
	lists.render_from_top(list)
	panes.select_commit(selected and selected.id)
	panes.show_selected(list)
end

-- Returns the keys of a list in navigation mode: its own, and those that all lists have.
-- The menu shows the same tables, so a new action only has to be added here. Each is
-- { keys = {...}, desc = "...", command = "git ...", run = function }. command is only
-- for the menu, and only there if the key runs a git command. So is is_for_stash: the
-- commits list has stashes or commits, and the menu shows the keys for what's in it now.
local function get_keys(list)
	local own = {
		files = {
			{ keys = { "s" }, desc = "Stage or unstage the file or directory", command = "git add / git reset", run = actions.toggle_staged },
			{ keys = { "a" }, desc = "Stage all files, or unstage all", command = "git add --all", run = actions.toggle_all_staged },
			{ keys = { "c" }, desc = "Commit what's staged, or finish a merge", command = "git commit", run = actions.commit },
			{ keys = { "A" }, desc = "Amend the last commit", command = "git commit --amend", run = actions.amend },
			{ keys = { "d" }, desc = "Discard the changes in the file or directory", command = "git restore / git clean", run = actions.discard },
			{ keys = { "S" }, desc = "Stash all changes", command = "git stash push", run = actions.stash },
			{ keys = { "M" }, desc = "Abort the merge or revert", command = "git merge --abort", run = actions.abort_merge },
			{ keys = { "H" }, desc = "Filter the commits on this file", run = filters.show_history },
			{ keys = { "o" }, desc = "Open the file in another tabpage", run = windows.open_file },
			{ keys = { "<Tab>" }, desc = "Go to its staged or unstaged changes", run = panes.jump_to_twin },
		},
		commits = {
			{ keys = { "s" }, desc = "Check out the commit", command = "git switch --detach", run = actions.checkout_commit },
			{ keys = { "u" }, desc = "Undo the last commit, keep its changes", command = "git reset --soft HEAD~1", run = actions.undo_commit },
			{ keys = { "F" }, desc = "Fixup: add what's staged to this commit", command = "git commit --fixup", run = actions.fix_commit },
			{ keys = { "e" }, desc = "Edit the message of the commit", run = actions.reword_commit },
			{ keys = { "r" }, desc = "Revert the commit", command = "git revert", run = actions.revert_commit },
			{ keys = { "n" }, desc = "New branch from this commit", command = "git switch --create", run = actions.create_branch_from_commit },
			{ keys = { "v" }, desc = "Mark it, to compare it with another one", run = actions.toggle_mark },
			{ keys = { "=" }, desc = "Compare the marked one with this one", command = "git diff", run = actions.compare },
			{ keys = { "<Tab>" }, desc = "Show one branch or the graph", run = switch_commits_tab },
			{ keys = { "s" }, desc = "Apply the stash", command = "git stash apply", run = actions.apply_stash, is_for_stash = true },
			{ keys = { "p" }, desc = "Pop: apply it, then drop it", command = "git stash pop", run = actions.pop_stash, is_for_stash = true },
			{ keys = { "d" }, desc = "Drop the stash", command = "git stash drop", run = actions.drop_stash, is_for_stash = true },
		},
		branches = {
			{ keys = { "s" }, desc = "Switch to the branch", command = "git switch", run = actions.switch_branch },
			{ keys = { "n" }, desc = "New branch from this one", command = "git switch --create", run = actions.create_branch_from_branch },
			{ keys = { "m" }, desc = "Merge it into the branch you're on", command = "git merge", run = actions.merge_branch },
			{ keys = { "v" }, desc = "Mark it, to compare it with another one", run = actions.toggle_mark },
			{ keys = { "=" }, desc = "Compare the marked one with this one", command = "git diff", run = actions.compare },
			{ keys = { "d" }, desc = "Delete the branch, or remove a comparison", command = "git branch --delete", run = actions.delete_branch },
			{ keys = { "P" }, desc = "Push the branch you're on", command = "git push", run = actions.push },
			{ keys = { "p" }, desc = "Pull the branch you're on", command = "git pull --ff-only", run = actions.pull },
			{ keys = { "F" }, desc = "Fetch", command = "git fetch", run = actions.fetch },
			{ keys = { "<Tab>" }, desc = "Show local or remote branches", run = switch_branches_tab },
		},
	}
	local common = {
		{
			keys = { "l", "<Right>" },
			desc = "Next list",
			run = function()
				move_to_list(1)
			end,
		},
		{
			keys = { "h", "<Left>" },
			desc = "Previous list",
			run = function()
				move_to_list(-1)
			end,
		},
		{
			keys = { "<CR>" },
			desc = "Go to its commits, files or diff, or collapse",
			run = function()
				panes.enter_selected(list)
			end,
		},
		{ keys = { "." }, desc = "Back to the current branch and changes", run = panes.go_to_current },
		{ keys = { "f" }, desc = "Filter the commits", run = filters.open_filters },
		{
			keys = { "<BS>" },
			desc = "Clear all filters",
			run = function()
				filters.set_filters({})
			end,
		},
		{ keys = { "w" }, desc = "Widen the lists, or make them narrow", run = windows.toggle_wide_lists },
		{ keys = { "R" }, desc = "Refresh", run = panes.refresh },
		{
			keys = { "i" },
			desc = "Text mode, <Esc> goes back",
			run = function()
				M.set_text_mode(true)
			end,
		},
		{
			keys = { "?" },
			desc = "This menu",
			run = function()
				M.open_help(list)
			end,
		},
		{ keys = { "q" }, desc = "Close", run = windows.close_ui },
	}
	return own[list.name], common
end

-- Opens a menu with keys, and goes back to win when it closes. Each section is
-- { title = "...", entries = {...} }, see get_keys() for the entries. The keys of the first
-- section also work in the menu.
local function open_menu(win_to_return_to, sections)
	local lines, entries, headings, commands = {}, {}, {}, {}
	for i, section in ipairs(sections) do
		if i > 1 then
			table.insert(lines, "")
		end
		table.insert(lines, section.title)
		table.insert(headings, #lines)
		for _, entry in ipairs(section.entries) do
			local keys = table.concat(entry.keys, " ")
			local text = ("  %-12s %-42s"):format(entry.mode == "x" and "V " .. keys or keys, entry.desc)
			if entry.command then
				table.insert(commands, { line = #lines, col = #text })
				text = text .. entry.command
			end
			table.insert(lines, text)
			entries[#lines] = entry
		end
	end

	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	for _, line in ipairs(headings) do
		vim.api.nvim_buf_set_extmark(buf, state.namespace, line - 1, 0, { line_hl_group = "Title" })
	end
	for _, command in ipairs(commands) do
		vim.api.nvim_buf_set_extmark(buf, state.namespace, command.line, command.col, {
			end_col = #lines[command.line + 1],
			hl_group = "Comment",
		})
	end
	local win = util.open_popup(buf, 84, #lines, "Keys", " press a key, or <CR> on a line   q close ")
	vim.wo[win][0].cursorline = true
	vim.wo[win][0].wrap = false
	vim.api.nvim_win_set_cursor(win, { 2, 0 })

	local function close()
		vim.api.nvim_win_close(win, true)
		vim.api.nvim_set_current_win(win_to_return_to)
	end
	-- Not for keys that need a selection, there isn't one in the menu.
	local function run_entry(entry)
		if entry.mode ~= "x" then
			close()
			entry.run()
		end
	end
	local function map(key, action)
		vim.keymap.set("n", key, action, { buffer = buf, nowait = true })
	end
	for _, entry in ipairs(sections[1].entries) do
		for _, key in ipairs(entry.mode ~= "x" and entry.keys or {}) do
			map(key, function()
				run_entry(entry)
			end)
		end
	end
	map("<CR>", function()
		local entry = entries[vim.api.nvim_win_get_cursor(win)[1]]
		if entry then
			run_entry(entry)
		end
	end)
	for _, key in ipairs({ "q", "?", "<Esc>" }) do
		map(key, close)
	end
end

-- Returns whether an entry is for what's in the list now: the commits list can have stashes.
local function is_for_shown(list, entry)
	local has_stashes = list == state.commits and state.branch == state.stashes
	return (entry.is_for_stash or false) == has_stashes
end

-- Opens the menu of a list.
function M.open_help(list)
	local own, common = get_keys(list)
	local has_stashes = list == state.commits and state.branch == state.stashes
	own = vim.tbl_filter(function(entry)
		return is_for_shown(list, entry)
	end, own)
	open_menu(list.win, {
		{ title = has_stashes and "Stashes" or list.name:gsub("^%l", string.upper), entries = own },
		{ title = "All lists", entries = common },
	})
end

-- Sets the keys of a list for the current mode.
function M.update_keys(list)
	local own, common = get_keys(list)
	local entries = vim.list_extend(own, common)
	-- A key can be there twice, for a commit and for a stash. Then it depends on what's in the
	-- list when you press it.
	local function run_key(key)
		local found
		for _, entry in ipairs(entries) do
			if vim.list_contains(entry.keys, key) and (not found or is_for_shown(list, entry)) then
				found = entry
			end
		end
		found.run()
	end
	for _, entry in ipairs(entries) do
		for _, key in ipairs(entry.keys) do
			if state.is_text_mode then
				pcall(vim.keymap.del, "n", key, { buffer = list.buf })
			else
				-- nowait: don't wait for longer mappings that start with the same key.
				vim.keymap.set("n", key, function()
					run_key(key)
				end, { buffer = list.buf, desc = entry.desc, nowait = true })
			end
		end
	end

	if state.is_text_mode then
		for _, key in ipairs({ "i", "<Esc>" }) do
			vim.keymap.set("n", key, function()
				M.set_text_mode(false)
			end, { buffer = list.buf, desc = "Back to navigation mode", nowait = true })
		end
	else
		pcall(vim.keymap.del, "n", "<Esc>", { buffer = list.buf })
	end
end

-- Returns the diff pane you're in, or nil. Also nil if something else was opened in
-- it, layout.restore_layout() is about to move that elsewhere.
local function get_current_pane()
	local win = vim.api.nvim_get_current_win()
	for _, pane in ipairs(diff.get_panes()) do
		if pane.win == win and pane.buf == vim.api.nvim_win_get_buf(win) then
			return pane
		end
	end
end

-- Returns the keys of a diff pane, like get_keys(), but these can also have:
--   mode        "x" if it's for a selection, otherwise it's for normal mode
--   is_builtin  true if the key already works without this, then it's only for the menu.
--               Remove it if you change the key.
local function get_pane_keys(pane)
	local function go_back()
		vim.api.nvim_set_current_win(state.active_list.win)
	end
	local function set_mode(is_text_mode)
		return function()
			M.set_text_mode(is_text_mode)
		end
	end
	if state.is_text_mode then
		return { { keys = { "<Esc>" }, desc = "Back to navigation mode", run = set_mode(false) } }
	end

	local function press(key)
		return function()
			vim.cmd.normal(key)
		end
	end
	local function toggle_selected()
		local first, last = vim.fn.line("v"), vim.fn.line(".")
		vim.cmd("normal! \27") -- <Esc>, ends the selection
		file_view.toggle_change(math.min(first, last), math.max(first, last))
	end
	local keys = {}
	if not state.merged.side then
		local function toggle_change()
			file_view.toggle_change()
		end
		table.insert(keys, { keys = { "s" }, desc = "Stage or unstage this change", run = toggle_change })
		table.insert(keys, { keys = { "s" }, mode = "x", desc = "Stage or unstage the selected lines", run = toggle_selected })
		table.insert(keys, { keys = { "<Tab>" }, desc = "Go to its staged or unstaged changes", run = panes.jump_to_twin })
	elseif pane ~= state.merged then
		-- See conflicts.open_conflict().
		table.insert(keys, { keys = { "dp" }, desc = "Take this side of the conflict", run = press("dp"), is_builtin = true })
	end
	vim.list_extend(keys, {
		{ keys = { "n" }, desc = "Next change", run = press("]c") },
		{ keys = { "p" }, desc = "Previous change", run = press("[c") },
		{ keys = { "o" }, desc = "Open the file in another tabpage", run = windows.open_file },
		{ keys = { "<Esc>" }, desc = "Back to the list", run = go_back },
		{ keys = { "i" }, desc = "Text mode, <Esc> goes back", run = set_mode(true) },
		{
			keys = { "?" },
			desc = "This menu",
			run = function()
				local title = state.merged.side and "Conflict" or "Diff"
				open_menu(pane.win, { { title = title, entries = get_pane_keys(pane) } })
			end,
		},
		{ keys = { "q" }, desc = "Close", run = windows.close_ui },
	})
	return keys
end

-- Gives the diff pane you're in its extra keys, and removes them from the one you
-- left. We can't just leave them there: one of the panes shows your real file, and
-- in your other tabpages that should have its normal keys.
local function update_pane_keys()
	local old = state.pane_keys
	if old and vim.api.nvim_buf_is_valid(old.buf) then
		for _, mapped in ipairs(old.keys) do
			pcall(vim.keymap.del, mapped.mode, mapped.key, { buffer = old.buf })
			if mapped.replaced.buffer == 1 then -- the buffer had its own mapping for this key
				vim.api.nvim_buf_call(old.buf, function()
					vim.fn.mapset(mapped.mode, false, mapped.replaced)
				end)
			end
		end
	end
	state.pane_keys = nil

	local pane = get_current_pane()
	if not pane then
		return
	end
	state.pane_keys = { buf = pane.buf, keys = {} }
	for _, entry in ipairs(get_pane_keys(pane)) do
		local mode = entry.mode or "n"
		for _, key in ipairs(entry.is_builtin and {} or entry.keys) do
			local replaced = vim.fn.maparg(key, mode, false, true)
			table.insert(state.pane_keys.keys, { mode = mode, key = key, replaced = replaced })
			vim.keymap.set(mode, key, entry.run, { buffer = pane.buf, desc = entry.desc, nowait = true })
		end
	end
end

-- Runs when you enter a window, or when the diff shows something else.
function M.update_panes()
	update_pane_keys()
	local current_win = vim.api.nvim_get_current_win()
	for _, pane in ipairs(diff.get_panes()) do
		if pane.side and util.is_open(pane.win) and vim.api.nvim_win_get_buf(pane.win) == pane.buf then
			lists.set_winbar(pane.win, diff.get_side_title(pane.side), pane.win == current_win and lists.get_mode_label() or nil)
		end
	end
end

function M.set_text_mode(is_text_mode)
	state.is_text_mode = is_text_mode
	for _, list in ipairs(lists.get_lists()) do
		M.update_keys(list)
		if not is_text_mode then
			-- Back to the start of the line, and onto an item.
			local line = vim.api.nvim_win_get_cursor(list.win)[1]
			vim.api.nvim_win_set_cursor(list.win, { line, 0 })
			lists.select_closest(list, false)
		end
		lists.highlight_selected(list)
	end
	M.update_panes()
end

return M
