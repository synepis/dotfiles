-- What the three lists on the left have in common: filling them, selecting something,
-- their titles and colours. What's in them is in panes.lua.

local state = require("custom.gitview.state")
local run = require("custom.gitview.run")

local M = {}

local selection_namespace = vim.api.nvim_create_namespace("gitview_selection")

-- Shows a title in the winbar, the line above a window's text. suffix is optional,
-- it can have highlights like "%#Title#", and "%=" to put the rest on the right.
function M.set_winbar(win, title, suffix)
	local winbar = "%#GitviewTitle#" .. title:gsub("%%", "%%%%")
	if suffix then
		winbar = winbar .. suffix
	end
	if vim.wo[win].winbar ~= winbar then
		vim.wo[win][0].winbar = winbar
	end
end

-- The label on the right of the title of the window you're in.
function M.get_mode_label()
	return state.is_text_mode and "%=%#GitviewTextMode# TEXT " or "%=%#GitviewNavMode# NAV "
end

-- Works out what goes in a list, for fill_list(). The list has sections, each
-- { title = "Staged", rows = {...} }. A row is { text = "M a.lua", item = file }, without
-- an item it can't be selected. A row can have highlights: "0,3,Title;4,9,Comment;" means
-- columns 0 to 2 and 4 to 8. With many commits, text takes a lot less memory than tables.
-- Its right_text is shown at the right edge of the window, over a text that's too long.
-- A section can also have notes, lines of text above the rows that can't be selected. With
-- hides_total its title doesn't show how many items it has.
-- We add to each section:
--   first_line   where it starts, that's its title except for the first section
--   total        how many items it has, "100+" if there may be more
-- The first title isn't in the buffer: update_titles() shows it above the window.
function M.build_lines(sections)
	local lines, items, title_lines, note_lines, highlights, right_texts = {}, {}, {}, {}, {}, {}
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
			if row.item and not row.item.is_uncounted then
				count = count + 1
				row.item.position = count
			elseif row.item then
				count = count + (row.item.hidden_count or 0) -- files in a collapsed directory
			end
			highlights[#lines] = row.highlights
			right_texts[#lines] = row.right_text
			run.pause()
		end
		section.total = count .. (section.is_partial and "+" or "")
	end
	return {
		lines = lines,
		items = items,
		sections = sections,
		highlights = highlights,
		right_texts = right_texts,
		title_lines = title_lines,
		note_lines = note_lines,
	}
end

-- Puts what build_lines() returned in the buffer of a list.
function M.fill_list(list, content)
	list.items, list.sections = content.items, content.sections
	list.highlights, list.right_texts = content.highlights, content.right_texts
	vim.bo[list.buf].modifiable = true
	vim.api.nvim_buf_clear_namespace(list.buf, state.namespace, 0, -1)
	vim.api.nvim_buf_set_lines(list.buf, 0, -1, false, content.lines)
	vim.bo[list.buf].modifiable = false
	for _, line in ipairs(content.title_lines) do
		vim.api.nvim_buf_set_extmark(list.buf, state.namespace, line - 1, 0, { line_hl_group = "Title" })
	end
	for _, line in ipairs(content.note_lines) do
		vim.api.nvim_buf_set_extmark(list.buf, state.namespace, line - 1, 0, { line_hl_group = "Comment" })
	end
end

function M.set_list(list, sections)
	M.fill_list(list, M.build_lines(sections))
end

-- Returns the selected file or commit and its line number.
function M.get_selected(list)
	local line = vim.api.nvim_win_get_cursor(list.win)[1]
	return list.items[line], line
end

-- Colours one line of a list. Neovim calls this for each line it's about to draw. Doing
-- it for all lines in set_list() would take longer than everything else together.
function M.draw_highlights(list, line)
	for first_col, last_col, group in (list.highlights[line] or ""):gmatch("(%d+),(%d+),(%w+);") do
		-- + 2 for the indent
		vim.api.nvim_buf_set_extmark(list.buf, state.namespace, line - 1, first_col + 2, {
			end_col = last_col + 2,
			hl_group = group,
			ephemeral = true, -- only for this time
		})
	end
	local right_text = list.right_texts[line] or ""
	if state.marked and list.items[line] and list.items[line].id == state.marked.id then
		right_text = "marked"
	end
	if right_text ~= "" then
		vim.api.nvim_buf_set_extmark(list.buf, state.namespace, line - 1, 0, {
			virt_text = { { " " .. right_text .. " ", "GitviewFilter" } },
			virt_text_pos = "right_align",
			ephemeral = true,
		})
	end
end

-- From top to bottom.
function M.get_lists()
	return { state.files, state.commits, state.branches }
end

-- Returns the list the cursor is in, or nil.
function M.get_current_list()
	local win = vim.api.nvim_get_current_win()
	for _, list in ipairs(M.get_lists()) do
		if list.win == win then
			return list
		end
	end
end

-- Returns whether the rest of the commits is still coming.
function M.is_loading(list)
	return list.shown ~= nil and list.shown.task ~= nil
end

-- Updates the titles: "Staged (2/6)" for the section you're in, "Staged (6)" for
-- the others. The section at the top of the window has its title in the winbar,
-- which stays in place when you scroll.
local function update_titles(list)
	local item, selected_line = M.get_selected(list)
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

		if section.hides_total then
			title = section.title
		end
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

	local suffix = ""
	if list.tabs and not list.hides_tabs then
		for _, tab in ipairs(list.tabs) do
			local group = tab == list.tab and "GitviewActiveTab" or "GitviewTab"
			suffix = suffix .. ("%%#Normal# %%#%s# %s "):format(group, tab)
		end
		suffix = suffix .. "%#Normal#"
	end
	if M.is_loading(list) then
		suffix = suffix .. " loading… "
	elseif state.running and state.running.list == list then
		suffix = suffix .. " " .. state.running.label .. " "
	end
	if list == state.commits and not (state.branch and state.branch.is_special) and next(state.filters) then
		suffix = suffix .. (" %%#GitviewFilter#▼%d%%#Normal# "):format(vim.tbl_count(state.filters))
	end
	if list == M.get_current_list() then
		suffix = suffix .. M.get_mode_label()
	end
	M.set_winbar(list.win, top_title, suffix)
end

-- Marks the selected line, so you can still see it from another window. We don't
-- use 'cursorline', because many configs turn that off in other windows.
-- The list you're in gets a stronger colour.
function M.highlight_selected(list)
	vim.api.nvim_buf_clear_namespace(list.buf, selection_namespace, 0, -1)
	local item, line = M.get_selected(list)
	if item then
		local group = list == M.get_current_list() and "GitviewActive" or "GitviewSelected"
		vim.api.nvim_buf_set_extmark(list.buf, selection_namespace, line - 1, 0, { line_hl_group = group })
	end
	-- Also the same file in the other section. Not while you're in the diff: with the same
	-- colour for both you couldn't see which one it's from.
	if item and item.twin_id and list == M.get_current_list() then
		for twin_line, other in pairs(list.items) do
			if other.id == item.twin_id then
				vim.api.nvim_buf_set_extmark(list.buf, selection_namespace, twin_line - 1, 0, { line_hl_group = "GitviewSelected" })
			end
		end
	end
	update_titles(list)
end

-- Selects an item by its id, returns false if it isn't in the list.
function M.select_item(list, id)
	for line, item in pairs(list.items) do
		if item.id == id then
			vim.api.nvim_win_set_cursor(list.win, { line, 0 })
			M.highlight_selected(list)
			return true
		end
	end
	return false
end

-- If no item is selected, selects the closest one in the given direction, or in
-- the other direction if there is none.
function M.select_closest(list, upwards)
	local line = vim.api.nvim_win_get_cursor(list.win)[1]
	local line_count = vim.api.nvim_buf_line_count(list.buf)
	local function find(last_line, step)
		for i = line, last_line, step do
			if list.items[i] then
				return i
			end
		end
	end

	local up, down = find(1, -1), find(line_count, 1)
	local closest = upwards and (up or down) or not upwards and (down or up)
	if closest then
		vim.api.nvim_win_set_cursor(list.win, { closest, 0 })
	end
	M.highlight_selected(list)
end

-- Neovim scrolls just far enough to show the cursor, which can hide lines above it
-- for no reason. So scroll to the top if the selected line still fits.
function M.scroll_to_top(list)
	vim.api.nvim_win_call(list.win, function()
		if vim.fn.line(".") <= vim.fn.winheight(0) then
			vim.fn.winrestview({ topline = 1 })
		end
	end)
end

-- Fills a list with something else and selects the first item.
function M.render_from_top(list)
	list.render()
	list.last_line = 1
	vim.api.nvim_win_set_cursor(list.win, { 1, 0 })
	M.select_closest(list, false)
	M.scroll_to_top(list)
end

-- Does something with a list without scrolling it.
function M.keep_view(list, action)
	local view = vim.api.nvim_win_call(list.win, vim.fn.winsaveview)
	action()
	vim.api.nvim_win_call(list.win, function()
		vim.fn.winrestview(view)
	end)
end

-- Titles and empty lines can't be selected: carry on to the next item.
function M.skip_titles(list)
	local item, line = M.get_selected(list)
	if not item and not state.is_text_mode then
		M.select_closest(list, line < list.last_line)
	end
	M.highlight_selected(list)
	list.last_line = vim.api.nvim_win_get_cursor(list.win)[1]
end

-- Re-reads a list and keeps what's selected, or something close to it.
function M.refresh_list(list)
	local item, line = M.get_selected(list)
	list.render()
	if not item or not M.select_item(list, item.id) then
		local line_count = vim.api.nvim_buf_line_count(list.buf)
		vim.api.nvim_win_set_cursor(list.win, { math.min(line, line_count), 0 })
		M.select_closest(list, true)
	end
end

return M
