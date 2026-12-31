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

local function get_messages()
	return lua([[return vim.fn.execute("messages")]])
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
		-- What the tests look for, whatever your own settings are.
		local config = require("custom.gitview.config")
		config.open_symbol, config.collapsed_symbol = "▼", "▶"
		config.author_width = 10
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

-- Makes changes in several directories.
local function make_tree()
	sh("mkdir -p lua/custom/git docs 'x y'; echo 1 > lua/custom/git/one.lua; echo 2 > lua/custom/git/two.lua")
	sh("echo 3 > lua/custom/init.lua; echo 4 > docs/help.txt; echo 5 > 'x y/z'; echo change >> a.txt")
end

local function get_shown_file()
	return lua([[local shown = require("custom.gitview.state").shown_file; return shown and shown.path or ""]])
end

test("files are in a tree", function()
	make_tree()
	open()
	is_equal(get_list("files"), table.concat({
		"    ▼ docs/",
		"      ? help.txt",
		"    ▼ lua/custom/",
		"      ▼ git/",
		"        ? one.lua",
		"        ? two.lua",
		"      ? init.lua",
		"    ▼ x y/",
		"      ? z",
		"    M a.txt",
		"",
		"Staged (0)",
	}, "\n"))
	is_equal(get_shown_file(), "docs/help.txt")
	select_line("files", "lua/custom/")
	is_equal(get_shown_file(), "lua/custom/git/one.lua") -- the first file in it
end)

test("the status of a file has a colour", function()
	commit("gone", "gone", "second")
	commit("moved", "1\n2\n3\n4", "third")
	sh("mkdir d; echo 1 > d/added; git add d; git mv moved renamed; rm gone; echo x >> a.txt; echo 1 > new")
	open()
	is_equal(lua([[
		local list = require("custom.gitview.state").files
		local found = {}
		for line = 1, vim.api.nvim_buf_line_count(list.buf) do
			for first, last, group in (list.highlights[line] or ""):gmatch("(%d+),(%d+),(%w+);") do
				-- + 2 for the indent, see draw_highlights()
				local text = vim.api.nvim_buf_get_lines(list.buf, line - 1, line, false)[1]:sub(first + 3, last + 2)
				table.insert(found, text .. " " .. group:gsub("Gitview", ""))
			end
		end
		return table.concat(found, ", ")
	]]), "M Changed, D Deleted, ? Added, A Added, R Renamed")
end)

test("the authors are in a column", function()
	for name, message in vim.spairs({ Bo = "short name", ["Alexandra Longname"] = "long name", ["山田太郎山田太郎"] = "wide name" }) do
		sh(("git commit -q --allow-empty --author='%s <a@b>' -m '%s'"):format(name, message))
	end
	sh("git branch other")
	open()
	-- Returns the author and the message, and checks that all messages start in the same column.
	local function get_authors()
		local found, columns = {}, {}
		for _, line in ipairs(vim.split(get_list("commits"), "\n")) do
			local before, author, message = line:match("^(.-%x%x%x%x%x%x%x+ )(.-) +(%[?[%a*]*%]? ?%[?%a*%]? ?%a+ name)$")
			if before then
				columns[vim.fn.strdisplaywidth(line:sub(1, #line - #message))] = true
				table.insert(found, author)
			end
		end
		is_equal(#vim.tbl_keys(columns), 1)
		table.sort(found)
		return table.concat(found, "|")
	end
	is_equal(get_authors(), "Alexandra…|Bo|山田太郎…")
	select_line("commits", "short name")
	press("<Tab>")
	is_equal(get_authors(), "Alexandra…|Bo|山田太郎…")

	-- Without them.
	lua("require('custom.gitview.config').author_width = 0")
	press("<Tab>")
	lua("require('custom.gitview.state').commits.loads = {} require('custom.gitview.state').commits.shown = nil")
	press("R")
	assert(get_list("commits"):find("%x+ short name"), get_list("commits"))
end)

test("collapse and open a directory", function()
	make_tree()
	open()
	select_line("files", "lua/custom/")
	press("<CR>")
	assert(get_list("files"):find("▶ lua/custom/ (3)", 1, true), get_list("files"))
	assert(not get_list("files"):find("init.lua", 1, true), get_list("files"))
	press("R")
	assert(get_list("files"):find("▶ lua/custom/ (3)", 1, true), "a refresh opened it")
	press("j")
	is_equal(get_shown_file(), "x y/z")
	press("k<CR>")
	assert(get_list("files"):find("two.lua", 1, true), get_list("files"))
end)

test("stage and unstage a directory", function()
	make_tree()
	open()
	select_line("files", "lua/custom/")
	press("s")
	is_equal(sh("git diff --cached --name-only | wc -l | tr -d ' '"), "3")
	vim.wait(200)
	is_equal(get_shown_file(), "x y/z") -- moved on
	is_equal(vim.trim(lua("return vim.api.nvim_get_current_line()")), "? z") -- on the file, not on "x y/"
	select_line("files", "lua/custom/")
	press("s")
	is_equal(sh("git diff --cached --name-only"), "")
end)

test("staging a directory leaves conflicts in it alone", function()
	sh("mkdir d; echo 1 > d/c; echo 1 > d/n; git add .; git commit -qm d; git switch -qc other; echo o > d/c; git commit -qam o")
	sh("git switch -q main; echo m > d/c; git commit -qam m; git merge other >/dev/null || true; echo 2 > d/n")
	open()
	lua([[
		local list = require("custom.gitview.state").files
		for line, item in pairs(list.items) do
			if item.files and not item.files[1].conflicted then
				vim.api.nvim_win_set_cursor(list.win, { line, 0 })
			end
		end
	]])
	press("s")
	is_equal(sh("git status --short"), "UU d/c\nM  d/n")
	select_line("files", "d/") -- the conflicts come first
	press("s")
	is_equal(sh("git status --short"), "UU d/c\nM  d/n")
	assert(get_messages():find("d/c: this file still has conflict markers", 1, true), get_messages())
end)

test("staging one file after the other skips directories", function()
	make_tree()
	open()
	for count, shown in ipairs({ "lua/custom/git/one.lua", "lua/custom/git/two.lua", "lua/custom/init.lua", "x y/z", "a.txt" }) do
		press("s")
		vim.wait(200)
		is_equal(get_shown_file(), shown)
		is_equal(sh("git diff --cached --name-only | wc -l | tr -d ' '"), tostring(count))
	end
	press("s")
	vim.wait(200)
	is_equal(sh("git diff --cached --name-only | wc -l | tr -d ' '"), "6")
	is_equal(get_shown_file(), "a.txt") -- the last one: follows it to the staged files
end)

test("saving in the diff keeps a directory collapsed", function()
	make_tree()
	open()
	select_line("files", "lua/custom/")
	press("<CR>")
	lua([[
		vim.api.nvim_set_current_win(require("custom.gitview.state").right.win)
		vim.api.nvim_buf_set_lines(0, 0, 0, false, { "more" })
		vim.cmd("silent write")
	]])
	vim.wait(300)
	assert(get_list("files"):find("▶ lua/custom/ (3)", 1, true), get_list("files"))
	is_equal(get_shown_file(), "lua/custom/git/one.lua")
	press("<Esc>")
	select_line("files", "a.txt")
end)

test("the history of a file and a directory", function()
	commit("b.txt", "b", "other")
	sh("mkdir -p d/e; echo 1 > d/e/f; echo 1 > d/g; git add .; git commit -qm 'in d'; echo 2 > d/e/f; git commit -qam 'also in d'; echo 3 > d/g; git commit -qam 'only g'; echo x >> d/e/f")
	open()
	select_line("files", "d/e/")
	press("H")
	vim.wait(300)
	local commits = get_list("commits")
	assert(commits:find("also in d", 1, true) and not commits:find("only g", 1, true), commits)
	select_line("commits", "in d")
	vim.wait(200)
	press("<BS>")
	press("l")
	vim.wait(200)
	assert(get_list("commits"):find("other", 1, true), get_list("commits"))
end)

test("stage one of two deletions", function()
	commit("b.txt", "1\n2\n3\n4\n5\n6", "six lines")
	sh("sed -i.bak -e 2d -e 5d b.txt; rm b.txt.bak")
	open()
	select_line("files", "M b.txt")
	press("<CR>2ggdp") -- on 3, the line below the first deletion
	wait_for_git("git show :b.txt | tr '\\n' ' '", "1 3 4 5 6")
end)

test("stage one of two deleted lines next to each other", function()
	commit("b.txt", "1\n2\n3\n4", "four lines")
	sh("sed -i.bak -e 2,3d b.txt; rm b.txt.bak")
	open()
	select_line("files", "M b.txt")
	press("<CR>")
	lua([[vim.api.nvim_set_current_win(require("custom.gitview.state").left.win)]])
	press("2ggdd") -- in the staged version
	wait_for_git("git show :b.txt | tr '\\n' ' '", "1 3 4")
end)

-- Goes to a line of the "left" or "right" side of the diff.
local function go_to(side, line)
	lua([[
		local side, line = ...
		local win = require("custom.gitview.state")[side].win
		vim.api.nvim_set_current_win(win)
		vim.api.nvim_win_set_cursor(win, { line, 0 })
	]], side, line)
end

test("both sides of the diff start at the top", function()
	local function get_lines(first, last, text)
		local lines = {}
		for i = first, last do
			table.insert(lines, (text or "line ") .. i)
		end
		return lines
	end
	local numbers = get_lines(1, 300)
	local versions = {
		deleted = vim.list_extend(get_lines(1, 100), get_lines(200, 300)),
		added = vim.list_extend(vim.list_extend(get_lines(1, 100), get_lines(1, 90, "added ")), get_lines(101, 300)),
		top = vim.list_extend(get_lines(1, 80, "added "), numbers),
	}
	for name in pairs(versions) do
		vim.fn.writefile(numbers, vim.fs.joinpath(repo, name))
	end
	sh("git add .; git commit -qm files")
	for name, lines in pairs(versions) do
		vim.fn.writefile(lines, vim.fs.joinpath(repo, name))
	end
	open()

	-- What's on each row of the screen has to be the same, or a gap on one side.
	local function check(name)
		select_line("files", "M " .. name)
		is_equal(lua([[
			vim.cmd("redraw")
			local state = require("custom.gitview.state")
			local function get_row(win, row)
				local position, text = vim.api.nvim_win_get_position(win), ""
				for col = 1, 25 do
					text = text .. vim.fn.screenstring(position[1] + row, position[2] + col)
				end
				return vim.trim(text)
			end
			-- Without the last row: if a gap is larger than the window, there's still a line there.
			for row = 2, vim.api.nvim_win_get_height(state.left.win) - 1 do
				local left, right = get_row(state.left.win, row), get_row(state.right.win, row)
				-- A gap on one side is fine, but only next to a line that was added or deleted.
				local is_gap = left:find("^%-%-%-") and right:find("^added") or right:find("^%-%-%-") and left:find("^line")
				if left ~= right and not is_gap then
					return ("%s: %s | %s"):format(row, left, right)
				end
			end
			local function get_top(win)
				local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
				return ("line %d, cursor %d"):format(view.topline, view.lnum)
			end
			return get_top(state.left.win) .. " | " .. get_top(state.right.win)
		]]), "line 1, cursor 1 | line 1, cursor 1")
	end
	for _ = 1, 2 do
		for name in vim.spairs(versions) do
			check(name)
		end
		for name in vim.spairs(versions) do -- the second time you've been in there
			select_line("files", "M " .. name)
			go_to("right", 150)
			press("zz<Esc>")
		end
	end
	-- The preview doesn't change where you were in your own window.
	lua([[
		vim.api.nvim_set_current_tabpage(vim.api.nvim_list_tabpages()[1])
		vim.cmd("edit added | normal! 170G")
		vim.cmd("edit a.txt")
		require("custom.gitview").toggle_ui()
	]])
	select_line("files", "M deleted")
	select_line("files", "M added")
	press("o")
	is_equal(lua("return vim.fs.basename(vim.api.nvim_buf_get_name(0)) .. vim.api.nvim_win_get_cursor(0)[1]"), "added170")
end)

-- Each: what sed changes in the lines 1 to 9, where the cursor is, the keys, what's staged then.
for _, case in ipairs({
	{ "s/3/three/;s/7/seven/", "right", 3, "s", "1 2 three 4 5 6 7 8 9" },
	{ "s/3/three/;s/7/seven/", "left", 7, "s", "1 2 3 4 5 6 seven 8 9" },
	{ "3d;7d", "right", 3, "s", "1 2 4 5 6 7 8 9" }, -- below the deletion
	{ "3d;7d", "right", 2, "s", "1 2 4 5 6 7 8 9" }, -- above it
	{ "3d;7d", "left", 3, "s", "1 2 4 5 6 7 8 9" }, -- on it
	{ "3d;9d", "right", 7, "s", "1 2 3 4 5 6 7 8" }, -- at the end
	{ "1d;5d", "right", 1, "s", "2 3 4 5 6 7 8 9" }, -- at the start
	{ "3d;7d", "right", 4, "s", "1 2 3 4 5 6 7 8 9" }, -- no change here
	{ "3d;4d;5d", "left", 4, "Vs", "1 2 3 5 6 7 8 9" }, -- one of three
	{ "3a\\\nx\\\ny\\\nz", "right", 5, "Vs", "1 2 3 y 4 5 6 7 8 9" },
	{ "s/[345]/&&/", "right", 5, "Vks", "1 2 3 44 55 6 7 8 9" }, -- selected upwards
}) do
	local script, side, line, keys, expected = unpack(case)
	test(("s in the diff: %s, %s %d %s"):format(script:gsub("\n", " "), side, line, keys), function()
		commit("b.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9", "nine lines")
		sh(("sed -i.bak '%s' b.txt; rm b.txt.bak"):format(script))
		local working = sh("cat b.txt")
		open()
		select_line("files", "M b.txt")
		go_to(side, line)
		press(keys)
		vim.wait(200)
		is_equal(sh("git show :b.txt | tr '\\n' ' '"), expected)
		is_equal(sh("cat b.txt"), working)
	end)
end

test("s in the diff of a staged file unstages", function()
	commit("b.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9", "nine lines")
	for _, side in ipairs({ "left", "right" }) do
		sh("sed -i.bak 's/3/three/;s/7/seven/' b.txt; rm b.txt.bak; git add .")
		if not child then
			open()
		end
		press("R")
		select_line("files", "Staged")
		press("G")
		vim.wait(200)
		go_to(side, 3)
		press("s")
		wait_for_git("git show :b.txt | tr '\\n' ' '", "1 2 3 4 5 6 seven 8 9")
		press("<Esc>")
	end
end)

test("s in the diff, a part of a new file", function()
	sh("printf 'one\\ntwo\\nthree\\n' > new.txt")
	open()
	select_line("files", "new.txt")
	go_to("right", 2)
	press("Vs")
	wait_for_git("git show :new.txt", "two")
end)

test("s only stages in navigation mode, and your own s comes back", function()
	sh("echo change >> a.txt")
	open()
	lua([[vim.keymap.set("n", "s", "<Cmd>let g:mine = 1<CR>", { buffer = vim.fn.bufnr("a.txt") })]])
	select_line("files", "M a.txt")
	go_to("right", 2)
	press("s")
	wait_for_git("git diff --name-only", "")
	press("<Esc>")
	press("q")
	lua("vim.cmd.buffer('a.txt')")
	press("s")
	is_equal(lua("return vim.g.mine"), 1)
	is_equal(lua("return vim.fn.maparg('s', 'x')"), "")
end)

-- Returns the text of the menu, or false if it isn't open.
local function get_menu()
	return lua([[
		if vim.api.nvim_win_get_config(0).relative == "" then
			return false -- nil would come back as vim.NIL, and that counts as true
		end
		return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
	]])
end

test("the menu of the diff", function()
	commit("b.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9", "nine lines")
	sh("sed -i.bak 's/3/three/;s/7/seven/' b.txt; rm b.txt.bak")
	open()
	select_line("files", "M b.txt")
	go_to("right", 7)
	press("?")
	local menu = get_menu()
	assert(menu and menu:find("^Diff\n  s ") and menu:find("V s", 1, true), menu)
	for _, key in ipairs({ "q", "?", "<Esc>" }) do
		press(key)
		assert(not get_menu(), key .. " doesn't close it")
		is_equal(lua("return vim.api.nvim_win_get_cursor(0)[1]"), 7)
		press("?")
	end
	press("j<CR>") -- the one for a selection
	assert(get_menu(), "it can't do this one")
	press("s")
	wait_for_git("git show :b.txt | tr '\\n' ' '", "1 2 3 4 5 6 seven 8 9")
	press("gg?/Next<CR><CR>")
	is_equal(lua("return vim.api.nvim_win_get_cursor(0)[1]"), 3)
	press("?")
	press("/Back<CR><CR>")
	is_equal(lua("return vim.api.nvim_buf_get_name(0)"), "gitview://files")
end)

test("n and p in the diff, and text mode", function()
	commit("b.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9", "nine lines")
	sh("sed -i.bak 's/3/three/;s/7/seven/' b.txt; rm b.txt.bak")
	open()
	select_line("files", "M b.txt")
	local function get_state()
		return lua([[
			local is_text = vim.wo.winbar:find("TEXT", 1, true) and "TEXT" or vim.wo.winbar:find("NAV", 1, true) and "NAV"
			local name = vim.fs.basename(vim.api.nvim_buf_get_name(0))
			return ("%s %s %d"):format(name, is_text, vim.api.nvim_win_get_cursor(0)[1])
		]])
	end
	for _, side in ipairs({ "left", "right" }) do
		go_to(side, 1)
		local name = side == "left" and "b.txt (staged)" or "b.txt"
		press("n")
		is_equal(get_state(), name .. " NAV 3")
		press("n")
		is_equal(get_state(), name .. " NAV 7")
		press("p")
		is_equal(get_state(), name .. " NAV 3")
	end

	-- In text mode they're Neovim's own keys again.
	press("i")
	is_equal(get_state(), "b.txt TEXT 3")
	press("yyp")
	is_equal(get_state(), "b.txt TEXT 4")
	press("inew <Esc>")
	is_equal(lua("return vim.api.nvim_get_current_line()"), "new three")
	press("uu<Esc>")
	is_equal(get_state(), "b.txt NAV 3")
	press("<Esc>")
	assert(get_state():find("^files NAV"), get_state())

	-- It's the same mode as in the lists.
	press("i")
	go_to("right", 1)
	is_equal(get_state(), "b.txt TEXT 1")
	press("<Esc><Esc>")
	assert(get_state():find("^files NAV"), get_state())
end)

test("open the file from the list and the diff", function()
	commit("b.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9", "nine lines")
	commit("gone.txt", "gone", "gone")
	sh("sed -i.bak '3d' b.txt; rm b.txt.bak; rm gone.txt; mkdir d; echo new > d/new.lua")
	open()
	local function get_place()
		return lua([[
			local is_ours = vim.api.nvim_get_current_tabpage() == require("custom.gitview.state").tab
			local name = vim.fs.basename(vim.api.nvim_buf_get_name(0))
			return ("%s %d %s"):format(name, vim.api.nvim_win_get_cursor(0)[1], is_ours and "gitview" or "elsewhere")
		]])
	end
	local function go_back()
		lua("vim.api.nvim_set_current_tabpage(require('custom.gitview.state').tab)")
	end

	select_line("files", "new.lua")
	press("o")
	is_equal(get_place(), "new.lua 1 elsewhere")
	is_equal(lua("return vim.bo.filetype .. ' ' .. tostring(vim.bo.buflisted) .. ' ' .. vim.wo.winbar"), "lua true ")
	is_equal(lua("return #vim.api.nvim_list_tabpages()"), 2) -- in the window you came from
	is_equal(lua("return vim.fn.maparg('o', 'n')"), "")

	go_back()
	select_line("files", "M b.txt")
	go_to("left", 7) -- that's line 6 of the file, without the 3
	press("o")
	is_equal(get_place(), "b.txt 6 elsewhere")
	go_back()
	go_to("right", 2)
	press("o") -- it's open already
	is_equal(get_place(), "b.txt 2 elsewhere")

	go_back()
	select_line("files", "gone.txt")
	press("o")
	assert(get_messages():find("doesn't exist anymore", 1, true), get_messages())
	select_line("files", "d/")
	press("o")
	assert(get_messages():find("this is a directory", 1, true), get_messages())

	-- Without another tabpage it makes one.
	lua("vim.cmd('tabonly')")
	select_line("files", "M b.txt")
	press("o")
	assert(get_place():find("^b.txt %d elsewhere"), get_place())
	is_equal(lua("return tostring(vim.wo.diff) .. vim.wo.winbar"), "false")
	go_back()
	assert(lua("return vim.wo.winbar"):find("Unstaged") or lua("return vim.wo.diff"), "the layout is broken")

	-- From a commit: the file as it is now, which is shorter.
	select_line("commits", "nine lines")
	go_to("right", 9)
	press("o")
	is_equal(get_place(), "b.txt 8 elsewhere")
end)

test("the menu for a conflict", function()
	sh("git switch -qc other; echo o > a.txt; git commit -qam o; git switch -q main; echo m > a.txt; git commit -qam m; git merge other >/dev/null || true")
	open()
	select_line("files", "a.txt")
	go_to("merged", 1)
	press("?")
	assert(get_menu():find("^Conflict\n  n "), get_menu())
	press("q")
	go_to("left", 1)
	press("?")
	assert(get_menu():find("^Conflict\n  dp"), get_menu())
	press("dp")
	vim.wait(200)
	is_equal(sh("cat a.txt | head -1"), "<<<<<<< HEAD") -- not saved yet
	is_equal(lua([[return vim.api.nvim_buf_get_lines(vim.fn.bufnr("a.txt"), 0, -1, false)]])[1], "o")
end)

test("s in the diff of a commit or deleted file says why not", function()
	commit("b.txt", "b", "second")
	sh("rm b.txt")
	open()
	select_line("files", "D b.txt")
	go_to("left", 1)
	press("s")
	assert(get_messages():find("as a whole", 1, true), get_messages())
	press("<Esc>")
	select_line("commits", "second")
	go_to("right", 1)
	press("s")
	assert(get_messages():find("part of a commit", 1, true), get_messages())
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

-- Selects the directory in one of the sections.
local function select_directory(path, is_staged)
	lua([[
		local path, is_staged = ...
		local list = require("custom.gitview.state").files
		for line, item in pairs(list.items) do
			if item.files and item.path == path and (item.files[1].staged or false) == is_staged then
				vim.api.nvim_win_set_cursor(list.win, { line, 0 })
			end
		end
	]], path, is_staged)
	vim.wait(150)
end

test("discard an unstaged directory", function()
	sh("mkdir d; for i in 1 2 3; do echo $i > d/$i; done; echo same > d/staged; git add .; git commit -qm d")
	sh("echo x >> d/1; echo x >> d/2; rm d/3; mkdir -p 'd/new dir/deep'; echo n > 'd/new dir/deep/n'; echo n > d/n; echo keep >> a.txt; echo y >> d/staged; git add d/staged")
	open()
	select_line("files", "3") -- a deleted one
	select_line("files", "1")
	edit_buffer("d/1", "unsaved")
	select_directory("d", false)
	local before = sh("git status --short")
	press("dn")
	is_equal(sh("git status --short"), before)
	press("dy")
	wait_for_git("git status --short", "M a.txt\nM  d/staged")
	is_equal(sh("ls d"), "1\n2\n3\nstaged")
	is_equal(sh("cat d/1 d/staged a.txt"), "1\nsame\ny\na\nkeep")
	assert(not lua("return vim.bo[vim.fn.bufnr('d/1')].modified"), "still unsaved")
end)

test("discard a staged directory", function()
	sh("mkdir d other; echo 1 > d/1; printf '1\\n2\\n3\\n4\\n' > other/moved; echo 3 > d/3; git add .; git commit -qm d")
	sh("echo x >> d/1; git mv other/moved d/moved; git rm -q d/3; echo n > d/n; echo keep >> a.txt; git add .; echo y >> d/1; echo u > d/untracked")
	open()
	select_directory("d", true)
	press("dy")
	wait_for_git("git status --short", "M  a.txt\n?? d/untracked")
	is_equal(sh("ls d other"), "d:\n1\n3\nuntracked\n\nother:\nmoved")
	is_equal(sh("cat d/1"), "1")
end)

test("discard a directory changes nothing if one file is a problem", function()
	sh("mkdir d; echo 1 > d/1; git add .; git commit -qm d; echo x >> d/1; git init -q d/sub; echo 1 > d/sub/f")
	open()
	select_directory("d", false)
	press("d")
	assert(get_messages():find("d/sub/: this is another repository", 1, true), get_messages())
	is_equal(sh("cat d/1"), "1\nx")
end)

test("discard a directory with very many new files", function()
	sh("mkdir -p d/e; cd d/e; for i in $(seq 250); do echo $i > \"a file $i\"; done")
	open()
	select_directory("d/e", false)
	press("dy")
	wait_for_git("git status --short", "")
	is_equal(sh("ls"), "a.txt")
end)

test("binary files aren't shown", function()
	sh("printf 'PK\\003\\004\\000\\000' > old.zip; git add .; git commit -qm zip; printf 'PK\\003\\004\\000\\001' > old.zip; printf 'PK\\003\\004\\000\\002' > new.zip")
	open()
	local function get_right()
		return lua([[return vim.api.nvim_buf_get_lines(require("custom.gitview.state").right.buf, 0, 1, false)[1] ]])
	end
	for _, name in ipairs({ "new.zip", "old.zip" }) do
		select_line("files", name)
		is_equal(get_right(), "This is a binary file")
		is_equal(lua("return vim.fn.bufexists(vim.fn.getcwd() .. '/' .. ...)", name), 0)
	end
	press("s")
	vim.wait(200)
	is_equal(sh("git diff --cached --name-only"), "old.zip") -- you can still stage it
	select_line("commits", "zip")
	is_equal(get_right(), "This is a binary file")
	select_line("commits", "Uncommitted")
	select_line("files", "new.zip")
	press("dy")
	wait_for_git("git status --short", "M  old.zip")
end)

test("refreshes when you leave a floating terminal, or after :!", function()
	open()
	lua([[
		local buf = vim.api.nvim_create_buf(false, true)
		_G.float = vim.api.nvim_open_win(buf, true, { relative = "editor", row = 2, col = 2, width = 40, height = 5 })
		vim.fn.jobstart({ "sh" }, { term = true })
	]])
	sh("echo change >> a.txt")
	lua("vim.api.nvim_win_hide(_G.float)")
	vim.wait(300)
	assert(get_list("files"):find("M a.txt", 1, true), get_list("files"))
	lua("vim.cmd('silent !echo new > n.txt')")
	vim.wait(300)
	assert(get_list("files"):find("? n.txt", 1, true), get_list("files"))
end)

test("a file with staged and unstaged changes", function()
	sh("mkdir d")
	commit("d/b.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9", "nine lines")
	sh("echo x >> a.txt; sed -i.bak 's/3/three/' d/b.txt; git add d; sed -i.bak 's/7/seven/' d/b.txt; rm d/*.bak; git reset -q -- 'd/*.bak'")
	open()
	-- What's at the right edge, and which lines have a colour.
	local function get_marks()
		return lua([[
			local list = require("custom.gitview.state").files
			local namespace = vim.api.nvim_get_namespaces().gitview_selection
			local marks = {}
			for line, item in pairs(list.items) do
				if item.twin_id then
					local colour = vim.api.nvim_buf_get_extmarks(list.buf, namespace, { line - 1, 0 }, { line - 1, -1 }, { details = true })[1]
					marks[item.staged and 2 or 1] = item.path .. " " .. list.right_texts[line] .. " " .. (colour and colour[4].line_hl_group or "-")
				end
			end
			return table.concat(marks, "\n")
		]])
	end
	local function get_place()
		return lua([[
			local state = require("custom.gitview.state")
			local item = state.files.items[vim.api.nvim_win_get_cursor(state.files.win)[1] ]
			local win = vim.api.nvim_get_current_win()
			local name = ({ [state.files.win] = "list", [state.left.win] = "left", [state.right.win] = "right" })[win]
			return ("%s %s %s %s %d"):format(name, item.staged and "staged" or "unstaged", state.left.side.label, state.right.side.label, vim.api.nvim_win_get_cursor(win)[1])
		]])
	end

	select_line("files", "a.txt")
	is_equal(get_marks(), "d/b.txt ↓ staged -\nd/b.txt ↑ unstaged -")
	press("<Tab>")
	assert(get_messages():find("no staged changes", 1, true), get_messages())
	select_line("files", "M b.txt")
	is_equal(get_marks(), "d/b.txt ↓ staged GitviewActive\nd/b.txt ↑ unstaged GitviewSelected")

	-- In the list, also into a collapsed directory.
	select_directory("d", true)
	press("<CR>")
	select_directory("d", false)
	press("j<Tab>")
	assert(get_place():find("^list staged HEAD staged"), get_place())
	is_equal(get_marks(), "d/b.txt ↓ staged GitviewSelected\nd/b.txt ↑ unstaged GitviewActive")
	press("<Tab>")
	assert(get_place():find("^list unstaged staged working"), get_place())

	-- In the diff.
	go_to("right", 7)
	is_equal(get_marks(), "d/b.txt ↓ staged GitviewSelected\nd/b.txt ↑ unstaged -")
	press("<Tab>")
	is_equal(get_place(), "right staged HEAD staged 7")
	press("<Tab>")
	is_equal(get_place(), "right unstaged staged working 7")
	press("s") -- the last one, so now it's only staged
	wait_for_git("git diff --name-only", "a.txt")
	is_equal(get_marks(), "")
	press("<Tab>")
	is_equal(get_place(), "right staged HEAD staged 7")
	press("<Tab>")
	assert(get_messages():find("no unstaged changes", 1, true), get_messages())
	press("<Esc>")
	assert(get_place():find("^list staged HEAD staged"), get_place())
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

test("check out a commit, and go back", function()
	commit("a.txt", "b", "second")
	commit("a.txt", "c", "third")
	local first = sh("git rev-parse HEAD~2")
	open()
	select_line("commits", "third")
	press("s")
	assert(get_messages():find("already on this commit", 1, true), get_messages())
	select_line("commits", "first")
	press("sn")
	is_equal(sh("git branch --show-current"), "main")
	press("sy")
	wait_for_git("git rev-parse HEAD", first)
	is_equal(sh("cat a.txt; git branch --show-current"), "a")
	vim.wait(200)
	assert(get_list("branches"):find("* (HEAD detached at", 1, true), get_list("branches"))
	assert(not get_list("commits"):find("second", 1, true), get_list("commits"))
	select_line("branches", "main")
	press("s") -- without a question, there's nothing to lose
	wait_for_git("git branch --show-current", "main")
	is_equal(sh("cat a.txt"), "c")
end)

-- What's selected in the three lists, and what the diff shows.
local function get_selection()
	return lua([[
		local state = require("custom.gitview.state")
		local function get(list)
			local item = list.items[vim.api.nvim_win_get_cursor(list.win)[1] ]
			return item and (item.path or item.name or item.id:match("^%a+")) or "-"
		end
		local left, right = state.left.side, state.right.side
		return ("%s | %s | %s | %s - %s"):format(get(state.branches), get(state.commits), get(state.files), left and left.label or "", right and right.label or "")
	]])
end

test("compare two branches and two commits", function()
	commit("same.txt", "same", "second")
	sh("git switch -qc feature; echo b > a.txt; mkdir d; echo n > d/new; git add .; git commit -qm on-feature")
	sh("git switch -q main; git mv same.txt moved.txt; git commit -qm moved; echo dirty >> a.txt")
	open()
	select_line("branches", "feature")
	press("=")
	assert(get_messages():find("mark the other one first", 1, true), get_messages())
	select_line("branches", "main")
	press("v=")
	assert(get_messages():find("select another", 1, true), get_messages())
	select_line("branches", "feature")
	press("=")
	is_equal(get_selection(), "compare | compare | d/new | main - feature")
	is_equal(get_list("branches"), "    main → feature\n    feature\n  * main")
	is_equal(get_list("files"), "    ▼ d/\n      A new\n    M a.txt\n    R same.txt")
	select_line("files", "a.txt")
	is_equal(lua([[
		local state = require("custom.gitview.state")
		local function get(pane) return vim.api.nvim_buf_get_lines(pane.buf, 0, 1, false)[1] end
		return get(state.left) .. get(state.right)
	]]), "ab") -- not "dirty", it's about commits
	select_line("files", "R same.txt")
	is_equal(get_selection(), "compare | compare | same.txt | main - feature")
	press("d")
	is_equal(sh("git status --short"), "M a.txt")

	-- It stays when you look at something else, and after a refresh.
	press("R")
	is_equal(get_selection(), "compare | compare | same.txt | main - feature")
	press(".")
	is_equal(get_selection(), "main | uncommitted | a.txt | staged - working")

	-- Two commits, from different branches, in the graph.
	select_line("commits", "Uncommitted")
	press("<Tab>")
	select_line("commits", "on-feature")
	press("v")
	select_line("commits", "first")
	press("=")
	assert(get_list("files"):find("D new", 1, true), get_list("files"))
	assert(not get_list("branches"):find("main → feature", 1, true), "the old one is still there")
	select_line("branches", "→")
	press("d")
	vim.wait(200)
	assert(not get_list("branches"):find("→", 1, true), get_list("branches"))
	assert(vim.startswith(get_selection(), "main |"), get_selection())
end)

-- Makes a branch "old", and "new": the same after a rebase onto a newer main, with changes.
local function make_versions()
	commit("a.txt", table.concat(vim.fn.range(1, 60), "\n"), "numbers")
	local function change(script, message)
		sh(("sed -i.bak '%s' a.txt; rm a.txt.bak; git commit -qam '%s'"):format(script, message))
	end
	sh("git switch -qc old")
	change("5s/$/ five/;6s/$/ six/;7s/$/ seven/", "tweaked")
	change("25s/.*/something/", "one line")
	change("35s/$/ same/", "unchanged")
	change("45s/$/ message/", "other message")
	commit("gone.txt", "gone", "dropped")
	sh("git switch -q main; echo readme > README; sed -i.bak '55s/$/ from main/' a.txt; rm a.txt.bak; git add .; git commit -qm 'on main'")
	sh("git switch -qc new")
	change("5s/$/ five/;6s/$/ six/;7s/$/ seven!/", "tweaked")
	change("25s/.*/completely different here/", "one line")
	change("35s/$/ same/", "unchanged")
	sh("sed -i.bak '45s/$/ message/' a.txt; rm a.txt.bak; git commit -qam 'other message' -m 'with an explanation'")
	commit("added.txt", "added", "extra")
	sh("git switch -q main")
end

local function compare(old, new)
	for name, key in vim.spairs({ ["1" .. old] = "v", ["2" .. new] = "=" }) do
		lua([[
			local list = require("custom.gitview.state").branches
			vim.api.nvim_set_current_win(list.win)
			for line, item in pairs(list.items) do
				if item.name == ... then
					vim.api.nvim_win_set_cursor(list.win, { line, 0 })
				end
			end
		]], name:sub(2))
		press(key)
	end
	assert(vim.wait(5000, function()
		return not get_list("commits"):find("Matching", 1, true)
	end, 20), "it's still matching")
end

test("match the commits of a rewritten branch", function()
	make_versions()
	open()
	compare("old", "new")
	local commits = get_list("commits"):gsub("%x%x%x%x%x%x%x%x", "#")
	is_equal(commits, table.concat({
		"old: old (#)",
		"new: new (#)",
		"1 same, 3 changed, 1 gone, 1 new",
		"1 commit of the main branch left out",
		"  All differences",
		"  + # Test extra",
		"  - # Test dropped",
		"  ! # Test other message",
		"  = # Test unchanged",
		"  ! # Test one line",
		"  ! # Test tweaked",
	}, "\n"))

	-- Only what was changed in that commit. Not the ones before it, or on main.
	local function get_changes()
		return lua([[
			local state = require("custom.gitview.state")
			local function get(pane) return vim.api.nvim_buf_get_lines(pane.buf, 0, -1, false) end
			local left, right, changes = get(state.left), get(state.right), {}
			for i = 1, math.max(#left, #right) do
				if left[i] ~= right[i] then
					table.insert(changes, ("%s > %s"):format(left[i], right[i]))
				end
			end
			return table.concat(changes, ", ")
		]])
	end
	select_line("commits", "tweaked")
	is_equal(get_changes(), "7 seven > 7 seven!")
	select_line("commits", "one line")
	is_equal(get_changes(), "something > completely different here")
	select_line("commits", "other message")
	assert(get_list("files"):find("Only the message is different", 1, true), get_list("files"))
	is_equal(get_shown_file(), "")
	select_line("commits", "unchanged")
	is_equal(get_changes(), "35 > 35 same") -- what the commit does
	select_line("commits", "dropped")
	is_equal(get_shown_file(), "gone.txt")
	assert(get_list("files"):find("Only in the old version", 1, true), get_list("files"))
	select_line("commits", "extra")
	is_equal(get_shown_file(), "added.txt")

	-- It stays like that after a refresh, and other actions know it's not a normal commit.
	press("R")
	is_equal(get_shown_file(), "added.txt")
	press("u")
	assert(get_messages():find("select a commit first", 1, true), get_messages())
end)

test("match small commits that git doesn't pair", function()
	commit("a.txt", table.concat(vim.fn.range(1, 20), "\n"), "numbers")
	sh([[
		git switch -qc old; sed -i.bak 's/^3$/three/' a.txt; git commit -qam one; sed -i.bak 's/^15$/fifteen/' a.txt; git commit -qam two
		git switch -qc new main; sed -i.bak 's/^3$/THREE/' a.txt; git commit -qam one; sed -i.bak 's/^15$/fifteen!/' a.txt; git commit -qam two
		rm a.txt.bak; git switch -q main
	]])
	open()
	assert(sh("git range-diff -s old...new"):find("[<>]"), "git pairs them now, so this doesn't test anything")
	compare("old", "new")
	assert(get_list("commits"):find("\n2 changed\n"), get_list("commits"))
end)

test("match commits if one branch is behind, or has nothing in common", function()
	sh("git switch -qc ahead; echo 1 >> a.txt; git commit -qam one; echo 2 >> a.txt; git commit -qam two; git switch -q --orphan alone; git commit -q --allow-empty -m alone; git switch -q main")
	open()
	compare("main", "ahead")
	local commits = get_list("commits")
	assert(commits:find("\n2 new\n") and commits:find("two.*one"), commits)
	compare("ahead", "main")
	commits = get_list("commits")
	assert(commits:find("\n2 gone\n") and commits:find("- %x+ Test two"), commits)
	compare("ahead", "alone")
	assert(get_list("commits"):find("no commits in common", 1, true), get_list("commits"))
end)

test("a tweak that conflicts is compared as it is", function()
	commit("a.txt", "1", "one")
	sh("git switch -qc old; echo old > a.txt; git commit -qam change; git switch -q main; echo main > a.txt; git commit -qam main; git switch -qc new; echo new > a.txt; git commit -qam change; git switch -q main")
	open()
	compare("old", "new")
	select_line("commits", "! ")
	assert(get_list("files"):find("Can't redo the old version", 1, true), get_list("files"))
	is_equal(get_shown_file(), "a.txt")
end)

test("opens again where you were", function()
	commit("b.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9", "second")
	sh("git switch -qc feature; mkdir d; echo 1 > d/1; sed -i.bak 's/8/eight/' b.txt; rm b.txt.bak; git add .; git commit -qm 'on feature'; git commit -q --allow-empty -m newest; git switch -q main; echo x >> a.txt; echo n > n.txt")
	open()
	local function reopen(command)
		lua("require('custom.gitview').toggle_ui()") -- from the diff it goes to the list first
		if lua("return require('custom.gitview.state').tab ~= nil") then
			press("q")
		end
		assert(lua("return require('custom.gitview.state').tab == nil"), "it's still open")
		sh(command or "true")
		lua("require('custom.gitview').toggle_ui()")
		vim.wait(300)
	end
	local function get_place()
		return get_selection() .. " | " .. lua([[
			local state, win = require("custom.gitview.state"), vim.api.nvim_get_current_win()
			for _, name in ipairs({ "files", "commits", "branches", "left", "right" }) do
				if state[name].win == win then
					return name .. " " .. vim.api.nvim_win_get_cursor(win)[1]
				end
			end
		]])
	end

	-- Each list, on another branch and an older commit.
	select_line("branches", "feature")
	select_line("commits", "on feature")
	local commit_id = sh("git rev-parse --short feature~1")
	for list, text in vim.spairs({ branches = "feature", commits = "on feature", files = "b.txt" }) do
		select_line(list, text)
		local before = get_place()
		reopen()
		is_equal(get_place(), before)
		is_equal(lua("return require('custom.gitview.state').commit.id"), commit_id)
	end

	-- In the diff, with q in there.
	select_line("files", "b.txt")
	go_to("left", 8)
	local before = get_place()
	press("q")
	lua("require('custom.gitview').toggle_ui()")
	vim.wait(300)
	is_equal(get_place(), before)
	press("<Esc>")

	-- A collapsed directory, a filter, the graph and a comparison.
	select_line("files", "d/")
	press("<CR>")
	reopen()
	assert(get_list("files"):find("▶ d/ (1)", 1, true), get_list("files"))
	select_line("commits", "on feature")
	press("<Tab>")
	select_line("commits", "second")
	before = get_place()
	reopen()
	is_equal(get_place(), before)
	assert(get_list("commits"):find("●", 1, true), get_list("commits"))
	compare("main", "feature")
	select_line("commits", "newest")
	before = get_place()
	reopen()
	is_equal(get_place(), before)
	assert(get_list("commits"):find("\n2 new\n"), get_list("commits"))

	-- The commit was replaced, so it's at another one. And the branch is gone.
	select_line("branches", "    feature")
	press("<Tab>") -- it was the graph
	press("<Tab>")
	reopen("git branch -qD feature")
	is_equal(lua("return require('custom.gitview.state').branch.name"), "main")
	is_equal(get_messages():find("fatal"), nil)

	-- You've switched to another branch, so start there.
	select_line("commits", "first")
	reopen("git switch -qc elsewhere")
	assert(vim.startswith(get_selection(), "elsewhere | uncommitted |"), get_selection())
end)

test("opens with new changes, and the history of a file starts without old filters", function()
	commit("b.txt", "b", "second")
	sh("echo x >> a.txt")
	open()
	select_line("files", "a.txt")
	press("q")
	sh("git commit -qam third; echo y >> b.txt; echo z >> a.txt")
	lua("require('custom.gitview').toggle_ui()")
	vim.wait(300)
	is_equal(get_selection(), "main | uncommitted | a.txt | staged - working")
	assert(get_list("files"):find("b.txt", 1, true) and get_list("commits"):find("third", 1, true), get_list("commits"))
	lua("require('custom.gitview.filters').set_filters({ author = 'nobody' })")
	press("q")
	lua("require('custom.gitview').file_history()")
	vim.wait(300)
	is_equal(lua("return vim.inspect(require('custom.gitview.state').filters):gsub('%s+', ' ')"), '{ file = "a.txt" }')
end)

test("compare two commits with the same files", function()
	commit("b.txt", "b", "second")
	sh("git branch other; git commit -q --amend -m 'other message'")
	open()
	select_line("branches", "main")
	press("v")
	select_line("branches", "other")
	press("=")
	assert(get_list("files"):find("exactly the same files", 1, true), get_list("files"))
	is_equal(get_shown_file(), "")
end)

test("the mark is visible, and v removes it", function()
	open()
	local function is_marked()
		return lua([[
			vim.cmd("redraw")
			local win = require("custom.gitview.state").branches.win
			local text, row = "", vim.fn.screenpos(win, 1, 1).row
			for col = 1, 40 do
				text = text .. vim.fn.screenstring(row, col)
			end
			return text:find("marked", 1, true) ~= nil
		]])
	end
	select_line("branches", "main")
	assert(not is_marked(), "marked already")
	press("v")
	assert(is_marked(), "not marked")
	press("v")
	assert(not is_marked(), "still marked")
end)

test("<Tab> goes to the other version of a branch", function()
	sh("git branch one; git branch two; git branch only-here; git branch follows")
	sh("git clone -q . ../remote$$; git remote add origin $PWD/../remote$$; git -C ../remote$$ branch one; git -C ../remote$$ branch two; git -C ../remote$$ branch zz-other; git fetch -q; git branch -q -u origin/zz-other follows")
	open()
	for from, to in pairs({ one = "origin/one", two = "origin/two", follows = "origin/zz-other", main = "origin/main" }) do
		select_line("branches", " " .. from)
		press("<Tab>")
		assert(vim.startswith(get_selection(), to .. " |"), get_selection())
		press("<Tab>")
		assert(vim.startswith(get_selection(), from .. " |"), get_selection())
	end
	-- Without another version it goes to what you had there the last time.
	select_line("branches", " one")
	press("<Tab>")
	press("<Tab>")
	select_line("branches", "only-here")
	press("<Tab>")
	assert(vim.startswith(get_selection(), "origin/one |"), get_selection())
end)

test("back to the current branch and changes", function()
	commit("b.txt", "b", "second")
	sh("git branch other HEAD~1; git switch -q other; echo o > o.txt; git add .; git commit -qm 'on other'; git switch -q main")
	sh("echo stashed >> b.txt; git stash -q; mkdir d; echo 1 > d/1; echo staged >> b.txt; git add b.txt; echo x >> a.txt")
	open()
	local function check()
		press(".")
		is_equal(lua([[
			local state = require("custom.gitview.state")
			local file = state.files.items[vim.api.nvim_win_get_cursor(0)[1] ]
			local is_in_files = vim.api.nvim_get_current_win() == state.files.win
			return ("%s %s %s %s %s"):format(is_in_files, state.branch.name, state.commit.id, file.id, state.shown_file.id)
		]]), "true main uncommitted unstaged:d/1 unstaged:d/1")
		vim.wait(200) -- a preview that comes later shouldn't change it
		is_equal(get_shown_file(), "d/1")
		local branches = get_list("branches")
		assert(branches:find("* main", 1, true), branches)
	end
	select_line("branches", "other")
	select_line("commits", "on other")
	select_line("files", "o.txt")
	check()
	select_line("branches", "Stashes")
	select_line("commits", "WIP")
	check()
	select_line("commits", "first") -- in the graph
	press("<Tab>")
	press("G")
	check()
	press("ll<Tab>") -- the branches of the remote, there are none
	check()
	select_line("files", "a.txt")
	press("H")
	check()
	assert(lua("return next(require('custom.gitview.state').filters) == nil"), "there's still a filter")
	assert(get_list("commits"):find("second", 1, true), get_list("commits"))

	-- Also right after moving, before the preview.
	press("lj")
	vim.rpcrequest(child, "nvim_input", "j.")
	vim.wait(300)
	is_equal(get_shown_file(), "d/1")
end)

test("back to the current changes, without any changes", function()
	commit("b.txt", "b", "second")
	open()
	select_line("commits", "first")
	press(".")
	is_equal(lua("return require('custom.gitview.state').commit.id"), "uncommitted")
	is_equal(get_shown_file(), "")
end)

test("warns before you leave commits that aren't on a branch", function()
	commit("a.txt", "b", "second")
	sh("git switch -q --detach HEAD~1; echo new > n.txt; git add .; git commit -qm lost")
	local lost = sh("git rev-parse HEAD")
	open()
	select_line("branches", "main")
	press("sn")
	vim.wait(200)
	is_equal(sh("git rev-parse HEAD"), lost)
	select_line("branches", "HEAD detached")
	select_line("commits", "first")
	press("syn") -- yes, check it out, but no, don't leave
	vim.wait(200)
	is_equal(sh("git rev-parse HEAD"), lost)
	select_line("commits", "lost")
	press("n")
	press("kept<CR>") -- a branch from here loses nothing, so no question
	wait_for_git("git branch --show-current", "kept")
	vim.wait(200)
	select_line("branches", "main")
	press("s")
	wait_for_git("git branch --show-current", "main")
end)

test("s is for a stash or a commit, whichever is in the list", function()
	commit("a.txt", "b", "second")
	sh("echo stashed >> a.txt; git stash -q")
	open()
	select_line("branches", "Stashes")
	select_line("commits", "WIP")
	press("s")
	wait_for_git("git diff --name-only", "a.txt")
	is_equal(sh("git branch --show-current"), "main")
	sh("git restore a.txt")
	vim.wait(200)
	select_line("branches", "main")
	select_line("commits", "first")
	press("sy")
	wait_for_git("git branch --show-current", "")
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
