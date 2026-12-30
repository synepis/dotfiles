-- What we ask git, and how to read its answers. Nothing here changes anything, except
-- write_to_index(). For the commands that do, see actions.lua.

local config = require("custom.gitview.config")
local state = require("custom.gitview.state")
local run = require("custom.gitview.run")

local M = {}

-- What we ask "git log" for, see parse_commits(). %x00 can't be part of a name.
local commit_format = "--format=%h%x00%H%x00%P%x00%cn%x00%an%x00%cd%x00"
local commit_date_format = "--date=format-local:%Y-%m-%d %H:%M"

-- Identifies a file across refreshes.
function M.get_file_id(path, staged)
	return (staged and "staged:" or "unstaged:") .. path
end

-- Returns your uncommitted changes, as three lists (unstaged, staged, conflicts) of
-- { id = ..., status = "M", path = "lua/foo.lua", staged = false }.
-- Renamed and copied files also have an old_path.
-- Files with conflicts have conflicted = true. If one side deleted or renamed the
-- file, there's nothing to compare: then they have is_unmergeable = true too.
-- Staged files also have head_hash and staged_hash, unstaged ones only staged_hash: the
-- names git gave to the contents of those versions, for get_text().
function M.get_files()
	local unstaged, staged, conflicts = {}, {}, {}
	local output = run.git({ "status", "--porcelain=v2", "-z", "--untracked-files=all" })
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

		-- <submodule> is "N..." for a normal file, and starts with "S" for a submodule.
		local is_submodule = kind:match("[12]") and rest:match("^%S+ S") ~= nil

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
			file.id = M.get_file_id(path, true)
			file.old_path = staged_rename and old_path
			file.is_submodule = is_submodule
			table.insert(staged, file)
		end
		if not conflicted and y ~= " " then
			local file = { status = y, path = path, staged = false, staged_hash = staged_hash }
			file.id = M.get_file_id(path, false)
			file.old_path = unstaged_rename and old_path
			file.is_submodule = is_submodule
			table.insert(unstaged, file)
		end
		i = i + 1
	end

	return unstaged, staged, conflicts
end

-- Returns the exact contents of one version of a file, or nil if git failed.
-- "HEAD:path" is the last commit, ":0:path" is the staged version, and
-- "a1b2c3d^:path" is the version before commit a1b2c3d. A full hash works too.
function M.get_text(version)
	-- The fast way isn't for the staged version or HEAD: those change, and a git process
	-- that keeps running may not notice.
	local is_hash = version:match("^%x+$") and #version >= 40
	if (is_hash or version:match("^%x+%^?:")) and not version:find("\n") then
		local output = run.ask_git({ "cat-file", "--batch" }, version)
		-- The answer is "<hash> blob <size>", a newline, the text and another newline.
		local _, header_end = (output or ""):find("^%x+ blob %d+\n")
		if header_end then
			return output:sub(header_end + 1, -2)
		end
	end
	return run.git({ "cat-file", "blob", version })
end

-- Returns the mode ("100644") and hash of a file's staged version, or nil if
-- it isn't in the index.
function M.get_index_entry(path)
	local output = run.git({ "ls-files", "--stage", "-z", "--", path })
	return (output or ""):match("^(%d+) (%x+) ")
end

-- Makes text the staged version of a file. Returns false if git failed.
function M.write_to_index(path, text)
	local mode = M.get_index_entry(path)
	if not mode then
		local stat = vim.uv.fs_stat(vim.fs.joinpath(state.root, path))
		local is_executable = stat and bit.band(stat.mode, 64) ~= 0 -- 64: owner may execute
		mode = is_executable and "100755" or "100644"
	end
	local hash = run.git({ "hash-object", "-w", "--stdin" }, text)
	if not hash then
		return false
	end
	local entry = ("%s,%s,%s"):format(mode, vim.trim(hash), path)
	return run.git({ "update-index", "--add", "--cacheinfo", entry }) ~= nil
end

-- Returns the local or remote branches, most recently used first, as a list of
-- { id = "refs/heads/main", name = "main", is_current = true }. Remote ones have
-- { id = "refs/remotes/origin/main", name = "origin/main" }. That's what the remote
-- looked like at your last fetch, this doesn't connect to it.
function M.get_branches(tab)
	local args = {
		"branch",
		"--list",
		"--no-color",
		"--sort=-committerdate",
		"--format=%(HEAD)%(refname)%00%(objectname)%00%(upstream)", -- "*refs/heads/main", ...
	}
	if tab == "remote" then
		table.insert(args, "--remotes")
		-- Leaves the line empty for "origin/HEAD", that's only an alias.
		args[5] = "--format=%(if)%(symref)%(then)%(else) %(refname)%(end)"
	end
	local branches = {}
	for line in vim.gsplit(run.git(args) or "", "\n", { trimempty = true }) do
		local id, hash, upstream = line:match("^.?(%Z*)%z?(%Z*)%z?(.*)$")
		local name = id:match("^refs/heads/(.*)") or id:match("^refs/remotes/(.*)")
		if not name then
			-- You're not on a branch, then git says "(HEAD detached at a1b2c3d)".
			id, name = "HEAD", id
		end
		if line ~= "" then
			local is_current = line:sub(1, 1) == "*"
			table.insert(branches, { id = id, name = name, is_current = is_current, hash = hash, upstream = upstream })
		end
	end
	return branches
end

function M.get_current_branch()
	for _, branch in ipairs(M.get_branches("local")) do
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
		run.pause()
	end
	return commits
end

-- The filters you can set, in the order of the popup. get_args returns the options for
-- git log. A file isn't an option but goes at the end, see get_filter_args().
M.filter_fields = {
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
	for _, field in ipairs(M.filter_fields) do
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
function M.get_commits(branch_id, limit)
	local options, paths = get_filter_args()
	local output = run.git(vim.iter({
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
		run.pause()
		local name = #merge.parents == 2 and get_merged_name(merge.subject)
		local commit = by_hash[merge.parents[2]]
		if name and commit and not vim.list_contains(config.main_branches, name) then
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
function M.get_all_commits(limit)
	local output = run.git({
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
		run.pause()
	end
	local has_more = remove_extra_commit(commits, limit)
	add_merged_names(commits)
	return commits, has_more
end

-- Returns the hashes of all commits that match the filters, on any branch, as a set.
function M.get_matching_hashes()
	local options, paths = get_filter_args()
	local output = run.git(vim.iter({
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
		run.pause()
	end
	return hashes
end

-- Returns your stashes, newest first. They're commits with two extra fields:
-- is_stash = true and name = "stash@{0}".
function M.get_stashes()
	-- %gs: the stash's message.
	local commits = parse_commits(run.git({ "stash", "list", commit_format .. "%gs", commit_date_format, "--no-color" }))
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

-- Reads what "git diff-tree --name-status -z" returns, see get_commit_files().
local function parse_changed_files(output, commit_id)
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

-- Returns the files a commit changed, as a list of
-- { id = ..., status = "M", path = "lua/foo.lua", commit_id = "a1b2c3d" }.
-- Renamed and copied files also have an old_path.
-- commit_hash has to be the full hash.
function M.get_commit_files(commit_id, commit_hash)
	local output = run.ask_git({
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
	return parse_changed_files(output, commit_id)
end

-- Returns the files that differ between the two commits of a comparison, like
-- get_commit_files(). They also have the comparison itself.
function M.get_compared_files(comparison)
	local args = { "diff-tree", "-r", "--name-status", "-z", "--find-renames" }
	local output = run.git(vim.list_extend(args, { comparison.old.hash, comparison.new.hash }))
	local files = parse_changed_files(output, comparison.id)
	for _, file in ipairs(files) do
		file.comparison = comparison
	end
	return files
end

-- Returns the files in a stash, like get_commit_files().
function M.get_stash_files(stash)
	-- Its first parent is the commit you were on, so this gives all your changes.
	local files = M.get_commit_files(stash.id, stash.hash)
	-- With "git stash -u", the untracked files are in a third parent of their own.
	if stash.parents[3] then
		for _, file in ipairs(M.get_commit_files(stash.parents[3], stash.parents[3])) do
			file.status = "?"
			table.insert(files, file)
		end
	end
	for _, file in ipairs(files) do
		file.is_stashed = true
	end
	return files
end

-- Describes where HEAD and all branches and tags are. As long as this is the same, git
-- log gives the same commits.
function M.get_refs_state()
	local refs = run.git({ "for-each-ref", "--format=%(HEAD)%(objectname) %(refname)" })
	-- Only needed if you're not on a branch, otherwise the "*" above is enough.
	local head = run.git({ "log", "--max-count=1", "--format=%H", "--no-show-signature", "--ignore-missing", "HEAD", "--" })
	return (refs or "") .. (head or "")
end

-- Returns the full path of a file that git keeps for itself, like "MERGE_HEAD", or nil
-- if it doesn't exist now.
function M.get_git_file(name)
	local path = vim.trim(run.git({ "rev-parse", "--path-format=absolute", "--git-path", name }) or "")
	return vim.uv.fs_stat(path) and path
end

-- Whether a remote branch has a commit, as of your last fetch.
function M.is_pushed(revision)
	return run.git({ "for-each-ref", "--count=1", "--contains=" .. revision, "refs/remotes" }) ~= ""
end

-- Returns the full hash of the commit that a branch is at.
function M.get_commit_hash(branch_id)
	return vim.trim(run.git({ "rev-parse", "--verify", branch_id .. "^{commit}" }) or "")
end

-- Returns the whole message of a commit, or "" if there are no commits yet.
function M.get_message(revision)
	local args = { "log", "--max-count=1", "--format=%B", "--no-show-signature", "--ignore-missing", revision, "--" }
	return vim.trim(run.git(args) or "")
end

return M
