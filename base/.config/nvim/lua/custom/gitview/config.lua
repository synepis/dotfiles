-- Settings. This is the file to change.

local M = {}

-- How long the cursor has to rest on a file or commit before its diff is shown.
M.preview_delay_ms = 50
-- How long after that its diff gets syntax highlighting. That's the slowest part of
-- showing a diff, so it's not worth it for diffs you scroll past.
M.highlight_delay_ms = 50

-- How many commits to load at first. "Load more" doubles it each time.
M.first_commit_limit = 10000
-- If that's more than this, you see this many right away. The rest is loaded in the
-- background and takes their place, in pieces of at most this long.
M.first_batch = 500
M.max_pause_ms = 8
-- Selecting an old branch in the graph loads commits until it's there, but not more
-- than this.
M.max_automatic_limit = 100000

-- If <Space> is your leader, Neovim waits for 'timeoutlen' after it, to see if you're typing
-- a longer mapping. With true it doesn't, so <Space> works right away in the lists. But
-- then your <leader> mappings don't work there, only in the rest of Neovim.
M.is_space_instant = true

-- Commits that are on one of these are never shown as part of another branch, and the
-- graph keeps its first lane for them.
M.main_branches = { "main", "master" }

-- With a Nerd Font you could use "\u{f417}" and "\u{f419}", for example.
M.commit_symbol = "●"
M.merge_symbol = "○"

M.open_symbol = "▼"
M.collapsed_symbol = "▶"

return M
