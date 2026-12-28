-- The view for a file with conflicts.
--
--   theirs │ ours
--   ───────┴─────
--      merged
--
-- "merged" is the working file, with git's conflict markers in it. The two at the
-- top are the same file with every conflict resolved to that side, so only the
-- conflicts differ. state.conflict_view remembers all this while it's shown:
--   id, buf     the file and its buffer
--   sides       for show_sides()
--   conflicts   where each conflict is, see build_conflict_view()

local state = require("custom.gitview.state")
local util = require("custom.gitview.util")
local git = require("custom.gitview.git")
local diff = require("custom.gitview.diff")

local M = {}

-- Returns why a conflicted file can't be marked as resolved, or nil if it can.
function M.get_conflict_problem(file)
	if file.is_unmergeable then
		return "one side deleted or renamed this file, please resolve it in lazygit"
	end
	for _, line in ipairs(vim.fn.readfile(vim.fs.joinpath(state.root, file.path))) do
		-- Any marker counts, also a leftover one that isn't a whole conflict anymore.
		if line:match("^<<<<<<< ") or line:match("^>>>>>>> ") then
			return "this file still has conflict markers"
		end
		if line:find("\n") then -- how readfile() returns a NUL byte
			return "git can't merge binary files, please resolve it in lazygit"
		end
	end
end

-- Returns a list of { first = 3, last = 9, ours = {lines}, theirs = {lines} }.
-- first and last are the lines with the outer markers.
local function find_conflicts(lines)
	local conflicts = {}
	local conflict, section = nil, nil
	for i, line in ipairs(lines) do
		if line:match("^<<<<<<< ") then
			conflict = { first = i, ours = {}, base = {}, theirs = {} }
			section = "ours"
		elseif conflict and line:match("^||||||| ") then
			section = "base" -- only there with some values of merge.conflictStyle
		elseif conflict and section ~= "theirs" and line:match("^=======\r?$") then
			section = "theirs"
		elseif conflict and section == "theirs" and line:match("^>>>>>>> ") then
			conflict.last = i
			table.insert(conflicts, conflict)
			conflict = nil
		elseif conflict then
			table.insert(conflict[section], line)
		end
	end
	return conflicts
end

local function build_conflict_view(file, buf)
	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	local conflicts = find_conflicts(lines)
	vim.api.nvim_buf_clear_namespace(buf, state.namespace, 0, -1)

	-- Resolves every conflict to one side. Also remembers which lines each
	-- conflict has there, as conflict.theirs_first for example.
	local function get_side(name)
		local result = {}
		local next_line = 1
		for _, conflict in ipairs(conflicts) do
			vim.list_extend(result, lines, next_line, conflict.first - 1)
			conflict[name .. "_first"] = #result + 1
			vim.list_extend(result, conflict[name])
			next_line = conflict.last + 1
		end
		vim.list_extend(result, lines, next_line)
		return { path = file.path, label = name, text = util.join_lines(result, "unix", true) }
	end

	for _, conflict in ipairs(conflicts) do
		-- Follows the conflict while you edit. The gravity makes the mark keep
		-- covering whatever we replace the conflict with.
		conflict.mark = vim.api.nvim_buf_set_extmark(buf, state.namespace, conflict.first - 1, 0, {
			end_row = conflict.last,
			end_col = 0,
			right_gravity = false,
			end_right_gravity = true,
		})
	end

	return {
		id = file.id,
		buf = buf,
		conflicts = conflicts,
		sides = {
			left = get_side("theirs"),
			right = get_side("ours"),
			merged = { path = file.path, label = "merged", working_file = vim.fs.joinpath(state.root, file.path) },
		},
	}
end

-- dp in "theirs" or "ours": puts that side of the conflict under the cursor in
-- "merged". We don't use Neovim's own dp, it can leave some markers behind.
local function take_side(name)
	local view = state.conflict_view
	local line = vim.api.nvim_win_get_cursor(0)[1]

	-- A side can be empty, then the cursor can only be next to it. So if there's
	-- no conflict on this very line, also look one line further.
	local found = nil
	for distance = 0, 1 do
		for _, conflict in ipairs(view.conflicts) do
			local first = conflict[name .. "_first"]
			local last = first + #conflict[name] - 1
			if not found and line >= first - distance and line <= last + distance then
				found = conflict
			end
		end
	end
	if not found then
		util.warn("no conflict under the cursor")
		return
	end

	local mark = vim.api.nvim_buf_get_extmark_by_id(view.buf, state.namespace, found.mark, { details = true })
	vim.api.nvim_buf_set_lines(view.buf, mark[1], mark[3].end_row, false, found[name])
	vim.api.nvim_buf_call(view.buf, function()
		vim.cmd("let &undolevels = &undolevels") -- makes each dp a separate undo step
	end)
end

function M.open_conflict(file)
	if file.is_unmergeable then
		diff.show_message(file, "One side deleted or renamed this file, please resolve it in lazygit")
		return
	end

	local view = state.conflict_view
	local is_new = not view or not vim.api.nvim_buf_is_loaded(view.buf)
	if is_new then
		view = build_conflict_view(file, diff.load_working_file(vim.fs.joinpath(state.root, file.path)))
	end
	if #view.conflicts == 0 then
		-- All resolved, but not staged yet: show what the merge changed for you.
		local left = { path = file.path, label = "HEAD", text = git.get_text("HEAD:" .. file.path) or "" }
		diff.show_sides({ left = left, right = view.sides.merged }, true)
		return
	end

	state.conflict_view = view
	diff.show_sides(view.sides, true)
	for name, pane in pairs({ theirs = state.left, ours = state.right }) do
		vim.keymap.set("n", "dp", function()
			take_side(name)
		end, { buffer = pane.buf, desc = "Resolve conflict to " .. name })
	end

	if is_new then
		-- Start at the first conflict.
		local conflict = view.conflicts[1]
		local first_lines = { left = conflict.theirs_first, right = conflict.ours_first, merged = conflict.first }
		for name, line in pairs(first_lines) do
			local line_count = vim.api.nvim_buf_line_count(state[name].buf)
			vim.api.nvim_win_set_cursor(state[name].win, { math.min(line, line_count), 0 })
		end
	end
end

return M
