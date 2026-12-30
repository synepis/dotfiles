-- Shows only some of the commits: those of a file, an author or a period.

local state = require("custom.gitview.state")
local git = require("custom.gitview.git")
local lists = require("custom.gitview.lists")
local panes = require("custom.gitview.panes")

local M = {}

-- Changes the filters and updates everything. filters is like state.filters.
function M.set_filters(filters)
	if vim.deep_equal(filters, state.filters) then
		return
	end
	state.filters = filters
	if next(filters) and state.branch and state.branch.is_special then
		-- Filters are for commits, so go to the branch you're on.
		state.branch = git.get_current_branch()
		lists.select_item(state.branches, state.branch and state.branch.id)
	end

	-- Stay on the same commit if we can.
	local old_id = state.commit.id
	lists.render_from_top(state.commits)
	panes.select_commit(old_id)
	panes.show_commit()
	panes.select_filtered_file()
	panes.show_selected_file()
end

-- Returns a copy of the filters with one of them changed. An empty value removes it.
function M.with_filter(key, value)
	local filters = vim.deepcopy(state.filters)
	filters[key] = value ~= "" and value or nil
	return filters
end

-- Shows the commits that changed the selected file, or anything in the selected directory.
function M.show_history()
	local file = lists.get_selected(state.files)
	if file then
		M.set_filters(M.with_filter("file", file.path))
		vim.api.nvim_set_current_win(state.commits.win)
	end
end

-- Asks for the value of a filter. on_done is called after it's changed.
local function edit_filter(field, on_done)
	local default = state.filters[field.key]
	if field.key == "file" and not default then
		local selected = lists.get_selected(state.files)
		default = selected and selected.path
	end
	vim.ui.input({ prompt = field.label .. ": ", default = default }, function(value)
		if not value then
			return -- cancelled
		end
		value = vim.trim(value)
		if field.key == "file" and vim.startswith(value, state.root .. "/") then
			value = value:sub(#state.root + 2) -- git wants it relative to the repository
		end
		M.set_filters(M.with_filter(field.key, value))
		on_done()
	end)
end

-- Opens a popup with all filters.
function M.open_filters()
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	local win = vim.api.nvim_open_win(buf, true, {
		relative = "win",
		win = state.commits.win,
		row = 1,
		col = 2,
		width = 48,
		height = #git.filter_fields,
		style = "minimal",
		border = "rounded",
		title = " Filters ",
		footer = " <CR> edit  x clear  X clear all  q close ",
	})
	vim.wo[win][0].cursorline = true

	local function render()
		if not vim.api.nvim_buf_is_valid(buf) then
			return
		end
		local lines = {}
		for _, field in ipairs(git.filter_fields) do
			table.insert(lines, (" %-8s %s"):format(field.label, state.filters[field.key] or "-"))
		end
		vim.bo[buf].modifiable = true
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		vim.bo[buf].modifiable = false
	end
	local function get_field()
		return git.filter_fields[vim.api.nvim_win_get_cursor(win)[1]]
	end
	local function close()
		vim.api.nvim_win_close(win, true)
		vim.api.nvim_set_current_win(state.commits.win)
	end
	local function map(key, action)
		vim.keymap.set("n", key, action, { buffer = buf, nowait = true })
	end

	map("<CR>", function()
		edit_filter(get_field(), render)
	end)
	map("x", function()
		M.set_filters(M.with_filter(get_field().key, nil))
		render()
	end)
	map("X", function()
		M.set_filters({})
		render()
	end)
	map("q", close)
	map("<Esc>", close)
	map("f", close)
	render()
end

return M
