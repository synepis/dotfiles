-- What's in the three lists, and how they depend on each other: selecting a branch shows
-- its commits, selecting a commit shows its files, and selecting a file shows its diff.

local config = require("custom.gitview.config")
local state = require("custom.gitview.state")
local util = require("custom.gitview.util")
local run = require("custom.gitview.run")
local git = require("custom.gitview.git")
local compare = require("custom.gitview.compare")
local graph = require("custom.gitview.graph")
local tree = require("custom.gitview.tree")
local lists = require("custom.gitview.lists")
local diff = require("custom.gitview.diff")
local file_view = require("custom.gitview.file_view")

local M = {}

-- Marks the files that have both staged and unstaged changes. Each gets the id of the other,
-- its twin.
local function link_twins(unstaged, staged)
	local staged_files = {}
	for _, file in ipairs(staged) do
		staged_files[file.path] = file
	end
	for _, file in ipairs(unstaged) do
		local twin = staged_files[file.path]
		if twin then
			file.twin_id, twin.twin_id = twin.id, file.id
			file.right_text, twin.right_text = "↓ staged", "↑ unstaged"
		end
	end
end

function state.files.render()
	state.files.all_files = {}
	local function get_section(title, files)
		for _, file in ipairs(files) do
			state.files.all_files[file.id] = file
		end
		return { title = title, rows = tree.build_rows(files, title, state.files.collapsed) }
	end

	local commit = state.commit
	if commit == state.no_commit then
		lists.set_list(state.files, { get_section("Files", {}) })
		return
	end
	if commit == state.comparison then
		local section = get_section("Files that differ", git.get_compared_files(commit))
		if #section.rows == 0 then
			section.notes = { "Both have exactly the same files." }
		end
		lists.set_list(state.files, { section })
		return
	end
	if commit.kind == "changed" then
		local section = get_section("Changed in this commit", git.get_compared_files(commit))
		section.notes = { commit.subject }
		if commit.is_message_changed then
			table.insert(section.notes, #section.rows == 0 and "Only the message is different." or "The message is different too.")
		end
		if not commit.old_tree then
			vim.list_extend(section.notes, { "Can't redo the old version here, so you", "also see changes from other commits." })
		end
		lists.set_list(state.files, { section })
		return
	end
	if commit.is_match then
		local texts = { same = "The same in both versions.", gone = "Only in the old version.", new = "Only in the new version." }
		local section = get_section("Files in " .. commit.name, git.get_commit_files(commit.name, commit.hash_shown))
		section.notes = { commit.subject, texts[commit.kind] }
		lists.set_list(state.files, { section })
		return
	end
	if commit.is_stash then
		local section = get_section("Files in " .. commit.name, git.get_stash_files(commit))
		section.notes = { commit.subject, commit.date }
		lists.set_list(state.files, { section })
		return
	end
	if commit ~= state.uncommitted then
		local section = get_section("Files in " .. commit.id, git.get_commit_files(commit.id, commit.hash))
		section.notes = { commit.committer, commit.date }
		if commit.author ~= commit.committer then
			table.insert(section.notes, 1, "Author: " .. commit.author)
			section.notes[2] = "Committer: " .. commit.committer
		end
		if commit.children then -- only in the graph, otherwise you've selected the branch
			local names, merge = graph.find_branches(commit)
			if merge then
				table.insert(section.notes, 1, ("Merged in %s: %s"):format(merge.id, merge.subject))
			end
			if #names > 0 then
				table.insert(section.notes, 1, "Branch: " .. table.concat(names, ", "))
			end
		end
		lists.set_list(state.files, { section })
		return
	end
	local unstaged, staged, conflicts = git.get_files()
	link_twins(unstaged, staged)
	local sections = { get_section("Unstaged", unstaged), get_section("Staged", staged) }
	if #conflicts > 0 then
		table.insert(sections, 1, get_section("Conflicts", conflicts))
	end
	lists.set_list(state.files, sections)
end

-- Whether the graph is shown. Stashes have no graph, they're always a plain list. So is a
-- comparison.
local function is_graph_shown()
	return state.commits.tab == "graph" and not (state.branch and state.branch.is_special)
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
		return run.git({ "status", "--porcelain", "--untracked-files=all", "--", filters.file }) ~= ""
	end
	return true
end

-- Loads the commits up to a limit. Returns what lists.fill_list() needs, and also
--   ref_lines   where the branches are, for select_branch_tip()
--   has_more
-- branch_id is nil for the graph.
-- get_matching returns the same as git.get_matching_hashes(), or nil if there are no filters.
local function load_commits(limit, branch_id, has_uncommitted, get_matching)
	local is_graph = not branch_id
	local commits, has_more
	local rows, ref_lines = {}, {}
	if has_uncommitted then
		table.insert(rows, { text = "Uncommitted changes", item = state.uncommitted })
	end
	local notes = {}
	for _, field in ipairs(git.filter_fields) do
		if state.filters[field.key] then
			table.insert(notes, ("%s: %s"):format(field.label, state.filters[field.key]))
		end
	end

	if is_graph then
		commits, has_more = git.get_all_commits(limit)
		vim.list_extend(rows, graph.get_graph_rows(commits, get_matching()))
		graph.link_children(commits)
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
		commits, has_more = git.get_commits(branch_id, limit)
		local authors = util.align_authors(commits)
		for _, commit in ipairs(commits) do
			local start, author = commit.id .. " ", authors[commit.author]
			table.insert(rows, {
				text = start .. author .. commit.subject,
				highlights = ("%d,%d,GitviewAuthor;"):format(#start, #start + #author),
				item = commit,
			})
			run.pause()
		end
	end
	if has_more then
		local is_all = limit == state.commit_limit -- otherwise the rest comes by itself
		table.insert(rows, is_all and { text = "▼ Load more", item = state.load_more } or { text = "Loading…" })
	end
	local content = lists.build_lines({ { title = "Commits", notes = notes, rows = rows, is_partial = has_more } })
	content.ref_lines, content.has_more = ref_lines, has_more
	return content
end

local function set_commits(content)
	local list = state.commits
	lists.fill_list(list, content)
	list.ref_lines = content.ref_lines
end

function state.commits.render()
	local list, branch = state.commits, state.branch
	list.hides_tabs = branch ~= nil and branch.is_special
	if list.hides_tabs then
		list.when_loaded = nil
	end
	if branch and branch == state.comparison then
		list.shown = nil
		local old, new = branch.old, branch.new
		local function describe(version)
			local is_commit = vim.startswith(version.hash, version.name) -- then that's enough
			return is_commit and version.name or ("%s (%s)"):format(version.name, version.hash:sub(1, 8))
		end
		local notes = { "old: " .. describe(old), "new: " .. describe(new) }
		-- The comparison is also the first thing in its own list.
		local rows = { { text = "All differences", item = branch } }
		local authors = util.align_authors(branch.matches or {})
		for _, match in ipairs(branch.matches or {}) do
			local kind = compare.kinds[match.kind]
			local start, author = ("%s %s "):format(kind.symbol, match.name), authors[match.author]
			local text = start .. author .. match.subject
			local highlights = ("0,%d,%s;%d,%d,GitviewAuthor;"):format(#kind.symbol, kind.highlight, #start, #start + #author)
			if match.kind == "same" then
				-- What's the same is grey, so the others stand out.
				highlights = ("0,%d,%s;"):format(#text, kind.highlight)
			end
			table.insert(rows, { text = text, item = match, highlights = highlights })
		end
		table.insert(notes, branch.matches and compare.get_summary(branch.matches) or branch.problem or "Matching the commits…")
		table.insert(notes, branch.hidden)
		lists.set_list(list, { { title = "Comparison", hides_total = true, notes = notes, rows = rows } })
		return
	end
	if branch == state.stashes then
		list.shown = nil
		local rows = {}
		for _, stash in ipairs(git.get_stashes()) do
			table.insert(rows, { text = stash.subject, item = stash })
		end
		lists.set_list(list, { { title = "Stashes", rows = rows } })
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
		refs = git.get_refs_state(),
		has_uncommitted = has_uncommitted,
	}
	local shown = list.shown
	if shown and vim.deep_equal(description, shown.description) then
		return
	end
	list.when_loaded = nil -- that was for another list

	-- Stop loading what nobody will look at anymore. The other tab can go on.
	for tab, load in pairs(list.loads) do
		local is_outdated = load.description.refs ~= description.refs
			or load.description.root ~= description.root
			or load.description.limit ~= limit
			or not vim.deep_equal(load.description.filters, description.filters)
		if is_outdated or (tab == list.tab and load.description.branch_id ~= branch_id) then
			run.cancel_task(load.task)
			list.loads[tab] = nil
		end
	end

	local load = list.loads[list.tab]
	if load and load.content and vim.deep_equal(description, load.description) then
		list.shown = load
		set_commits(load.content)
		return
	end
	run.cancel_task(load and load.task)
	load = { description = description }
	list.loads[list.tab], list.shown = load, load

	local matching
	local function get_matching()
		if next(state.filters) and not matching then
			matching = git.get_matching_hashes()
		end
		return matching
	end

	-- If you're further down than the first batch, the old list stays until the new one
	-- is ready. Otherwise you'd lose your place.
	local is_same_view = shown
		and shown.description.root == description.root
		and shown.description.branch_id == branch_id
		and vim.deep_equal(shown.description.filters, description.filters)
	local _, line = lists.get_selected(list)
	if limit <= config.first_batch or not is_same_view or line <= config.first_batch then
		load.content = load_commits(math.min(limit, config.first_batch), branch_id, has_uncommitted, get_matching)
		set_commits(load.content)
		if limit <= config.first_batch or not load.content.has_more then
			return
		end
	end
	load.task = run.start_task(function()
		load.content = load_commits(limit, branch_id, has_uncommitted, get_matching)
		load.task = nil
		if list.shown == load then
			M.finish_loading(load.content)
		end
		-- Clean up now, in small steps. Otherwise Lua does it while you're scrolling.
		while not collectgarbage("step", 200) do
			run.pause()
		end
	end)
end

-- Returns how far branches are from the one they follow on the remote: id -> "↑2 ↓1" if a
-- branch has 2 commits to push and 1 to pull, as of your last fetch.
--
-- To count those, git has to walk through the history, and that's slow for a branch that's
-- far behind. But the answer only depends on two commits, the last one of both branches. So
-- it's remembered for those two, and only counted again if one of them is different. That's
-- after a commit, push, pull or fetch, but not when you switch to another branch.
local function get_distances(branches)
	local list = state.branches
	local args = { "for-each-ref", "--format=%(objectname) %(refname)" }
	for _, branch in ipairs(branches) do
		if branch.upstream ~= "" then
			table.insert(args, branch.upstream)
		end
	end
	local upstream_hashes = {}
	if #args > 2 then
		for hash, id in (run.git(args) or ""):gmatch("(%x+) ([^\n]+)") do
			upstream_hashes[id] = hash
		end
	end

	list.uncounted = {} -- for count_distances()
	for _, branch in ipairs(branches) do
		local hash = upstream_hashes[branch.upstream]
		local key = branch.hash .. " " .. (hash or "")
		if branch.upstream == "" then
			list.distances[branch.id] = nil
		elseif not hash then
			list.distances[branch.id] = "gone" -- deleted on the remote
		elseif list.distances[key] then
			list.distances[branch.id] = list.distances[key]
		else
			list.uncounted[branch.id] = key -- until then the old text stays
		end
	end
	return list.distances
end

function state.branches.render()
	local list = state.branches
	local branches = git.get_branches(list.tab)
	if list.tab == "remote" and #branches == 0 then
		list.tab = "local" -- nothing to show there
		branches = git.get_branches(list.tab)
	end
	local distances = list.tab == "local" and get_distances(branches) or {}

	local rows = {}
	if state.comparison then
		local text = ("  %s → %s"):format(state.comparison.old.name, state.comparison.new.name)
		table.insert(rows, { text = text, item = state.comparison })
	end
	local stash_count = list.tab == "local" and #git.get_stashes() or 0
	if stash_count > 0 then
		table.insert(rows, { text = ("  Stashes (%d)"):format(stash_count), item = state.stashes })
	end
	for _, branch in ipairs(branches) do
		table.insert(rows, {
			text = (branch.is_current and "* " or "  ") .. branch.name,
			item = branch,
			right_text = distances[branch.id],
		})
	end
	lists.set_list(list, { { title = "Branches", rows = rows } })
end

-- Shows the diff of a file, if it isn't shown already.
local function show_file(file)
	-- After a refresh all items are new. A commit never changes, so there the
	-- same id is enough, but an uncommitted file may have changed.
	local shown = state.shown_file
	local is_shown = file == shown or (file.commit_id and shown and file.id == shown.id)
	if not is_shown or not diff.is_diff_intact() then
		file_view.show_file(file)
	end
end

-- Shows the diff of the selected file, without moving into it. For a directory that's the
-- first file in it.
function M.show_selected_file()
	local item = lists.get_selected(state.files)
	if item then
		show_file(item.files and item.files[1] or item)
	else
		diff.clear_diff() -- the list is empty
	end
end

-- Moves to the first file, past the directories above it. So <CR> and s do something with a
-- file, unless you move to a directory yourself.
function M.select_first_file()
	local list = state.files
	for line = 1, vim.api.nvim_buf_line_count(list.buf) do
		local item = list.items[line]
		if item and not item.files then
			lists.select_item(list, item.id)
			return
		end
	end
end

-- Selects a file. If it's in a collapsed directory, that's opened first.
function M.reveal_file(id)
	local list = state.files
	local file = list.all_files[id]
	if not file or lists.select_item(list, id) then
		return
	end
	for _, item in pairs(list.items) do
		if item.is_collapsed and vim.list_contains(item.files, file) then
			M.toggle_directory(item)
			return M.reveal_file(id) -- there can be another one in it
		end
	end
end

-- Goes from the unstaged changes of a file to the staged ones, or back. In the diff you stay
-- in the diff, at about the same line.
function M.jump_to_twin()
	local list, is_in_list = state.files, lists.get_current_list() ~= nil
	local file = state.shown_file
	if is_in_list then
		file = lists.get_selected(list)
	end
	if not file then
		return
	elseif file.files then
		util.warn("this is a directory, select a file")
		return
	elseif file.commit_id then
		util.warn("this file is part of a commit or stash")
		return
	end
	-- Not twin_id: if you've just staged the last change in the diff, that's still empty.
	local twin = list.all_files[git.get_file_id(file.path, not file.staged)]
	if not twin then
		util.notify(file.staged and "this file has no unstaged changes" or "this file has no staged changes")
		return
	end

	local line = vim.api.nvim_win_get_cursor(0)[1]
	M.reveal_file(twin.id)
	show_file(twin)
	if not is_in_list then
		vim.api.nvim_win_set_cursor(0, { math.min(line, vim.api.nvim_buf_line_count(0)), 0 })
		vim.cmd("normal! zvzz")
	end
end

-- Collapses a directory, or opens it again.
function M.toggle_directory(directory)
	local list = state.files
	for _, id in ipairs(directory.ids) do
		list.collapsed[id] = nil
	end
	if not directory.is_collapsed then
		list.collapsed[directory.id] = true
	end
	lists.keep_view(list, list.render)
	lists.select_item(list, directory.id)
end

-- Returns what to select after the item on this line is gone, or nil if it was the only one
-- in its section. That's the next file or collapsed directory, otherwise the one before it.
-- Not an open directory: that can be gone as well, if this was the last file in it.
function M.get_neighbour(line)
	local items = state.files.items
	local depth = items[line].files and items[line].depth
	local is_inside = depth ~= nil
	local i = line + 1
	while items[i] do
		is_inside = is_inside and items[i].depth > depth
		if not is_inside and (not items[i].files or items[i].is_collapsed) then
			return items[i]
		end
		i = i + 1
	end
	i = line - 1
	while items[i] do
		if not items[i].files or items[i].is_collapsed then
			return items[i]
		end
		i = i - 1
	end
end

-- If you've filtered on a file: selects that file in the list of files.
function M.select_filtered_file()
	for id, file in pairs(state.files.all_files) do
		if file.path == state.filters.file then
			M.reveal_file(id)
			return
		end
	end
end

-- Makes the selected commit the one whose files are listed. Only this changes
-- state.commit. Returns whether it's another commit than before.
local function set_commit()
	local old_id, commit = state.commit.id, lists.get_selected(state.commits) or state.no_commit
	if commit ~= state.load_more then
		state.commit = commit
	end
	return state.commit.id ~= old_id
end

-- Shows the files of the selected commit, starting at the first one.
function M.show_commit()
	if set_commit() then
		lists.render_from_top(state.files)
		M.select_first_file()
		M.select_filtered_file()
	end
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
	lists.select_closest(list, false)
	return true
end

-- Does something once all commits are loaded, unless you've moved in the list by then.
local function when_loaded(action)
	local list = state.commits
	if lists.is_loading(list) then
		list.when_loaded = { action = action, line = select(2, lists.get_selected(list)) }
	end
end

-- Puts the commits that were loaded in the background in the list, without moving in it.
function M.finish_loading(content)
	local list, waiting = state.commits, state.commits.when_loaded
	list.when_loaded = nil
	if not util.is_open(list.win) then
		return
	end

	local item, line = lists.get_selected(list)
	lists.keep_view(list, function()
		set_commits(content)
	end)
	-- If you were on "Load more": stay on that line, the first new commit is there now.
	if not item or item == state.load_more or not lists.select_item(list, item.id) then
		lists.select_closest(list, true)
	end
	if waiting and waiting.line == line then
		waiting.action()
	end

	-- Another commit may be selected now. Unless you're working in the diff.
	if lists.get_current_list() then
		M.show_commit()
		M.show_selected_file()
	end
end

-- Loads more commits, without moving in the list.
local function set_commit_limit(limit)
	local list = state.commits
	state.commit_limit = limit
	lists.keep_view(list, list.render)
	lists.select_closest(list, true)
end

-- In the graph: goes to a branch, and loads more commits if it's not there yet.
local function go_to_branch(branch)
	if not branch or select_branch_tip(branch) then
		return
	end
	if not lists.is_loading(state.commits) then
		if state.commit_limit >= config.max_automatic_limit then
			util.notify(("%s isn't among the latest %d commits"):format(branch.name, state.commit_limit))
			return
		end
		set_commit_limit(config.max_automatic_limit)
	end

	if lists.is_loading(state.commits) then
		when_loaded(function()
			go_to_branch(branch)
		end)
	else
		go_to_branch(branch)
	end
end

-- Selects a commit, after the list of commits has changed completely. If it's not in
-- there, the graph goes to the selected branch instead.
function M.select_commit(id)
	local function select()
		if not lists.select_item(state.commits, id) and is_graph_shown() then
			go_to_branch(state.branch)
		end
	end
	select()
	if lists.get_selected(state.commits) and lists.get_selected(state.commits).id ~= id then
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
		lists.render_from_top(state.commits)
	end
	if is_graph_shown() then
		go_to_branch(branch)
	end
end

-- Updates everything that depends on what's selected in a list.
function M.show_selected(list)
	state.active_list = list
	local item = lists.get_selected(list)
	if item and list == state.branches then
		show_branch(item)
		M.show_commit()
	elseif item and list == state.commits then
		M.show_commit()
	end
	M.show_selected_file()
end

-- Runs on every cursor move. Waits a moment, so that holding j doesn't open
-- everything on the way.
function M.preview_selected(list)
	local item = lists.get_selected(list)
	vim.defer_fn(function()
		-- In text mode you can be on a line that isn't an item, keep the last diff then.
		local is_on_text = not item and state.is_text_mode
		if lists.get_current_list() == list and lists.get_selected(list) == item and not is_on_text then
			M.show_selected(list)
		end
	end, config.preview_delay_ms)
end

-- <CR>: from a branch to its commits, to a commit's files, to a file's diff. On a directory
-- it collapses that.
function M.enter_selected(list)
	local selected = lists.get_selected(list)
	if selected and selected.files then
		M.toggle_directory(selected)
	elseif selected == state.load_more then
		-- The first new commit comes on this line.
		if not lists.is_loading(list) then
			set_commit_limit(state.commit_limit * 2)
			M.show_selected(list)
		end
	elseif lists.get_selected(list) then
		M.show_selected(list) -- in case the preview hasn't caught up yet
		if list == state.branches then
			if is_graph_shown() and select_branch_tip(lists.get_selected(list)) then
				M.show_selected(list) -- you may have moved elsewhere in the graph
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

-- Shows the new version of the selected file, after the lists were refreshed.
local function refresh_diff()
	if lists.get_current_list() then
		M.show_selected_file()
		return
	end

	-- You're working in the diff: update it, but never switch to another file.
	local file = state.shown_file and state.files.all_files[state.shown_file.id]
	if not file or not diff.is_diff_intact() then
		return
	end
	-- Unless you came from its directory, then stay there.
	local selected = lists.get_selected(state.files)
	if not (selected and selected.files and vim.list_contains(selected.files, file)) then
		M.reveal_file(file.id)
	end
	show_file(file)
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

-- Counts what get_distances() didn't know yet, in the background.
local function count_distances()
	local list = state.branches
	local uncounted = list.uncounted or {}
	if not next(uncounted) or list.is_counting then
		return
	end
	list.is_counting = true
	run.start_task(function()
		local args = { "for-each-ref", "--format=%(refname) %(upstream:track,nobracket)" }
		local output = run.git(vim.list_extend(args, vim.tbl_keys(uncounted))) or ""
		for _, key in pairs(uncounted) do
			list.distances[key] = "" -- if it fails, don't keep trying
		end
		for id, text in output:gmatch("(%S+) ([^\n]*)") do
			-- "ahead 2, behind 1"
			text = text:gsub("ahead ", "↑"):gsub("behind ", "↓"):gsub(",", "")
			list.distances[uncounted[id]] = text
		end
		list.is_counting = false
		-- Not in this task: it could pause halfway, and you may have moved by then.
		vim.schedule(function()
			if util.is_open(list.win) then
				lists.refresh_list(list)
				count_distances() -- a branch may have changed in the meantime
			end
		end)
	end)
end

-- Updates everything, and keeps what's selected. Each list depends on what's selected in
-- the one before, so the order matters. options can have:
--   only_files          only the list of files and the diff. Enough after staging something,
--                       and faster.
--   to_current_branch   selects your uncommitted changes on the branch you're on
function M.refresh(options)
	options = options or {}
	if options.only_files then
		lists.refresh_list(state.files)
		refresh_diff()
		return
	end

	local list, old_branch = state.branches, state.branch
	if options.to_current_branch then
		list.tab = "local"
	end
	lists.refresh_list(list)
	local branch = lists.get_selected(list)
	-- You switched to another branch, in lazygit for example, so follow you.
	local has_switched = old_branch and old_branch.is_current and branch and not branch.is_current
	-- Or your last stash is gone, or the comparison.
	local is_special_gone = old_branch and old_branch.is_special and branch ~= old_branch
	if options.to_current_branch or has_switched or is_special_gone then
		branch = git.get_current_branch() or branch
		lists.select_item(list, branch and branch.id)
		lists.scroll_to_top(list)
	end
	state.branch = branch

	if options.to_current_branch then
		lists.render_from_top(state.commits)
	else
		lists.refresh_list(state.commits)
	end
	local is_other_commit = set_commit()
	lists.refresh_list(state.files)
	if is_other_commit then
		M.select_filtered_file()
	end
	count_distances()

	-- Shows the lists already: reloading a large file can take a while, because your other
	-- plugins look at it again. And only then the diff, a conflict view depends on what's in
	-- the file.
	vim.cmd("redraw")
	reload_changed_files()
	refresh_diff()
end

-- Goes back to what you're working on, wherever you've been looking around: the branch you're
-- on, your uncommitted changes, and the first file in there.
function M.go_to_current()
	state.filters = {} -- they can hide your uncommitted changes
	M.refresh({ to_current_branch = true })
	vim.api.nvim_set_current_win(state.files.win)
	M.select_first_file()
	lists.scroll_to_top(state.files)
	M.show_selected(state.files)
end

return M
