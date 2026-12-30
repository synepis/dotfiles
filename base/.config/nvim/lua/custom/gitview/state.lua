-- What gitview remembers, and the special items in the lists.
--
-- All other files use this same table.

local config = require("custom.gitview.config")

-- Everything we need to remember while the UI is open.
local state = {
	root = nil, -- repository root, git commands run from here
	tab = nil, -- our tabpage
	foldmethod = "manual", -- of the window you came from

	-- The lists on the left. Selecting a branch shows its commits, selecting a
	-- commit shows its files. Each has:
	--   name, win, buf
	--   height     follows your resizing, so we can restore it (not for files)
	--   items      line number -> file, commit or branch on that line
	--   sections   see lists.set_list()
	--   last_line  where the cursor was before it last moved
	-- And files has:
	--   all_files     id -> file, also those in collapsed directories
	--   collapsed     the ids of collapsed directories, as keys. See tree.lua.
	files = { name = "files", items = {}, all_files = {}, collapsed = {}, last_line = 1 },
	-- These two have tabs, so they also have:
	--   tabs, tab     the names of the tabs, and which one is open
	--   hides_tabs    true if the tabs don't apply to what's in the list
	-- And commits has, only for the graph:
	--   ref_lines     id of a branch -> line of its latest commit
	-- And for both tabs:
	--   shown         which of the loads below is in the list
	--   loads         tab -> what was last loaded for it, so you can switch back without
	--                 loading it again. Also kept when you close the UI. It has:
	--                   description  if this is still the same, so are the commits
	--                   content      the commits, see panes.load_commits()
	--                   task         loads the rest in the background, nil if that's done
	--   when_loaded   what to do once everything is loaded, see panes.when_loaded()
	-- "branch" shows the commits of the selected branch, "graph" those of all branches.
	commits = {
		name = "commits",
		items = {},
		last_line = 1,
		tabs = { "branch", "graph" },
		tab = "branch",
		loads = {},
	},
	--   selected_ids  tab -> what to select when you go back to it
	-- distances has the "↑2 ↓1", see panes.get_distances().
	branches = {
		name = "branches",
		distances = {},
		items = {},
		last_line = 1,
		tabs = { "local", "remote" },
		tab = "local",
		selected_ids = {},
	},
	active_list = nil, -- the list you were in last
	-- Where you were when you closed the view, for when you open it again. The rest is still
	-- in here then, like the branch and the filters. It has:
	--   root             of which repository
	--   file_id          what's selected in the list of files
	--   shown_id         the file in the diff
	--   pane, cursor     "left", "right" or "merged" if you were in the diff
	place = nil,
	is_text_mode = false, -- see keys.lua
	commit_draft = nil, -- a commit message you didn't use yet
	-- True while the diff is being replaced. Neovim can ask you something halfway, and then
	-- a refresh or layout.restore_layout() shouldn't come in between.
	is_changing_windows = false,
	running = nil, -- the git command that's running now, see actions.run_in_background()
	pane_keys = nil, -- { buf = ..., keys = {...} }, see keys.update_pane_keys()
	branch = nil, -- whose commits are listed, nil if there are no branches yet
	commit = nil, -- whose files are listed, can be uncommitted or no_commit
	-- For comparing two commits, or the last commits of two branches:
	--   marked       the first one, { id = ..., name = "main", hash = ... }
	--   comparison   see actions.compare(). It's in the list of branches, like the stashes.
	marked = nil,
	comparison = nil,
	filters = {}, -- which commits to show: key of a filter_field -> what you typed
	commit_limit = config.first_commit_limit,
	lists_width = 40, -- also follows your resizing
	narrow_width = nil, -- lists_width before you widened the lists, nil if you didn't

	-- The diff. Each pane has:
	--   win, buf
	--   side       what it shows, see diff.lua
	left = {},
	right = {},
	merged = {}, -- below the other two, only open for conflicts
	shown_file = nil, -- file whose diff is currently shown
	conflict_view = nil, -- see conflicts.lua
}

-- Stands for your uncommitted changes in the list of commits.
state.uncommitted = { id = "uncommitted", is_uncounted = true }

-- Stands for your stashes in the list of branches, as if they were the commits of
-- a branch. That's almost true: a stash is a commit, it just isn't on a branch.
-- is_special: it's in the list of branches but isn't one. See also state.comparison.
state.stashes = { id = "stashes", is_uncounted = true, is_special = true }

-- The last line of the commits, if there are more.
state.load_more = { id = "load_more", is_uncounted = true }

-- What's selected if the list of commits is empty.
state.no_commit = { id = "none" }

state.namespace = vim.api.nvim_create_namespace("gitview")

-- Functions for when a file has to call one that comes later, see init.lua:
--   after_diff      another diff is shown, or none
--   after_staging   you've changed what's staged in the diff
state.hooks = {}

return state
