-- Small things that several files need: messages, questions, popups and text.

local M = {}

function M.notify(message, level)
	vim.notify("gitview: " .. message, level)
end

function M.warn(message)
	M.notify(message, vim.log.levels.WARN)
end

-- Splits text into buffer lines. Also returns its 'fileformat'.
function M.split_text(text)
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
function M.join_lines(lines, fileformat, has_final_newline)
	if #lines == 1 and lines[1] == "" then
		return ""
	end
	local newline = fileformat == "dos" and "\r\n" or "\n"
	return table.concat(lines, newline) .. (has_final_newline and newline or "")
end

function M.is_open(win)
	return win ~= nil and vim.api.nvim_win_is_valid(win)
end

function M.confirm(question)
	return vim.fn.confirm(question, "&Yes\n&No", 2) == 1
end

-- Opens a popup in the middle of the screen. Returns its window.
function M.open_popup(buf, width, height, title, footer)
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

return M
