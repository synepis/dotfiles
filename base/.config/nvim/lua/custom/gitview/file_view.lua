-- Shows the right diff for a file: unstaged, staged, in a commit or with conflicts. And
-- stages parts of a file.
--
-- The staged side of a diff can be changed, with dp and do for example, and we
-- store every change in the index right away.

local state = require("custom.gitview.state")
local util = require("custom.gitview.util")
local run = require("custom.gitview.run")
local git = require("custom.gitview.git")
local diff = require("custom.gitview.diff")
local conflicts = require("custom.gitview.conflicts")

local M = {}

-- Returns whether this is the start of a file that isn't text. Git looks at the same thing: a
-- zero byte in the first 8000. Text in UTF-16 has those too, Git also can't diff that.
local function is_binary(text)
	return text:sub(1, 8000):find("\0", 1, true) ~= nil
end

-- The same for a file on disk. Checks that before Neovim opens it, because its plugins for
-- zip and gz files would show what's in there.
local function is_binary_file(path)
	local file = io.open(path, "rb")
	local text = file and file:read(8000) or ""
	if file then
		file:close()
	end
	return is_binary(text)
end

-- Returns what to ask git.get_text() for the staged version of a file. By hash if we can,
-- that doesn't need a new git process.
local function get_staged_version(file)
	local has_hash = file.staged_hash and not file.staged_hash:match("^0+$")
	return has_hash and file.staged_hash or ":0:" .. (file.old_path or file.path)
end

-- Staged version on the left, working file on the right.
local function open_unstaged_diff(file)
	local full_path = vim.fs.joinpath(state.root, file.path)
	if vim.fn.isdirectory(full_path) == 1 then
		diff.show_message(file, "This is a directory")
		return
	elseif is_binary_file(full_path) then
		diff.show_message(file, "This is a binary file")
		return
	end

	-- An untracked file has no staged version, so compare it with nothing.
	local old_path = file.old_path or file.path
	local staged_text = file.status == "?" and "" or git.get_text(get_staged_version(file))
	if not staged_text then
		diff.show_message(file, "Git couldn't read this file")
		return
	elseif is_binary(staged_text) then
		diff.show_message(file, "This was a binary file")
		return
	end

	local left = { path = old_path, label = "staged", text = staged_text }
	if file.status:match("[MA?]") then
		left.on_change = M.save_index_buffer
	end
	local right = { path = file.path, label = "working", working_file = full_path }
	if file.status == "D" then
		right = { path = file.path, label = "deleted", text = "" }
	end
	diff.show_sides({ left = left, right = right }, true)

	-- Neovim converts other encodings to UTF-8, which we'd then stage by mistake.
	local options = vim.bo[state.right.buf]
	if options.bomb or (options.fileencoding ~= "" and options.fileencoding ~= "utf-8") then
		vim.bo[state.left.buf].modifiable = false
	end
end

-- Compares two versions that are both stored in git, see git.get_text().
local function open_stored_diff(file, old_version, old_label, new_version, new_label)
	local old_path = file.old_path or file.path
	-- A new file has no old version, a deleted one has no new version.
	local old_text = file.status:match("[A?]") and "" or git.get_text(old_version)
	local new_text = file.status == "D" and "" or git.get_text(new_version)
	if not old_text or not new_text then
		diff.show_message(file, "Git couldn't read this file")
		return
	elseif is_binary(old_text) or is_binary(new_text) then
		diff.show_message(file, "This is a binary file")
		return
	end

	local left = { path = old_path, label = old_label, text = old_text }
	local right = { path = file.path, label = new_label, text = new_text }
	if file.staged and file.status:match("[MAR]") then
		right.on_change = M.save_index_buffer
	end
	diff.show_sides({ left = left, right = right }, true)
end

function M.show_file(file)
	state.shown_file = file
	if state.conflict_view and state.conflict_view.id ~= file.id then
		state.conflict_view = nil
	end
	if file.comparison then
		local old, new = file.comparison.old, file.comparison.new
		local old_version = old.hash .. ":" .. (file.old_path or file.path)
		open_stored_diff(file, old_version, old.name, new.hash .. ":" .. file.path, new.name)
	elseif file.commit_id then
		local id = file.commit_id
		local label = file.is_stashed and "stash" or id
		local old_version = id .. "^:" .. (file.old_path or file.path)
		open_stored_diff(file, old_version, "before " .. label, id .. ":" .. file.path, label)
	elseif file.conflicted then
		if is_binary_file(vim.fs.joinpath(state.root, file.path)) then
			diff.show_message(file, "This is a binary file, git can't merge those. Please resolve it in lazygit")
		else
			conflicts.open_conflict(file)
		end
	elseif file.staged then
		open_stored_diff(file, file.head_hash, "HEAD", file.staged_hash, "staged")
	else
		open_unstaged_diff(file)
	end
	state.hooks.after_diff()
end

-- Makes the index match a staged buffer.
function M.save_index_buffer(buf)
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
	local _, hash = git.get_index_entry(path)
	if (hash and git.get_text(hash) or "") ~= side.text then
		util.warn("the staged version changed in the meantime, please try again")
		side.text = nil -- makes sure it's shown again
		state.hooks.after_staging()
		return
	end

	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	local other_lines = vim.api.nvim_buf_get_lines(other_buf, 0, -1, false)
	local is_same = vim.deep_equal(lines, other_lines)
	local text

	if is_same and other_side.working_file and not vim.bo[other_buf].modified then
		-- Everything is staged. Let git do it, so that details we don't show, like
		-- the final newline and the file mode, are the same too.
		if run.git({ "add", "--", path }) then
			text = git.get_text(":0:" .. path)
		end
	elseif is_same and not other_side.working_file and path == other_side.path then
		-- Nothing is staged anymore.
		if run.git({ "reset", "--quiet", "--", path }) then
			text = other_side.text
		end
	else
		local is_new = side.text == ""
		local format_buf = is_new and other_side.working_file and other_buf or buf
		local fileformat = vim.bo[format_buf].fileformat
		local new_text = util.join_lines(lines, fileformat, is_new or vim.endswith(side.text, "\n"))
		if new_text == side.text or git.write_to_index(path, new_text) then
			text = new_text
		end
	end

	if text then
		side.text = text -- it's already on screen, so a refresh can leave it alone
		state.hooks.after_staging()
	end
end

-- Finds the line to use for the change at the cursor. A deletion isn't on a line: Neovim
-- counts it as part of the line below it. This also accepts the line above it. Returns nil
-- if there's no change here.
local function find_change()
	local line = vim.fn.line(".")
	if vim.fn.diff_hlID(line, 1) ~= 0 or vim.fn.diff_filler(line) > 0 then
		return line
	elseif vim.fn.diff_filler(line + 1) > 0 then
		return math.min(line + 1, vim.fn.line("$")) -- it can also be below the last line
	end
end

-- Stages the change at the cursor, or unstages it if you're looking at what's staged. It
-- doesn't matter which side you're on. first and last are optional: with those it's only
-- about these lines.
function M.toggle_change(first, last)
	local is_left = vim.api.nvim_get_current_win() == state.left.win
	local pane, other = state.left, state.right
	if not is_left then
		pane, other = other, pane
	end
	local file = state.shown_file
	if not file or not pane.side then
		return
	elseif file.commit_id then
		util.warn("this file is part of a commit or stash")
		return
	end

	-- One side is what's staged. It has to get the lines of the other side.
	local staged = pane.side.on_change and pane or other.side.on_change and other
	if not staged or not vim.bo[staged.buf].modifiable then
		util.warn("this can only be staged as a whole, press s in the list")
		return
	end
	if not first then
		first = find_change()
		if not first then
			util.warn("there's no change here, n goes to the next one")
			return
		end
		vim.api.nvim_win_set_cursor(0, { first, 0 })
	end
	-- Changing the staged side stages it, see save_index_buffer().
	local command = staged == pane and "diffget" or "diffput"
	vim.cmd((last and ("%d,%d"):format(first, last) or "") .. command)
end

return M
