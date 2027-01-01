local M = {}

local function format_size(bytes)
	local units = { "B", "KB", "MB", "GB" }
	local index = 1
	while bytes >= 1024 and index < #units do
		bytes = bytes / 1024
		index = index + 1
	end
	return (index == 1 and "%d %s" or "%.1f %s"):format(bytes, units[index])
end

-- Returns a list of { label, value }, in the order they're shown.
local function get_rows()
	local path = vim.api.nvim_buf_get_name(0)
	local line = vim.api.nvim_win_get_cursor(0)[1]
	local rows = {}
	local function add(label, value)
		table.insert(rows, { label, tostring(value) })
	end

	-- Terminals and plugin windows have names that aren't files
	if path ~= "" and vim.bo.buftype == "" then
		add("Path", path)
		-- Differs for symlinks, like dotfiles linked with stow
		local real_path = vim.uv.fs_realpath(path)
		if real_path and real_path ~= path then
			add("Real path", real_path)
		end
		add("Directory", vim.fs.dirname(path))
		add("Name", vim.fs.basename(path))
		add("Location", path .. ":" .. line)

		local stat = vim.uv.fs_stat(path)
		if stat then
			add("Size", format_size(stat.size))
			add("Changed", os.date("%Y-%m-%d %H:%M", stat.mtime.sec))
			add("Permissions", vim.fn.getfperm(path))
		else
			add("Size", "not saved yet")
		end
	else
		add("Name", path ~= "" and path or "[No Name]")
	end

	add("Lines", vim.api.nvim_buf_line_count(0))
	add("Filetype", vim.bo.filetype ~= "" and vim.bo.filetype or "none")
	local encoding = vim.bo.fileencoding ~= "" and vim.bo.fileencoding or vim.o.encoding
	add("Encoding", encoding .. ", " .. vim.bo.fileformat)
	return rows
end

function M.show()
	local rows = get_rows()
	local label_width = 13
	local lines, width = {}, 0
	for _, row in ipairs(rows) do
		-- A file name can contain a line break, which a buffer line can't
		local line = (" %-" .. label_width .. "s%s "):format(row[1], (row[2]:gsub("\n", "\\n")))
		table.insert(lines, line)
		width = math.max(width, vim.api.nvim_strwidth(line))
	end

	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	vim.bo[buf].bufhidden = "wipe"
	local namespace = vim.api.nvim_create_namespace("bufinfo")
	for index = 1, #lines do
		vim.api.nvim_buf_set_extmark(buf, namespace, index - 1, 0, { end_col = label_width, hl_group = "Comment" })
	end

	width = math.max(1, math.min(width, vim.o.columns - 4))
	local height = math.max(1, math.min(#lines, vim.o.lines - 4))
	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
		col = math.max(0, math.floor((vim.o.columns - width) / 2) - 1),
		width = width,
		height = height,
		style = "minimal",
		border = "rounded",
		title = " Buffer info ",
		footer = " y copy  q close ",
	})
	vim.wo[win].cursorline = true
	vim.wo[win].wrap = false
	vim.api.nvim_win_set_cursor(win, { 1, label_width + 1 })

	local function close()
		if vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end
	end

	local function copy_row()
		local value = rows[vim.api.nvim_win_get_cursor(win)[1]][2]
		vim.fn.setreg('"', value) -- for p
		vim.fn.setreg("+", value) -- for other programs
		close()
		vim.notify("Copied: " .. value)
	end

	local function map(key, action)
		vim.keymap.set("n", key, action, { buffer = buf, nowait = true })
	end
	map("y", copy_row)
	map("<CR>", copy_row)
	map("q", close)
	map("<Esc>", close)
	vim.api.nvim_create_autocmd("WinLeave", { buffer = buf, once = true, callback = vim.schedule_wrap(close) })
end

return M
