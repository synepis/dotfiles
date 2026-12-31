-- Small things that several files need: messages, questions, popups and text.

local config = require("custom.gitview.config")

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

-- Makes a column of the authors of these commits. Returns a table of name -> text, all as wide
-- as the longest name. There can be very many commits but only a few authors, so this only
-- looks at each name once.
function M.align_authors(commits)
	local max_width = config.author_width or 10 -- if your config.lua doesn't have it yet
	local texts, widths, column_width = {}, {}, 0
	for _, commit in ipairs(commits) do
		local name = commit.author
		if not texts[name] then
			local text = name
			if vim.fn.strdisplaywidth(name) > max_width then
				local length = max_width - 1
				repeat -- some characters are two columns wide
					text = vim.fn.strcharpart(name, 0, length) .. "…"
					length = length - 1
				until vim.fn.strdisplaywidth(text) <= max_width or length < 0
			end
			texts[name], widths[name] = text, vim.fn.strdisplaywidth(text)
			column_width = math.max(column_width, widths[name])
		end
	end
	for name, text in pairs(texts) do
		texts[name] = max_width > 0 and text .. (" "):rep(column_width - widths[name]) .. " " or ""
	end
	return texts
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
