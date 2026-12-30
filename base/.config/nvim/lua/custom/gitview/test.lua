-- Tests for gitview. Run them after a change, from anywhere:
--
--   nvim -l ~/.config/nvim/lua/custom/gitview/test.lua
--
-- Each test makes a new repository in a temporary folder, starts a second Neovim in it
-- without your config, presses keys in there, and checks what git and the lists say. To run
-- only some of them, add a part of their name: ... test.lua stash

local here = vim.fs.dirname(vim.fs.abspath(debug.getinfo(1, "S").source:sub(2)))
local config_dir = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(here))) -- has lua/custom/gitview

local tests = {} -- { name, function }, in this order
local child -- the second Neovim
local repo -- its repository

-- Helpers ---------------------------------------------------------------------

local function sh(script)
	local result = vim.system({ "sh", "-c", script }, { cwd = repo, text = true }):wait()
	assert(result.code == 0, script .. "\n" .. result.stderr)
	return vim.trim(result.stdout)
end

-- What Neovim is waiting for: "r" is a message that needs <Enter>, "r?" a question.
local function get_prompt()
	local mode = vim.rpcrequest(child, "nvim_get_mode")
	return mode.blocking and mode.mode or nil
end

local function lua(code, ...)
	-- Neovim only answers after the prompt is gone, so without this we'd wait forever.
	assert(not get_prompt(), "Neovim is waiting for a key, mode " .. tostring(get_prompt()))
	return vim.rpcrequest(child, "nvim_exec_lua", code, { ... })
end

-- Waits until a function returns something that isn't nil or false.
local function wait_for(what, condition)
	local ok = vim.wait(5000, function()
		return condition() and true or false
	end, 20)
	assert(ok, "waited too long for: " .. what)
end

-- Presses keys, and waits until Neovim has handled them.
local function press(keys)
	vim.rpcrequest(child, "nvim_input", keys)
	vim.wait(150)
	for _ = 1, 10 do
		local prompt = get_prompt()
		if prompt ~= "r" and prompt ~= "rm" then
			break
		end
		vim.rpcrequest(child, "nvim_input", "<CR>")
		vim.wait(50)
	end
end

-- Returns the text of a list: "files", "commits" or "branches".
local function get_list(name)
	return lua([[
		local list = require("custom.gitview.state")[...]
		return table.concat(vim.api.nvim_buf_get_lines(list.buf, 0, -1, false), "\n")
	]], name)
end

-- Goes to a list and selects the first line with this text.
local function select_line(name, text)
	local found = lua([[
		local name, text = ...
		local list = require("custom.gitview.state")[name]
		vim.api.nvim_set_current_win(list.win)
		for i, line in ipairs(vim.api.nvim_buf_get_lines(list.buf, 0, -1, false)) do
			if line:find(text, 1, true) then
				vim.api.nvim_win_set_cursor(list.win, { i, 0 })
				return true
			end
		end
	]], name, text)
	assert(found, ("%q isn't in %s:\n%s"):format(text, name, get_list(name)))
	vim.wait(200) -- for the preview
end

local function is_equal(actual, expected)
	assert(actual == expected, ("expected %q, got %q"):format(expected, actual))
end

local function wait_for_git(script, expected)
	local actual
	vim.wait(5000, function()
		actual = sh(script)
		return actual == expected
	end, 50)
	is_equal(actual, expected)
	vim.wait(150) -- for the refresh after it
end

-- Commits a file with this text.
local function commit(path, text, message)
	vim.fn.writefile(vim.split(text, "\n"), vim.fs.joinpath(repo, path))
	sh(("git add -- '%s' && git commit -qm '%s'"):format(path, message))
end

local function open()
	child = vim.fn.jobstart({ vim.v.progpath, "-n", "--clean", "--embed", "--headless" }, { rpc = true, cwd = repo })
	vim.rpcrequest(child, "nvim_ui_attach", 160, 45, {})
	lua([[
		vim.opt.runtimepath:prepend(...)
		vim.cmd.edit("a.txt")
		require("custom.gitview").setup()
		require("custom.gitview").toggle_ui()
	]], config_dir)
	vim.wait(400)
end

local function test(name, action)
	table.insert(tests, { name = name, action = action })
end

-- Tests -----------------------------------------------------------------------

test("stage and unstage one file", function()
	sh("echo change >> a.txt")
	open()
	select_line("files", "M a.txt")
	press("s")
	is_equal(sh("git status --short"), "M  a.txt")
	press("s")
	is_equal(sh("git status --short"), "M a.txt") -- " M", but sh() trims
	is_equal(sh("git diff --name-only"), "a.txt")
end)

test("stage and unstage all files", function()
	sh("echo change >> a.txt; echo new > 'it'\\''s new.txt'")
	open()
	press("a")
	is_equal(sh("git diff --cached --name-only | wc -l | tr -d ' '"), "2")
	press("a")
	is_equal(sh("git diff --cached --name-only"), "")
end)

test("stage a part of a file in the diff", function()
	commit("b.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9", "nine lines")
	sh("sed -i.bak -e 's/^1$/one/' -e 's/^9$/nine/' b.txt; rm b.txt.bak")
	open()
	select_line("files", "M b.txt")
	press("<CR>ggdp") -- the first change, from the working side
	wait_for_git("git show :b.txt | tr '\\n' ' '", "one 2 3 4 5 6 7 8 9")
end)

test("commit, a cancelled message comes back", function()
	sh("echo change >> a.txt; git add a.txt")
	open()
	press("c")
	press("My message<Esc>")
	press("q")
	is_equal(sh("git log -1 --format=%s"), "first")
	press("c")
	press("<CR>")
	wait_for_git("git log -1 --format=%s", "My message")
end)

test("amend", function()
	sh("echo change >> a.txt; git add a.txt")
	open()
	press("A")
	press("ggcwchanged<Esc><CR>")
	wait_for_git("git log --format=%s | tr '\\n' ' '", "changed")
	is_equal(sh("git status --short"), "")
end)

test("discard asks first", function()
	sh("echo change >> a.txt")
	open()
	select_line("files", "M a.txt")
	press("dn")
	is_equal(sh("git diff --name-only"), "a.txt")
	press("dy")
	wait_for_git("git diff --name-only", "")
end)

-- Puts a line at the top of an open file without saving it.
local function edit_buffer(name, text)
	lua([[
		local name, text = ...
		vim.api.nvim_buf_set_lines(vim.fn.bufnr(name), 0, 0, false, { text })
	]], name, text)
end

local function get_messages()
	return lua([[return vim.fn.execute("messages")]])
end

test("discard also takes unsaved changes, undo brings them back", function()
	sh("echo change >> a.txt")
	open()
	edit_buffer("a.txt", "unsaved")
	select_line("files", "M a.txt")
	press("dn")
	assert(lua("return vim.bo[vim.fn.bufnr('a.txt')].modified"), "it's gone already")
	press("dy")
	wait_for_git("git diff --name-only", "")
	is_equal(lua("return vim.fn.getbufline('a.txt', 1, '$')")[1], "a")
	assert(not lua("return vim.bo[vim.fn.bufnr('a.txt')].modified"), "still unsaved")
	lua("vim.api.nvim_buf_call(vim.fn.bufnr('a.txt'), function() vim.cmd('silent undo') end)")
	is_equal(lua("return vim.fn.getbufline('a.txt', 1, '$')")[1], "unsaved")
end)

test("discard an untracked file with unsaved changes", function()
	sh("echo new > n.txt")
	open()
	select_line("files", "n.txt") -- the preview opens it
	edit_buffer("n.txt", "unsaved")
	press("dy")
	wait_for_git("git status --short", "")
	is_equal(sh("ls"), "a.txt")
end)

test("discard staged files", function()
	commit("old name.txt", "1\n2\n3\n4\n5\n6", "to rename")
	commit("gone.txt", "gone", "to delete")
	sh("echo staged >> a.txt; echo new > new.txt; git rm -q gone.txt; git mv 'old name.txt' 'new name.txt'; git add .")
	sh("echo unstaged >> a.txt; echo unstaged >> new.txt; echo unstaged >> 'new name.txt'")
	open()
	for _, text in ipairs({ "M a.txt", "A new.txt", "D gone.txt", "R " }) do
		select_line("files", "Staged") -- the same file is also under "Unstaged"
		lua([[
			local list = require("custom.gitview.state").files
			for line, file in pairs(list.items) do
				if file.staged and file.status == ... then
					vim.api.nvim_win_set_cursor(list.win, { line, 0 })
				end
			end
		]], text:sub(1, 1))
		press("dy")
		vim.wait(200)
	end
	is_equal(sh("git status --short"), "")
	is_equal(sh("ls"), "a.txt\ngone.txt\nold name.txt")
end)

test("discard an unstaged change keeps what's staged", function()
	sh("echo staged >> a.txt; git add .; echo unstaged >> a.txt")
	open()
	select_line("files", "M a.txt")
	lua([[
		local list = require("custom.gitview.state").files
		for line, file in pairs(list.items) do
			if not file.staged and file.path then
				vim.api.nvim_win_set_cursor(list.win, { line, 0 })
			end
		end
	]])
	press("dy")
	wait_for_git("git status --short", "M  a.txt")
	is_equal(sh("cat a.txt"), "a\nstaged")
end)

test("discard doesn't touch a new file with the name of a deleted one", function()
	sh("git rm -q --cached a.txt; echo mine > a.txt")
	open()
	select_line("files", "D a.txt")
	press("dy")
	is_equal(sh("cat a.txt"), "mine")
	assert(get_messages():find("also a new file", 1, true), get_messages())
end)

test("discard after git add -N", function()
	sh("echo new > n.txt; git add -N n.txt")
	open()
	select_line("files", "n.txt")
	press("dy")
	wait_for_git("git status --short", "")
	is_equal(sh("ls"), "a.txt")
end)

test("discard says why it can't do a submodule", function()
	sh("git init -q sub; cd sub; echo 1 > f; git add f; git commit -qm s; cd ..; git add sub 2>/dev/null; git commit -qm sub; echo 2 > sub/f")
	open()
	select_line("files", "sub")
	press("d")
	assert(get_messages():find("another repository", 1, true), get_messages())
	is_equal(sh("cat sub/f"), "2")
end)

test("offers to save files first", function()
	sh("git branch other; echo change >> a.txt; echo b > b.txt")
	open()
	edit_buffer("a.txt", "unsaved")
	select_line("files", "M a.txt")
	press("sn")
	is_equal(sh("git diff --cached --name-only"), "")
	press("sy")
	wait_for_git("git show :a.txt | head -1", "unsaved")

	-- Also a file that isn't in a window.
	lua("vim.cmd.badd('b.txt') vim.fn.bufload('b.txt')")
	edit_buffer("b.txt", "also unsaved")
	select_line("branches", "other")
	press("sy")
	wait_for_git("git branch --show-current", "other")
	is_equal(sh("head -1 b.txt"), "also unsaved")
end)

test("stops if a file can't be saved", function()
	sh("git branch other")
	open()
	edit_buffer("a.txt", "unsaved")
	lua("vim.bo[vim.fn.bufnr('a.txt')].readonly = true")
	select_line("branches", "other")
	press("sy")
	vim.wait(300)
	is_equal(sh("git branch --show-current"), "main")
	assert(get_messages():find("couldn't save a.txt", 1, true), get_messages())
end)

test("no amending during a rebase, except where it stops for that", function()
	sh("git switch -qc other; echo o > a.txt; git commit -qam other; git switch -q main; echo m > a.txt; git commit -qam mine")
	sh("git rebase other >/dev/null 2>&1 || true; echo both > a.txt; git add a.txt")
	open()
	select_line("files", "a.txt")
	press("A")
	assert(get_messages():find("finish the rebase first", 1, true), get_messages())
	press("<Esc>")
	sh("GIT_EDITOR=true git rebase --continue >/dev/null 2>&1; GIT_SEQUENCE_EDITOR='sed -i.bak s/^pick/edit/' git rebase -q -i HEAD~1 >/dev/null 2>&1")
	press("A")
	press("<Esc>ccchanged<Esc><CR>")
	wait_for_git("git log -1 --format=%s", "changed")
end)

test("stash, with untracked files, and pop", function()
	sh("echo change >> a.txt; mkdir 'a dir'; echo new > 'a dir/new.txt'")
	open()
	press("S")
	press("my stash<CR>")
	wait_for_git("git status --short", "")
	select_line("branches", "Stashes")
	select_line("commits", "my stash")
	press("p")
	wait_for_git("git status --short | wc -l | tr -d ' '", "2")
	is_equal(sh("git stash list"), "")
end)

test("undo the last commit", function()
	commit("b.txt", "b", "second")
	open()
	select_line("commits", "second")
	press("u")
	wait_for_git("git log -1 --format=%s", "first")
	is_equal(sh("git status --short"), "A  b.txt")
end)

test("fixup of an older commit", function()
	commit("b.txt", "b", "second")
	commit("c.txt", "c", "third")
	sh("echo more >> b.txt; git add b.txt")
	open()
	select_line("commits", "second")
	press("Fy")
	wait_for_git("git show --format= HEAD~1 | grep -c '^+more'", "1")
	is_equal(sh("git log --format=%s | tr '\\n' ' '"), "third second first")
end)

test("fixup with a conflict changes nothing", function()
	commit("b.txt", "b", "second")
	commit("b.txt", "something else", "third")
	sh("echo other > b.txt; git add b.txt")
	local before = sh("git rev-parse HEAD; git status --short")
	open()
	select_line("commits", "second")
	press("Fy")
	wait_for("git to finish", function()
		return lua([[return require("custom.gitview.state").running == nil]])
	end)
	is_equal(sh("git rev-parse HEAD; git status --short"), before)
end)

test("edit an older message, below a merge", function()
	commit("b.txt", "b", "second")
	sh("git switch -qc side")
	commit("c.txt", "c", "on side")
	sh("git switch -q main; git merge -q --no-ff -m merge side; echo x >> a.txt; git add a.txt; echo y >> a.txt")
	local before = sh("git log --format='%T %an %ad'; git status --short")
	open()
	select_line("commits", "second")
	press("e")
	press("ggdGi\"New\" 'message'<Esc><CR>")
	wait_for_git("git log --format=%s | grep -c \"\\\"New\\\" 'message'\"", "1")
	is_equal(sh("git log --format='%T %an %ad'; git status --short"), before)
end)

test("revert", function()
	commit("b.txt", "b", "second")
	open()
	select_line("commits", "second")
	press("ry")
	wait_for_git("git ls-files", "a.txt")
end)

test("make, switch and delete branches", function()
	open()
	select_line("branches", "main")
	press("n")
	press("topic<CR>")
	wait_for_git("git branch --show-current", "topic")
	select_line("branches", "main")
	press("s")
	wait_for_git("git branch --show-current", "main")
	select_line("branches", "topic")
	press("dy")
	wait_for_git("git branch --format='%(refname:short)'", "main")
end)

test("merge with a conflict, take theirs, finish", function()
	sh("git switch -qc side")
	commit("a.txt", "theirs", "on side")
	sh("git switch -q main")
	commit("a.txt", "ours", "on main")
	open()
	select_line("branches", "side")
	press("my")
	wait_for("the conflict view", function()
		return lua([[return require("custom.gitview.state").conflict_view ~= nil]])
	end)
	lua([[vim.api.nvim_set_current_win(require("custom.gitview.state").left.win)]]) -- theirs
	press("dp")
	press("<Esc>")
	lua([[vim.cmd("wall")]])
	vim.wait(200)
	is_equal(sh("cat a.txt"), "theirs")
	select_line("files", "a.txt")
	press("s")
	press("c")
	press("<CR>")
	wait_for_git("git log -1 --format=%p | wc -w | tr -d ' '", "2")
end)

test("push, and force push after an amend", function()
	sh("git init -q --bare .git/remote.git; git remote add origin \"$PWD/.git/remote.git\"")
	open()
	select_line("branches", "main")
	press("Py") -- isn't on a remote yet
	wait_for_git("git rev-parse origin/main 2>/dev/null || true", sh("git rev-parse main"))
	sh("git commit -q --amend -m changed")
	press("R")
	press("Pn")
	assert(sh("git rev-parse origin/main") ~= sh("git rev-parse main"), "it pushed after a no")
	press("Py")
	wait_for_git("git rev-parse origin/main", sh("git rev-parse main"))
end)

test("arrows, and remote branches of a clone", function()
	sh("git init -q --bare .git/remote.git; git remote add origin \"$PWD/.git/remote.git\"; git push -qu origin main")
	sh("git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main")
	-- A newer branch, so that git's empty line for origin/HEAD isn't the first one.
	sh("git switch -qc newer; GIT_COMMITTER_DATE='2090-01-01 00:00' git commit -q --allow-empty -m newer")
	sh("git push -q origin newer; git switch -q main; git branch -qD newer")
	commit("b.txt", "b", "second")
	open()
	wait_for("the arrows", function()
		return lua([[return require("custom.gitview.state").branches.distances["refs/heads/main"] == "↑1"]])
	end)
	select_line("branches", "main")
	press("<Tab>")
	is_equal(vim.trim(get_list("branches")), "origin/newer\n    origin/main")
end)

test("the graph, and a filter", function()
	sh("git switch -qc side")
	commit("b.txt", "b", "on side")
	sh("git switch -q main")
	commit("c.txt", "c", "on main")
	open()
	select_line("commits", "Uncommitted")
	assert(not get_list("commits"):find("on side", 1, true), "the branch tab shows another branch")
	press("<Tab>")
	assert(get_list("commits"):find("on side", 1, true), "the graph doesn't show the other branch")
	press("<Tab>")
	lua([[require("custom.gitview.filters").set_filters({ file = "c.txt" })]])
	vim.wait(200)
	assert(not get_list("commits"):find("first", 1, true), "the filter doesn't work")
end)

test("the layout is restored, q closes everything", function()
	sh("echo change >> a.txt")
	open()
	local count = lua("return #vim.api.nvim_tabpage_list_wins(0)")
	press("<CR>:q<CR>")
	vim.wait(200)
	is_equal(lua("return #vim.api.nvim_tabpage_list_wins(0)"), count)
	press("<Esc>")
	select_line("files", "a.txt")
	press("q")
	is_equal(lua("return #vim.api.nvim_list_tabpages()"), 1)
end)

-- Running them ----------------------------------------------------------------

-- Your own git config shouldn't matter, and shouldn't be changed.
vim.env.GIT_CONFIG_GLOBAL = "/dev/null"
vim.env.GIT_CONFIG_NOSYSTEM = "1"
for _, who in ipairs({ "AUTHOR", "COMMITTER" }) do
	vim.env["GIT_" .. who .. "_NAME"] = "Test"
	vim.env["GIT_" .. who .. "_EMAIL"] = "test@example.com"
end

local failed, count = 0, 0
for _, case in ipairs(tests) do
	if case.name:find(arg[1] or "", 1, true) then
		count = count + 1
		repo = vim.fn.tempname()
		vim.fn.mkdir(repo, "p")
		repo = vim.uv.fs_realpath(repo)
		sh("git init -q -b main")
		commit("a.txt", "a", "first")

		local ok, message = xpcall(case.action, debug.traceback)
		if ok then
			local errors = lua([[return vim.fn.execute("messages")]])
			if errors:find("stack traceback", 1, true) then
				ok, message = false, errors
			end
		end
		if child then
			vim.fn.jobstop(child)
			child = nil
		end
		print((ok and "ok      " or "FAILED  ") .. case.name .. (ok and "" or "\n" .. message))
		failed = failed + (ok and 0 or 1)
	end
end
print(("\n%d tests, %d failed"):format(count, failed))
os.exit(failed == 0 and 0 or 1)
