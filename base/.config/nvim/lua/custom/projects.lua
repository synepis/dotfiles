-- projects.lua — tiny project switcher
--
-- :ProjectAdd [dir]      store dir (default: current working directory)
-- :ProjectRemove [dir]   remove a stored project (no arg: pick from list)
-- :Project [dir]         cd into a stored project (no arg: pick from list)
--
-- Projects are kept in stdpath("data")/projects.json, most recently used first.

local M = {}

local config = {
	store_path = vim.fs.joinpath(vim.fn.stdpath("data"), "projects.json"),
	-- called with the project path after switching, e.g. to open a file explorer
	on_switch = nil,
}

local function normalize(path)
	return vim.fs.normalize(vim.fs.abspath(vim.fs.normalize(path)))
end

local function pretty(path)
	return vim.fn.fnamemodify(path, ":~")
end

local function notify(msg, level)
	vim.notify("projects: " .. msg, level or vim.log.levels.INFO)
end

local function load()
	local fd = io.open(config.store_path, "r")
	if not fd then
		return {}
	end
	local content = fd:read("*a")
	fd:close()
	local ok, data = pcall(vim.json.decode, content)
	if not ok or type(data) ~= "table" then
		notify("could not parse " .. config.store_path, vim.log.levels.WARN)
		return {}
	end
	return data
end

local function save(projects)
	vim.fn.mkdir(vim.fs.dirname(config.store_path), "p")
	local fd, err = io.open(config.store_path, "w")
	if not fd then
		notify("could not write store: " .. err, vim.log.levels.ERROR)
		return
	end
	fd:write(vim.json.encode(projects))
	fd:close()
end

local function find_index(projects, path)
	for i, project in ipairs(projects) do
		if project.path == path then
			return i
		end
	end
	return nil
end

local function sorted(projects)
	table.sort(projects, function(a, b)
		return (a.last_used or 0) > (b.last_used or 0)
	end)
	return projects
end

local function pick(prompt, on_choice)
	local projects = sorted(load())
	if #projects == 0 then
		notify("no stored projects, add one with :ProjectAdd")
		return
	end
	vim.ui.select(projects, {
		prompt = prompt,
		format_item = function(project)
			return pretty(project.path)
		end,
	}, function(project)
		if project then
			on_choice(project.path)
		end
	end)
end

function M.add(path)
	path = normalize(path or vim.fn.getcwd())
	if vim.fn.isdirectory(path) == 0 then
		notify("not a directory: " .. path, vim.log.levels.ERROR)
		return
	end
	local projects = load()
	if find_index(projects, path) then
		notify("already stored: " .. pretty(path))
		return
	end
	table.insert(projects, { path = path, last_used = os.time() })
	save(projects)
	notify("added " .. pretty(path))
end

function M.remove(path)
	if not path then
		pick("Remove project", M.remove)
		return
	end
	path = normalize(path)
	local projects = load()
	local index = find_index(projects, path)
	if not index then
		notify("not stored: " .. pretty(path), vim.log.levels.WARN)
		return
	end
	table.remove(projects, index)
	save(projects)
	notify("removed " .. pretty(path))
end

function M.switch(path)
	if not path then
		pick("Switch project", M.switch)
		return
	end
	path = normalize(path)
	if vim.fn.isdirectory(path) == 0 then
		notify("directory no longer exists: " .. pretty(path) .. " (:ProjectRemove it)", vim.log.levels.ERROR)
		return
	end

	vim.cmd("cd " .. vim.fn.fnameescape(path))

	local projects = load()
	local index = find_index(projects, path)
	if index then
		projects[index].last_used = os.time()
	else
		table.insert(projects, { path = path, last_used = os.time() })
	end
	save(projects)

	if config.on_switch then
		config.on_switch(path)
	end
end

local function complete_stored(arg_lead)
	local matches = {}
	for _, project in ipairs(sorted(load())) do
		local shown = pretty(project.path)
		if arg_lead == "" or shown:find(arg_lead, 1, true) then
			table.insert(matches, shown)
		end
	end
	return matches
end

local function arg_or_nil(opts)
	return opts.args ~= "" and opts.args or nil
end

function M.setup(opts)
	config = vim.tbl_extend("force", config, opts or {})

	vim.api.nvim_create_user_command("ProjectAdd", function(cmd_opts)
		M.add(arg_or_nil(cmd_opts))
	end, { nargs = "?", complete = "dir", desc = "Store a project directory" })

	vim.api.nvim_create_user_command("ProjectRemove", function(cmd_opts)
		M.remove(arg_or_nil(cmd_opts))
	end, { nargs = "?", complete = complete_stored, desc = "Remove a stored project" })

	vim.api.nvim_create_user_command("Project", function(cmd_opts)
		M.switch(arg_or_nil(cmd_opts))
	end, { nargs = "?", complete = complete_stored, desc = "Switch to a stored project" })
end

return M
