local M = {}

-- How long the cursor has to rest on a file or commit before its diff is shown.
local preview_delay_ms = 50

local max_commits = 100

-- Stands for your uncommitted changes in the list of commits.
local uncommitted = { id = "uncommitted" }

local namespace = vim.api.nvim_create_namespace("gitview")
local selection_namespace = vim.api.nvim_create_namespace("gitview_selection")

-- Everything we need to remember while the UI is open.
local state = {
	root = nil, -- repository root, git commands run from here
	tab = nil, -- our tabpage

	-- The lists on the left. Selecting a branch shows its commits, selecting a
	-- commit shows its files. Each has:
	--   name, win, buf
	--   height     follows your resizing, so we can restore it (not for files)
	--   items      line number -> file, commit or branch on that line
	--   sections   see set_list()
	--   last_line  where the cursor was before it last moved
	files = { name = "files", items = {}, last_line = 1 },
	commits = { name = "commits", items = {}, last_line = 1 },
	branches = { name = "branches", items = {}, last_line = 1 },
	active_list = nil, -- the list you were in last
	branch = nil, -- whose commits are listed, nil if there are no branches yet
	commit = nil, -- whose files are listed, can be uncommitted
	lists_width = 40, -- also follows your resizing

	-- The diff. Each pane has:
	--   win, buf
	--   side       what it shows, see "Diff view"
	left = {},
	right = {},
	merged = {}, -- below the other two, only open for conflicts
	shown_file = nil, -- file whose diff is currently shown
	conflict_view = nil, -- see "Conflicts"
}

-- 1. Git ---------------------------------------------------------------------

-- Runs git in the repository and returns its output, or nil if it failed.
local function git(args, stdin)
	-- Literal pathspecs: a file named "*.lua" means that file, not a pattern.
	-- No optional locks: our refreshes shouldn't get in the way of lazygit.
	local command = vim.list_extend({ "git", "--literal-pathspecs", "--no-optional-locks" }, args)
	local result = vim.system(command, { cwd = state.root, stdin = stdin }):wait()
	if result.code ~= 0 then
		vim.notify("gitview: " .. vim.trim(result.stderr), vim.log.levels.ERROR)
		return nil
	end
	return result.stdout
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
local function get_files()
	local unstaged, staged, conflicts = {}, {}, {}
	local output = git({ "status", "--porcelain", "-z", "--untracked-files=all" })
	local entries = vim.split(output or "", "\0", { trimempty = true })

	local i = 1
	while i <= #entries do
		-- Each entry is "XY path": X is the staged status, Y the unstaged one.
		local x, y, path = entries[i]:match("^(.)(.) (.*)$")
		-- Renames and copies are followed by an extra entry: the old path.
		local staged_rename, unstaged_rename = x:match("[RC]"), y:match("[RC]")
		local old_path = nil
		if staged_rename or unstaged_rename then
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
			local file = { status = x, path = path, staged = true }
			file.id = get_file_id(path, true)
			file.old_path = staged_rename and old_path
			table.insert(staged, file)
		end
		if not conflicted and y ~= " " then
			local file = { status = y, path = path, staged = false }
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
-- "a1b2c3d^:path" is the version before commit a1b2c3d.
local function get_text(version)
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

-- Returns the local branches, most recently used first, as a list of
-- { id = "refs/heads/main", name = "main", is_current = true }.
local function get_branches()
	local output = git({
		"branch",
		"--list",
		"--no-color",
		"--sort=-committerdate",
		"--format=%(HEAD)%(refname)", -- "*refs/heads/main"
	})
	local branches = {}
	for line in vim.gsplit(output or "", "\n", { trimempty = true }) do
		local id = line:sub(2)
		local name = id:match("^refs/heads/(.*)")
		if not name then
			-- You're not on a branch, then git says "(HEAD detached at a1b2c3d)".
			id, name = "HEAD", id
		end
		table.insert(branches, { id = id, name = name, is_current = line:sub(1, 1) == "*" })
	end
	return branches
end

local function get_current_branch()
	for _, branch in ipairs(get_branches()) do
		if branch.is_current then
			return branch
		end
	end
end

-- Returns a branch's commits, newest first, as a list of { id = "a1b2c3d",
-- committer = "Joe", author = "Joe", date = "2026-12-27 15:57", subject = "Fix bug" }.
local function get_commits(branch_id)
	local output = git({
		"log",
		"--max-count=" .. max_commits,
		"--format=%h%x00%cn%x00%an%x00%cd%x00%s", -- %x00 can't be part of a name
		"--date=format-local:%Y-%m-%d %H:%M",
		"--no-color",
		"--no-show-signature",
		"--ignore-missing", -- no error if there are no commits yet
		branch_id,
		"--", -- in case a file has the same name
	})
	local commits = {}
	for line in vim.gsplit(output or "", "\n", { trimempty = true }) do
		local id, committer, author, date, subject = unpack(vim.split(line, "\0"))
		table.insert(commits, { id = id, committer = committer, author = author, date = date, subject = subject })
	end
	return commits
end

-- Returns the files a commit changed, as a list of
-- { id = ..., status = "M", path = "lua/foo.lua", commit_id = "a1b2c3d" }.
-- Renamed and copied files also have an old_path.
local function get_commit_files(commit_id)
	local output = git({
		"show",
		"--format=", -- only the files, not the commit message
		"--name-status",
		"-z",
		"--diff-merges=first-parent", -- merges: what they brought into this branch
		"--find-renames",
		"--no-show-signature",
		commit_id,
	})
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

-- Splits text into buffer lines. Also returns its 'fileformat'.
local function split_text(text)
	local is_dos = text:find("\r\n") and not text:find("^\n") and not text:find("[^\r]\n")
	if is_dos then
		text = text:gsub("\r\n", "\n")
	end
	-- Drop the final newline, otherwise we'd get an extra empty line.
	return vim.split(text:gsub("\n$", ""), "\n"), is_dos and "dos" or "unix"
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
local function clear_window(win)
	local blank = vim.api.nvim_create_buf(false, true)
	vim.bo[blank].bufhidden = "wipe"
	vim.api.nvim_win_set_buf(win, blank)
	return blank
end

local function clear_diff()
	ensure_diff_windows(false)
	vim.cmd("diffoff!")
	state.left.buf = clear_window(state.left.win)
	state.right.buf = clear_window(state.right.win)
	state.left.side, state.right.side, state.merged.side = nil, nil, nil
	state.shown_file = nil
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

-- Shows a title in the winbar, the line above a window's text.
local function set_winbar(win, title)
	local winbar = "%#GitviewTitle#" .. title:gsub("%%", "%%%%")
	if vim.wo[win].winbar ~= winbar then
		vim.wo[win][0].winbar = winbar
	end
end

-- Shows a side in a window and returns its buffer.
local function show_side(win, side)
	local title = ("%s (%s)"):format(vim.fs.basename(side.path), side.label)
	if side.working_file then
		local buf = load_working_file(side.working_file)
		vim.api.nvim_win_set_buf(win, buf)
		set_winbar(win, title)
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
	vim.api.nvim_win_set_buf(win, buf)
	set_winbar(win, title)
	-- The label goes last so it's still visible when only the filename is shown.
	vim.api.nvim_buf_set_name(buf, ("gitview://%s (%s)"):format(side.path, side.label))
	-- Highlight it as if it were the file at path.
	vim.bo[buf].filetype = vim.filetype.match({ filename = side.path, buf = buf }) or ""
	return buf
end

-- Shows sides next to each other: { left = ..., right = ..., merged = ... },
-- merged is optional. A side that's already shown is left alone, so a refresh
-- doesn't disturb the file you're editing.
local function show_sides(sides, is_diff)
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

-- For files we can't diff: shows the reason instead.
local function show_message(file, message)
	local left = { path = file.path, label = "empty", text = "" }
	local right = { path = file.path, label = "no diff", text = message }
	show_sides({ left = left, right = right }, false)
end

-- Staged version on the left, working file on the right.
local function open_unstaged_diff(file)
	local full_path = vim.fs.joinpath(state.root, file.path)
	if vim.fn.isdirectory(full_path) == 1 then
		show_message(file, "This is a directory")
		return
	end

	-- An untracked file has no staged version, so compare it with nothing.
	local old_path = file.old_path or file.path
	local staged_text = file.status == "?" and "" or get_text(":0:" .. old_path)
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

-- Compares two versions that are both stored in git.
local function open_stored_diff(file, old_version, old_label, new_version, new_label)
	local old_path = file.old_path or file.path
	-- An added file has no old version, a deleted one has no new version.
	local old_text = file.status == "A" and "" or get_text(old_version .. ":" .. old_path)
	local new_text = file.status == "D" and "" or get_text(new_version .. ":" .. file.path)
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
		open_stored_diff(file, id .. "^", "before " .. id, id, id)
	elseif file.conflicted then
		open_conflict(file)
	elseif file.staged then
		open_stored_diff(file, "HEAD", "HEAD", ":0", "staged")
	else
		open_unstaged_diff(file)
	end
end

-- 3. Lists -------------------------------------------------------------------

-- Fills a list with sections, each { title = "Staged", rows = {...} }. A row is
-- { text = "M a.lua", item = file }. It can also have notes, lines of text above
-- the rows that can't be selected. We add to each section:
--   first_line   where it starts, that's its title except for the first section
--   total        how many items it has, "100+" if there may be more
-- The first title isn't in the buffer: update_titles() shows it above the window.
local function set_list(list, sections)
	local lines, items, title_lines, note_lines = {}, {}, {}, {}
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
			if row.item ~= uncommitted then
				count = count + 1
				row.item.position = count
			end
		end
		section.total = count .. (section.is_partial and "+" or "")
	end
	list.items, list.sections = items, sections

	vim.bo[list.buf].modifiable = true
	vim.api.nvim_buf_clear_namespace(list.buf, namespace, 0, -1)
	vim.api.nvim_buf_set_lines(list.buf, 0, -1, false, lines)
	vim.bo[list.buf].modifiable = false
	for _, line in ipairs(title_lines) do
		vim.api.nvim_buf_set_extmark(list.buf, namespace, line - 1, 0, { line_hl_group = "Title" })
	end
	for _, line in ipairs(note_lines) do
		vim.api.nvim_buf_set_extmark(list.buf, namespace, line - 1, 0, { line_hl_group = "Comment" })
	end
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
	if commit ~= uncommitted then
		local section = get_section("Files in " .. commit.id, get_commit_files(commit.id))
		section.notes = { commit.committer, commit.date }
		if commit.author ~= commit.committer then
			table.insert(section.notes, 1, "Author: " .. commit.author)
			section.notes[2] = "Committer: " .. commit.committer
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

function state.commits.render()
	local branch = state.branch
	local rows = {}
	if not branch or branch.is_current then
		table.insert(rows, { text = "Uncommitted changes", item = uncommitted })
	end
	local commits = get_commits(branch and branch.id or "HEAD")
	for _, commit in ipairs(commits) do
		table.insert(rows, { text = commit.id .. " " .. commit.subject, item = commit })
	end
	set_list(state.commits, { { title = "Commits", rows = rows, is_partial = #commits == max_commits } })
end

function state.branches.render()
	local rows = {}
	for _, branch in ipairs(get_branches()) do
		table.insert(rows, { text = (branch.is_current and "* " or "  ") .. branch.name, item = branch })
	end
	set_list(state.branches, { { title = "Branches", rows = rows } })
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

-- Returns the selected file or commit and its line number.
local function get_selected(list)
	local line = vim.api.nvim_win_get_cursor(list.win)[1]
	return list.items[line], line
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

	set_winbar(list.win, top_title)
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
	vim.api.nvim_win_call(list.win, function()
		-- Only items are indented. Flags: b = backwards, c = accept the current
		-- line, W = don't wrap around.
		if vim.fn.search("^  ", upwards and "bcW" or "cW") == 0 then
			vim.fn.search("^  ", upwards and "cW" or "bcW")
		end
	end)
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

-- Shows the files of a commit, starting at the first one.
local function show_commit(commit)
	if commit.id ~= state.commit.id then
		state.commit = commit
		render_from_top(state.files)
	end
end

-- Shows the commits of a branch, starting at the newest one.
local function show_branch(branch)
	if branch.id ~= state.branch.id then
		state.branch = branch
		render_from_top(state.commits)
		show_commit(get_selected(state.commits))
	end
end

-- Updates everything that depends on what's selected in a list.
local function show_selected(list)
	state.active_list = list
	local item = get_selected(list)
	if item and list == state.branches then
		show_branch(item)
	elseif item and list == state.commits then
		show_commit(item)
	end
	show_selected_file()
end

-- Runs on every cursor move. Waits a moment, so that holding j doesn't open
-- everything on the way.
local function preview_selected(list)
	local item = get_selected(list)
	vim.defer_fn(function()
		if get_current_list() == list and get_selected(list) == item then
			show_selected(list)
		end
	end, preview_delay_ms)
end

-- Titles and empty lines can't be selected: carry on to the next item.
local function skip_titles(list)
	local item, line = get_selected(list)
	if not item then
		select_closest(list, line < list.last_line)
	end
	highlight_selected(list)
	list.last_line = vim.api.nvim_win_get_cursor(list.win)[1]
end

-- <CR>: from a branch to its commits, to a commit's files, to a file's diff.
local function enter_selected(list)
	if get_selected(list) then
		show_selected(list) -- in case the preview hasn't caught up yet
		if list == state.branches then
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

local function refresh_lists()
	-- In this order, because each list depends on what's selected in the previous.
	local was_current = state.branch and state.branch.is_current
	refresh_list(state.branches)
	local branch = get_selected(state.branches)
	if was_current and branch and not branch.is_current then
		-- You switched to another branch, in lazygit for example, so follow you.
		branch = get_current_branch() or branch
		select_item(state.branches, branch.id)
	end
	state.branch = branch

	refresh_list(state.commits)
	state.commit = get_selected(state.commits)
	refresh_list(state.files)
end

local function refresh()
	refresh_lists()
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
		vim.notify("gitview: this file is part of a commit", vim.log.levels.WARN)
		return
	end
	if not file.staged and has_unsaved_changes(file) then
		vim.notify("gitview: save the file before staging it", vim.log.levels.WARN)
		return
	end
	local problem = file.conflicted and get_conflict_problem(file)
	if problem then
		vim.notify("gitview: " .. problem, vim.log.levels.WARN)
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
	refresh_lists()
	select_item(list, neighbour and neighbour.id or get_file_id(file.path, not file.staged))
	show_selected(list)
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
		vim.notify("gitview: the staged version changed in the meantime, please try again", vim.log.levels.WARN)
		side.text = nil -- makes sure it's shown again
		show_file(state.shown_file)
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
		refresh()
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
		vim.notify("gitview: no conflict under the cursor", vim.log.levels.WARN)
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

-- 6. Tab and windows ---------------------------------------------------------

local function open_list(list, position, selected_id)
	-- Unlisted scratch buffer, deleted once its window closes.
	list.buf = vim.api.nvim_create_buf(false, true)
	vim.bo[list.buf].bufhidden = "wipe"
	-- The name lets us recognise it in a saved session, see remove_leftovers().
	vim.api.nvim_buf_set_name(list.buf, "gitview://" .. list.name)

	local function map(key, action, desc)
		vim.keymap.set("n", key, action, { buffer = list.buf, desc = desc })
	end
	map("<CR>", function()
		enter_selected(list)
	end, "Go to its commits, files or diff")
	map("R", refresh, "Refresh")
	map("q", M.toggle_ui, "Close")
	if list == state.files then
		map("s", toggle_staged, "Stage/unstage file")
	end

	list.win = vim.api.nvim_open_win(list.buf, false, position)
	local options = vim.wo[list.win][0] -- [0]: only for this buffer in this window
	options.number = false
	options.relativenumber = false
	options.signcolumn = "no"
	options.wrap = false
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
local function restore_sizes()
	vim.api.nvim_win_set_width(state.files.win, state.lists_width)
	vim.cmd("wincmd =") -- evens out the diff, the lists have a fixed size
	vim.api.nvim_win_set_height(state.branches.win, state.branches.height)
	vim.api.nvim_win_set_height(state.commits.win, state.commits.height)
	for _, list in ipairs(get_lists()) do
		scroll_to_top(list)
	end
end

local function open_ui()
	state.root = vim.fs.root(0, ".git")
	if not state.root then
		vim.notify("gitview: not in a git repository", vim.log.levels.WARN)
		return
	end

	-- "tab split" reuses the current buffer, "tabnew" would create an empty one.
	vim.cmd("tab split")
	state.tab = vim.api.nvim_get_current_tabpage()
	state.right.win = vim.api.nvim_get_current_win()
	state.left.win, state.merged.win = nil, nil
	state.left.side, state.right.side, state.merged.side = nil, nil, nil
	state.shown_file, state.conflict_view = nil, nil
	state.branch = get_current_branch()
	state.commit = uncommitted

	ensure_lists()
	vim.api.nvim_set_current_win(state.files.win)
	show_selected(state.files)
	restore_sizes()
end

local function close_ui()
	if #vim.api.nvim_list_tabpages() == 1 then
		vim.notify("gitview: can't close the last tabpage", vim.log.levels.WARN)
		return
	end
	local tab_number = vim.api.nvim_tabpage_get_number(state.tab)
	vim.cmd("silent! tabnext #") -- go back to where we came from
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

-- 7. Keeping the layout ------------------------------------------------------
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
	if not in_our_tab or vim.fn.getcmdwintype() ~= "" then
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
local function auto_refresh(event)
	local in_our_tab = state.tab == vim.api.nvim_get_current_tabpage()
	if not in_our_tab or vim.fn.getcmdwintype() ~= "" then
		return
	end
	restore_layout() -- a window may have been closed from another tabpage
	if event ~= "BufWritePost" then
		vim.cmd("checktime") -- reload files that were changed outside Neovim
	end

	refresh()
end

-- 8. Public API --------------------------------------------------------------

-- Opens the view, goes back to the list you were in, or closes the view from a list.
function M.toggle_ui()
	if not state.tab or not vim.api.nvim_tabpage_is_valid(state.tab) then
		open_ui()
	elseif state.tab ~= vim.api.nvim_get_current_tabpage() then
		vim.api.nvim_set_current_tabpage(state.tab)
	elseif not get_current_list() and is_open(state.active_list.win) then
		vim.api.nvim_set_current_win(state.active_list.win)
	else
		close_ui()
	end
end

function M.setup()
	local group = vim.api.nvim_create_augroup("gitview", { clear = true })
	-- "default": your own colours for these groups win.
	vim.api.nvim_set_hl(0, "GitviewSelected", { link = "Visual", default = true })
	vim.api.nvim_set_hl(0, "GitviewActive", { link = "PmenuSel", default = true })
	vim.api.nvim_set_hl(0, "GitviewTitle", { link = "Title", default = true })

	vim.api.nvim_create_autocmd({
		"WinEnter", -- another list may be the active one now
		"WinScrolled", -- another section may be at the top now
	}, {
		group = group,
		callback = function()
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
		callback = function(args)
			vim.schedule(function()
				auto_refresh(args.event)
			end)
		end,
	})
end

return M
