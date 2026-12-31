-- gitview: git status, commits and branches next to Neovim's own diff view.
--
-- Each file only uses the ones above it in this list:
--   config     settings
--   state      what gitview remembers
--   util       messages, questions, popups
--   run        running git, and work in the background
--   git        what we ask git, and reading the answers
--   compare    matches the commits of two versions of a branch
--   graph      works out the graph of commits
--   tree       puts files in a tree of directories
--   lists      what the three lists have in common
--   diff       shows versions of a file next to each other
--   conflicts  the view for a file with conflicts
--   file_view  picks the right diff for a file, stages parts of it
--   panes      what's in the lists, how they depend on each other, and refreshing
--   filters    shows only some of the commits
--   windows    sizes, closing, and opening files elsewhere
--   actions    commit, push, stash and so on
--   keys       keys, the menu and the modes
--   layout     opens the windows and protects them
--   init       this file: setup() and what you can map keys to

-- If your config loads this again after a change, also load the other files again.
for name in pairs(package.loaded) do
	if vim.startswith(name, "custom.gitview.") then
		package.loaded[name] = nil
	end
end

local state = require("custom.gitview.state")
local util = require("custom.gitview.util")
local lists = require("custom.gitview.lists")
local panes = require("custom.gitview.panes")
local filters = require("custom.gitview.filters")
local windows = require("custom.gitview.windows")
local keys = require("custom.gitview.keys")
local layout = require("custom.gitview.layout")

local M = {}

state.hooks.after_diff = keys.update_panes
state.hooks.after_staging = function()
	panes.refresh({ only_files = true })
end

M.close_ui = windows.close_ui

-- Opens the view, goes back to the list you were in, or closes the view from a list.
function M.toggle_ui()
	if not state.tab or not vim.api.nvim_tabpage_is_valid(state.tab) then
		layout.open_ui()
	elseif state.tab ~= vim.api.nvim_get_current_tabpage() then
		vim.api.nvim_set_current_tabpage(state.tab)
	elseif not lists.get_current_list() and util.is_open(state.active_list.win) then
		vim.api.nvim_set_current_win(state.active_list.win)
	else
		windows.close_ui()
	end
end

-- Opens the view with the history of the file you're in.
function M.file_history()
	local is_open_here = state.tab == vim.api.nvim_get_current_tabpage()
	local name = vim.api.nvim_buf_get_name(0)
	local is_file = name ~= "" and vim.bo.buftype == ""
	local root = vim.fs.root(0, ".git")
	local path = is_file and root and vim.fs.relpath(root, vim.fs.normalize(name)) or nil
	if is_open_here and not path and state.shown_file then
		path = state.shown_file.path -- you're in a list, or in a side of the diff that isn't a file
	end
	if not path then
		util.warn("this isn't a file in a git repository")
		return
	end

	if state.tab and vim.api.nvim_tabpage_is_valid(state.tab) and not is_open_here then
		if state.root == root then
			vim.api.nvim_set_current_tabpage(state.tab)
		else
			windows.close_ui() -- it shows another repository
		end
	end
	if not state.tab or not vim.api.nvim_tabpage_is_valid(state.tab) then
		layout.open_ui(true) -- not with the filters you had before
	end
	filters.set_filters(filters.with_filter("file", path))
	vim.api.nvim_set_current_win(state.commits.win)
end

function M.setup()
	local group = vim.api.nvim_create_augroup("gitview", { clear = true })
	vim.api.nvim_set_decoration_provider(state.namespace, {
		-- For each window: returns whether to call on_line for its lines.
		on_win = function(_, win)
			return state.tab ~= nil and vim.iter(lists.get_lists()):any(function(list)
				return list.win == win and list.highlights ~= nil
			end)
		end,
		on_line = function(_, win, _, row)
			for _, list in ipairs(lists.get_lists()) do
				if list.win == win then
					lists.draw_highlights(list, row + 1)
				end
			end
		end,
	})
	-- "default": your own colours for these groups win.
	vim.api.nvim_set_hl(0, "GitviewSelected", { link = "Visual", default = true })
	vim.api.nvim_set_hl(0, "GitviewActive", { link = "PmenuSel", default = true })
	vim.api.nvim_set_hl(0, "GitviewTitle", { link = "Title", default = true })
	-- 1 is for the main branch, the others take turns.
	for i, group in ipairs({ "DiagnosticInfo", "DiagnosticOk", "DiagnosticWarn", "DiagnosticError", "DiagnosticHint" }) do
		vim.api.nvim_set_hl(0, "GitviewGraph" .. i, { link = group, default = true })
	end
	vim.api.nvim_set_hl(0, "GitviewCurrentRef", { link = "DiagnosticOk", default = true })
	vim.api.nvim_set_hl(0, "GitviewLocalRef", { link = "Function", default = true })
	vim.api.nvim_set_hl(0, "GitviewRemoteRef", { link = "DiagnosticWarn", default = true })
	vim.api.nvim_set_hl(0, "GitviewMergedRef", { link = "LineNr", default = true })
	vim.api.nvim_set_hl(0, "GitviewAuthor", { link = "Comment", default = true })
	vim.api.nvim_set_hl(0, "GitviewTagRef", { link = "Comment", default = true })
	vim.api.nvim_set_hl(0, "GitviewDimmed", { link = "NonText", default = true })
	-- The status of a file, and of a commit in a comparison.
	vim.api.nvim_set_hl(0, "GitviewAdded", { link = "DiagnosticOk", default = true })
	vim.api.nvim_set_hl(0, "GitviewChanged", { link = "DiagnosticWarn", default = true })
	vim.api.nvim_set_hl(0, "GitviewDeleted", { link = "DiagnosticError", default = true })
	vim.api.nvim_set_hl(0, "GitviewRenamed", { link = "DiagnosticInfo", default = true })
	vim.api.nvim_set_hl(0, "GitviewFilter", { link = "WarningMsg", default = true })
	vim.api.nvim_set_hl(0, "GitviewTab", { link = "TabLine", default = true })
	vim.api.nvim_set_hl(0, "GitviewActiveTab", { link = "TabLineSel", default = true })
	vim.api.nvim_set_hl(0, "GitviewNavMode", { link = "Comment", default = true })
	vim.api.nvim_set_hl(0, "GitviewTextMode", { link = "IncSearch", default = true })

	vim.api.nvim_create_autocmd({
		"WinEnter", -- another list may be the active one now
		"WinScrolled", -- another section may be at the top now
	}, {
		group = group,
		callback = function()
			keys.update_panes() -- also when you leave our tabpage, to remove the keys
			if state.tab ~= vim.api.nvim_get_current_tabpage() then
				return
			end
			for _, list in ipairs(lists.get_lists()) do
				if util.is_open(list.win) then
					lists.highlight_selected(list)
				end
			end
		end,
	})

	-- Both callbacks are scheduled: files opened inside an autocommand get no
	-- filetype, and "go to definition" still has to move the cursor.
	vim.api.nvim_create_autocmd({ "WinClosed", "BufEnter", "WinResized" }, {
		group = group,
		callback = function()
			vim.schedule(layout.restore_layout)
		end,
	})

	-- Not ExitPre: closing the current window there cancels quitting.
	vim.api.nvim_create_autocmd("VimLeavePre", { group = group, callback = windows.close_before_exit })
	vim.api.nvim_create_autocmd("SessionLoadPost", {
		group = group,
		callback = function()
			vim.schedule(windows.remove_leftovers) -- once the session is completely loaded
		end,
	})

	-- The file was read again, so its conflicts may be different now.
	vim.api.nvim_create_autocmd("BufReadPost", {
		group = group,
		callback = function(args)
			if state.conflict_view and state.conflict_view.buf == args.buf then
				state.conflict_view = nil
			end
		end,
	})

	vim.api.nvim_create_autocmd({
		"BufWritePost", -- you saved a file
		"FocusGained", -- you came back from another window
		"VimResume", -- you came back with fg
		"TermClose", -- a program in a Neovim terminal exited
		"ShellCmdPost", -- you ran something with :!
		"TabEnter", -- you came back from another tabpage
	}, {
		group = group,
		callback = function()
			vim.schedule(layout.auto_refresh)
		end,
	})
	-- You leave a Neovim terminal, or hide it. The shell in it goes on, so there's no TermClose.
	vim.api.nvim_create_autocmd("BufLeave", {
		group = group,
		callback = function(args)
			if vim.bo[args.buf].buftype == "terminal" then
				vim.schedule(layout.auto_refresh)
			end
		end,
	})
end

return M
