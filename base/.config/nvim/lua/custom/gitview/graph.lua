-- Works out the graph of commits: which lanes there are, and which symbols to draw. This
-- only turns commits into rows for lists.build_lines(), it doesn't know about windows.

local config = require("custom.gitview.config")
local util = require("custom.gitview.util")
local run = require("custom.gitview.run")

local M = {}

-- Links each commit of the graph to the ones after it, for find_branches(). Adds:
--   children  the commits that have it as their first parent
--   merge     the first merge that has it as another parent, or nil
function M.link_children(commits)
	local by_hash = {}
	for _, commit in ipairs(commits) do
		commit.children = {}
		by_hash[commit.hash] = commit
	end
	for _, commit in ipairs(commits) do
		for i, hash in ipairs(commit.parents) do
			local parent = by_hash[hash]
			if parent and i == 1 then
				table.insert(parent.children, commit)
			elseif parent then
				parent.merge = parent.merge or commit
			end
		end
		run.pause()
	end
end

-- "main" for both "main" and "origin/main".
local function get_short_name(ref)
	return ref.kind == "remote" and ref.name:match("^[^/]+/(.*)") or ref.name
end

-- Finds out which branch a commit in the graph is on. git doesn't remember that, so we
-- follow the line up from the commit, to the branches at the end of it. Returns
--   1. the names of the branches, for example { "main", "origin/main" }
--   2. the closest merge that brought the commit into another branch, or nil
function M.find_branches(commit)
	local refs, merge = {}, nil
	-- All commits on the lines up, closest first. There can be several lines, because
	-- other branches may have started here or further up.
	local queue, is_queued = { commit }, { [commit] = true }
	local i = 1
	while queue[i] do
		for _, ref in ipairs(queue[i].refs) do
			if ref.kind ~= "tag" and ref.id ~= "HEAD" then
				table.insert(refs, ref)
			end
		end
		merge = merge or queue[i].merge
		for _, child in ipairs(queue[i].children) do
			if not is_queued[child] then
				is_queued[child] = true
				table.insert(queue, child)
			end
		end
		i = i + 1
	end

	-- The main branch if it's one of them, otherwise the closest one.
	local short_name = refs[1] and get_short_name(refs[1])
	for _, ref in ipairs(refs) do
		if vim.list_contains(config.main_branches, get_short_name(ref)) then
			short_name, merge = get_short_name(ref), nil
			break
		end
	end
	local names = {}
	for _, ref in ipairs(refs) do
		if get_short_name(ref) == short_name then
			-- The local one first.
			local name = ref.kind == "merged" and ref.name .. " (merged)" or ref.name
			table.insert(names, (ref.kind == "remote" or ref.kind == "merged") and #names + 1 or 1, name)
		end
	end
	return names, merge
end

local ref_groups = {
	current = "GitviewCurrentRef",
	["local"] = "GitviewLocalRef",
	remote = "GitviewRemoteRef",
	tag = "GitviewTagRef",
	merged = "GitviewMergedRef",
}

-- The sides of a cell that a line leaves from, added together.
local UP, DOWN, LEFT, RIGHT = 1, 2, 4, 8
local line_symbols = {
	[0] = " ",
	[UP + DOWN] = "│",
	[LEFT + RIGHT] = "─",
	[DOWN + RIGHT] = "╭",
	[DOWN + LEFT] = "╮",
	[UP + RIGHT] = "╰",
	[UP + LEFT] = "╯",
	[UP + DOWN + RIGHT] = "├",
	[UP + DOWN + LEFT] = "┤",
	[DOWN + LEFT + RIGHT] = "┬",
	[UP + LEFT + RIGHT] = "┴",
	[UP + DOWN + LEFT + RIGHT] = "┼",
}

-- Returns the hashes of the commits on the line of the main branch, as a set. If there
-- are several, like main and origin/main, it's the line of the one that comes first.
local function get_main_line(commits)
	local main_line, next_hash = {}, nil
	for _, commit in ipairs(commits) do
		local is_main = false
		for _, ref in ipairs(commit.refs) do
			is_main = is_main or ref.kind ~= "merged" and vim.list_contains(config.main_branches, get_short_name(ref))
		end
		if commit.hash == next_hash or (not next_hash and is_main) then
			main_line[commit.hash] = true
			next_hash = commit.parents[1] or "none" -- "none": this was the very first commit
		end
	end
	return main_line
end

-- Works out the graph. Returns a list of cells for each commit. A cell has:
--   sides      see above
--   colour     1 for the main branch, 2 to 5 for the others
--   is_commit  true where the commit itself is
--
-- The graph has lanes: vertical lines, each on its way down to a commit. A lane is
-- { hash = the commit it leads to, colour = 2 }, or false if it's free. Right after a
-- merge started it, it also has is_new = true. Going down the commits, each one
--   1. ends the lanes that lead to it: those come from its children. It's drawn in the
--      first of them, or in a free lane if it has no children.
--   2. continues its own lane to its first parent.
--   3. starts a lane for each other parent, or joins one that already leads there.
-- The first lane is only for the main branch, so that's always a straight line.
local function build_graph(commits)
	local main_line = get_main_line(commits)
	local first_lane = next(main_line) and 2 or 1 -- for other branches
	local lanes = first_lane == 2 and { false } or {}

	local last_colour = 1
	local function get_new_colour()
		last_colour = last_colour < 5 and last_colour + 1 or 2
		return last_colour
	end

	local function find_lane(hash)
		for i, lane in ipairs(lanes) do
			if lane and lane.hash == hash then
				return i
			end
		end
	end

	-- Doesn't use a lane that ended at this very commit: it would look as if that
	-- branch just went on.
	local function find_free_lane(ended)
		for i = first_lane, #lanes do
			if not lanes[i] and not ended[i] then
				return i
			end
		end
		return #lanes + 1
	end

	local rows = {}
	for _, commit in ipairs(commits) do
		run.pause()
		local lanes_above = vim.list_slice(lanes)
		local is_main = main_line[commit.hash]
		local connected = {} -- the lanes with a horizontal line to this commit

		-- 1.
		local commit_lane = is_main and 1 or find_lane(commit.hash) or find_free_lane({})
		local ended = {}
		for i, lane in ipairs(lanes) do
			if i ~= commit_lane and lane and lane.hash == commit.hash then
				lanes[i] = false
				ended[i] = true
				table.insert(connected, i)
			end
		end

		-- 2. A branch label starts a new colour, also halfway down a line: from there
		-- on it's a different branch.
		local above = lanes_above[commit_lane]
		local has_branch = false
		for _, ref in ipairs(commit.refs) do
			has_branch = has_branch or ref.kind ~= "tag" and ref.id ~= "HEAD"
		end
		local keeps_colour = above and (above.is_new or not has_branch)
		local colour = is_main and 1 or keeps_colour and above.colour or get_new_colour()
		lanes[commit_lane] = commit.parents[1] and { hash = commit.parents[1], colour = colour } or false

		-- 3.
		for i = 2, #commit.parents do
			local lane = find_lane(commit.parents[i])
			if not lane then
				lane = find_free_lane(ended)
				lanes[lane] = { hash = commit.parents[i], colour = get_new_colour(), is_new = true }
			end
			table.insert(connected, lane)
		end

		-- Lane i is in column 2 * i - 1, the columns in between are only for
		-- horizontal lines.
		local cells = {}
		for column = 1, 2 * math.max(#lanes_above, #lanes) - 1 do
			cells[column] = { sides = 0 }
		end
		for i = 1, math.max(#lanes_above, #lanes) do
			local lane = lanes[i] or lanes_above[i]
			local cell = cells[2 * i - 1]
			cell.sides = (lanes_above[i] and UP or 0) + (lanes[i] and DOWN or 0)
			cell.colour = lane and lane.colour
		end
		local commit_column = 2 * commit_lane - 1
		cells[commit_column].is_commit = true
		cells[commit_column].colour = colour
		for _, lane in ipairs(connected) do
			local column = 2 * lane - 1
			local first, last = math.min(column, commit_column), math.max(column, commit_column)
			for i = first, last do
				local cell = cells[i]
				cell.colour = cell.colour or cells[column].colour
				cell.sides = bit.bor(cell.sides, i > first and LEFT or 0, i < last and RIGHT or 0)
			end
		end
		table.insert(rows, cells)

		while #lanes >= first_lane and not lanes[#lanes] do
			table.remove(lanes)
		end
	end
	return rows
end

-- Returns the rows of the "graph" tab: "│ ● a1b2c3d Joe [main] [origin/main] Fix bug".
-- matching is nil or a set of hashes: other commits are greyed out then, and can't be
-- selected.
function M.get_graph_rows(commits, matching)
	local graph = build_graph(commits)
	-- Align the commits, unless the graph is very wide.
	local graph_width = 0
	for _, cells in ipairs(graph) do
		graph_width = math.max(graph_width, math.min(#cells, 12))
	end

	local rows = {}
	local authors = util.align_authors(commits)
	for i, commit in ipairs(commits) do
		run.pause()
		local is_dimmed = matching and not matching[commit.hash]
		local row = { text = "", item = not is_dimmed and commit or nil }
		local highlights = {}
		local function add_highlight(text, group)
			table.insert(highlights, ("%d,%d,%s;"):format(#row.text, #row.text + #text, group))
		end
		local function add(text, group)
			group = is_dimmed and "GitviewDimmed" or group
			if group then
				add_highlight(text, group)
			end
			row.text = row.text .. text
		end

		for _, cell in ipairs(graph[i]) do
			local symbol = line_symbols[cell.sides]
			if cell.is_commit then
				symbol = #commit.parents > 1 and config.merge_symbol or config.commit_symbol
			end
			local group = "GitviewGraph" .. (cell.colour or 1)
			if is_dimmed and not cell.is_commit then
				-- Lines keep their colour, they may lead to a commit that does match.
				add_highlight(symbol, group)
				row.text = row.text .. symbol
			else
				add(symbol, group)
			end
		end
		add((" "):rep(graph_width - #graph[i]) .. " " .. commit.id .. " ")
		add(authors[commit.author], "GitviewAuthor")
		for _, ref in ipairs(commit.refs) do
			local format = ({ current = "[*%s]", merged = "(%s)" })[ref.kind] or "[%s]"
			add(format:format(ref.name), ref_groups[ref.kind])
			add(" ")
		end
		add(commit.subject)
		row.highlights = table.concat(highlights)
		table.insert(rows, row)
	end
	return rows
end

return M
