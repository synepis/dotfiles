-- Matches the commits of two versions of a branch, after somebody has rewritten it. All hashes
-- are different then, also of commits that didn't change. "git range-diff" compares what the
-- commits do instead, and pairs the ones that are most alike.

local config = require("custom.gitview.config")
local run = require("custom.gitview.run")

local M = {}

-- With more than this in one of the versions we don't try. Git compares every commit of one
-- with every commit of the other.
local max_commits = 300

-- What's in front of a commit in the list, and its colour.
M.kinds = {
	same = { symbol = "=", highlight = "GitviewDimmed" },
	changed = { symbol = "!", highlight = "GitviewChanged" },
	gone = { symbol = "-", highlight = "GitviewDeleted" },
	new = { symbol = "+", highlight = "GitviewAdded" },
}

-- Returns how many commits a version has that aren't in base.
local function count_commits(base, version)
	return tonumber(run.git({ "rev-list", "--count", base .. ".." .. version.hash })) or 0
end

-- Works out where both versions start. That's the last commit they have in common. But if
-- one of them was moved to a newer main branch, all commits from there would count as new. So
-- then it starts at the main branch. Returns the start of old and of new, each as
-- { base = ..., count = how many commits after it, hidden = how many are left out }.
-- Returns nil if they have no commits in common.
local function find_starts(old, new)
	local common = run.try_git({ "merge-base", old.hash, new.hash })
	if not common then
		return nil
	end
	common = vim.trim(common)
	local starts = {}
	for i, version in ipairs({ old, new }) do
		starts[i] = { base = common, count = count_commits(common, version), hidden = 0 }
	end

	local patterns = {}
	for _, name in ipairs(config.main_branches) do
		vim.list_extend(patterns, { "refs/heads/" .. name, "refs/remotes/*/" .. name })
	end
	local refs = run.git(vim.list_extend({ "for-each-ref", "--format=%(refname)" }, patterns)) or ""
	for ref in refs:gmatch("[^\n]+") do
		local counts = { count_commits(ref, old), count_commits(ref, new) }
		-- If one of them has nothing of its own, you're comparing with the main branch itself.
		if counts[1] > 0 and counts[2] > 0 then
			for i, start in ipairs(starts) do
				if counts[i] < start.count then
					start.hidden = start.hidden + start.count - counts[i]
					start.base, start.count = ref, counts[i]
				end
			end
		end
	end
	return starts[1], starts[2]
end

-- Reads a line of "git range-diff":
--    2:  56f3b1f ! 3:  a5d00fc Fix scrolling
-- Without one of the versions it has dashes there. Returns a match, see match_commits().
local function parse_match(line)
	local old_hash, sign, new_hash, subject = line:match("^%s*%S+:%s+(%S+) ([=!<>])%s+%S+:%s+(%S+) ?(.*)$")
	if not sign then
		return nil
	end
	local kinds = { ["="] = "same", ["!"] = "changed", ["<"] = "gone", [">"] = "new" }
	return {
		kind = kinds[sign],
		subject = subject,
		old_hash = old_hash:match("^%x+$"),
		new_hash = new_hash:match("^%x+$"),
	}
end

-- Returns all commits of one version as matches, for when the other version has none.
local function list_commits(start, version, kind)
	local range = start.base .. ".." .. version.hash
	local output = run.git({ "log", "--no-merges", "--no-show-signature", "--format=%H %s", range, "--" }) or ""
	local matches = {}
	for hash, subject in output:gmatch("(%x+) ([^\n]*)") do
		table.insert(matches, { kind = kind, subject = subject, [kind == "gone" and "old_hash" or "new_hash"] = hash })
	end
	return matches
end

-- Git doesn't pair two commits if too much is different, and for a commit of one line that's
-- soon the case. If there's one gone and one new commit with the same subject, they're most
-- likely the same one.
local function pair_by_subject(matches)
	local by_subject = {}
	for _, match in ipairs(matches) do
		if match.kind == "gone" or match.kind == "new" then
			by_subject[match.subject] = by_subject[match.subject] or { gone = {}, new = {} }
			table.insert(by_subject[match.subject][match.kind], match)
		end
	end
	return vim.tbl_filter(function(match)
		local group = by_subject[match.subject]
		if match.kind ~= "gone" and match.kind ~= "new" or #group.gone ~= 1 or #group.new ~= 1 then
			return true
		elseif match.kind == "gone" then
			return false -- it goes where the new one is
		end
		match.kind, match.old_hash = "changed", group.gone[1].old_hash
		return true
	end, matches)
end

-- Works out what's really different in the changed ones. If we'd just compare the files of
-- both commits, we'd also see what changed in the commits before them. So git first redoes the
-- old commit on top of the parent of the new one, in memory. What's different then, is what
-- somebody changed in this commit.
local function compare_changed(matches)
	local changed = vim.tbl_filter(function(match)
		return match.kind == "changed"
	end, matches)
	if #changed == 0 then
		return
	end

	local hashes, questions = {}, {}
	for _, match in ipairs(changed) do
		vim.list_extend(hashes, { match.old_hash, match.new_hash })
		table.insert(questions, ("%s^ -- %s^ %s\n"):format(match.old_hash, match.new_hash, match.old_hash))
	end
	local commits = {} -- hash -> { tree = ..., message = ... }
	local format = "--format=%H%x00%T%x00%B%x01"
	local output = run.git(vim.list_extend({ "log", "--no-walk=unsorted", "--no-show-signature", format }, hashes)) or ""
	for hash, tree, message in output:gmatch("(%x+)%z(%x+)%z([^\1]*)\1") do
		commits[hash] = { tree = tree, message = vim.trim(message) }
	end

	-- For each question it returns: "1" or "0" if there were conflicts, the hash of the tree
	-- with all files, the files with conflicts, and an empty field. Older versions of git
	-- can't do this, then all of them are compared as they are.
	local answer = run.try_git({ "merge-tree", "--stdin", "--name-only", "--no-messages" }, table.concat(questions)) or ""
	local fields = vim.split(answer, "\0")
	local i = 1
	for _, match in ipairs(changed) do
		local old, new = commits[match.old_hash], commits[match.new_hash]
		if fields[i] == "1" then
			match.old_tree = fields[i + 1]
		end
		i = i + 2
		while fields[i] and fields[i] ~= "" do
			i = i + 1
		end
		i = i + 1
		match.is_message_changed = old and new and old.message ~= new.message
		if new and match.old_tree == new.tree and not match.is_message_changed then
			match.kind = "same" -- only the lines around it are different
		end
	end
end

-- Fills in what the list needs, see panes.lua.
local function add_details(match)
	local old_id, new_id = (match.old_hash or ""):sub(1, 8), (match.new_hash or ""):sub(1, 8)
	match.id = ("match %s %s"):format(match.old_hash or "", match.new_hash or "")
	match.is_uncounted = true
	match.is_match = true
	-- The commit it's about.
	match.name, match.hash_shown = new_id ~= "" and new_id or old_id, match.new_hash or match.old_hash
	if match.kind == "changed" then
		-- The same fields as a comparison, a tree is also something git can compare with.
		match.old = { name = "old " .. old_id, hash = match.old_tree or match.old_hash }
		match.new = { name = "new " .. new_id, hash = match.new_hash }
	end
end

-- Finds the authors, "git range-diff" doesn't return them.
local function add_authors(matches)
	if #matches == 0 then
		return
	end
	local args = { "log", "--no-walk=unsorted", "--no-show-signature", "--format=%H %an" }
	for _, match in ipairs(matches) do
		table.insert(args, match.hash_shown)
	end
	local authors = {}
	for hash, author in (run.git(args) or ""):gmatch("(%x+) ([^\n]*)") do
		authors[hash] = author
	end
	for _, match in ipairs(matches) do
		match.author = authors[match.hash_shown] or ""
	end
end

-- Matches the commits of a comparison, see actions.compare(). Takes a while, so it's for a
-- background task. Sets one of these in the comparison:
--   matches   newest first, a list of { kind = "changed", subject = ..., old_hash = ...,
--             new_hash = ... } and what add_details() adds. The kinds are above.
--   problem   why it's not possible
-- And maybe hidden: a text about commits that aren't in there.
function M.match_commits(comparison)
	local old_start, new_start = find_starts(comparison.old, comparison.new)
	if not old_start then
		comparison.problem = "They have no commits in common."
		return
	elseif math.max(old_start.count, new_start.count) > max_commits then
		comparison.problem = ("Too many commits to match, %d and %d."):format(old_start.count, new_start.count)
		return
	end

	local matches = {}
	if old_start.count == 0 then
		matches = list_commits(new_start, comparison.new, "new") -- one is just behind the other
	elseif new_start.count == 0 then
		matches = list_commits(old_start, comparison.old, "gone")
	else
		local output = run.try_git({
			"range-diff",
			"--no-patch",
			"--no-color",
			"--no-notes",
			"--abbrev=64", -- the full hashes
			old_start.base .. ".." .. comparison.old.hash,
			new_start.base .. ".." .. comparison.new.hash,
		})
		if not output then
			comparison.problem = "Git couldn't match the commits."
			return
		end
		for line in output:gmatch("[^\n]+") do
			local match = parse_match(line)
			if match then
				table.insert(matches, 1, match) -- git starts with the oldest
			end
		end
		matches = pair_by_subject(matches)
		compare_changed(matches)
	end
	for _, match in ipairs(matches) do
		add_details(match)
	end
	add_authors(matches)

	local hidden = old_start.hidden + new_start.hidden
	if hidden > 0 then
		comparison.hidden = ("%d commit%s of the main branch left out"):format(hidden, hidden == 1 and "" or "s")
	end
	comparison.matches = matches
end

-- Returns "6 same, 4 changed, 3 new".
function M.get_summary(matches)
	local counts = {}
	for _, match in ipairs(matches) do
		counts[match.kind] = (counts[match.kind] or 0) + 1
	end
	local parts = {}
	for _, kind in ipairs({ "same", "changed", "gone", "new" }) do
		if counts[kind] then
			table.insert(parts, counts[kind] .. " " .. kind)
		end
	end
	return #parts > 0 and table.concat(parts, ", ") or "No commits to match"
end

return M
