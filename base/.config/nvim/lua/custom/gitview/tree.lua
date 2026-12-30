-- Turns a list of files into a tree, for the list of files. Only works out the rows, so it
-- doesn't know about git or windows.
--
--   ▼ lua/custom/       a directory. Directories with nothing else in them are on one line.
--     ▶ gitview/ (3)    a collapsed one, with how many files are in there
--   M   init.lua
--   M README.md

local config = require("custom.gitview.config")

local M = {}

-- The colours of the status letters. Any other letter, like for conflicts, is red.
local status_highlights = {
	A = "GitviewAdded",
	["?"] = "GitviewAdded",
	M = "GitviewChanged",
	T = "GitviewChanged", -- now it's a link instead of a file, for example
	R = "GitviewRenamed",
	C = "GitviewRenamed",
}

local function new_node()
	return { directories = {}, files = {} } -- directories is name -> node
end

-- Puts the files in nested nodes, one for each directory.
local function build_nodes(files)
	local root = new_node()
	for _, file in ipairs(files) do
		local node = root
		-- The path of another repository ends with "/", that's not a directory for us.
		local parent = file.path:match("^(.*/)[^/]+/?$") or ""
		for name in parent:gmatch("[^/]+") do
			node.directories[name] = node.directories[name] or new_node()
			node = node.directories[name]
		end
		table.insert(node.files, file)
	end
	return root
end

-- A newline is legal in a path, but not in a buffer line.
local function to_line(text)
	return (text:gsub("\n", "\\n"))
end

-- Returns the rows for lists.set_list(). scope is the title of the section: you can collapse
-- the same directory in one section and not in another. collapsed has the ids of all
-- collapsed directories as keys. A directory is an item like a file, with:
--   id
--   path          without a "/" at the end
--   files         all files in it, also in its subdirectories, from top to bottom
--   ids           of all the directories on this line, the last one is its own
--   is_collapsed
-- Files and directories both get a depth, that's how far they're indented.
function M.build_rows(files, scope, collapsed)
	local rows = {}

	-- Adds what's in a node. Returns its files. If it's hidden we only want to know those.
	local function add_node(node, path, depth, is_hidden)
		local files_inside = {}
		local names = vim.tbl_keys(node.directories)
		table.sort(names)
		for _, name in ipairs(names) do
			local child, child_path = node.directories[name], path .. name
			local ids = { scope .. ":" .. child_path }
			-- Go on for as long as there's only one directory in it.
			local next_name = next(child.directories)
			while #child.files == 0 and next(child.directories, next_name) == nil do
				child, child_path = child.directories[next_name], child_path .. "/" .. next_name
				table.insert(ids, scope .. ":" .. child_path)
				next_name = next(child.directories)
			end

			-- Any of them: it may have been on a line of its own when you collapsed it.
			local is_collapsed = vim.iter(ids):any(function(id)
				return collapsed[id] ~= nil
			end)
			local item = {
				id = ids[#ids],
				ids = ids,
				path = child_path,
				depth = depth,
				is_collapsed = is_collapsed,
				is_uncounted = true, -- the title counts files
			}
			local row = { item = item }
			if not is_hidden then
				table.insert(rows, row)
			end
			item.files = add_node(child, child_path .. "/", depth + 1, is_hidden or is_collapsed)
			item.hidden_count = is_collapsed and #item.files or 0
			vim.list_extend(files_inside, item.files)

			local symbol = is_collapsed and config.collapsed_symbol or config.open_symbol
			local label = to_line(child_path:sub(#path + 1)) .. "/"
			row.text = ("  %s%s %s"):format(("  "):rep(depth), symbol, label)
			if is_collapsed then
				row.text = ("%s (%d)"):format(row.text, #item.files)
			end
		end

		table.sort(node.files, function(a, b)
			return a.path < b.path
		end)
		for _, file in ipairs(node.files) do
			file.depth = depth
			table.insert(files_inside, file)
			if not is_hidden then
				local indent = ("  "):rep(depth) .. "  "
				local group = status_highlights[file.status] or "GitviewDeleted"
				table.insert(rows, {
					text = indent .. file.status .. " " .. to_line(file.path:sub(#path + 1)),
					highlights = ("%d,%d,%s;"):format(#indent, #indent + #file.status, group),
					item = file,
					right_text = file.right_text,
				})
			end
		end
		return files_inside
	end

	add_node(build_nodes(files), "", 0, false)
	return rows
end

return M
