-- What you can do with git. Everything a key can do is in the table M, the other functions
-- here only help with that. The keys themselves are in keys.get_keys().

local state = require("custom.gitview.state")
local util = require("custom.gitview.util")
local run = require("custom.gitview.run")
local git = require("custom.gitview.git")
local lists = require("custom.gitview.lists")
local conflicts = require("custom.gitview.conflicts")
local panes = require("custom.gitview.panes")

local M = {}

-- Returns the buffer of a file if it has changes that you haven't saved, otherwise nil.
local function get_unsaved_buffer(file)
	local full_path = vim.fs.joinpath(state.root, file.path)
	local buf = vim.fn.bufexists(full_path) == 1 and vim.fn.bufadd(full_path)
	return buf and vim.bo[buf].modified and buf or nil
end

-- Asks if you want to save these buffers. Returns whether they're all saved now.
local function save_buffers(buffers)
	if #buffers == 0 then
		return true
	end
	local names = vim.tbl_map(function(buf)
		return vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ":t")
	end, buffers)
	if not util.confirm(("Save %s first?"):format(table.concat(names, ", "))) then
		return false
	end
	for i, buf in ipairs(buffers) do
		-- Fails if it's read-only for example, or if the file has changed since you opened it.
		local ok, reason = pcall(vim.api.nvim_buf_call, buf, function()
			vim.cmd("silent write")
		end)
		if not ok or vim.bo[buf].modified then
			util.warn(("couldn't save %s: %s"):format(names[i], ok and "it still has changes" or reason:match("E%d+:[^\n]*") or reason))
			return false
		end
	end
	return true
end

-- Stages an unstaged file, unstages a staged one. For a file with conflicts,
-- staging tells git they're resolved.
function M.toggle_staged()
	local list = state.files
	local file, line = lists.get_selected(list)
	if not file then
		return
	end
	if file.commit_id then
		util.warn("this file is part of a commit or stash")
		return
	end
	-- Pick a neighbour already, saving can change the list.
	local neighbour = list.items[line + 1] or list.items[line - 1]
	if not file.staged and not save_buffers({ get_unsaved_buffer(file) }) then
		return
	end
	local problem = file.conflicted and conflicts.get_conflict_problem(file)
	if problem then
		util.warn(problem)
		return
	end

	-- "add --all" also stages deletions, "reset" only touches the index.
	local args = file.staged and { "reset", "--quiet", "--", file.path } or { "add", "--all", "--", file.path }
	if file.status == "R" then
		table.insert(args, file.old_path) -- a rename is a change to both paths
	end
	run.git(args)

	-- Move on to the neighbour in the same list, or follow the file if it was the last.
	lists.refresh_list(list)
	lists.select_item(list, neighbour and neighbour.id or git.get_file_id(file.path, not file.staged))
	-- Like when you move there yourself. So the lists change right away, and if you stage
	-- several files in a row you don't have to wait for the diffs in between.
	panes.preview_selected(list)
end

-- These actions are about your uncommitted changes, so only do them when you see those.
local function is_uncommitted_shown()
	if state.commit ~= state.uncommitted then
		util.warn('select "Uncommitted changes" in the commits first')
	end
	return state.commit == state.uncommitted
end

-- Git is about to change files. Neovim would then have an older version of them, with your
-- changes on top. So this asks to save them. Returns whether everything is saved.
local function save_all_buffers()
	local unsaved = vim.tbl_filter(function(buf)
		if not vim.bo[buf].modified or vim.bo[buf].buftype ~= "" then
			return false
		end
		-- The real path, you may have opened it through a link from outside the repository.
		local name = vim.api.nvim_buf_get_name(buf)
		return vim.startswith(vim.uv.fs_realpath(name) or name, state.root .. "/")
	end, vim.api.nvim_list_bufs())
	return save_buffers(unsaved)
end

-- Stages everything. If everything is staged already, unstages it.
function M.toggle_all_staged()
	if not is_uncommitted_shown() then
		return
	end
	local unstaged, staged, conflicts = git.get_files()
	if #conflicts > 0 then
		util.warn("resolve the conflicts first") -- staging a file tells git it's resolved
		return
	elseif #unstaged + #staged == 0 then
		util.warn("there's nothing to stage")
		return
	elseif #unstaged > 0 and not save_all_buffers() then
		return
	end
	-- The "." matters: "git reset" without a path also forgets that you're merging.
	run.git(#unstaged > 0 and { "add", "--all" } or { "reset", "--quiet", "--", "." })
	panes.refresh({ only_files = true })
end

-- What git can be in the middle of, by the file or folder it keeps for that.
local unfinished = {
	{ "MERGE_HEAD", "merge" },
	{ "REVERT_HEAD", "revert" },
	{ "CHERRY_PICK_HEAD", "cherry-pick" },
	{ "rebase-merge", "rebase" },
	{ "rebase-apply", "rebase" },
}

-- Some actions can't be done halfway a merge or rebase. The last commit is then often not
-- the one you think. Returns whether you're in one, and warns you.
local function warn_unfinished()
	for _, item in ipairs(unfinished) do
		if git.get_git_file(item[1]) then
			util.warn(("finish the %s first"):format(item[2]))
			return true
		end
	end
	local _, _, conflicts = git.get_files() -- from a stash for example
	if #conflicts > 0 then
		util.warn("resolve the conflicts first")
	end
	return #conflicts > 0
end

-- Runs a git command that changes something, without blocking Neovim. Not with run.git(): its
-- --literal-pathspecs also applies to commands that git runs itself, like your hooks, and
-- with it "stash" leaves untracked files behind. options has:
--   list, label   shown in the title of that list while it's running
--   stdin         optional
--   message       what to tell you afterwards, otherwise the last line of git's output
--   on_success    optional, runs before everything is refreshed
--   to_current_branch   optional, see panes.refresh(). Only if it worked.
--   on_failure    optional, gets the error and the exit code. Returns true if you don't
--                 have to see the error.
--   command       optional, runs this instead of git with args
local function run_in_background(args, options)
	if state.running then
		util.warn("git is still busy: " .. state.running.label)
		return
	end
	state.running = options
	lists.highlight_selected(options.list)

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
				panes.refresh({ to_current_branch = result.code == 0 and options.to_current_branch })
			end
			if result.code == 0 then
				local last_line = vim.trim(output:match("[^\n]*$"))
				util.notify(options.message or last_line ~= "" and last_line or "done")
			elseif not (is_visible and options.on_failure and options.on_failure(output, result.code)) then
				-- Without git's hints, those are about commands you'd type yourself.
				local lines = vim.tbl_filter(function(line)
					return not vim.startswith(line, "hint:")
				end, vim.split(output, "\n"))
				util.notify(vim.trim(table.concat(lines, "\n")), vim.log.levels.ERROR)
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
	local win = util.open_popup(buf, 76, 12, title, " <CR> in normal mode: save   q cancel ")
	vim.bo[buf].filetype = "gitcommit"

	local function close()
		vim.api.nvim_win_close(win, true)
		if util.is_open(old_win) then
			vim.api.nvim_set_current_win(old_win)
		end
	end
	vim.keymap.set("n", "q", close, { buffer = buf, nowait = true, desc = "Cancel" })
	vim.keymap.set("n", "<CR>", function()
		local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
		if text == "" then
			util.warn("the message is empty")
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
function M.commit()
	if not is_uncommitted_shown() then
		return
	end
	local _, staged, conflicts = git.get_files()
	local is_merge = git.get_git_file("MERGE_HEAD")
	if #conflicts > 0 then
		util.warn("resolve the conflicts first")
		return
	elseif #staged == 0 and not is_merge then
		util.warn("nothing is staged")
		return
	end

	local message = state.commit_draft
	local prepared = not message and git.get_git_file("MERGE_MSG")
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

-- Changes the message of the last commit, and adds what's staged to it.
function M.amend()
	if not is_uncommitted_shown() then
		return
	end
	local _, staged = git.get_files()
	-- If a rebase stops at a commit that you wanted to edit, amending is what you should do.
	if not git.get_git_file("rebase-merge/amend") and warn_unfinished() then
		return
	end
	local message = git.get_message("HEAD")
	if message == "" then
		util.warn("there's no commit to amend yet")
		return
	end
	if git.is_pushed("HEAD") and not util.confirm("You've already pushed this commit. Amending it means you'll have to force push. Go on?") then
		return
	end
	local title = #staged == 0 and "Amend: only the message" or ("Amend: add %d staged file%s"):format(#staged, #staged == 1 and "" or "s")
	edit_message(title, message, function(text)
		run_commit({ "--amend" }, text)
	end)
end

-- Throws away the changes in the selected file. For a staged file also the unstaged ones, so
-- it's the same as in the last commit again.
function M.discard()
	local list = state.files
	local file, line = lists.get_selected(list)
	if not is_uncommitted_shown() or not file then
		return
	elseif file.conflicted then
		util.warn("this file has conflicts, resolve them or abort the merge")
		return
	elseif file.is_submodule or vim.endswith(file.path, "/") then
		util.warn("this is another repository, please discard its changes in there")
		return
	elseif file.staged and warn_unfinished() then
		return -- it would throw away what you're merging, without a conflict to tell you
	end

	local other -- the same file in the unstaged list
	for _, unstaged in ipairs(file.staged and git.get_files() or {}) do
		other = unstaged.path == file.path and unstaged or other
		if unstaged.status == "?" and (unstaged.path == file.path or unstaged.path == file.old_path) then
			util.warn("there's also a new file with this name, so unstage this one instead")
			return
		end
	end

	-- A new file gets deleted, others go back to the old version. For a rename it's both:
	-- the new name is deleted and the old one comes back. "A" is also "git add -N".
	local is_new = file.status:match("[?AC]")
	local path_to_delete = (is_new or file.status == "R") and file.path
	local path_to_restore = not is_new and (file.old_path or file.path)

	local unsaved_buf = get_unsaved_buffer(file)
	local kind = file.staged and (other and "staged and unstaged" or "staged") or "unstaged"
	local question = ("Discard the %s changes in %s?"):format(kind, file.path)
	if is_new then
		question = ("Delete %s? It's not in any commit yet."):format(file.path)
	elseif path_to_delete then
		question = ("Rename %s back to %s, and discard its changes?"):format(file.path, file.old_path)
	end
	if unsaved_buf then
		question = question .. "\nIt also has changes that you haven't saved, you'd lose those too."
	end
	if not util.confirm(question) then
		return
	end

	local ok = true
	if path_to_delete then
		local command = file.status == "?" and "clean" or "rm"
		ok = run.git({ command, "--force", "--quiet", "--", path_to_delete })
	end
	if ok and path_to_restore then
		local from = file.staged and { "--source=HEAD", "--staged", "--worktree" } or { "--worktree" }
		ok = run.git(vim.list_extend(vim.list_extend({ "restore" }, from), { "--", path_to_restore }))
	end
	if ok and unsaved_buf then
		if vim.uv.fs_stat(vim.api.nvim_buf_get_name(unsaved_buf)) then
			vim.api.nvim_buf_call(unsaved_buf, function()
				vim.cmd("silent edit!")
			end)
		else
			vim.bo[unsaved_buf].modified = false -- there's nothing left to save it to
		end
	end
	local neighbour = list.items[line + 1] or list.items[line - 1]
	lists.select_item(list, neighbour and neighbour.id)
	panes.refresh()
end

function M.stash()
	if not is_uncommitted_shown() then
		return
	end
	local unstaged, staged, conflicts = git.get_files()
	if #conflicts > 0 then
		util.warn("resolve the conflicts first")
		return
	elseif not save_all_buffers() then
		return
	end
	unstaged, staged = git.get_files() -- again, you may just have saved the only change
	if #unstaged + #staged == 0 then
		util.warn("there's nothing to stash")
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
function M.abort_merge()
	if not is_uncommitted_shown() then
		return
	end
	local command = git.get_git_file("MERGE_HEAD") and "merge" or git.get_git_file("REVERT_HEAD") and "revert"
	if not command then
		util.warn("there's no merge or revert to abort")
		return
	end
	if util.confirm("Abort the " .. command .. "? You'll lose the conflicts you've already resolved.") and save_all_buffers() then
		run_in_background({ command, "--abort" }, { list = state.files, label = "aborting…", message = "aborted the " .. command })
	end
end

-- Returns the selected branch, or warns you and returns nil.
local function get_selected_branch()
	local branch = lists.get_selected(state.branches)
	if branch and branch ~= state.stashes then
		return branch
	end
	util.warn("select a branch first")
end

function M.switch_branch()
	local branch = get_selected_branch()
	if not branch then
		return
	elseif branch.is_current then
		util.warn("you're already on this branch")
		return
	elseif not save_all_buffers() then
		return
	end

	-- Quiet: otherwise git counts how many commits you're ahead and behind, to tell you
	-- about it. That can take 0.2 s, and we do it in the background.
	local args = { "switch", "--quiet", branch.name }
	if state.branches.tab == "remote" then
		-- You can't be on a remote branch, only on a local one that follows it. Use that
		-- if you have it already.
		local local_name = branch.name:match("^[^/]+/(.*)")
		local has_local = vim.iter(git.get_branches("local")):any(function(other)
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
		if name == "" or not save_all_buffers() then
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

function M.create_branch_from_branch()
	local branch = get_selected_branch()
	if branch then
		create_branch(branch.name, branch.id)
	end
end

-- Goes to the first conflict, if git stopped because of one. Returns whether it did.
local function go_to_conflicts()
	local _, _, conflicts = git.get_files()
	if #conflicts == 0 then
		return false
	end
	state.filters = {} -- they can hide your uncommitted changes
	panes.refresh({ to_current_branch = true })
	lists.select_item(state.files, conflicts[1].id)
	vim.api.nvim_set_current_win(state.files.win)
	panes.show_selected(state.files)
	util.warn(("%d file%s with conflicts"):format(#conflicts, #conflicts == 1 and "" or "s"))
	return true
end

function M.merge_branch()
	local branch = get_selected_branch()
	local current = git.get_current_branch()
	if not branch or not current then
		return
	elseif branch.is_current then
		util.warn("select another branch, it gets merged into the one you're on")
		return
	elseif not util.confirm(("Merge %s into %s?"):format(branch.name, current.name)) or not save_all_buffers() then
		return
	end
	run_in_background({ "merge", "--no-edit", branch.id }, {
		list = state.branches,
		label = "merging…",
		to_current_branch = true,
		on_failure = go_to_conflicts,
	})
end

function M.delete_branch()
	local branch = get_selected_branch()
	if not branch then
		return
	elseif state.branches.tab == "remote" then
		util.warn("this only deletes local branches")
		return
	elseif branch.is_current then
		util.warn("you're on this branch, switch to another one first")
		return
	elseif not util.confirm(("Delete the branch %s?"):format(branch.name)) then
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
			if util.confirm(question:format(branch.name)) then
				run_in_background({ "branch", "--delete", "--force", branch.name }, { list = state.branches, label = "deleting…" })
			end
			return true
		end,
	})
end

-- Pushes the branch you're on, whichever one is selected.
function M.push()
	local current = git.get_current_branch()
	if not current or current.id == "HEAD" then
		util.warn("you're not on a branch")
		return
	end
	local options = { list = state.branches, label = "pushing…" }

	-- What it follows on the remote: "refs/remotes/origin/main", "origin", "refs/heads/main".
	local format = "--format=%(upstream)%00%(upstream:remotename)%00%(upstream:remoteref)"
	local info = vim.trim(run.git({ "for-each-ref", format, current.id }) or "")
	local upstream, remote, remote_ref = unpack(vim.split(info, "\0"))
	if upstream == "" then
		local remotes = vim.split(run.git({ "remote" }) or "", "\n", { trimempty = true })
		remote = vim.list_contains(remotes, "origin") and "origin" or remotes[1]
		if not remote then
			util.warn("this repository has no remote")
		elseif util.confirm(("%s isn't on a remote yet. Push it to %s?"):format(current.name, remote)) then
			run_in_background({ "push", "--set-upstream", remote, current.name }, options)
		end
		return
	end

	-- Commits on the remote that you don't have. Pushing would throw them away, so git
	-- refuses that. But it's what you want after changing a commit you had already pushed.
	-- If the remote branch is gone there are none, a normal push makes it again.
	local missing = ""
	if run.git({ "for-each-ref", upstream }) ~= "" then
		missing = vim.trim(run.git({ "log", "--format=  %h %an: %s", "--no-show-signature", "HEAD.." .. upstream, "--" }) or "")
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
	if util.confirm(question) then
		-- with-lease: refuses if somebody has pushed since your last fetch. if-includes: also
		-- if you've fetched their commits, but never had them in your branch. The last
		-- argument makes sure that it's only about this branch, whatever your git config says.
		local args = { "push", "--force-with-lease", "--force-if-includes", remote, current.id .. ":" .. remote_ref }
		run_in_background(args, options)
	end
end

function M.pull()
	if save_all_buffers() then
		run_in_background({ "pull", "--ff-only" }, { list = state.branches, label = "pulling…" })
	end
end

function M.fetch()
	run_in_background({ "fetch" }, { list = state.branches, label = "fetching…", message = "fetched" })
end

-- Returns the selected commit, or warns you and returns nil.
local function get_selected_commit()
	local commit = lists.get_selected(state.commits)
	if commit and commit.hash and not commit.is_stash then
		return commit
	end
	util.warn("select a commit first")
end

-- Takes back the last commit, its changes are staged again.
function M.undo_commit()
	local commit = get_selected_commit()
	if not commit then
		return
	elseif commit.hash ~= vim.trim(run.git({ "rev-parse", "HEAD" }) or "") then
		util.warn("you can only undo the last commit of the branch you're on")
		return
	elseif #commit.parents ~= 1 then
		util.warn("can't undo a merge or the very first commit")
		return
	elseif warn_unfinished() then
		return
	elseif git.is_pushed("HEAD") and not util.confirm("You've already pushed this commit. Undoing it means you'll have to force push. Go on?") then
		return
	end
	local message = git.get_message("HEAD")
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
	local is_on_branch = vim.trim(run.git({ "rev-list", "--count", commit.hash, "--not", "HEAD" }) or "") == "0"
	if not is_on_branch then
		util.warn("this commit isn't on the branch you're on")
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
function M.reword_commit()
	local commit = get_selected_commit()
	if not commit or warn_unfinished() or not check_on_branch(commit) then
		return
	elseif vim.trim(run.git({ "config", "--type=bool", "--default=false", "commit.gpgsign" }) or "") == "true" then
		util.warn("you sign your commits, please do this in lazygit so they're signed again")
		return
	end
	local head = vim.trim(run.git({ "rev-parse", "HEAD" }) or "")
	local question = "You've already pushed this commit. Changing it means you'll have to force push. Go on?"
	if git.is_pushed(commit.hash) and not util.confirm(question) then
		return
	end
	local old_message = git.get_message(commit.hash)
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
function M.fix_commit()
	local commit = get_selected_commit()
	if not commit then
		return
	end
	local _, staged = git.get_files()
	if warn_unfinished() then
		return
	elseif #staged == 0 then
		util.warn("nothing is staged")
		return
	elseif not check_on_branch(commit) then
		return
	elseif #commit.parents > 1 or run.git({ "rev-list", "--merges", "--max-count=1", commit.hash .. "..HEAD" }) ~= "" then
		util.warn("there's a merge in between, please do this one in lazygit")
		return
	end

	local question = ('Add %d staged file%s to "%s"?'):format(#staged, #staged == 1 and "" or "s", commit.subject)
	if git.is_pushed(commit.hash) then
		question = question .. "\nYou've already pushed this commit, so you'll have to force push."
	end
	if not util.confirm(question) or not save_all_buffers() then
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
				util.warn("this conflicts with a later commit, so nothing was changed")
			end
			return code == 2
		end,
	})
end

-- Makes a new commit that does the opposite of the selected one.
function M.revert_commit()
	local commit = get_selected_commit()
	if not commit or not util.confirm(('Revert "%s"?'):format(commit.subject)) or not save_all_buffers() then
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

function M.create_branch_from_commit()
	local commit = get_selected_commit()
	if commit then
		create_branch(commit.id, commit.hash)
	end
end

-- Returns the selected stash, or warns you and returns nil.
local function get_selected_stash()
	local stash = lists.get_selected(state.commits)
	if not stash or not stash.is_stash then
		util.warn('select a stash first, they\'re under "Stashes" in the branches')
		return
	end
	-- Git only knows stashes by their number, and that changes if you drop another one, in
	-- lazygit for example.
	if vim.trim(run.git({ "rev-parse", stash.name }) or "") ~= stash.hash then
		util.warn("your stashes have changed, please try again")
		panes.refresh()
		return
	end
	return stash
end

-- Puts back the changes in the selected stash. command is "apply" or "pop", which also
-- removes the stash. If there are conflicts, git always keeps it.
local function restore_stash(command)
	local stash = get_selected_stash()
	if not stash or not save_all_buffers() then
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

function M.apply_stash()
	restore_stash("apply")
end

function M.pop_stash()
	restore_stash("pop")
end

function M.drop_stash()
	local stash = get_selected_stash()
	if stash and util.confirm(('Drop the stash "%s"? You can\'t get it back.'):format(stash.subject)) then
		run_in_background({ "stash", "drop", "--quiet", stash.name }, {
			list = state.commits,
			label = "dropping…",
			message = "dropped: " .. stash.subject,
		})
	end
end

return M
