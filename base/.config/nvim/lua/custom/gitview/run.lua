-- How git commands are run, and how slow work is done in the background.
--
-- Neovim runs one piece of Lua at a time, and you can't do anything until it's done. So
-- something slow has to stop now and then. A coroutine is a function that can do that:
-- it stops at coroutine.yield(), and coroutine.resume() continues it from there.
--
-- Functions that may be slow call pause() in their loops. That does nothing if they're
-- called normally, so they don't have to know whether they're in the background.

local config = require("custom.gitview.config")
local state = require("custom.gitview.state")
local util = require("custom.gitview.util")

local M = {}

local running_task = nil

-- Runs a function in the background. Returns a task, for cancel_task().
function M.start_task(work)
	local task = { thread = coroutine.create(work) }
	local function continue()
		if task.is_cancelled then
			return
		end
		task.pause_at = vim.uv.hrtime() + config.max_pause_ms * 1e6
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

function M.cancel_task(task)
	if task then
		task.is_cancelled = true
		if task.process then
			task.process:kill("sigterm")
		end
	end
end

function M.pause()
	if running_task and vim.uv.hrtime() > running_task.pause_at then
		coroutine.yield()
	end
end

-- Neovim has to copy a list of all its memory to start a program. With tens of thousands
-- of commits loaded that takes up to 30 ms on some computers, and you'd notice it on every
-- key. So we start a few small programs once, keep them running and send them questions:
--   "sh"                   runs other git commands. It's tiny, so for a shell that's fast.
--   "git cat-file"         returns the contents of files
--   "git diff-tree"        returns which files a commit changed
-- Each is name -> { process, root, chunks }.
local helpers = {}

function M.stop_helpers()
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
		util.notify("no answer from " .. name, vim.log.levels.ERROR)
		return nil
	end
	local output = table.concat(helper.chunks)
	return output:sub(1, #output - (last - first + 1)), captured
end

-- Asks git something about a commit. args is a git command that reads questions from
-- stdin. Returns the output, or nil if that didn't work.
function M.ask_git(args, question)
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

-- Runs git and returns its output, or nil if it failed. Unlike M.git() it doesn't show the
-- error: for when that's just one of the possible answers.
function M.try_git(args, stdin)
	local output, code = start_git(vim.list_extend({ "git", "--no-optional-locks" }, args), stdin)
	return code == "0" and output or nil
end

-- Runs git in the repository and returns its output, or nil if it failed. stdin is
-- optional.
function M.git(args, stdin)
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
		util.notify(vim.trim(output), vim.log.levels.ERROR)
		return nil
	end
	return output
end

return M
