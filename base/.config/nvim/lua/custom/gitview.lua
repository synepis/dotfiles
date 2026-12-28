local M = {}

-- How long the cursor has to rest on a file or commit before its diff is shown.
local preview_delay_ms = 50
-- How long after that its diff gets syntax highlighting. That's the slowest part of
-- showing a diff, so it's not worth it for diffs you scroll past.
local highlight_delay_ms = 200

-- How many commits to load at first. "Load more" doubles it each time.
local first_commit_limit = 1000
-- If that's more than this, you see this many right away. The rest is loaded in the
-- background and takes their place, in pieces of at most this long.
local first_batch = 500
local max_pause_ms = 8
-- Selecting an old branch in the graph loads commits until it's there, but not more
-- than this.
local max_automatic_limit = 10000

-- If <Space> is your leader, Neovim waits for 'timeoutlen' after it, to see if you're typing
-- a longer mapping. With true it doesn't, so <Space> works right away in the lists. But
-- then your <leader> mappings don't work there, only in the rest of Neovim.
local is_space_instant = true

-- Commits that are on one of these are never shown as part of another branch, and the
-- graph keeps its first lane for them.
local main_branches = { "main", "master" }

-- With a Nerd Font you could use "\u{f417}" and "\u{f419}", for example.
local commit_symbol = "●"
local merge_symbol = "○"

-- Stands for your uncommitted changes in the list of commits.
local uncommitted = { id = "uncommitted", is_uncounted = true }

-- Stands for your stashes in the list of branches, as if they were the commits of
-- a branch. That's almost true: a stash is a commit, it just isn't on a branch.
local stashes = { id = "stashes", is_uncounted = true }

-- The last line of the commits, if there are more.
local load_more = { id = "load_more", is_uncounted = true }

-- What's selected if the list of commits is empty.
local no_commit = { id = "none" }

-- What we ask "git log" for, see parse_commits(). %x00 can't be part of a name.
local commit_format = "--format=%h%x00%H%x00%P%x00%cn%x00%an%x00%cd%x00"
local commit_date_format = "--date=format-local:%Y-%m-%d %H:%M"

local namespace = vim.api.nvim_create_namespace("gitview")
local selection_namespace = vim.api.nvim_create_namespace("gitview_selection")

-- Everything we need to remember while the UI is open.
local state = {
	root = nil, -- repository root, git commands run from here
	tab = nil, -- our tabpage
	foldmethod = "manual", -- of the window you came from

	-- The lists on the left. Selecting a branch shows its commits, selecting a
	-- commit shows its files. Each has:
	--   name, win, buf
	--   height     follows your resizing, so we can restore it (not for files)
	--   items      line number -> file, commit or branch on that line
	--   sections   see set_list()
	--   last_line  where the cursor was before it last moved
	files = { name = "files", items = {}, last_line = 1 },
	-- These two have tabs, so they also have:
	--   tabs, tab     the names of the tabs, and which one is open
	--   hides_tabs    true if the tabs don't apply to what's in the list
	-- And commits has, only for the graph:
	--   ref_lines     id of a branch -> line of its latest commit
	-- And for both tabs:
	--   shown         which of the loads below is in the list
	--   loads         tab -> what was last loaded for it, so you can switch back without
	--                 loading it again. Also kept when you close the UI. It has:
	--                   description  if this is still the same, so are the commits
	--                   content      the commits, see load_commits()
	--                   task         loads the rest in the background, nil if that's done
	--   when_loaded   what to do once everything is loaded, see when_loaded()
	-- "branch" shows the commits of the selected branch, "graph" those of all branches.
	commits = {
		name = "commits",
		items = {},
		last_line = 1,
		tabs = { "branch", "graph" },
		tab = "branch",
		loads = {},
	},
	--   selected_ids  tab -> what to select when you go back to it
	-- Its remote_status is the "↑2 ↓1", see update_remote_status().
	branches = {
		name = "branches",
		items = {},
		last_line = 1,
		tabs = { "local", "remote" },
		tab = "local",
		selected_ids = {},
	},
	active_list = nil, -- the list you were in last
	is_text_mode = false, -- see "Modes"
	commit_draft = nil, -- a commit message you didn't use yet
	-- True while the diff is being replaced. Neovim can ask you something halfway, and then
	-- a refresh or restore_layout() shouldn't come in between.
	is_changing_windows = false,
	running = nil, -- the git command that's running now, see run_in_background()
	pane_keys = nil, -- { buf = ..., replaced = {...} }, see update_pane_keys()
	branch = nil, -- whose commits are listed, nil if there are no branches yet
	commit = nil, -- whose files are listed, can be uncommitted or no_commit
	filters = {}, -- which commits to show: key of a filter_field -> what you typed
	commit_limit = first_commit_limit,
	lists_width = 40, -- also follows your resizing
	narrow_width = nil, -- lists_width before you widened the lists, nil if you didn't

	-- The diff. Each pane has:
	--   win, buf
	--   side       what it shows, see "Diff view"
	left = {},
	right = {},
	merged = {}, -- below the other two, only open for conflicts
	shown_file = nil, -- file whose diff is currently shown
	conflict_view = nil, -- see "Conflicts"
}

local function notify(message, level)
	vim.notify("gitview: " .. message, level)
end

local function warn(message)
	notify(message, vim.log.levels.WARN)
end

-- 0. Background work ----------------------------------------------------------
--
-- Neovim runs one piece of Lua at a time, and you can't do anything until it's done. So
-- something slow has to stop now and then. A coroutine is a function that can do that:
-- it stops at coroutine.yield(), and coroutine.resume() continues it from there.
--
-- Functions that may be slow call pause() in their loops. That does nothing if they're
-- called normally, so they don't have to know whether they're in the background.

local running_task = nil

-- Runs a function in the background. Returns a task, for cancel_task().
local function start_task(work)
	local task = { thread = coroutine.create(work) }
	local function continue()
		if task.is_cancelled then
			return
		end
		task.pause_at = vim.uv.hrtime() + max_pause_ms * 1e6
		running_task = task
		local ok, message = coroutine.resume(task.thread)
		running_task = nil
		if not ok then
			error(debug.traceback(task.thread, message))
		end
		if coroutine.status(task.thread) ~= "dead" then
			vim.defer_fn(continue, 1) -- Neovim handles your keys first
		end
	end
	vim.schedule(continue)
	return task
end

local function cancel_task(task)
	if task then
		task.is_cancelled = true
		if task.process then
			task.process:kill("sigterm")
		end
	end
end

local function pause()
	if running_task and vim.uv.hrtime() > running_task.pause_at then
		coroutine.yield()
	end
end

-- 1. Git ---------------------------------------------------------------------

-- Neovim has to copy a list of all its memory to start a program. With tens of thousands
-- of commits loaded that takes up to 30 ms on some computers, and you'd notice it on every
-- key. So we start a few small programs once, keep them running and send them questions:
--   "sh"                   runs other git commands. It's tiny, so for a shell that's fast.
--   "git cat-file"         returns the contents of files
--   "git diff-tree"        returns which files a commit changed
-- Each is name -> { process, root, chunks }.
local helpers = {}

local function stop_helpers()
	for _, helper in pairs(helpers) do
		helper.process:kill("sigterm")
	end
	helpers = {}
end

-- Sends text to a helper and waits for the answer. A program doesn't tell when its answer
-- is complete, so the text has to end with something that makes it print end_pattern.
-- Returns the output before that, and what the pattern captured. Or nil if it failed.
local function ask(name, command, text, end_pattern)
	local helper = helpers[name]
	if not helper or helper.root ~= state.root or helper.process:is_closing() then
		if helper then
			helper.process:kill("sigterm")
		end
		helper = { root = state.root }
		helper.process = vim.system(command, {
			cwd = state.root,
			stdin = true,
			stdout = function(_, chunk)
				table.insert(helper.chunks, chunk)
			end,
		})
		helpers[name] = helper
	end

	helper.chunks = {}
	helper.process:write(text)
	local first, last, captured
	-- 1 minute: a very large repository can take a while. <C-c> stops waiting.
	vim.wait(60000, function()
		-- The end can be spread over several chunks.
		local tail, i = "", #helper.chunks
		while i > 0 and #tail < 40 do
			tail = helper.chunks[i] .. tail
			i = i - 1
		end
		first, last, captured = tail:sub(-40):find(end_pattern)
		return first ~= nil or helper.process:is_closing()
	end, 1, true)
	if not first then
		-- It may still answer later, and then we'd mistake that for the next answer.
		helper.process:kill("sigterm")
		helpers[name] = nil
		notify("no answer from " .. name, vim.log.levels.ERROR)
		return nil
	end
	local output = table.concat(helper.chunks)
	return output:sub(1, #output - (last - first + 1)), captured
end

-- Asks git something about a commit. args is a git command that reads questions from
-- stdin. Returns the output, or nil if that didn't work.
local function ask_git(args, question)
	local command = vim.list_extend({ "git", "--no-optional-locks" }, args)
	-- Ends with a nonsense question: both commands repeat that.
	return (ask("git " .. args[1], command, question .. "\ngitview_end\n", "gitview_end[ a-z]*\n$"))
end

-- Runs git without the shell, so this start is slow. For when you won't notice: in a
-- background task, or if git has to read something from stdin.
local function start_git(command, stdin)
	local process = vim.system(command, { cwd = state.root, stdin = stdin })
	if running_task then
		running_task.process = process
		while not process:is_closing() do
			coroutine.yield()
		end
		running_task.process = nil
	end
	local result = process:wait()
	return result.code == 0 and result.stdout or result.stderr, tostring(result.code)
end

-- Runs git in the repository and returns its output, or nil if it failed. stdin is
-- optional.
local function git(args, stdin)
	-- Literal pathspecs: a file named "*.lua" means that file, not a pattern.
	-- No optional locks: our refreshes shouldn't get in the way of lazygit.
	local command = vim.list_extend({ "git", "--literal-pathspecs", "--no-optional-locks" }, args)
	local output, code
	if stdin or running_task then
		output, code = start_git(command, stdin)
	else
		-- In single quotes nothing is special to a shell, except the quote itself.
		local words = vim.tbl_map(function(word)
			return "'" .. word:gsub("'", "'\\''") .. "'"
		end, command)
		-- The shell keeps the errors in a variable. If git fails, we get those too.
		local script = '{ errors=$(%s 2>&1 >&3 </dev/null); } 3>&1; code=$?; [ $code = 0 ] || printf %%s "$errors"; '
		local text = script:format(table.concat(words, " ")) .. 'printf "\\ngitview_end %s\\n" $code\n'
		output, code = ask("sh", { "sh" }, text, "\ngitview_end (%d+)\n$")
	end
	if output and code ~= "0" then
		notify(vim.trim(output), vim.log.levels.ERROR)
		return nil
	end
	return output
end

-- Identifies a file across refreshes.
local function get_file_id(path, staged)
	return (staged and "staged:" or "unstaged:") .. path
end

-- Returns your uncommitted changes, as three lists (unstaged, staged, conflicts) of
-- { id = ..., status = "M", path = "lua/foo.lua", staged = false }.
-- Renamed and copied files also have an old_path.
-- Files with conflicts have conflicted = true. If one side deleted or renamed the
-- file, there's nothing to compare: then they have is_unmergeable = true too.
-- Staged files also have head_hash and staged_hash, unstaged ones only staged_hash: the
-- names git gave to the contents of those versions, for get_text().
local function get_files()
	local unstaged, staged, conflicts = {}, {}, {}
	local output = git({ "status", "--porcelain=v2", "-z", "--untracked-files=all" })
	local entries = vim.split(output or "", "\0", { trimempty = true })
	entries = vim.tbl_filter(function(entry)
		return not vim.startswith(entry, "# ") -- extra information, depends on your git config
	end, entries)

	local i = 1
	while i <= #entries do
		-- The kind of entry: "1" changed, "2" renamed or copied, "u" conflict, "?" untracked.
		-- In XY, X is the staged status and Y the unstaged one, or "." for no change:
		--   1 XY <submodule> <3 modes> <hash in HEAD> <staged hash> <path>
		--   2 the same, but with "R100" before the path. The next entry is the old path.
		--   u XY <submodule> <4 modes> <3 hashes> <path>
		--   ? <path>
		local kind, rest = entries[i]:match("^(.) (.*)$")
		local x, y, path, head_hash, staged_hash
		if kind == "?" then
			x, y, path = " ", "?", rest
		elseif kind == "u" then
			x, y, path = rest:match("^(.)(.)" .. (" %S+"):rep(8) .. " (.*)$")
		else
			local score = kind == "2" and " %S+" or ""
			x, y, head_hash, staged_hash, path =
				rest:match("^(.)(.)" .. (" %S+"):rep(4) .. " (%x+) (%x+)" .. score .. " (.*)$")
			x, y = x:gsub("%.", " "), y:gsub("%.", " ")
		end
		local staged_rename, unstaged_rename = x:match("[RC]"), y:match("[RC]")
		local old_path = nil
		if kind == "2" then
			i = i + 1
			old_path = entries[i]
		end
		local conflicted = x == "U" or y == "U" or x .. y == "AA" or x .. y == "DD"

		if conflicted then
			table.insert(conflicts, {
				id = "conflict:" .. path,
				status = "U",
				path = path,
				conflicted = true,
				is_unmergeable = x .. y ~= "UU" and x .. y ~= "AA",
			})
		elseif x ~= " " and x ~= "?" then
			local file = { status = x, path = path, staged = true, head_hash = head_hash, staged_hash = staged_hash }
			file.id = get_file_id(path, true)
			file.old_path = staged_rename and old_path
			table.insert(staged, file)
		end
		if not conflicted and y ~= " " then
			local file = { status = y, path = path, staged = false, staged_hash = staged_hash }
			file.id = get_file_id(path, false)
			file.old_path = unstaged_rename and old_path
			table.insert(unstaged, file)
		end
		i = i + 1
	end

	return unstaged, staged, conflicts
end

-- Returns the exact contents of one version of a file, or nil if git failed.
-- "HEAD:path" is the last commit, ":0:path" is the staged version, and
-- "a1b2c3d^:path" is the version before commit a1b2c3d. A full hash works too.
local function get_text(version)
	-- The fast way isn't for the staged version or HEAD: those change, and a git process
	-- that keeps running may not notice.
	local is_hash = version:match("^%x+$") and #version >= 40
	if (is_hash or version:match("^%x+%^?:")) and not version:find("\n") then
		local output = ask_git({ "cat-file", "--batch" }, version)
		-- The answer is "<hash> blob <size>", a newline, the text and another newline.
		local _, header_end = (output or ""):find("^%x+ blob %d+\n")
		if header_end then
			return output:sub(header_end + 1, -2)
		end
	end
	return git({ "cat-file", "blob", version })
end

-- Returns the mode ("100644") and hash of a file's staged version, or nil if
-- it isn't in the index.
local function get_index_entry(path)
	local output = git({ "ls-files", "--stage", "-z", "--", path })
	return (output or ""):match("^(%d+) (%x+) ")
end

-- Makes text the staged version of a file. Returns false if git failed.
local function write_to_index(path, text)
	local mode = get_index_entry(path)
	if not mode then
		local stat = vim.uv.fs_stat(vim.fs.joinpath(state.root, path))
		local is_executable = stat and bit.band(stat.mode, 64) ~= 0 -- 64: owner may execute
		mode = is_executable and "100755" or "100644"
	end
	local hash = git({ "hash-object", "-w", "--stdin" }, text)
	if not hash then
		return false
	end
	local entry = ("%s,%s,%s"):format(mode, vim.trim(hash), path)
	return git({ "update-index", "--add", "--cacheinfo", entry }) ~= nil
end

-- Returns the local or remote branches, most recently used first, as a list of
-- { id = "refs/heads/main", name = "main", is_current = true }. Remote ones have
-- { id = "refs/remotes/origin/main", name = "origin/main" }. That's what the remote
-- looked like at your last fetch, this doesn't connect to it.
local function get_branches(tab)
	local args = {
		"branch",
		"--list",
		"--no-color",
		"--sort=-committerdate",
		"--format=%(HEAD)%(refname)", -- "*refs/heads/main"
	}
	if tab == "remote" then
		table.insert(args, "--remotes")
		-- Leaves the line empty for "origin/HEAD", that's only an alias.
		args[5] = "--format=%(if)%(symref)%(then)%(else) %(refname)%(end)"
	end
	local branches = {}
	for line in vim.gsplit(git(args) or "", "\n", { trimempty = true }) do
		local id = line:sub(2)
		local name = id:match("^refs/heads/(.*)") or id:match("^refs/remotes/(.*)")
		if not name then
			-- You're not on a branch, then git says "(HEAD detached at a1b2c3d)".
			id, name = "HEAD", id
		end
		if line ~= "" then
			table.insert(branches, { id = id, name = name, is_current = line:sub(1, 1) == "*" })
		end
	end
	return branches
end

local function get_current_branch()
	for _, branch in ipairs(get_branches("local")) do
		if branch.is_current then
			return branch
		end
	end
end

-- Returns { id = "a1b2c3d", hash = "a1b2c3d4...", parents = {hashes}, committer = "Joe", author = "Joe",
-- date = "2026-12-27 15:57", subject = "Fix bug" }, and any fields after those.
local function parse_commit(line)
	-- %Z* is everything up to the next %x00. This is a lot faster than vim.split().
	local id, hash, parents, committer, author, date, subject, rest =
		line:match("^(%Z*)%z(%Z*)%z(%Z*)%z(%Z*)%z(%Z*)%z(%Z*)%z(%Z*)%z?(.*)$")
	local commit = {
		id = id,
		hash = hash,
		parents = {},
		committer = committer,
		author = author,
		date = date,
		subject = subject,
	}
	for parent in parents:gmatch("%x+") do
		table.insert(commit.parents, parent)
	end
	return commit, rest
end

local function parse_commits(output)
	local commits = {}
	for line in (output or ""):gmatch("[^\n]+") do
		table.insert(commits, (parse_commit(line)))
		pause()
	end
	return commits
end

-- The filters you can set, in the order of the popup. get_args returns the options for
-- git log. A file isn't an option but goes at the end, see get_filter_args().
local filter_fields = {
	{ key = "file", label = "File" },
	{
		key = "author",
		label = "Author",
		get_args = function(value)
			return { "--author=" .. value, "--regexp-ignore-case" }
		end,
	},
	{
		key = "since",
		label = "Since",
		get_args = function(value)
			-- For only a date, git would use the current time on that day.
			local is_date = value:match("^%d+-%d+-%d+$")
			return { "--since-as-filter=" .. value .. (is_date and " 00:00:00" or "") }
		end,
	},
	{
		key = "before",
		label = "Until",
		get_args = function(value)
			local is_date = value:match("^%d+-%d+-%d+$")
			return { "--until=" .. value .. (is_date and " 23:59:59" or "") }
		end,
	},
}

-- Returns two lists for git log: the options, and what goes after the "--".
local function get_filter_args()
	local options, paths = {}, {}
	for _, field in ipairs(filter_fields) do
		local value = state.filters[field.key]
		if value and field.get_args then
			vim.list_extend(options, field.get_args(value))
		end
	end
	if state.filters.file then
		-- Every commit that changed the file itself. Without --full-history git leaves
		-- some out, if another branch ended up with the same file.
		vim.list_extend(options, { "--full-history", "--no-merges" })
		table.insert(paths, state.filters.file)
	end
	return options, paths
end

-- We ask for one commit more than the limit, to know if there are more. Removes that one,
-- and returns whether it was there.
local function remove_extra_commit(commits, limit)
	return table.remove(commits, limit + 1) ~= nil
end

-- Returns the commits of a branch that match the filters, newest first, and whether there
-- are more.
local function get_commits(branch_id, limit)
	local options, paths = get_filter_args()
	local output = git(vim.iter({
		"log",
		"--max-count=" .. limit + 1,
		commit_format .. "%s", -- %s: the first line of the message
		commit_date_format,
		"--no-color",
		"--no-show-signature",
		"--ignore-missing", -- no error if there are no commits yet
		options,
		branch_id,
		"--",
		paths,
	}):flatten():totable())
	local commits = parse_commits(output)
	local has_more = remove_extra_commit(commits, limit)
	return commits, has_more
end

-- Splits git's "HEAD -> refs/heads/main, refs/remotes/origin/main" into a list of
-- { id = "refs/heads/main", name = "main", kind = "current" }. The kind is "current",
-- "local", "remote" or "tag", and they're sorted in that order.
local function parse_refs(text)
	local refs = {}
	if text == "" then
		return refs -- that's almost every commit
	end
	for part in vim.gsplit(text, ", ", { plain = true, trimempty = true }) do
		local current_id = part:match("^HEAD %-> (.*)")
		local id = current_id or part:gsub("^tag: ", "")
		local local_name = id:match("^refs/heads/(.*)")
		local remote_name = id:match("^refs/remotes/(.*)")
		local tag_name = id:match("^refs/tags/(.*)")

		if current_id or id == "HEAD" then
			table.insert(refs, { id = id, name = local_name or id, kind = "current" })
		elseif local_name then
			table.insert(refs, { id = id, name = local_name, kind = "local" })
		elseif remote_name and not vim.endswith(id, "/HEAD") then -- "origin/HEAD" is an alias
			table.insert(refs, { id = id, name = remote_name, kind = "remote" })
		elseif tag_name then
			table.insert(refs, { id = id, name = tag_name, kind = "tag" })
		end
	end
	local order = { current = 1, ["local"] = 2, remote = 3, tag = 4 }
	table.sort(refs, function(a, b)
		if a.kind ~= b.kind then
			return order[a.kind] < order[b.kind]
		end
		return a.name < b.name
	end)
	return refs
end

-- Merge messages often have the name of the branch, also if it's deleted since. Returns
-- that name or nil.
local function get_merged_name(subject)
	return subject:match("^[Mm]erge pull request #%d+ from [^/%s]+/(%S+)")
		or subject:match("^[Mm]erged? remote%-tracking branch '[^/']+/([^']+)'")
		or subject:match("^[Mm]erged? [^'\"`]*['\"`]([^'\"`]+)['\"`]")
end

-- Adds the names of merged branches to the refs of their last commit, with the kind
-- "merged". Only if there's no real branch at that commit anymore.
local function add_merged_names(commits)
	local by_hash = {}
	for _, commit in ipairs(commits) do
		by_hash[commit.hash] = commit
	end
	for _, merge in ipairs(commits) do
		pause()
		local name = #merge.parents == 2 and get_merged_name(merge.subject)
		local commit = by_hash[merge.parents[2]]
		if name and commit and not vim.list_contains(main_branches, name) then
			local has_branch = vim.iter(commit.refs):any(function(ref)
				return ref.kind ~= "tag"
			end)
			if not has_branch then
				table.insert(commit.refs, { name = name, kind = "merged" })
			end
		end
	end
end

-- Returns the commits of all branches, newest first. They have an extra field: refs, the
-- branches and tags that are at that commit. A commit comes after all of its children.
-- Also returns whether there are more.
local function get_all_commits(limit)
	local output = git({
		"log",
		"--topo-order", -- never shows a parent before its children
		"--max-count=" .. limit + 1,
		commit_format .. "%s%x00%D",
		commit_date_format,
		"--decorate=full",
		"--no-color",
		"--no-show-signature",
		"--ignore-missing", -- no error if there are no commits yet
		"--branches",
		"--remotes",
		"HEAD",
		"--",
	})
	local commits = {}
	for line in (output or ""):gmatch("[^\n]+") do
		local commit, refs = parse_commit(line)
		commit.refs = parse_refs(refs)
		table.insert(commits, commit)
		pause()
	end
	local has_more = remove_extra_commit(commits, limit)
	add_merged_names(commits)
	return commits, has_more
end

-- Returns the hashes of all commits that match the filters, on any branch, as a set.
local function get_matching_hashes()
	local options, paths = get_filter_args()
	local output = git(vim.iter({
		"log",
		"--format=%H",
		"--no-color",
		"--no-show-signature",
		"--ignore-missing",
		options,
		"--branches",
		"--remotes",
		"HEAD",
		"--",
		paths,
	}):flatten():totable())
	local hashes = {}
	for hash in (output or ""):gmatch("[^\n]+") do
		hashes[hash] = true
		pause()
	end
	return hashes
end

-- Returns your stashes, newest first. They're commits with two extra fields:
-- is_stash = true and name = "stash@{0}".
local function get_stashes()
	-- %gs: the stash's message.
	local commits = parse_commits(git({ "stash", "list", commit_format .. "%gs", commit_date_format, "--no-color" }))
	for i, commit in ipairs(commits) do
		commit.is_stash = true
		commit.name = ("stash@{%d}"):format(i - 1)
		-- "On main: message" if you gave it one, otherwise git uses the commit you
		-- were on: "WIP on main: a1b2c3d Fix bug".
		local branch, message = commit.subject:match("^On ([^:]+): (.*)$")
		if not branch then
			branch, message = commit.subject:match("^WIP on ([^:]+): %x+ (.*)$")
			message = message and ("WIP (%s)"):format(message)
		end
		if branch then
			commit.subject = branch .. ": " .. message
		end
	end
	return commits
end

-- Returns the files a commit changed, as a list of
-- { id = ..., status = "M", path = "lua/foo.lua", commit_id = "a1b2c3d" }.
-- Renamed and copied files also have an old_path.
-- commit_hash has to be the full hash.
local function get_commit_files(commit_id, commit_hash)
	local output = ask_git({
		"diff-tree",
		"--stdin",
		"-r", -- also in subdirectories
		"--root", -- the very first commit too
		"--no-commit-id",
		"--name-status",
		"-z",
		"--diff-merges=first-parent", -- merges: what they brought into this branch
		"--find-renames",
	}, commit_hash)
	local fields = vim.split(output or "", "\0", { trimempty = true })

	local files = {}
	local i = 1
	while i <= #fields do
		-- "M", path or "R100", old path, path. The number is the similarity.
		local file = { status = fields[i]:sub(1, 1), commit_id = commit_id }
		if file.status:match("[RC]") then
			i = i + 1
			file.old_path = fields[i]
		end
		file.path = fields[i + 1]
		file.id = commit_id .. ":" .. file.path
		table.insert(files, file)
		i = i + 2
	end
	return files
end

-- Returns the files in a stash, like get_commit_files().
local function get_stash_files(stash)
	-- Its first parent is the commit you were on, so this gives all your changes.
	local files = get_commit_files(stash.id, stash.hash)
	-- With "git stash -u", the untracked files are in a third parent of their own.
	if stash.parents[3] then
		for _, file in ipairs(get_commit_files(stash.parents[3], stash.parents[3])) do
			file.status = "?"
			table.insert(files, file)
		end
	end
	for _, file in ipairs(files) do
		file.is_stashed = true
	end
	return files
end

-- Splits text into buffer lines. Also returns its 'fileformat'.
local function split_text(text)
	local is_dos = text:find("\r\n") and not text:find("^\n") and not text:find("[^\r]\n")
	if is_dos then
		text = text:gsub("\r\n", "\n")
	end
	-- The last line may or may not end with a newline.
	if text:sub(-1) ~= "\n" then
		text = text .. "\n"
	end
	local lines = {}
	for line in text:gmatch("([^\n]*)\n") do
		table.insert(lines, line)
	end
	return lines, is_dos and "dos" or "unix"
end

-- The opposite of split_text().
local function join_lines(lines, fileformat, has_final_newline)
	if #lines == 1 and lines[1] == "" then
		return ""
	end
	local newline = fileformat == "dos" and "\r\n" or "\n"
	return table.concat(lines, newline) .. (has_final_newline and newline or "")
end

-- 2. Diff view ---------------------------------------------------------------
--
-- What to show in a window is described by a "side", which is either
--   { path = "a.lua", label = "HEAD", text = "..." }  a version stored in git, or
--   { path = "a.lua", label = "working", working_file = "/repo/a.lua" }  the real file
-- The label is shown above the window.
-- A stored version is read-only, unless it has is_index = true: then it's the
-- staged version, and changing the buffer changes what's staged.

local function is_open(win)
	return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function get_panes()
	return { state.left, state.right, state.merged }
end

-- False if a pane was closed.
local function are_panes_open()
	return is_open(state.left.win) and is_open(state.right.win) and is_open(state.merged.win) == (state.merged.side ~= nil)
end

-- False if a pane was closed, or something else was opened in it.
local function is_diff_intact()
	if not are_panes_open() then
		return false
	end
	for _, pane in ipairs(get_panes()) do
		if is_open(pane.win) and vim.api.nvim_win_get_buf(pane.win) ~= pane.buf then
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
		if is_open(pane.win) then
			vim.api.nvim_win_close(pane.win, true)
		end
		pane.win = nil
	end

	if not needs_merged then
		close(merged)
	elseif not is_open(merged.win) then
		close(left) -- so that splitting the right pane gives us the full width
	end

	if not is_open(right.win) then
		if is_open(left.win) then
			right.win = open({ split = "right", win = left.win })
		elseif is_open(merged.win) then
			right.win = open({ split = "above", win = merged.win })
		else
			right.win = open({ split = "right", win = -1 }) -- -1: split the whole tabpage
		end
	end
	if needs_merged and not is_open(merged.win) then
		merged.win = open({ split = "below", win = right.win })
	end
	if not is_open(left.win) then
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

local update_panes -- defined in "Modes"

local function clear_diff()
	without_autocommands(function()
		ensure_diff_windows(false)
		vim.cmd("diffoff!")
		state.left.buf = clear_window(state.left.win)
		state.right.buf = clear_window(state.right.win)
	end)
	state.left.side, state.right.side, state.merged.side = nil, nil, nil
	state.shown_file = nil
	update_panes()
end

-- Loads the real file and returns its buffer.
local function load_working_file(path)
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

local make_index_buffer -- defined in "Staging parts of a file"

-- Shows a title in the winbar, the line above a window's text. suffix is optional,
-- it can have highlights like "%#Title#", and "%=" to put the rest on the right.
local function set_winbar(win, title, suffix)
	local winbar = "%#GitviewTitle#" .. title:gsub("%%", "%%%%")
	if suffix then
		winbar = winbar .. suffix
	end
	if vim.wo[win].winbar ~= winbar then
		vim.wo[win][0].winbar = winbar
	end
end

-- The label on the right of the title of the window you're in.
local function get_mode_label()
	return state.is_text_mode and "%=%#GitviewTextMode# TEXT " or "%=%#GitviewNavMode# NAV "
end

local function get_side_title(side)
	return ("%s (%s)"):format(vim.fs.basename(side.path), side.label)
end

-- Shows a side in a window and returns its buffer.
local function show_side(win, side)
	if side.working_file then
		local buf = load_working_file(side.working_file)
		set_next_foldmethod(win, state.foldmethod) -- your own file, so your own setting
		vim.api.nvim_win_set_buf(win, buf)
		set_winbar(win, get_side_title(side))
		return buf
	end

	local buf = vim.api.nvim_create_buf(false, true)
	local lines, fileformat = split_text(side.text)
	vim.bo[buf].undolevels = -1 -- so "u" can't undo filling the buffer
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].undolevels = vim.go.undolevels
	vim.bo[buf].fileformat = fileformat
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].modified = false
	if side.is_index then
		make_index_buffer(buf)
	else
		vim.bo[buf].modifiable = false
	end
	set_next_foldmethod(win, "manual")
	vim.api.nvim_win_set_buf(win, buf)
	set_winbar(win, get_side_title(side))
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
	end, highlight_delay_ms)
	return buf
end

-- Shows sides next to each other: { left = ..., right = ..., merged = ... },
-- merged is optional. A side that's already shown is left alone, so a refresh
-- doesn't disturb the file you're editing.
local function replace_sides(sides, is_diff)
	local intact = is_diff_intact()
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

	if main_changed then
		for name in pairs(sides) do
			vim.api.nvim_win_call(state[name].win, vim.cmd.diffthis)
		end
		return
	end
	local main_win = state[main_name].win
	local main_view = vim.api.nvim_win_call(main_win, vim.fn.winsaveview)
	for _, name in ipairs(changed) do
		-- A new side has closed folds and starts at the top, so match it to the
		-- main pane again.
		local win = state[name].win
		vim.api.nvim_win_call(win, vim.cmd.diffthis)
		vim.wo[win][0].foldlevel = vim.wo[main_win].foldlevel
		vim.wo[win][0].foldenable = vim.wo[main_win].foldenable
		vim.api.nvim_win_call(win, function()
			vim.fn.winrestview({ lnum = main_view.lnum, topline = main_view.topline })
		end)
	end
end

local function show_sides(sides, is_diff)
	-- Your own files do need their autocommands, that's how they get their filetype.
	for _, side in pairs(sides) do
		if side.working_file then
			load_working_file(side.working_file)
		end
	end
	without_autocommands(function()
		replace_sides(sides, is_diff)
	end)
end

-- For files we can't diff: shows the reason instead.
local function show_message(file, message)
	local left = { path = file.path, label = "empty", text = "" }
	local right = { path = file.path, label = "no diff", text = message }
	show_sides({ left = left, right = right }, false)
end

-- Staged version on the left, working file on the right.
-- Returns what to ask get_text() for the staged version of a file. By hash if we can,
-- that doesn't need a new git process.
local function get_staged_version(file)
	local has_hash = file.staged_hash and not file.staged_hash:match("^0+$")
	return has_hash and file.staged_hash or ":0:" .. (file.old_path or file.path)
end

local function open_unstaged_diff(file)
	local full_path = vim.fs.joinpath(state.root, file.path)
	if vim.fn.isdirectory(full_path) == 1 then
		show_message(file, "This is a directory")
		return
	end

	-- An untracked file has no staged version, so compare it with nothing.
	local old_path = file.old_path or file.path
	local staged_text = file.status == "?" and "" or get_text(get_staged_version(file))
	if not staged_text then
		show_message(file, "Git couldn't read this file")
		return
	end

	local left = { path = old_path, label = "staged", text = staged_text }
	left.is_index = file.status:match("[MA?]") ~= nil
	local right = { path = file.path, label = "working", working_file = full_path }
	if file.status == "D" then
		right = { path = file.path, label = "deleted", text = "" }
	end
	show_sides({ left = left, right = right }, true)

	-- Neovim converts other encodings to UTF-8, which we'd then stage by mistake.
	local options = vim.bo[state.right.buf]
	if options.bomb or (options.fileencoding ~= "" and options.fileencoding ~= "utf-8") then
		vim.bo[state.left.buf].modifiable = false
	end
end

-- Compares two versions that are both stored in git, see get_text().
local function open_stored_diff(file, old_version, old_label, new_version, new_label)
	local old_path = file.old_path or file.path
	-- A new file has no old version, a deleted one has no new version.
	local old_text = file.status:match("[A?]") and "" or get_text(old_version)
	local new_text = file.status == "D" and "" or get_text(new_version)
	if not old_text or not new_text then
		show_message(file, "Git couldn't read this file")
		return
	end

	local left = { path = old_path, label = old_label, text = old_text }
	local right = { path = file.path, label = new_label, text = new_text }
	right.is_index = file.staged and file.status:match("[MAR]") ~= nil
	show_sides({ left = left, right = right }, true)
end

local open_conflict -- defined in "Conflicts"

local function show_file(file)
	state.shown_file = file
	if state.conflict_view and state.conflict_view.id ~= file.id then
		state.conflict_view = nil
	end
	if file.commit_id then
		local id = file.commit_id
		local label = file.is_stashed and "stash" or id
		local old_version = id .. "^:" .. (file.old_path or file.path)
		open_stored_diff(file, old_version, "before " .. label, id .. ":" .. file.path, label)
	elseif file.conflicted then
		open_conflict(file)
	elseif file.staged then
		open_stored_diff(file, file.head_hash, "HEAD", file.staged_hash, "staged")
	else
		open_unstaged_diff(file)
	end
	update_panes()
end

-- 3. Lists -------------------------------------------------------------------

-- Works out what goes in a list, for fill_list(). The list has sections, each
-- { title = "Staged", rows = {...} }. A row is { text = "M a.lua", item = file }, without
-- an item it can't be selected. A row can have highlights: "0,3,Title;4,9,Comment;" means
-- columns 0 to 2 and 4 to 8. With many commits, text takes a lot less memory than tables.
-- A section can also have notes, lines of text above the rows that can't be selected. We add to each section:
--   first_line   where it starts, that's its title except for the first section
--   total        how many items it has, "100+" if there may be more
-- The first title isn't in the buffer: update_titles() shows it above the window.
local function build_lines(sections)
	local lines, items, title_lines, note_lines, highlights = {}, {}, {}, {}, {}
	for i, section in ipairs(sections) do
		if i > 1 then
			table.insert(lines, "")
			table.insert(lines, section.title)
			table.insert(title_lines, #lines)
		end
		section.first_line = i > 1 and #lines or 1
		for _, note in ipairs(section.notes or {}) do
			table.insert(lines, note)
			table.insert(note_lines, #lines)
		end

		local count = 0
		for _, row in ipairs(section.rows) do
			table.insert(lines, "  " .. row.text)
			items[#lines] = row.item
			if row.item and not row.item.is_uncounted then
				count = count + 1
				row.item.position = count
			end
			highlights[#lines] = row.highlights
			pause()
		end
		section.total = count .. (section.is_partial and "+" or "")
	end
	return {
		lines = lines,
		items = items,
		sections = sections,
		highlights = highlights,
		title_lines = title_lines,
		note_lines = note_lines,
	}
end

-- Puts what build_lines() returned in the buffer of a list.
local function fill_list(list, content)
	list.items, list.sections, list.highlights = content.items, content.sections, content.highlights
	vim.bo[list.buf].modifiable = true
	vim.api.nvim_buf_clear_namespace(list.buf, namespace, 0, -1)
	vim.api.nvim_buf_set_lines(list.buf, 0, -1, false, content.lines)
	vim.bo[list.buf].modifiable = false
	for _, line in ipairs(content.title_lines) do
		vim.api.nvim_buf_set_extmark(list.buf, namespace, line - 1, 0, { line_hl_group = "Title" })
	end
	for _, line in ipairs(content.note_lines) do
		vim.api.nvim_buf_set_extmark(list.buf, namespace, line - 1, 0, { line_hl_group = "Comment" })
	end
end

local function set_list(list, sections)
	fill_list(list, build_lines(sections))
end

-- Returns the selected file or commit and its line number.
local function get_selected(list)
	local line = vim.api.nvim_win_get_cursor(list.win)[1]
	return list.items[line], line
end

-- Colours one line of a list. Neovim calls this for each line it's about to draw. Doing
-- it for all lines in set_list() would take longer than everything else together.
local function draw_highlights(list, line)
	for first_col, last_col, group in (list.highlights[line] or ""):gmatch("(%d+),(%d+),(%w+);") do
		-- + 2 for the indent
		vim.api.nvim_buf_set_extmark(list.buf, namespace, line - 1, first_col + 2, {
			end_col = last_col + 2,
			hl_group = group,
			ephemeral = true, -- only for this time
		})
	end
end

-- Links each commit of the graph to the ones after it, for find_branches(). Adds:
--   children  the commits that have it as their first parent
--   merge     the first merge that has it as another parent, or nil
local function link_children(commits)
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
		pause()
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
local function find_branches(commit)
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
		if vim.list_contains(main_branches, get_short_name(ref)) then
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

function state.files.render()
	local function get_section(title, files)
		local rows = {}
		for _, file in ipairs(files) do
			-- A newline is legal in a path, but not in a buffer line.
			local path = file.path:gsub("\n", "\\n")
			table.insert(rows, { text = file.status .. " " .. path, item = file })
		end
		return { title = title, rows = rows }
	end

	local commit = state.commit
	if commit == no_commit then
		set_list(state.files, { get_section("Files", {}) })
		return
	end
	if commit.is_stash then
		local section = get_section("Files in " .. commit.name, get_stash_files(commit))
		section.notes = { commit.subject, commit.date }
		set_list(state.files, { section })
		return
	end
	if commit ~= uncommitted then
		local section = get_section("Files in " .. commit.id, get_commit_files(commit.id, commit.hash))
		section.notes = { commit.committer, commit.date }
		if commit.author ~= commit.committer then
			table.insert(section.notes, 1, "Author: " .. commit.author)
			section.notes[2] = "Committer: " .. commit.committer
		end
		if commit.children then -- only in the graph, otherwise you've selected the branch
			local names, merge = find_branches(commit)
			if merge then
				table.insert(section.notes, 1, ("Merged in %s: %s"):format(merge.id, merge.subject))
			end
			if #names > 0 then
				table.insert(section.notes, 1, "Branch: " .. table.concat(names, ", "))
			end
		end
		set_list(state.files, { section })
		return
	end
	local unstaged, staged, conflicts = get_files()
	local sections = { get_section("Unstaged", unstaged), get_section("Staged", staged) }
	if #conflicts > 0 then
		table.insert(sections, 1, get_section("Conflicts", conflicts))
	end
	set_list(state.files, sections)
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
			is_main = is_main or ref.kind ~= "merged" and vim.list_contains(main_branches, get_short_name(ref))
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
		pause()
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

-- Returns the rows of the "graph" tab: "│ ● a1b2c3d [main] [origin/main] Fix bug".
-- matching is nil or a set of hashes: other commits are greyed out then, and can't be
-- selected.
local function get_graph_rows(commits, matching)
	local graph = build_graph(commits)
	-- Align the commits, unless the graph is very wide.
	local graph_width = 0
	for _, cells in ipairs(graph) do
		graph_width = math.max(graph_width, math.min(#cells, 12))
	end

	local rows = {}
	for i, commit in ipairs(commits) do
		pause()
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
				symbol = #commit.parents > 1 and merge_symbol or commit_symbol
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

-- Whether the graph is shown. Stashes have no graph, they're always a plain list.
local function is_graph_shown()
	return state.commits.tab == "graph" and state.branch ~= stashes
end

-- Whether to show "Uncommitted changes" in the list of commits.
local function has_uncommitted_row(is_graph)
	local filters = state.filters
	if not is_graph and state.branch and not state.branch.is_current then
		return false
	end
	if filters.author or filters.since or filters.before then
		return false -- those are about commits
	end
	if filters.file then
		return git({ "status", "--porcelain", "--untracked-files=all", "--", filters.file }) ~= ""
	end
	return true
end

-- Describes where HEAD and all branches and tags are. As long as this is the same, git
-- log gives the same commits.
local function get_refs_state()
	local refs = git({ "for-each-ref", "--format=%(HEAD)%(objectname) %(refname)" })
	-- Only needed if you're not on a branch, otherwise the "*" above is enough.
	local head = git({ "log", "--max-count=1", "--format=%H", "--no-show-signature", "--ignore-missing", "HEAD", "--" })
	return (refs or "") .. (head or "")
end

-- Loads the commits up to a limit. Returns what fill_list() needs, and also
--   ref_lines   where the branches are, for select_branch_tip()
--   has_more
-- branch_id is nil for the graph.
-- get_matching returns the same as get_matching_hashes(), or nil if there are no filters.
local function load_commits(limit, branch_id, has_uncommitted, get_matching)
	local is_graph = not branch_id
	local commits, has_more
	local rows, ref_lines = {}, {}
	if has_uncommitted then
		table.insert(rows, { text = "Uncommitted changes", item = uncommitted })
	end
	local notes = {}
	for _, field in ipairs(filter_fields) do
		if state.filters[field.key] then
			table.insert(notes, ("%s: %s"):format(field.label, state.filters[field.key]))
		end
	end

	if is_graph then
		commits, has_more = get_all_commits(limit)
		vim.list_extend(rows, get_graph_rows(commits, get_matching()))
		link_children(commits)
		-- Also those that are greyed out.
		local first_line = #notes + (has_uncommitted and 1 or 0)
		for i, commit in ipairs(commits) do
			for _, ref in ipairs(commit.refs) do
				if ref.id then
					ref_lines[ref.id] = first_line + i
				end
			end
		end
	else
		commits, has_more = get_commits(branch_id, limit)
		for _, commit in ipairs(commits) do
			table.insert(rows, { text = commit.id .. " " .. commit.subject, item = commit })
			pause()
		end
	end
	if has_more then
		local is_all = limit == state.commit_limit -- otherwise the rest comes by itself
		table.insert(rows, is_all and { text = "▼ Load more", item = load_more } or { text = "Loading…" })
	end
	local content = build_lines({ { title = "Commits", notes = notes, rows = rows, is_partial = has_more } })
	content.ref_lines, content.has_more = ref_lines, has_more
	return content
end

local function set_commits(content)
	local list = state.commits
	fill_list(list, content)
	list.ref_lines = content.ref_lines
end

local finish_loading -- see "Loads more commits"

function state.commits.render()
	local list, branch = state.commits, state.branch
	list.when_loaded = nil
	list.hides_tabs = branch == stashes
	if branch == stashes then
		list.shown = nil
		local rows = {}
		for _, stash in ipairs(get_stashes()) do
			table.insert(rows, { text = stash.subject, item = stash })
		end
		set_list(list, { { title = "Stashes", rows = rows } })
		return
	end

	-- This runs on every save, and with many commits it takes a while. So don't do
	-- anything if the list already has what we'd load, or is loading it.
	local is_graph = is_graph_shown()
	local branch_id = not is_graph and (branch and branch.id or "HEAD") or nil
	local has_uncommitted = has_uncommitted_row(is_graph)
	local limit = state.commit_limit
	local description = {
		root = state.root,
		branch_id = branch_id,
		filters = vim.deepcopy(state.filters),
		limit = limit,
		refs = get_refs_state(),
		has_uncommitted = has_uncommitted,
	}
	local shown = list.shown
	if shown and vim.deep_equal(description, shown.description) then
		return
	end

	-- Stop loading what nobody will look at anymore. The other tab can go on.
	for tab, load in pairs(list.loads) do
		local is_outdated = load.description.refs ~= description.refs
			or load.description.root ~= description.root
			or load.description.limit ~= limit
			or not vim.deep_equal(load.description.filters, description.filters)
		if is_outdated or (tab == list.tab and load.description.branch_id ~= branch_id) then
			cancel_task(load.task)
			list.loads[tab] = nil
		end
	end

	local load = list.loads[list.tab]
	if load and load.content and vim.deep_equal(description, load.description) then
		list.shown = load
		set_commits(load.content)
		return
	end
	cancel_task(load and load.task)
	load = { description = description }
	list.loads[list.tab], list.shown = load, load

	local matching
	local function get_matching()
		if next(state.filters) and not matching then
			matching = get_matching_hashes()
		end
		return matching
	end

	-- If you're further down than the first batch, the old list stays until the new one
	-- is ready. Otherwise you'd lose your place.
	local is_same_view = shown
		and shown.description.root == description.root
		and shown.description.branch_id == branch_id
		and vim.deep_equal(shown.description.filters, description.filters)
	local _, line = get_selected(list)
	if limit <= first_batch or not is_same_view or line <= first_batch then
		load.content = load_commits(math.min(limit, first_batch), branch_id, has_uncommitted, get_matching)
		set_commits(load.content)
		if limit <= first_batch or not load.content.has_more then
			return
		end
	end
	load.task = start_task(function()
		load.content = load_commits(limit, branch_id, has_uncommitted, get_matching)
		load.task = nil
		if list.shown == load then
			finish_loading(load.content)
		end
		-- Clean up now, in small steps. Otherwise Lua does it while you're scrolling.
		while not collectgarbage("step", 200) do
			pause()
		end
	end)
end

function state.branches.render()
	local list = state.branches
	local branches = get_branches(list.tab)
	if list.tab == "remote" and #branches == 0 then
		list.tab = "local" -- nothing to show there
		branches = get_branches(list.tab)
	end

	local rows = {}
	local stash_count = list.tab == "local" and #get_stashes() or 0
	if stash_count > 0 then
		table.insert(rows, { text = ("  Stashes (%d)"):format(stash_count), item = stashes })
	end
	for _, branch in ipairs(branches) do
		local row = { text = (branch.is_current and "* " or "  ") .. branch.name, item = branch }
		local status = list.remote_status
		if status and status.branch_id == branch.id and status.text ~= "" then
			local name_end = #row.text + 1
			row.text = row.text .. " " .. status.text
			row.highlights = ("%d,%d,GitviewFilter;"):format(name_end, #row.text)
		end
		table.insert(rows, row)
	end
	set_list(list, { { title = "Branches", rows = rows } })
end

-- From top to bottom.
local function get_lists()
	return { state.files, state.commits, state.branches }
end

-- Returns the list the cursor is in, or nil.
local function get_current_list()
	local win = vim.api.nvim_get_current_win()
	for _, list in ipairs(get_lists()) do
		if list.win == win then
			return list
		end
	end
end

-- Returns whether the rest of the commits is still coming.
local function is_loading(list)
	return list.shown ~= nil and list.shown.task ~= nil
end

-- Updates the titles: "Staged (2/6)" for the section you're in, "Staged (6)" for
-- the others. The section at the top of the window has its title in the winbar,
-- which stays in place when you scroll.
local function update_titles(list)
	local item, selected_line = get_selected(list)
	local top_line = vim.api.nvim_win_call(list.win, function()
		return vim.fn.line("w0")
	end)

	local top_title
	for i, section in ipairs(list.sections) do
		local next_section = list.sections[i + 1]
		local is_selected = selected_line >= section.first_line
			and (not next_section or selected_line < next_section.first_line)
		local position = is_selected and item and item.position
		local title = ("%s (%s%s)"):format(section.title, position and position .. "/" or "", section.total)

		if section.first_line <= top_line then
			top_title = title
		end
		if i > 1 then
			local row = section.first_line - 1
			vim.bo[list.buf].modifiable = true
			vim.api.nvim_buf_set_text(list.buf, row, 0, row, -1, { title })
			vim.bo[list.buf].modifiable = false
		end
	end

	local suffix = ""
	if list.tabs and not list.hides_tabs then
		for _, tab in ipairs(list.tabs) do
			local group = tab == list.tab and "GitviewActiveTab" or "GitviewTab"
			suffix = suffix .. ("%%#Normal# %%#%s# %s "):format(group, tab)
		end
		suffix = suffix .. "%#Normal#"
	end
	if is_loading(list) then
		suffix = suffix .. " loading… "
	elseif state.running and state.running.list == list then
		suffix = suffix .. " " .. state.running.label .. " "
	end
	if list == state.commits and state.branch ~= stashes and next(state.filters) then
		suffix = suffix .. (" %%#GitviewFilter#▼%d%%#Normal# "):format(vim.tbl_count(state.filters))
	end
	if list == get_current_list() then
		suffix = suffix .. get_mode_label()
	end
	set_winbar(list.win, top_title, suffix)
end

-- Marks the selected line, so you can still see it from another window. We don't
-- use 'cursorline', because many configs turn that off in other windows.
-- The list you're in gets a stronger colour.
local function highlight_selected(list)
	vim.api.nvim_buf_clear_namespace(list.buf, selection_namespace, 0, -1)
	local item, line = get_selected(list)
	if item then
		local group = list == get_current_list() and "GitviewActive" or "GitviewSelected"
		vim.api.nvim_buf_set_extmark(list.buf, selection_namespace, line - 1, 0, { line_hl_group = group })
	end
	update_titles(list)
end

-- Selects an item by its id, returns false if it isn't in the list.
local function select_item(list, id)
	for line, item in pairs(list.items) do
		if item.id == id then
			vim.api.nvim_win_set_cursor(list.win, { line, 0 })
			highlight_selected(list)
			return true
		end
	end
	return false
end

-- If no item is selected, selects the closest one in the given direction, or in
-- the other direction if there is none.
local function select_closest(list, upwards)
	local line = vim.api.nvim_win_get_cursor(list.win)[1]
	local line_count = vim.api.nvim_buf_line_count(list.buf)
	local function find(last_line, step)
		for i = line, last_line, step do
			if list.items[i] then
				return i
			end
		end
	end

	local up, down = find(1, -1), find(line_count, 1)
	local closest = upwards and (up or down) or not upwards and (down or up)
	if closest then
		vim.api.nvim_win_set_cursor(list.win, { closest, 0 })
	end
	highlight_selected(list)
end

-- Shows the diff of the selected file, without moving into it.
local function show_selected_file()
	local file = get_selected(state.files)
	if not file then
		clear_diff() -- the list is empty
		return
	end

	-- After a refresh all items are new. A commit never changes, so there the
	-- same id is enough, but an uncommitted file may have changed.
	local shown = state.shown_file
	local is_shown = file == shown or (file.commit_id and shown and file.id == shown.id)
	if not is_shown or not is_diff_intact() then
		show_file(file)
	end
end

-- Neovim scrolls just far enough to show the cursor, which can hide lines above it
-- for no reason. So scroll to the top if the selected line still fits.
local function scroll_to_top(list)
	vim.api.nvim_win_call(list.win, function()
		if vim.fn.line(".") <= vim.fn.winheight(0) then
			vim.fn.winrestview({ topline = 1 })
		end
	end)
end

-- Fills a list with something else and selects the first item.
local function render_from_top(list)
	list.render()
	list.last_line = 1
	vim.api.nvim_win_set_cursor(list.win, { 1, 0 })
	select_closest(list, false)
	scroll_to_top(list)
end

-- If you've filtered on a file: selects that file in the list of files.
local function select_filtered_file()
	for _, file in pairs(state.files.items) do
		if file.path == state.filters.file then
			select_item(state.files, file.id)
			return
		end
	end
end

-- Makes the selected commit the one whose files are listed. Only this changes
-- state.commit. Returns whether it's another commit than before.
local function set_commit()
	local old_id, commit = state.commit.id, get_selected(state.commits) or no_commit
	if commit ~= load_more then
		state.commit = commit
	end
	return state.commit.id ~= old_id
end

-- Shows the files of the selected commit, starting at the first one.
local function show_commit()
	if set_commit() then
		render_from_top(state.files)
		select_filtered_file()
	end
end

-- Does something with a list without scrolling it.
local function keep_view(list, action)
	local view = vim.api.nvim_win_call(list.win, vim.fn.winsaveview)
	action()
	vim.api.nvim_win_call(list.win, function()
		vim.fn.winrestview(view)
	end)
end

-- In the graph: selects the commit a branch is at, or the next one if it's greyed out.
-- Returns false if the branch isn't there.
local function select_branch_tip(branch)
	local list = state.commits
	local line = branch and list.ref_lines[branch.id]
	if not line then
		return false
	end
	vim.api.nvim_win_set_cursor(list.win, { line, 0 })
	select_closest(list, false)
	return true
end

-- Does something once all commits are loaded, unless you've moved in the list by then.
local function when_loaded(action)
	local list = state.commits
	if is_loading(list) then
		list.when_loaded = { action = action, line = select(2, get_selected(list)) }
	end
end

-- Puts the commits that were loaded in the background in the list, without moving in it.
function finish_loading(content)
	local list, waiting = state.commits, state.commits.when_loaded
	list.when_loaded = nil
	if not is_open(list.win) then
		return
	end

	local item, line = get_selected(list)
	keep_view(list, function()
		set_commits(content)
	end)
	-- If you were on "Load more": stay on that line, the first new commit is there now.
	if not item or item == load_more or not select_item(list, item.id) then
		select_closest(list, true)
	end
	if waiting and waiting.line == line then
		waiting.action()
	end

	-- Another commit may be selected now. Unless you're working in the diff.
	if get_current_list() then
		show_commit()
		show_selected_file()
	end
end

-- Loads more commits, without moving in the list.
local function set_commit_limit(limit)
	local list = state.commits
	state.commit_limit = limit
	keep_view(list, list.render)
	select_closest(list, true)
end

-- In the graph: goes to a branch, and loads more commits if it's not there yet.
local function go_to_branch(branch)
	if not branch or select_branch_tip(branch) then
		return
	end
	if not is_loading(state.commits) then
		if state.commit_limit >= max_automatic_limit then
			notify(("%s isn't among the latest %d commits"):format(branch.name, state.commit_limit))
			return
		end
		set_commit_limit(max_automatic_limit)
	end

	if is_loading(state.commits) then
		when_loaded(function()
			go_to_branch(branch)
		end)
	else
		go_to_branch(branch)
	end
end

-- Selects a commit, after the list of commits has changed completely. If it's not in
-- there, the graph goes to the selected branch instead.
local function select_commit(id)
	local function select()
		if not select_item(state.commits, id) and is_graph_shown() then
			go_to_branch(state.branch)
		end
	end
	select()
	if get_selected(state.commits) and get_selected(state.commits).id ~= id then
		when_loaded(select) -- it may still come
	end
end

-- Shows the commits of a branch, starting at the newest one. The graph already has all
-- branches, so there this only moves to the branch.
local function show_branch(branch)
	if state.branch and branch.id == state.branch.id then
		return
	end
	local had_graph = is_graph_shown()
	state.branch = branch
	if not (had_graph and is_graph_shown()) then
		render_from_top(state.commits)
	end
	if is_graph_shown() then
		go_to_branch(branch)
	end
end

-- Updates everything that depends on what's selected in a list.
local function show_selected(list)
	state.active_list = list
	local item = get_selected(list)
	if item and list == state.branches then
		show_branch(item)
		show_commit()
	elseif item and list == state.commits then
		show_commit()
	end
	show_selected_file()
end

-- Runs on every cursor move. Waits a moment, so that holding j doesn't open
-- everything on the way.
local function preview_selected(list)
	local item = get_selected(list)
	vim.defer_fn(function()
		-- In text mode you can be on a line that isn't an item, keep the last diff then.
		local is_on_text = not item and state.is_text_mode
		if get_current_list() == list and get_selected(list) == item and not is_on_text then
			show_selected(list)
		end
	end, preview_delay_ms)
end

-- Titles and empty lines can't be selected: carry on to the next item.
local function skip_titles(list)
	local item, line = get_selected(list)
	if not item and not state.is_text_mode then
		select_closest(list, line < list.last_line)
	end
	highlight_selected(list)
	list.last_line = vim.api.nvim_win_get_cursor(list.win)[1]
end

-- <CR>: from a branch to its commits, to a commit's files, to a file's diff.
local function enter_selected(list)
	if get_selected(list) == load_more then
		-- The first new commit comes on this line.
		if not is_loading(list) then
			set_commit_limit(state.commit_limit * 2)
			show_selected(list)
		end
	elseif get_selected(list) then
		show_selected(list) -- in case the preview hasn't caught up yet
		if list == state.branches then
			if is_graph_shown() and select_branch_tip(get_selected(list)) then
				show_selected(list) -- you may have moved elsewhere in the graph
			end
			vim.api.nvim_set_current_win(state.commits.win)
		elseif list == state.commits then
			vim.api.nvim_set_current_win(state.files.win)
		else
			-- For a conflict start at the top, that's where you pick a side.
			vim.api.nvim_set_current_win(state.merged.side and state.left.win or state.right.win)
		end
	end
end

-- Re-reads a list and keeps what's selected, or something close to it.
local function refresh_list(list)
	local item, line = get_selected(list)
	list.render()
	if not item or not select_item(list, item.id) then
		local line_count = vim.api.nvim_buf_line_count(list.buf)
		vim.api.nvim_win_set_cursor(list.win, { math.min(line, line_count), 0 })
		select_closest(list, true)
	end
end

-- Shows the new version of the selected file, after the lists were refreshed.
local function refresh_diff()
	if get_current_list() then
		show_selected_file()
		return
	end

	-- You're working in the diff: update it, but never switch to another file.
	local shown = state.shown_file
	if shown and is_diff_intact() and select_item(state.files, shown.id) then
		show_selected_file()
	end
end

-- Reloads open files that were changed outside Neovim.
local function reload_changed_files()
	-- Files that are gone now, but were only loaded for a preview.
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		local name, options = vim.api.nvim_buf_get_name(buf), vim.bo[buf]
		local is_preview = options.buftype == "" and not options.buflisted and not options.modified
		local is_gone = vim.startswith(name, state.root .. "/") and not vim.uv.fs_stat(name)
		if is_preview and is_gone and #vim.fn.win_findbuf(buf) == 0 then
			vim.api.nvim_buf_delete(buf, {})
		end
	end

	-- If one of your own is gone, like after you've switched to a branch without it, Neovim
	-- would show a warning and wait for a second so you can read it. This leaves that out.
	local autocommand = vim.api.nvim_create_autocmd("FileChangedShell", {
		callback = function()
			vim.v.fcs_choice = vim.v.fcs_reason == "deleted" and "" or "ask" -- "ask": as usual
		end,
	})
	vim.cmd("checktime")
	vim.api.nvim_del_autocmd(autocommand)
end

-- Finds out how far the branch you're on is from the one it follows on the remote, and
-- shows that: "↑2 ↓1" means it has 2 commits to push and 1 to pull. As of your last fetch.
-- Git has to walk through the history for this. That's slow for a branch that's far
-- behind, so it's in the background, and only for this one branch.
local function update_remote_status()
	local list = state.branches
	local refs = state.commits.shown and state.commits.shown.description.refs
	if not refs or (list.remote_status and list.remote_status.refs == refs) then
		return -- no branch has changed, so this hasn't either
	end

	-- Until we know the new text the old one stays, that's calmer.
	local old = list.remote_status or {}
	local status = { refs = refs, branch_id = old.branch_id, text = old.text }
	list.remote_status = status
	cancel_task(list.remote_status_task)
	local branch_id = refs:match("%*%x+ (refs/heads/[^\n]+)")
	if not branch_id then
		return -- you're not on a branch
	end
	list.remote_status_task = start_task(function()
		local output = git({ "for-each-ref", "--format=%(upstream:track,nobracket)", branch_id }) or ""
		-- "ahead 2, behind 1", or "gone" if it was deleted there.
		status.branch_id = branch_id
		status.text = vim.trim(output):gsub("ahead ", "↑"):gsub("behind ", "↓"):gsub(",", "")
		local is_changed = status.text ~= (old.branch_id == branch_id and old.text or "")
		if is_changed and is_open(list.win) then
			refresh_list(list)
		end
	end)
end

-- Updates everything, and keeps what's selected. Each list depends on what's selected in
-- the one before, so the order matters. options can have:
--   only_files          only the list of files and the diff. Enough after staging something,
--                       and faster.
--   to_current_branch   selects your uncommitted changes on the branch you're on
local function refresh(options)
	options = options or {}
	if options.only_files then
		refresh_list(state.files)
		refresh_diff()
		return
	end

	local list, old_branch = state.branches, state.branch
	if options.to_current_branch then
		list.tab = "local"
	end
	refresh_list(list)
	local branch = get_selected(list)
	-- You switched to another branch, in lazygit for example, so follow you.
	local has_switched = old_branch and old_branch.is_current and branch and not branch.is_current
	-- Or your last stash is gone.
	local has_no_stashes = old_branch == stashes and branch ~= stashes
	if options.to_current_branch or has_switched or has_no_stashes then
		branch = get_current_branch() or branch
		select_item(list, branch and branch.id)
		scroll_to_top(list)
	end
	state.branch = branch

	if options.to_current_branch then
		render_from_top(state.commits)
	else
		refresh_list(state.commits)
	end
	local is_other_commit = set_commit()
	refresh_list(state.files)
	if is_other_commit then
		select_filtered_file()
	end
	update_remote_status()

	-- Shows the lists already: reloading a large file can take a while, because your other
	-- plugins look at it again. And only then the diff, a conflict view depends on what's in
	-- the file.
	vim.cmd("redraw")
	reload_changed_files()
	refresh_diff()
end

local function has_unsaved_changes(file)
	local full_path = vim.fs.joinpath(state.root, file.path)
	return vim.fn.bufexists(full_path) == 1 and vim.bo[vim.fn.bufadd(full_path)].modified
end

-- Returns why a conflicted file can't be marked as resolved, or nil if it can.
local function get_conflict_problem(file)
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

-- Stages an unstaged file, unstages a staged one. For a file with conflicts,
-- staging tells git they're resolved.
local function toggle_staged()
	local list = state.files
	local file, line = get_selected(list)
	if not file then
		return
	end
	if file.commit_id then
		warn("this file is part of a commit or stash")
		return
	end
	if not file.staged and has_unsaved_changes(file) then
		warn("save the file before staging it")
		return
	end
	local problem = file.conflicted and get_conflict_problem(file)
	if problem then
		warn(problem)
		return
	end

	-- "add --all" also stages deletions, "reset" only touches the index.
	local args = file.staged and { "reset", "--quiet", "--", file.path } or { "add", "--all", "--", file.path }
	if file.status == "R" then
		table.insert(args, file.old_path) -- a rename is a change to both paths
	end
	git(args)

	-- Move on to a neighbour in the same list, or follow the file if it was the last.
	local neighbour = list.items[line + 1] or list.items[line - 1]
	refresh_list(list)
	select_item(list, neighbour and neighbour.id or get_file_id(file.path, not file.staged))
	-- Like when you move there yourself. So the lists change right away, and if you stage
	-- several files in a row you don't have to wait for the diffs in between.
	preview_selected(list)
end

-- 4. Staging parts of a file -------------------------------------------------
--
-- The staged side of a diff can be changed, with dp and do for example, and we
-- store every change in the index right away.

-- Makes the index match a staged buffer.
local function save_index_buffer(buf)
	local is_left = buf == state.left.buf
	if not vim.api.nvim_buf_is_valid(buf) or not (is_left or buf == state.right.buf) then
		return -- not shown anymore
	end
	local side = (is_left and state.left or state.right).side
	local other = is_left and state.right or state.left
	local other_side, other_buf = other.side, other.buf
	local path = side.path
	vim.bo[buf].modified = false

	-- Don't overwrite what lazygit may have staged since we read it.
	local _, hash = get_index_entry(path)
	if (hash and get_text(hash) or "") ~= side.text then
		warn("the staged version changed in the meantime, please try again")
		side.text = nil -- makes sure it's shown again
		refresh({ only_files = true })
		return
	end

	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	local other_lines = vim.api.nvim_buf_get_lines(other_buf, 0, -1, false)
	local is_same = vim.deep_equal(lines, other_lines)
	local text

	if is_same and other_side.working_file and not vim.bo[other_buf].modified then
		-- Everything is staged. Let git do it, so that details we don't show, like
		-- the final newline and the file mode, are the same too.
		if git({ "add", "--", path }) then
			text = get_text(":0:" .. path)
		end
	elseif is_same and not other_side.working_file and path == other_side.path then
		-- Nothing is staged anymore.
		if git({ "reset", "--quiet", "--", path }) then
			text = other_side.text
		end
	else
		local is_new = side.text == ""
		local format_buf = is_new and other_side.working_file and other_buf or buf
		local fileformat = vim.bo[format_buf].fileformat
		local new_text = join_lines(lines, fileformat, is_new or vim.endswith(side.text, "\n"))
		if new_text == side.text or write_to_index(path, new_text) then
			text = new_text
		end
	end

	if text then
		side.text = text -- it's already on screen, so a refresh can leave it alone
		refresh({ only_files = true })
	end
end

function make_index_buffer(buf)
	-- "acwrite": :w calls our BufWriteCmd instead of writing a file.
	vim.bo[buf].buftype = "acwrite"
	vim.api.nvim_create_autocmd({ "BufWriteCmd", "InsertLeave" }, {
		buffer = buf,
		callback = function()
			save_index_buffer(buf)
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
					save_index_buffer(buf)
				end
			end)
		end,
	})
end

-- 5. Conflicts ---------------------------------------------------------------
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
	vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)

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
		return { path = file.path, label = name, text = join_lines(result, "unix", true) }
	end

	for _, conflict in ipairs(conflicts) do
		-- Follows the conflict while you edit. The gravity makes the mark keep
		-- covering whatever we replace the conflict with.
		conflict.mark = vim.api.nvim_buf_set_extmark(buf, namespace, conflict.first - 1, 0, {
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
		warn("no conflict under the cursor")
		return
	end

	local mark = vim.api.nvim_buf_get_extmark_by_id(view.buf, namespace, found.mark, { details = true })
	vim.api.nvim_buf_set_lines(view.buf, mark[1], mark[3].end_row, false, found[name])
	vim.api.nvim_buf_call(view.buf, function()
		vim.cmd("let &undolevels = &undolevels") -- makes each dp a separate undo step
	end)
end

function open_conflict(file)
	if file.is_unmergeable then
		show_message(file, "One side deleted or renamed this file, please resolve it in lazygit")
		return
	end

	local view = state.conflict_view
	local is_new = not view or not vim.api.nvim_buf_is_loaded(view.buf)
	if is_new then
		view = build_conflict_view(file, load_working_file(vim.fs.joinpath(state.root, file.path)))
	end
	if #view.conflicts == 0 then
		-- All resolved, but not staged yet: show what the merge changed for you.
		local left = { path = file.path, label = "HEAD", text = get_text("HEAD:" .. file.path) or "" }
		show_sides({ left = left, right = view.sides.merged }, true)
		return
	end

	state.conflict_view = view
	show_sides(view.sides, true)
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

-- 6. Actions -----------------------------------------------------------------
--
-- What you can do with git, besides staging. Everything a key can do is in this table,
-- the other functions here only help with that. The keys themselves are in get_keys().

local actions = {}

local function confirm(question)
	return vim.fn.confirm(question, "&Yes\n&No", 2) == 1
end

-- Opens a popup in the middle of the screen. Returns its window.
local function open_popup(buf, width, height, title, footer)
	vim.bo[buf].bufhidden = "wipe"
	return vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		row = math.max(math.floor((vim.o.lines - height) / 2) - 1, 0),
		col = math.max(math.floor((vim.o.columns - width) / 2), 0),
		width = math.min(width, vim.o.columns - 2),
		height = math.min(height, vim.o.lines - 4),
		style = "minimal",
		border = "rounded",
		title = " " .. title .. " ",
		footer = footer,
	})
end

-- These actions are about your uncommitted changes, so only do them when you see those.
local function is_uncommitted_shown()
	if state.commit ~= uncommitted then
		warn('select "Uncommitted changes" in the commits first')
	end
	return state.commit == uncommitted
end

-- Git is about to change files. Neovim would then have an older version of them, with
-- your changes on top. Returns whether there are files like that, and warns you.
local function warn_unsaved_buffers()
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		local name = vim.api.nvim_buf_get_name(buf)
		if vim.bo[buf].modified and vim.bo[buf].buftype == "" and vim.startswith(name, state.root .. "/") then
			warn("save " .. name:sub(#state.root + 2) .. " first")
			return true
		end
	end
	return false
end

-- Stages everything. If everything is staged already, unstages it.
function actions.toggle_all_staged()
	if not is_uncommitted_shown() then
		return
	end
	local unstaged, staged, conflicts = get_files()
	if #conflicts > 0 then
		warn("resolve the conflicts first") -- staging a file tells git it's resolved
		return
	elseif #unstaged + #staged == 0 then
		warn("there's nothing to stage")
		return
	elseif #unstaged > 0 and warn_unsaved_buffers() then
		return
	end
	-- The "." matters: "git reset" without a path also forgets that you're merging.
	git(#unstaged > 0 and { "add", "--all" } or { "reset", "--quiet", "--", "." })
	refresh({ only_files = true })
end

-- Returns the full path of a file that git keeps for itself, like "MERGE_HEAD", or nil
-- if it doesn't exist now.
local function get_git_file(name)
	local path = vim.trim(git({ "rev-parse", "--path-format=absolute", "--git-path", name }) or "")
	return vim.uv.fs_stat(path) and path
end

-- Some actions can't be done halfway a merge or revert. Returns whether you're in one,
-- and warns you.
local function warn_unfinished()
	local is_unfinished = get_git_file("MERGE_HEAD") or get_git_file("REVERT_HEAD") or #select(3, get_files()) > 0
	if is_unfinished then
		warn("finish the merge or revert first")
	end
	return is_unfinished
end

-- Runs a git command that changes something, without blocking Neovim. Not with git(): its
-- --literal-pathspecs also applies to commands that git runs itself, like your hooks, and
-- with it "stash" leaves untracked files behind. options has:
--   list, label   shown in the title of that list while it's running
--   stdin         optional
--   message       what to tell you afterwards, otherwise the last line of git's output
--   on_success    optional, runs before everything is refreshed
--   to_current_branch   optional, see refresh(). Only if it worked.
--   on_failure    optional, gets the error and the exit code. Returns true if you don't
--                 have to see the error.
--   command       optional, runs this instead of git with args
local function run_in_background(args, options)
	if state.running then
		warn("git is still busy: " .. state.running.label)
		return
	end
	state.running = options
	highlight_selected(options.list)

	local command = options.command or vim.list_extend({ "git" }, args)
	vim.system(command, {
		cwd = state.root,
		stdin = options.stdin,
		-- Git can't ask you for a password here. detach takes away its terminal, otherwise
		-- ssh would draw its question right through Neovim.
		detach = true,
		env = { GIT_TERMINAL_PROMPT = "0", LC_ALL = "C.UTF-8" },
	}, function(result)
		vim.schedule(function()
			state.running = nil
			local is_visible = state.tab == vim.api.nvim_get_current_tabpage()
			-- Which of the two has the reason depends on the command.
			local output = vim.trim(result.stderr .. "\n" .. result.stdout)
			if result.code == 0 and options.on_success then
				options.on_success()
			end
			if is_visible then -- in another tabpage it happens when you come back
				refresh({ to_current_branch = result.code == 0 and options.to_current_branch })
			end
			if result.code == 0 then
				local last_line = vim.trim(output:match("[^\n]*$"))
				notify(options.message or last_line ~= "" and last_line or "done")
			elseif not (is_visible and options.on_failure and options.on_failure(output, result.code)) then
				-- Without git's hints, those are about commands you'd type yourself.
				local lines = vim.tbl_filter(function(line)
					return not vim.startswith(line, "hint:")
				end, vim.split(output, "\n"))
				notify(vim.trim(table.concat(lines, "\n")), vim.log.levels.ERROR)
			end
		end)
	end)
end

local function run_commit(args, message)
	run_in_background(vim.list_extend({ "commit", "--file=-" }, args), {
		list = state.files,
		label = "committing…", -- your hooks can take a while
		message = "committed",
		stdin = message,
		on_success = function()
			state.commit_draft = nil
		end,
	})
end

-- Opens a popup to write a commit message, and calls on_done with it. Afterwards you're
-- back in the list you came from.
local function edit_message(title, message, on_done)
	local old_win = vim.api.nvim_get_current_win()
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(message, "\n"))
	local win = open_popup(buf, 76, 12, title, " <CR> in normal mode: save   q cancel ")
	vim.bo[buf].filetype = "gitcommit"

	local function close()
		vim.api.nvim_win_close(win, true)
		if is_open(old_win) then
			vim.api.nvim_set_current_win(old_win)
		end
	end
	vim.keymap.set("n", "q", close, { buffer = buf, nowait = true, desc = "Cancel" })
	vim.keymap.set("n", "<CR>", function()
		local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
		if text == "" then
			warn("the message is empty")
			return
		end
		close()
		on_done(text)
	end, { buffer = buf, nowait = true, desc = "Commit" })
	if message == "" then
		vim.cmd("startinsert")
	end
	return buf
end

-- During a merge, this also finishes the merge.
function actions.commit()
	if not is_uncommitted_shown() then
		return
	end
	local _, staged, conflicts = get_files()
	local is_merge = get_git_file("MERGE_HEAD")
	if #conflicts > 0 then
		warn("resolve the conflicts first")
		return
	elseif #staged == 0 and not is_merge then
		warn("nothing is staged")
		return
	end

	local message = state.commit_draft
	local prepared = not message and get_git_file("MERGE_MSG")
	if prepared then
		-- Git has already written a message, "Merge branch 'feature'". Without the
		-- comments: those are only left out if git opens the editor itself.
		local lines = vim.tbl_filter(function(line)
			return not vim.startswith(line, "#")
		end, vim.fn.readfile(prepared))
		message = vim.trim(table.concat(lines, "\n"))
	end
	local title = is_merge and "Finish the merge" or ("Commit %d staged file%s"):format(#staged, #staged == 1 and "" or "s")
	local buf = edit_message(title, message or "", function(text)
		run_commit({}, text)
	end)
	-- If you cancel, or a hook refuses it, you get your message back next time.
	vim.api.nvim_create_autocmd("BufWinLeave", {
		buffer = buf,
		callback = function()
			local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
			state.commit_draft = text ~= "" and text or nil
		end,
	})
end

-- Whether a remote branch has a commit, as of your last fetch.
local function is_pushed(revision)
	return git({ "for-each-ref", "--count=1", "--contains=" .. revision, "refs/remotes" }) ~= ""
end

-- Returns the whole message of a commit, or "" if there are no commits yet.
local function get_message(revision)
	local args = { "log", "--max-count=1", "--format=%B", "--no-show-signature", "--ignore-missing", revision, "--" }
	return vim.trim(git(args) or "")
end

-- Changes the message of the last commit, and adds what's staged to it.
function actions.amend()
	if not is_uncommitted_shown() then
		return
	end
	local _, staged = get_files()
	if warn_unfinished() then
		return
	end
	local message = get_message("HEAD")
	if message == "" then
		warn("there's no commit to amend yet")
		return
	end
	if is_pushed("HEAD") and not confirm("You've already pushed this commit. Amending it means you'll have to force push. Go on?") then
		return
	end
	local title = #staged == 0 and "Amend: only the message" or ("Amend: add %d staged file%s"):format(#staged, #staged == 1 and "" or "s")
	edit_message(title, message, function(text)
		run_commit({ "--amend" }, text)
	end)
end

-- Throws away the unstaged changes in the selected file.
function actions.discard()
	local list = state.files
	local file, line = get_selected(list)
	if not is_uncommitted_shown() or not file then
		return
	elseif file.conflicted then
		warn("this file has conflicts, resolve them or abort the merge")
		return
	elseif file.staged then
		warn("unstage it first")
		return
	elseif not file.status:match("[MDT?]") or vim.endswith(file.path, "/") then
		warn("can't discard this one, please do it in lazygit") -- "git add -N", or another repository
		return
	elseif has_unsaved_changes(file) then
		warn("save the file first")
		return
	end

	if file.status == "?" then
		if not confirm(("Delete %s? Git doesn't have a copy of it."):format(file.path)) then
			return
		end
		git({ "clean", "--force", "--quiet", "--", file.path })
	else
		if not confirm(("Discard the unstaged changes in %s?"):format(file.path)) then
			return
		end
		git({ "restore", "--worktree", "--", file.path })
	end
	local neighbour = list.items[line + 1] or list.items[line - 1]
	select_item(list, neighbour and neighbour.id)
	refresh()
end

function actions.stash()
	if not is_uncommitted_shown() then
		return
	end
	local unstaged, staged, conflicts = get_files()
	if #conflicts > 0 then
		warn("resolve the conflicts first")
		return
	elseif #unstaged + #staged == 0 then
		warn("there's nothing to stash")
		return
	elseif warn_unsaved_buffers() then
		return
	end
	vim.ui.input({ prompt = "Stash message (optional): " }, function(message)
		if not message then
			return -- cancelled
		end
		local args = { "stash", "push", "--quiet", "--include-untracked" }
		if vim.trim(message) ~= "" then
			vim.list_extend(args, { "--message", vim.trim(message) })
		end
		run_in_background(args, { list = state.files, label = "stashing…", message = "stashed" })
	end)
end

-- Aborts a merge, or a revert that has conflicts.
function actions.abort_merge()
	if not is_uncommitted_shown() then
		return
	end
	local command = get_git_file("MERGE_HEAD") and "merge" or get_git_file("REVERT_HEAD") and "revert"
	if not command then
		warn("there's no merge or revert to abort")
		return
	end
	if warn_unsaved_buffers() then
		return
	end
	if confirm("Abort the " .. command .. "? You'll lose the conflicts you've already resolved.") then
		run_in_background({ command, "--abort" }, { list = state.files, label = "aborting…", message = "aborted the " .. command })
	end
end

-- Returns the selected branch, or warns you and returns nil.
local function get_selected_branch()
	local branch = get_selected(state.branches)
	if branch and branch ~= stashes then
		return branch
	end
	warn("select a branch first")
end

function actions.switch_branch()
	local branch = get_selected_branch()
	if not branch then
		return
	elseif branch.is_current then
		warn("you're already on this branch")
		return
	elseif warn_unsaved_buffers() then
		return
	end

	-- Quiet: otherwise git counts how many commits you're ahead and behind, to tell you
	-- about it. That can take 0.2 s, and we do it in the background.
	local args = { "switch", "--quiet", branch.name }
	if state.branches.tab == "remote" then
		-- You can't be on a remote branch, only on a local one that follows it. Use that
		-- if you have it already.
		local local_name = branch.name:match("^[^/]+/(.*)")
		local has_local = vim.iter(get_branches("local")):any(function(other)
			return other.name == local_name
		end)
		args = { "switch", "--quiet", local_name }
		if not has_local then
			args = { "switch", "--quiet", "--track", branch.name }
		end
	end
	run_in_background(args, {
		list = state.branches,
		label = "switching…",
		message = "switched to " .. args[#args],
		to_current_branch = true,
	})
end

-- Makes a branch from a branch or commit and switches to it. from_name is what you see.
local function create_branch(from_name, from_id)
	vim.ui.input({ prompt = ("New branch from %s: "):format(from_name) }, function(name)
		name = vim.trim(name or "")
		if name == "" or warn_unsaved_buffers() then
			return
		end
		-- No tracking: otherwise a branch from origin/main would pull from that.
		run_in_background({ "switch", "--quiet", "--no-track", "--create", name, from_id }, {
			list = state.branches,
			label = "creating…",
			message = "created " .. name,
			to_current_branch = true,
		})
	end)
end

function actions.create_branch_from_branch()
	local branch = get_selected_branch()
	if branch then
		create_branch(branch.name, branch.id)
	end
end

-- Goes to the first conflict, if git stopped because of one. Returns whether it did.
local function go_to_conflicts()
	local _, _, conflicts = get_files()
	if #conflicts == 0 then
		return false
	end
	state.filters = {} -- they can hide your uncommitted changes
	refresh({ to_current_branch = true })
	select_item(state.files, conflicts[1].id)
	vim.api.nvim_set_current_win(state.files.win)
	show_selected(state.files)
	warn(("%d file%s with conflicts"):format(#conflicts, #conflicts == 1 and "" or "s"))
	return true
end

function actions.merge_branch()
	local branch = get_selected_branch()
	local current = get_current_branch()
	if not branch or not current then
		return
	elseif branch.is_current then
		warn("select another branch, it gets merged into the one you're on")
		return
	elseif warn_unsaved_buffers() or not confirm(("Merge %s into %s?"):format(branch.name, current.name)) then
		return
	end
	run_in_background({ "merge", "--no-edit", branch.id }, {
		list = state.branches,
		label = "merging…",
		to_current_branch = true,
		on_failure = go_to_conflicts,
	})
end

function actions.delete_branch()
	local branch = get_selected_branch()
	if not branch then
		return
	elseif state.branches.tab == "remote" then
		warn("this only deletes local branches")
		return
	elseif branch.is_current then
		warn("you're on this branch, switch to another one first")
		return
	elseif not confirm(("Delete the branch %s?"):format(branch.name)) then
		return
	end
	run_in_background({ "branch", "--delete", branch.name }, {
		list = state.branches,
		label = "deleting…",
		on_failure = function(reason)
			if not reason:find("not fully merged", 1, true) then
				return false
			end
			local question = "%s has commits that aren't merged, you'd lose those. Delete it anyway?"
			if confirm(question:format(branch.name)) then
				run_in_background({ "branch", "--delete", "--force", branch.name }, { list = state.branches, label = "deleting…" })
			end
			return true
		end,
	})
end

-- Pushes the branch you're on, whichever one is selected.
function actions.push()
	local current = get_current_branch()
	if not current or current.id == "HEAD" then
		warn("you're not on a branch")
		return
	end
	local options = { list = state.branches, label = "pushing…" }

	-- What it follows on the remote: "refs/remotes/origin/main", "origin", "refs/heads/main".
	local format = "--format=%(upstream)%00%(upstream:remotename)%00%(upstream:remoteref)"
	local info = vim.trim(git({ "for-each-ref", format, current.id }) or "")
	local upstream, remote, remote_ref = unpack(vim.split(info, "\0"))
	if upstream == "" then
		local remotes = vim.split(git({ "remote" }) or "", "\n", { trimempty = true })
		remote = vim.list_contains(remotes, "origin") and "origin" or remotes[1]
		if not remote then
			warn("this repository has no remote")
		elseif confirm(("%s isn't on a remote yet. Push it to %s?"):format(current.name, remote)) then
			run_in_background({ "push", "--set-upstream", remote, current.name }, options)
		end
		return
	end

	-- Commits on the remote that you don't have. Pushing would throw them away, so git
	-- refuses that. But it's what you want after changing a commit you had already pushed.
	-- If the remote branch is gone there are none, a normal push makes it again.
	local missing = ""
	if git({ "for-each-ref", upstream }) ~= "" then
		missing = vim.trim(git({ "log", "--format=  %h %an: %s", "--no-show-signature", "HEAD.." .. upstream, "--" }) or "")
	end
	if missing == "" then
		run_in_background({ "push" }, options)
		return
	end

	local commits = vim.split(missing, "\n")
	local question = ("%s has %d commit%s that you don't have:\n"):format(
		upstream:gsub("^refs/remotes/", ""),
		#commits,
		#commits == 1 and "" or "s"
	)
	for i = 1, math.min(#commits, 8) do
		question = question .. "  " .. vim.trim(commits[i]) .. "\n"
	end
	question = question .. (#commits > 8 and "  ...\n" or "")
	question = question .. "If those are older versions of your own commits, force push to replace them.\n"
	question = question .. "If they're new, say no and pull first. Force push?"
	if confirm(question) then
		-- with-lease: refuses if somebody has pushed since your last fetch. if-includes: also
		-- if you've fetched their commits, but never had them in your branch. The last
		-- argument makes sure that it's only about this branch, whatever your git config says.
		local args = { "push", "--force-with-lease", "--force-if-includes", remote, current.id .. ":" .. remote_ref }
		run_in_background(args, options)
	end
end

function actions.pull()
	if not warn_unsaved_buffers() then
		run_in_background({ "pull", "--ff-only" }, { list = state.branches, label = "pulling…" })
	end
end

function actions.fetch()
	run_in_background({ "fetch" }, { list = state.branches, label = "fetching…", message = "fetched" })
end

-- Returns the selected commit, or warns you and returns nil.
local function get_selected_commit()
	local commit = get_selected(state.commits)
	if commit and commit.hash and not commit.is_stash then
		return commit
	end
	warn("select a commit first")
end

-- Takes back the last commit, its changes are staged again.
function actions.undo_commit()
	local commit = get_selected_commit()
	if not commit then
		return
	elseif commit.hash ~= vim.trim(git({ "rev-parse", "HEAD" }) or "") then
		warn("you can only undo the last commit of the branch you're on")
		return
	elseif #commit.parents ~= 1 then
		warn("can't undo a merge or the very first commit")
		return
	elseif warn_unfinished() then
		return
	elseif is_pushed("HEAD") and not confirm("You've already pushed this commit. Undoing it means you'll have to force push. Go on?") then
		return
	end
	local message = get_message("HEAD")
	run_in_background({ "reset", "--soft", "HEAD~1" }, {
		list = state.commits,
		label = "undoing…",
		message = "undone: " .. commit.subject,
		on_success = function()
			state.commit_draft = state.commit_draft or message -- for when you commit it again
		end,
		to_current_branch = true,
	})
end

-- Whether a commit is part of the branch you're on. Warns you if it isn't.
local function check_on_branch(commit)
	local is_on_branch = vim.trim(git({ "rev-list", "--count", commit.hash, "--not", "HEAD" }) or "") == "0"
	if not is_on_branch then
		warn("this commit isn't on the branch you're on")
	end
	return is_on_branch
end

-- For reword_commit(). A commit can't be changed, only replaced by a new one. And since
-- each commit has the hash of the one before it, all later ones have to be replaced too.
-- This makes those new commits with exactly the same contents, and then moves the branch
-- to the last one. So unlike with "git rebase", nothing happens to your files, what's
-- staged stays staged, and there can't be conflicts.
-- $1 is the commit, $2 the last one of the branch. The new message comes from stdin.
local reword_script = [[
	new=$(mktemp -d) || exit 1 # has a file for each replaced commit, with its new hash
	trap 'rm -rf "$new"' EXIT
	cat > "$new/message"
	# These aren't valid anymore for the new commits. They can go on on the next lines, those
	# start with a space.
	signatures='/^gpgsig/d
		/^mergetag/d
		/^ /d'

	# A commit is some lines like "parent <hash>" and "author ...", an empty line, and then
	# the message.
	{
		git cat-file commit "$1" | sed -n "/^\$/q
			$signatures
			/^encoding/d
			p"
		echo
		cat "$new/message"
	} | git hash-object -t commit -w --stdin > "$new/$1" || exit 1

	for commit in $(git rev-list --reverse --topo-order --ancestry-path "$1..$2"); do
		edits=$signatures
		for parent in $(git rev-parse "$commit^@"); do
			if [ -f "$new/$parent" ]; then
				edits="$edits
					s/^parent $parent\$/parent $(cat "$new/$parent")/"
			fi
		done
		git cat-file commit "$commit" | sed "1,/^\$/{
			$edits
		}" | git hash-object -t commit -w --stdin > "$new/$commit" || exit 1
	done

	# Only if the branch hasn't changed in the meantime.
	git update-ref -m "reword $1" HEAD "$(cat "$new/$2")" "$2"
]]

-- Changes the message of the selected commit.
function actions.reword_commit()
	local commit = get_selected_commit()
	if not commit or warn_unfinished() or not check_on_branch(commit) then
		return
	elseif vim.trim(git({ "config", "--type=bool", "--default=false", "commit.gpgsign" }) or "") == "true" then
		warn("you sign your commits, please do this in lazygit so they're signed again")
		return
	end
	local head = vim.trim(git({ "rev-parse", "HEAD" }) or "")
	local question = "You've already pushed this commit. Changing it means you'll have to force push. Go on?"
	if is_pushed(commit.hash) and not confirm(question) then
		return
	end
	local old_message = get_message(commit.hash)
	edit_message("Message of " .. commit.id, old_message, function(message)
		if message == old_message then
			return
		end
		run_in_background({}, {
			command = { "sh", "-c", reword_script, "sh", commit.hash, head },
			stdin = message .. "\n",
			list = state.commits,
			label = "rewording…",
			message = "changed the message",
		})
	end)
end

-- For fix_commit(). First makes a separate "fixup!" commit, then lets git combine it with
-- the commit it's for ($1). $2 is where the rebase starts. If that doesn't work, both
-- steps are taken back. Rebase wants to open its list of steps in an editor, "true" is a
-- program that does nothing.
local fixup_script = [[
	git commit --quiet --fixup="$1" || exit 1
	GIT_SEQUENCE_EDITOR=true git rebase --quiet --interactive --autosquash --autostash "$2" && exit 0
	git rebase --abort
	git reset --quiet --soft HEAD~1
	exit 2
]]

-- Adds what's staged to the selected commit.
function actions.fix_commit()
	local commit = get_selected_commit()
	if not commit then
		return
	end
	local _, staged = get_files()
	if warn_unfinished() then
		return
	elseif #staged == 0 then
		warn("nothing is staged")
		return
	elseif not check_on_branch(commit) then
		return
	elseif #commit.parents > 1 or git({ "rev-list", "--merges", "--max-count=1", commit.hash .. "..HEAD" }) ~= "" then
		warn("there's a merge in between, please do this one in lazygit")
		return
	elseif warn_unsaved_buffers() then
		return
	end

	local question = ('Add %d staged file%s to "%s"?'):format(#staged, #staged == 1 and "" or "s", commit.subject)
	if is_pushed(commit.hash) then
		question = question .. "\nYou've already pushed this commit, so you'll have to force push."
	end
	if not confirm(question) then
		return
	end
	local start = commit.parents[1] or "--root"
	run_in_background({}, {
		command = { "sh", "-c", fixup_script, "sh", commit.hash, start },
		list = state.commits,
		label = "fixing up…",
		message = "added to: " .. commit.subject,
		to_current_branch = true,
		on_failure = function(_, code)
			if code == 2 then
				warn("this conflicts with a later commit, so nothing was changed")
			end
			return code == 2
		end,
	})
end

-- Makes a new commit that does the opposite of the selected one.
function actions.revert_commit()
	local commit = get_selected_commit()
	if not commit or warn_unsaved_buffers() or not confirm(('Revert "%s"?'):format(commit.subject)) then
		return
	end
	local args = { "revert", "--no-edit", commit.hash }
	if #commit.parents > 1 then
		vim.list_extend(args, { "--mainline", "1" }) -- take back what the merge brought in
	end
	run_in_background(args, {
		list = state.commits,
		label = "reverting…",
		message = "reverted: " .. commit.subject,
		to_current_branch = true,
		on_failure = go_to_conflicts,
	})
end

function actions.create_branch_from_commit()
	local commit = get_selected_commit()
	if commit then
		create_branch(commit.id, commit.hash)
	end
end

-- Returns the selected stash, or warns you and returns nil.
local function get_selected_stash()
	local stash = get_selected(state.commits)
	if not stash or not stash.is_stash then
		warn('select a stash first, they\'re under "Stashes" in the branches')
		return
	end
	-- Git only knows stashes by their number, and that changes if you drop another one, in
	-- lazygit for example.
	if vim.trim(git({ "rev-parse", stash.name }) or "") ~= stash.hash then
		warn("your stashes have changed, please try again")
		refresh()
		return
	end
	return stash
end

-- Puts back the changes in the selected stash. command is "apply" or "pop", which also
-- removes the stash. If there are conflicts, git always keeps it.
local function restore_stash(command)
	local stash = get_selected_stash()
	if not stash or warn_unsaved_buffers() then
		return
	end
	local options = {
		list = state.commits,
		label = "restoring…",
		message = (command == "pop" and "popped: " or "applied: ") .. stash.subject,
		to_current_branch = true,
	}
	options.on_failure = function(reason)
		-- What was staged can't be staged again, so then restore everything as unstaged.
		if reason:find("without --index", 1, true) then
			options.on_failure = go_to_conflicts
			run_in_background({ "stash", command, "--quiet", stash.name }, options)
			return true
		end
		return go_to_conflicts()
	end
	run_in_background({ "stash", command, "--quiet", "--index", stash.name }, options)
end

function actions.apply_stash()
	restore_stash("apply")
end

function actions.pop_stash()
	restore_stash("pop")
end

function actions.drop_stash()
	local stash = get_selected_stash()
	if stash and confirm(('Drop the stash "%s"? You can\'t get it back.'):format(stash.subject)) then
		run_in_background({ "stash", "drop", "--quiet", stash.name }, {
			list = state.commits,
			label = "dropping…",
			message = "dropped: " .. stash.subject,
		})
	end
end

-- 7. Modes -------------------------------------------------------------------
--
-- The lists have two modes. In navigation mode, single keys do things. In text mode
-- they're normal buffers, for moving around in the text and copying from it.
--   i        navigation -> text mode, and back
--   <Esc>    text -> navigation mode
--
-- The diff always has normal keys, except:
--   <Esc>    back to the list you came from
--   q        closes the view, only in navigation mode

-- Moves to the next list (step = 1) or the previous one (step = -1).
local function move_to_list(step)
	local lists = get_lists()
	for i, list in ipairs(lists) do
		if list == get_current_list() then
			local next_index = (i - 1 + step) % #lists + 1 -- wraps around
			vim.api.nvim_set_current_win(lists[next_index].win)
			return
		end
	end
end

-- Switches between local and remote branches.
local function switch_branches_tab()
	local list = state.branches
	local selected = get_selected(list)
	if selected then
		-- For the branch you're on we remember nothing: if you've switched to another
		-- one by the time you come back, that's the one to select.
		list.selected_ids[list.tab] = not selected.is_current and selected.id or nil
	end

	local new_tab = list.tab == "local" and "remote" or "local"
	list.tab = new_tab
	render_from_top(list)
	if list.tab ~= new_tab then
		notify("there are no remote branches")
	end

	if not select_item(list, list.selected_ids[list.tab]) and list.tab == "local" then
		local current = get_current_branch()
		select_item(list, current and current.id)
	end
	scroll_to_top(list)
	show_selected(list)
end

-- Switches between the commits of one branch and the graph of all of them. Stays on the
-- same commit if it's in both.
local function switch_commits_tab()
	local list = state.commits
	if list.hides_tabs then
		return
	end
	local selected = get_selected(list)
	list.tab = list.tab == "branch" and "graph" or "branch"
	render_from_top(list)
	select_commit(selected and selected.id)
	show_selected(list)
end

-- Changes the filters and updates everything. filters is like state.filters.
local function set_filters(filters)
	if vim.deep_equal(filters, state.filters) then
		return
	end
	state.filters = filters
	if next(filters) and state.branch == stashes then
		-- Filters are for commits, so go to the branch you're on.
		state.branch = get_current_branch()
		select_item(state.branches, state.branch and state.branch.id)
	end

	-- Stay on the same commit if we can.
	local old_id = state.commit.id
	render_from_top(state.commits)
	select_commit(old_id)
	show_commit()
	select_filtered_file()
	show_selected_file()
end

-- Returns a copy of the filters with one of them changed. An empty value removes it.
local function with_filter(key, value)
	local filters = vim.deepcopy(state.filters)
	filters[key] = value ~= "" and value or nil
	return filters
end

-- Shows the commits that changed the selected file.
local function show_history()
	local file = get_selected(state.files)
	if file then
		set_filters(with_filter("file", file.path))
		vim.api.nvim_set_current_win(state.commits.win)
	end
end

-- Asks for the value of a filter. on_done is called after it's changed.
local function edit_filter(field, on_done)
	local default = state.filters[field.key]
	if field.key == "file" and not default then
		local selected = get_selected(state.files)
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
		set_filters(with_filter(field.key, value))
		on_done()
	end)
end

-- Opens a popup with all filters.
local function open_filters()
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	local win = vim.api.nvim_open_win(buf, true, {
		relative = "win",
		win = state.commits.win,
		row = 1,
		col = 2,
		width = 48,
		height = #filter_fields,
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
		for _, field in ipairs(filter_fields) do
			table.insert(lines, (" %-8s %s"):format(field.label, state.filters[field.key] or "-"))
		end
		vim.bo[buf].modifiable = true
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		vim.bo[buf].modifiable = false
	end
	local function get_field()
		return filter_fields[vim.api.nvim_win_get_cursor(win)[1]]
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
		set_filters(with_filter(get_field().key, nil))
		render()
	end)
	map("X", function()
		set_filters({})
		render()
	end)
	map("q", close)
	map("<Esc>", close)
	map("f", close)
	render()
end

local restore_sizes -- defined in "Tab and windows"

-- Makes the lists half as wide as the screen, or as wide as they were before.
local function toggle_wide_lists()
	if state.narrow_width then
		state.lists_width, state.narrow_width = state.narrow_width, nil
	else
		state.narrow_width = vim.api.nvim_win_get_width(state.files.win)
		state.lists_width = math.floor(vim.o.columns / 2)
	end
	restore_sizes()
end

local set_text_mode -- defined below, one of the keys needs it
local open_help -- the same

-- Returns the keys of a list in navigation mode: its own, and those that all lists have.
-- The menu shows the same tables, so a new action only has to be added here. Each is
-- { keys = {...}, desc = "...", command = "git ...", run = function }. command is only
-- for the menu, and only there if the key runs a git command. So is is_for_stash: the
-- commits list has stashes or commits, and the menu shows the keys for what's in it now.
local function get_keys(list)
	local own = {
		files = {
			{ keys = { "s", "<Space>" }, desc = "Stage or unstage the file", command = "git add / git reset", run = toggle_staged },
			{ keys = { "a" }, desc = "Stage all files, or unstage all", command = "git add --all", run = actions.toggle_all_staged },
			{ keys = { "c" }, desc = "Commit what's staged, or finish a merge", command = "git commit", run = actions.commit },
			{ keys = { "A" }, desc = "Amend the last commit", command = "git commit --amend", run = actions.amend },
			{ keys = { "d" }, desc = "Discard the changes in the file", command = "git restore / git clean", run = actions.discard },
			{ keys = { "S" }, desc = "Stash all changes", command = "git stash push", run = actions.stash },
			{ keys = { "M" }, desc = "Abort the merge or revert", command = "git merge --abort", run = actions.abort_merge },
			{ keys = { "H" }, desc = "Filter the commits on this file", run = show_history },
		},
		commits = {
			{ keys = { "u" }, desc = "Undo the last commit, keep its changes", command = "git reset --soft HEAD~1", run = actions.undo_commit },
			{ keys = { "F" }, desc = "Fixup: add what's staged to this commit", command = "git commit --fixup", run = actions.fix_commit },
			{ keys = { "e" }, desc = "Edit the message of the commit", run = actions.reword_commit },
			{ keys = { "r" }, desc = "Revert the commit", command = "git revert", run = actions.revert_commit },
			{ keys = { "n" }, desc = "New branch from this commit", command = "git switch --create", run = actions.create_branch_from_commit },
			{ keys = { "<Tab>" }, desc = "Show one branch or the graph", run = switch_commits_tab },
			{ keys = { "s", "<Space>" }, desc = "Apply the stash", command = "git stash apply", run = actions.apply_stash, is_for_stash = true },
			{ keys = { "p" }, desc = "Pop: apply it, then drop it", command = "git stash pop", run = actions.pop_stash, is_for_stash = true },
			{ keys = { "d" }, desc = "Drop the stash", command = "git stash drop", run = actions.drop_stash, is_for_stash = true },
		},
		branches = {
			{ keys = { "s", "<Space>" }, desc = "Switch to the branch", command = "git switch", run = actions.switch_branch },
			{ keys = { "n" }, desc = "New branch from this one", command = "git switch --create", run = actions.create_branch_from_branch },
			{ keys = { "m" }, desc = "Merge it into the branch you're on", command = "git merge", run = actions.merge_branch },
			{ keys = { "d" }, desc = "Delete the branch", command = "git branch --delete", run = actions.delete_branch },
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
			desc = "Go to its commits, files or diff",
			run = function()
				enter_selected(list)
			end,
		},
		{ keys = { "f" }, desc = "Filter the commits", run = open_filters },
		{
			keys = { "<BS>" },
			desc = "Clear all filters",
			run = function()
				set_filters({})
			end,
		},
		{ keys = { "w" }, desc = "Widen the lists, or make them narrow", run = toggle_wide_lists },
		{ keys = { "R" }, desc = "Refresh", run = refresh },
		{
			keys = { "i" },
			desc = "Text mode, <Esc> goes back",
			run = function()
				set_text_mode(true)
			end,
		},
		{
			keys = { "?" },
			desc = "This menu",
			run = function()
				open_help(list)
			end,
		},
		{ keys = { "q" }, desc = "Close", run = M.close_ui },
	}
	return own[list.name], common
end

-- Opens the menu with all keys of a list. The list's own keys also work in there.
function open_help(list)
	local own, common = get_keys(list)
	local lines, entries, headings, commands = {}, {}, {}, {}
	local function add_section(title, section)
		table.insert(lines, title)
		table.insert(headings, #lines)
		for _, entry in ipairs(section) do
			local text = ("  %-12s %-42s"):format(table.concat(entry.keys, " "), entry.desc)
			if entry.command then
				table.insert(commands, { line = #lines, col = #text })
				text = text .. entry.command
			end
			table.insert(lines, text)
			entries[#lines] = entry
		end
	end
	local has_stashes = list == state.commits and state.branch == stashes
	own = vim.tbl_filter(function(entry)
		return (entry.is_for_stash or false) == has_stashes
	end, own)
	add_section(has_stashes and "Stashes" or list.name:gsub("^%l", string.upper), own)
	table.insert(lines, "")
	add_section("All lists", common)

	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	for _, line in ipairs(headings) do
		vim.api.nvim_buf_set_extmark(buf, namespace, line - 1, 0, { line_hl_group = "Title" })
	end
	for _, command in ipairs(commands) do
		vim.api.nvim_buf_set_extmark(buf, namespace, command.line, command.col, {
			end_col = #lines[command.line + 1],
			hl_group = "Comment",
		})
	end
	local win = open_popup(buf, 84, #lines, "Keys", " press a key, or <CR> on a line   q close ")
	vim.wo[win][0].cursorline = true
	vim.wo[win][0].wrap = false
	vim.api.nvim_win_set_cursor(win, { 2, 0 })

	local function close()
		vim.api.nvim_win_close(win, true)
		vim.api.nvim_set_current_win(list.win)
	end
	local function map(key, action)
		vim.keymap.set("n", key, action, { buffer = buf, nowait = true })
	end
	for _, entry in ipairs(own) do
		for _, key in ipairs(entry.keys) do
			map(key, function()
				close()
				entry.run()
			end)
		end
	end
	map("<CR>", function()
		local entry = entries[vim.api.nvim_win_get_cursor(win)[1]]
		if entry then
			close()
			entry.run()
		end
	end)
	for _, key in ipairs({ "q", "?", "<Esc>" }) do
		map(key, close)
	end
end

-- Sets the keys of a list for the current mode.
local function update_keys(list)
	local own, common = get_keys(list)
	for _, entry in ipairs(vim.list_extend(own, common)) do
		for _, key in ipairs(entry.keys) do
			if state.is_text_mode then
				pcall(vim.keymap.del, "n", key, { buffer = list.buf })
			else
				-- nowait: don't wait for longer mappings that start with the same key.
				local options = { buffer = list.buf, desc = entry.desc }
				options.nowait = key ~= "<Space>" or is_space_instant
				vim.keymap.set("n", key, entry.run, options)
			end
		end
	end

	if state.is_text_mode then
		for _, key in ipairs({ "i", "<Esc>" }) do
			vim.keymap.set("n", key, function()
				set_text_mode(false)
			end, { buffer = list.buf, desc = "Back to navigation mode", nowait = true })
		end
	else
		pcall(vim.keymap.del, "n", "<Esc>", { buffer = list.buf })
	end
end

-- Returns the diff pane you're in, or nil. Also nil if something else was opened in
-- it, restore_layout() is about to move that elsewhere.
local function get_current_pane()
	local win = vim.api.nvim_get_current_win()
	for _, pane in ipairs(get_panes()) do
		if pane.win == win and pane.buf == vim.api.nvim_win_get_buf(win) then
			return pane
		end
	end
end

-- Gives the diff pane you're in its extra keys, and removes them from the one you
-- left. We can't just leave them there: one of the panes shows your real file, and
-- in your other tabpages that should have its normal keys.
local function update_pane_keys()
	local old = state.pane_keys
	if old and vim.api.nvim_buf_is_valid(old.buf) then
		for key, replaced in pairs(old.replaced) do
			pcall(vim.keymap.del, "n", key, { buffer = old.buf })
			if replaced.buffer == 1 then -- the buffer had its own mapping for this key
				vim.api.nvim_buf_call(old.buf, function()
					vim.fn.mapset("n", false, replaced)
				end)
			end
		end
	end
	state.pane_keys = nil

	local pane = get_current_pane()
	if not pane then
		return
	end
	local keys = { ["<Esc>"] = { M.toggle_ui, "Back to the list" } }
	if not state.is_text_mode then
		keys.q = { M.close_ui, "Close" }
	end
	state.pane_keys = { buf = pane.buf, replaced = {} }
	for key, entry in pairs(keys) do
		state.pane_keys.replaced[key] = vim.fn.maparg(key, "n", false, true)
		vim.keymap.set("n", key, entry[1], { buffer = pane.buf, desc = entry[2], nowait = true })
	end
end

-- Runs when you enter a window, or when the diff shows something else.
function update_panes()
	update_pane_keys()
	local current_win = vim.api.nvim_get_current_win()
	for _, pane in ipairs(get_panes()) do
		if pane.side and is_open(pane.win) and vim.api.nvim_win_get_buf(pane.win) == pane.buf then
			set_winbar(pane.win, get_side_title(pane.side), pane.win == current_win and get_mode_label() or nil)
		end
	end
end

function set_text_mode(is_text_mode)
	state.is_text_mode = is_text_mode
	for _, list in ipairs(get_lists()) do
		update_keys(list)
		if not is_text_mode then
			-- Back to the start of the line, and onto an item.
			local line = vim.api.nvim_win_get_cursor(list.win)[1]
			vim.api.nvim_win_set_cursor(list.win, { line, 0 })
			select_closest(list, false)
		end
		highlight_selected(list)
	end
end

-- 8. Tab and windows ---------------------------------------------------------

local function open_list(list, position, selected_id)
	-- Unlisted scratch buffer, deleted once its window closes.
	list.buf = vim.api.nvim_create_buf(false, true)
	vim.bo[list.buf].bufhidden = "wipe"
	-- The name lets us recognise it in a saved session, see remove_leftovers().
	vim.api.nvim_buf_set_name(list.buf, "gitview://" .. list.name)

	update_keys(list)

	list.win = vim.api.nvim_open_win(list.buf, false, position)
	list.shown = nil -- the new buffer is still empty
	local options = vim.wo[list.win][0] -- [0]: only for this buffer in this window
	options.number = false
	options.relativenumber = false
	options.signcolumn = "no"
	options.wrap = false
	options.foldmethod = "manual"
	options.cursorline = false -- see highlight_selected()
	if vim.o.laststatus ~= 3 then
		-- Neovim can't hide the status line of one window, so draw a separator there.
		-- With laststatus=3 there's one for the whole screen, that one is yours.
		options.statusline = "%#WinSeparator#%{repeat('─', winwidth(0))}"
	end
	options.winfixwidth = true
	options.winfixheight = list ~= state.files
	options.winfixbuf = true

	list.render()
	if not select_item(list, selected_id) then
		select_closest(list, false)
	end

	vim.api.nvim_create_autocmd("CursorMoved", {
		buffer = list.buf,
		callback = function()
			skip_titles(list)
			preview_selected(list)
		end,
	})
end

-- Opens the lists that aren't open: files at the top, then commits, then branches.
local function ensure_lists()
	local files, commits, branches = state.files, state.commits, state.branches
	if not is_open(files.win) then
		local position = { split = "left", win = -1, width = state.lists_width }
		for _, below in ipairs({ branches, commits }) do
			if is_open(below.win) then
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
	if not is_open(commits.win) then
		open_list(commits, { split = "below", win = files.win }, state.commit.id)
	end
	if not is_open(branches.win) then
		open_list(branches, { split = "below", win = commits.win }, state.branch and state.branch.id)
	end
end

-- Gives the panes the sizes you last gave them.
function restore_sizes()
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

	for _, list in ipairs(get_lists()) do
		scroll_to_top(list)
	end
end

local function open_ui()
	state.root = vim.fs.root(0, ".git")
	if not state.root then
		warn("not in a git repository")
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
	state.commit_limit = first_commit_limit
	state.branch = get_current_branch()
	state.commit = uncommitted
	state.filters = {}

	ensure_lists()
	vim.api.nvim_set_current_win(state.files.win)
	show_selected(state.files)
	restore_sizes()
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
		warn("can't close the last tabpage")
		return
	end
	list_unsaved_files()
	stop_helpers()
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
local function close_before_exit()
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
local function remove_leftovers()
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

-- 9. Keeping the layout ------------------------------------------------------
--
-- Neovim can't forbid closing a window or opening a file in it, so we put
-- things back right after it happened.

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

local function restore_layout()
	local in_our_tab = state.tab == vim.api.nvim_get_current_tabpage()
	if not in_our_tab or state.is_changing_windows or vim.fn.getcmdwintype() ~= "" then
		return
	end

	local lists_open = is_open(state.files.win) and is_open(state.commits.win) and is_open(state.branches.win)
	local all_open = lists_open and are_panes_open()
	if all_open and is_diff_intact() then
		state.lists_width = vim.api.nvim_win_get_width(state.files.win)
		state.commits.height = vim.api.nvim_win_get_height(state.commits.win)
		state.branches.height = vim.api.nvim_win_get_height(state.branches.win)
		return
	end

	-- Was another file opened in the diff? Then that's where you want to go.
	local new_win = nil
	for _, pane in ipairs(get_panes()) do
		if is_open(pane.win) and vim.api.nvim_win_get_buf(pane.win) ~= pane.buf then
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
		show_file(state.shown_file)
	else
		clear_diff()
	end
	if not all_open then
		restore_sizes()
	end

	vim.api.nvim_set_current_win(new_win or state.active_list.win)
end

-- Runs when something may have changed behind our back.
local function auto_refresh()
	local in_our_tab = state.tab == vim.api.nvim_get_current_tabpage()
	if not in_our_tab or state.is_changing_windows or vim.fn.getcmdwintype() ~= "" then
		return
	end
	restore_layout() -- a window may have been closed from another tabpage
	refresh()
end

-- 10. Public API -------------------------------------------------------------

-- Opens the view, goes back to the list you were in, or closes the view from a list.
function M.toggle_ui()
	if not state.tab or not vim.api.nvim_tabpage_is_valid(state.tab) then
		open_ui()
	elseif state.tab ~= vim.api.nvim_get_current_tabpage() then
		vim.api.nvim_set_current_tabpage(state.tab)
	elseif not get_current_list() and is_open(state.active_list.win) then
		vim.api.nvim_set_current_win(state.active_list.win)
	else
		M.close_ui()
	end
end

-- Opens the view with the history of the file you're in.
function M.file_history()
	local is_open_here = state.tab == vim.api.nvim_get_current_tabpage()
	local name = vim.api.nvim_buf_get_name(0)
	local is_file = name ~= "" and vim.bo.buftype == ""
	local root = vim.fs.root(0, ".git")
	local path = is_file and root and vim.fs.relpath(root, vim.fs.normalize(name)) or nil
	if is_open_here and not path and state.shown_file then
		path = state.shown_file.path -- you're in a list, or in a side of the diff that isn't a file
	end
	if not path then
		warn("this isn't a file in a git repository")
		return
	end

	if state.tab and vim.api.nvim_tabpage_is_valid(state.tab) and not is_open_here then
		if state.root == root then
			vim.api.nvim_set_current_tabpage(state.tab)
		else
			M.close_ui() -- it shows another repository
		end
	end
	if not state.tab or not vim.api.nvim_tabpage_is_valid(state.tab) then
		open_ui()
	end
	set_filters(with_filter("file", path))
	vim.api.nvim_set_current_win(state.commits.win)
end

function M.setup()
	local group = vim.api.nvim_create_augroup("gitview", { clear = true })
	vim.api.nvim_set_decoration_provider(namespace, {
		-- For each window: returns whether to call on_line for its lines.
		on_win = function(_, win)
			return state.tab ~= nil and vim.iter(get_lists()):any(function(list)
				return list.win == win and list.highlights ~= nil
			end)
		end,
		on_line = function(_, win, _, row)
			for _, list in ipairs(get_lists()) do
				if list.win == win then
					draw_highlights(list, row + 1)
				end
			end
		end,
	})
	-- "default": your own colours for these groups win.
	vim.api.nvim_set_hl(0, "GitviewSelected", { link = "Visual", default = true })
	vim.api.nvim_set_hl(0, "GitviewActive", { link = "PmenuSel", default = true })
	vim.api.nvim_set_hl(0, "GitviewTitle", { link = "Title", default = true })
	-- 1 is for the main branch, the others take turns.
	for i, group in ipairs({ "DiagnosticInfo", "DiagnosticOk", "DiagnosticWarn", "DiagnosticError", "DiagnosticHint" }) do
		vim.api.nvim_set_hl(0, "GitviewGraph" .. i, { link = group, default = true })
	end
	vim.api.nvim_set_hl(0, "GitviewCurrentRef", { link = "DiagnosticOk", default = true })
	vim.api.nvim_set_hl(0, "GitviewLocalRef", { link = "Function", default = true })
	vim.api.nvim_set_hl(0, "GitviewRemoteRef", { link = "DiagnosticWarn", default = true })
	vim.api.nvim_set_hl(0, "GitviewMergedRef", { link = "LineNr", default = true })
	vim.api.nvim_set_hl(0, "GitviewTagRef", { link = "Comment", default = true })
	vim.api.nvim_set_hl(0, "GitviewDimmed", { link = "NonText", default = true })
	vim.api.nvim_set_hl(0, "GitviewFilter", { link = "WarningMsg", default = true })
	vim.api.nvim_set_hl(0, "GitviewTab", { link = "TabLine", default = true })
	vim.api.nvim_set_hl(0, "GitviewActiveTab", { link = "TabLineSel", default = true })
	vim.api.nvim_set_hl(0, "GitviewNavMode", { link = "Comment", default = true })
	vim.api.nvim_set_hl(0, "GitviewTextMode", { link = "IncSearch", default = true })

	vim.api.nvim_create_autocmd({
		"WinEnter", -- another list may be the active one now
		"WinScrolled", -- another section may be at the top now
	}, {
		group = group,
		callback = function()
			update_panes() -- also when you leave our tabpage, to remove the keys
			if state.tab ~= vim.api.nvim_get_current_tabpage() then
				return
			end
			for _, list in ipairs(get_lists()) do
				if is_open(list.win) then
					highlight_selected(list)
				end
			end
		end,
	})

	-- Both callbacks are scheduled: files opened inside an autocommand get no
	-- filetype, and "go to definition" still has to move the cursor.
	vim.api.nvim_create_autocmd({ "WinClosed", "BufEnter", "WinResized" }, {
		group = group,
		callback = function()
			vim.schedule(restore_layout)
		end,
	})

	-- Not ExitPre: closing the current window there cancels quitting.
	vim.api.nvim_create_autocmd("VimLeavePre", { group = group, callback = close_before_exit })
	vim.api.nvim_create_autocmd("SessionLoadPost", {
		group = group,
		callback = function()
			vim.schedule(remove_leftovers) -- once the session is completely loaded
		end,
	})

	-- The file was read again, so its conflicts may be different now.
	vim.api.nvim_create_autocmd("BufReadPost", {
		group = group,
		callback = function(args)
			if state.conflict_view and state.conflict_view.buf == args.buf then
				state.conflict_view = nil
			end
		end,
	})

	vim.api.nvim_create_autocmd({
		"BufWritePost", -- you saved a file
		"FocusGained", -- you came back from another window
		"VimResume", -- you came back with fg
		"TermClose", -- a program in a Neovim terminal exited
		"TabEnter", -- you came back from another tabpage
	}, {
		group = group,
		callback = function()
			vim.schedule(auto_refresh)
		end,
	})
end

return M
