vim.g.mapleader = " "
vim.g.maplocalleader = " "

vim.g.have_nerd_font = true

-- [[ Options ]] --
vim.o.tabstop = 4
vim.o.shiftwidth = 4
vim.o.expandtab = true
vim.o.smartindent = true
vim.o.wrap = false
vim.o.breakindent = true
vim.o.number = true
vim.o.mouse = "a"
vim.o.showmode = false
vim.o.undofile = true
vim.o.signcolumn = "yes"
vim.o.winborder = "rounded"
vim.o.termguicolors = true
vim.o.showtabline = 2
vim.o.confirm = true

-- Case-insensitive searching UNLESS \C or one or more capital letters in the search term
vim.o.ignorecase = true
vim.o.smartcase = true
vim.o.inccommand = "nosplit"

vim.o.updatetime = 250
vim.o.timeoutlen = 300
vim.o.splitright = true
vim.o.splitbelow = true
vim.o.title = true
vim.o.titlestring = "%{fnamemodify(getcwd(), ':t')}"

vim.o.cursorline = true
vim.o.scrolloff = 10

-- Treesitter folds, everything open by default
vim.o.foldmethod = "expr"
vim.o.foldexpr = "v:lua.vim.treesitter.foldexpr()"
vim.o.foldlevel = 99

-- Sync clipboard between OS and Neovim (scheduled: the provider is slow to load)
vim.schedule(function()
	vim.o.clipboard = "unnamedplus"
end)

-- Enable the new UI and hide the command line when not in use
require("vim._core.ui2").enable({})
vim.o.cmdheight = 0
vim.o.cedit = "<C-o>" -- Easier edit key binding

-- [[ Keymaps ]] --
local map = vim.keymap.set
local nv = { "n", "v" }
local nvo = { "n", "v", "o" }

-- Quick replace
map("n", "R", [[:%s/\<<C-r><C-w>\>/]], { desc = "Search and replace word under cursor" })

-- Clear search highlights
map("n", "<Esc>", "<cmd>nohlsearch<CR>")

-- Escapes
map("i", "jk", "<Esc>", { silent = true })
map("t", "<Space><Esc>", [[<C-\><C-n>]], { desc = "Exit terminal mode" })

-- Navigation
map(nvo, "H", "0", { silent = true })
map(nvo, "L", "$", { silent = true })
map(nvo, "J", "<C-d>", { silent = true })
map(nvo, "K", "<C-u>", { silent = true })
map(nvo, "M", "J", { silent = true, desc = "Join lines (J is used for navigation)" })

-- Mouse horizontal scroll
map("n", "<S-ScrollWheelDown>", "3zl", { silent = true })
map("n", "<S-ScrollWheelUp>", "3zh", { silent = true })

-- Windows
map(nv, "<leader>wh", "<C-w>h", { silent = true })
map(nv, "<leader>wj", "<C-w>j", { silent = true })
map(nv, "<leader>wk", "<C-w>k", { silent = true })
map(nv, "<leader>wl", "<C-w>l", { silent = true })
map(nv, "<leader>wx", "<C-w>x", { desc = "Swap windows" })

-- Keep selection when indenting
map("v", ">", ">gv")
map("v", "<", "<gv")

-- Save / quit / buffers
map(nv, "<leader>q", "<cmd>q<CR>")
map(nv, "<leader>Q", "<cmd>q!<CR>")
map(nv, "<leader>ww", "<cmd>w<CR>")
map(nv, "<leader>wa", "<cmd>wa<CR>")
map(nv, "<leader>wq", "<cmd>wq<CR>")
map(nv, "<leader>x", "<cmd>bdelete<CR>")
map(nv, "<leader>a", "<C-^>", { desc = "Alternate buffer" })

-- Pasting over a selection doesn't replace the clipboard
map("x", "p", [["_dP]])

-- More natural redo
map("n", "U", "<C-r>")

-- Easier command line navigation
map("n", "<C-j>", function()
	return vim.fn.wildmenumode() == 1 and "<C-n>" or "<Down>"
end, { expr = true })
map("c", "<C-k>", function()
	return vim.fn.wildmenumode() == 1 and "<C-p>" or "<Up>"
end, { expr = true })

-- Easier sourcing of files
map("n", "<leader>rs", "<cmd>source %<CR>", { desc = "Source this file" })

-- Window resizing mode: hjkl resize (HJKL by 20), any other key exits
local function resize_mode()
	local winnr = vim.fn.winnr()
	local multiple = #vim.api.nvim_list_wins() > 1
	local is_last_col = multiple and vim.fn.winnr("l") == winnr
	local is_last_row = multiple and vim.fn.winnr("j") == winnr

	vim.api.nvim_set_hl(0, "ResizeModeActive", { bg = "#395075" })

	local current_win = vim.api.nvim_get_current_win()
	local original_winhl = vim.wo[current_win].winhighlight
	local new_winhl = "Normal:ResizeModeActive"
	if original_winhl ~= "" then
		new_winhl = original_winhl .. "," .. new_winhl
	end
	vim.wo[current_win].winhighlight = new_winhl
	vim.cmd("redraw")

	while true do
		local char = vim.fn.getchar()
		local key = type(char) == "number" and vim.fn.nr2char(char) or char
		local low_key = string.lower(key)
		local inc = key == low_key and "2" or "20"

		if low_key == "h" then
			vim.cmd("vertical resize " .. (is_last_col and "+" or "-") .. inc)
		elseif low_key == "l" then
			vim.cmd("vertical resize " .. (is_last_col and "-" or "+") .. inc)
		elseif low_key == "j" then
			vim.cmd("resize " .. (is_last_row and "-" or "+") .. inc)
		elseif low_key == "k" then
			vim.cmd("resize " .. (is_last_row and "+" or "-") .. inc)
		else
			vim.wo[current_win].winhighlight = original_winhl
			break
		end
		vim.cmd("redraw")
	end
end

map("n", "<leader>wr", resize_mode, { desc = "Enter window resizing mode" })

-- [[ Autocommands ]] --
vim.api.nvim_create_autocmd("TextYankPost", {
	desc = "Highlight when yanking text",
	group = vim.api.nvim_create_augroup("highlight-yank", { clear = true }),
	callback = function()
		vim.hl.on_yank()
	end,
})

vim.api.nvim_create_autocmd("VimResized", {
	desc = "Equalize splits when the OS window resizes",
	command = "wincmd =",
})

-- Cursor line only in the active window
local cursorline_group = vim.api.nvim_create_augroup("active_cursorline", { clear = true })
vim.api.nvim_create_autocmd({ "WinEnter", "BufEnter" }, {
	group = cursorline_group,
	callback = function()
		vim.opt_local.cursorline = true
	end,
})
vim.api.nvim_create_autocmd({ "WinLeave", "BufLeave" }, {
	group = cursorline_group,
	callback = function()
		vim.opt_local.cursorline = false
	end,
})

-- Blinking bar cursor in terminal mode. 'guicursor' is global, so restore it on leave.
local default_guicursor = vim.o.guicursor
vim.api.nvim_create_autocmd("TermEnter", {
	callback = function()
		vim.o.guicursor = "n-v-c-sm:block,i-ci-ve:ver25-blinkwait300-blinkoff200-blinkon250-Cursor/lCursor,r-cr-o:hor20"
	end,
})
vim.api.nvim_create_autocmd("TermLeave", {
	callback = function()
		vim.o.guicursor = default_guicursor
	end,
})

-- [[ Plugins ]] --
vim.pack.add({
	{ src = "https://github.com/rebelot/kanagawa.nvim" },
	{ src = "https://github.com/stevearc/conform.nvim" },
	{ src = "https://github.com/nvim-tree/nvim-tree.lua" },
	{ src = "https://github.com/nvim-tree/nvim-web-devicons" },
	{ src = "https://github.com/smoka7/hop.nvim" },
	{ src = "https://github.com/saghen/blink.lib" },
	{ src = "https://github.com/saghen/blink.cmp" },
	{ src = "https://github.com/nvim-mini/mini.pairs" },
	{ src = "https://github.com/nvim-mini/mini.surround" },
	{ src = "https://github.com/nvim-mini/mini.ai" },
	{ src = "https://github.com/lewis6991/gitsigns.nvim" },
	{ src = "https://github.com/mfussenegger/nvim-dap" },
	{ src = "https://github.com/nvim-treesitter/nvim-treesitter", version = "main" },
	{ src = "https://github.com/MeanderingProgrammer/render-markdown.nvim" },
})

-- [[ Color scheme ]] --
require("kanagawa").setup()
vim.cmd.colorscheme("kanagawa")
-- Light theme: vim.cmd.colorscheme("kanagawa-lotus")

-- [[ Markdown ]] --
local function set_markdown_heading_colors()
	local headings = {
		{ fg = "#FF5D62", bg = "#4c2b34" }, -- H1 peachRed
		{ fg = "#FFA066", bg = "#4c3934" }, -- H2 surimiOrange
		{ fg = "#E6C384", bg = "#47403a" }, -- H3 carpYellow
		{ fg = "#98BB6C", bg = "#373e36" }, -- H4 springGreen
		{ fg = "#7E9CD8", bg = "#32384b" }, -- H5 crystalBlue
		{ fg = "#957FB8", bg = "#373245" }, -- H6 oniViolet
	}
	for i, c in ipairs(headings) do
		vim.api.nvim_set_hl(0, "RenderMarkdownH" .. i, { fg = c.fg, bold = true })
		vim.api.nvim_set_hl(0, "RenderMarkdownH" .. i .. "Bg", { fg = c.fg, bg = c.bg, bold = true })
	end
end

-- set_markdown_heading_colors()
-- -- re-apply after any :colorscheme change, which clears custom highlights
-- vim.api.nvim_create_autocmd("ColorScheme", { callback = set_markdown_heading_colors })
--
-- require("render-markdown").setup({
-- 	render_modes = true,
-- 	heading = { position = "inline", border = true },
-- })

-- [[ Treesitter ]] --
local treesitter = require("nvim-treesitter")
treesitter.install({
	"bash",
	"c",
	"cpp",
	"diff",
	"html",
	"lua",
	"luadoc",
	"markdown",
	"markdown_inline",
	"query",
	"vim",
	"vimdoc",
	"python",
	"jinja",
	"jinja_inline",
})

---@param buf integer
---@param language string
local function treesitter_try_attach(buf, language)
	if not vim.treesitter.language.add(language) then
		return
	end
	if not pcall(vim.treesitter.start, buf, language) then
		return
	end
	-- treesitter indentation if the language has an indent query
	if vim.treesitter.query.get(language, "indents") ~= nil then
		vim.bo[buf].indentexpr = "v:lua.require'nvim-treesitter'.indentexpr()"
	end
end

local available_parsers = treesitter.get_available()
vim.api.nvim_create_autocmd("FileType", {
	callback = function(args)
		local buf = args.buf
		local language = vim.treesitter.language.get_lang(args.match)
		if not language then
			return
		end

		if vim.tbl_contains(treesitter.get_installed("parsers"), language) then
			treesitter_try_attach(buf, language)
		elseif vim.tbl_contains(available_parsers, language) then
			-- auto-install, then attach once done
			treesitter.install(language):await(function()
				treesitter_try_attach(buf, language)
			end)
		else
			-- parser may exist outside nvim-treesitter
			treesitter_try_attach(buf, language)
		end
	end,
})

-- [[ Mini ]] --
require("mini.pairs").setup()
require("mini.surround").setup()
local spec_treesitter = require("mini.ai").gen_spec.treesitter
require("mini.ai").setup({
	custom_textobjects = {
		f = spec_treesitter({ a = "@function.outer", i = "@function.inner" }),
		o = spec_treesitter({
			a = { "@conditional.outer", "@loop.outer" },
			i = { "@conditional.inner", "@loop.inner" },
		}),
	},
})

-- [[ Completion: blink (needs rust & cargo to build) ]] --
local has_blink, blink = pcall(require, "blink.cmp")
if has_blink then
	blink.build():pwait()
	blink.setup({
		keymap = {
			preset = "super-tab",
			["<CR>"] = { "accept", "fallback" },
			["<Tab>"] = { "accept", "fallback" },
			["<Up>"] = { "select_prev", "fallback" },
			["<Down>"] = { "select_next", "fallback" },
			["<C-k>"] = { "select_prev", "fallback" },
			["<C-j>"] = { "select_next", "fallback" },
		},
		sources = {
			default = { "lsp", "path", "snippets", "buffer" },
		},
		completion = {
			documentation = { auto_show = true, auto_show_delay_ms = 200 },
			menu = {
				draw = {
					columns = { { "kind_icon" }, { "label", "label_description", gap = 1 } },
				},
			},
		},
	})
else
	vim.notify("blink.cmp not found", vim.log.levels.WARN)
end

-- [[ LSP ]] --
-- shared by every server below
if has_blink then
	vim.lsp.config("*", { capabilities = blink.get_lsp_capabilities() })
end

map("n", "ge", vim.diagnostic.open_float, { desc = "[G]oto [E]rrors" })

vim.api.nvim_create_autocmd("LspAttach", {
	callback = function(args)
		local function buf_map(mode, lhs, rhs, desc)
			map(mode, lhs, rhs, { buffer = args.buf, desc = desc })
		end
		buf_map("n", "gh", vim.lsp.buf.hover, "LSP hover")
		buf_map("i", "<C-k>", vim.lsp.buf.signature_help, "LSP signature help")
		buf_map("n", "<leader>ca", vim.lsp.buf.code_action, "LSP [C]ode [A]ctions")
		buf_map("n", "<leader>rn", vim.lsp.buf.rename, "LSP [R]e[n]ame")
	end,
})

vim.lsp.config("lua_ls", {
	cmd = { "lua-language-server" },
	filetypes = { "lua" },
	root_markers = { ".luarc.json", ".luarc.jsonc", ".stylua.toml", "stylua.toml", ".git" },
	settings = {
		Lua = {
			diagnostics = { globals = { "vim" } },
			workspace = { checkThirdParty = false, library = { vim.env.VIMRUNTIME } },
			runtime = { version = "LuaJIT" },
			telemetry = { enable = false },
		},
	},
})

vim.lsp.config("clangd", {
	cmd = {
		"clangd",
		"--background-index",
		-- "--clang-tidy",
		"--header-insertion=iwyu",
		"--completion-style=detailed",
	},
	filetypes = { "c", "cpp", "objc", "objcpp" },
	root_markers = { ".git", "compile_commands.json", "Makefile" },
})

vim.lsp.config("pyrefly", {
	cmd = { "pyrefly", "lsp" },
	filetypes = { "python" },
	root_markers = { "pyrefly.toml", "pyproject.toml", "setup.py", "setup.cfg", "requirements.txt", ".git" },
})

vim.lsp.config("ruff", {
	cmd = { "ruff", "server" },
	filetypes = { "python" },
	root_markers = { "pyproject.toml", "ruff.toml", ".ruff.toml", ".git" },
	on_attach = function(client)
		-- let pyrefly handle hover
		client.server_capabilities.hoverProvider = false
	end,
})

vim.lsp.config("zls", {
	cmd = { "zls" },
	filetypes = { "zig", "zir" },
	root_markers = { "build.zig", "build.zig.zon", ".git" },
	settings = {
		zls = {
			-- needs a "check" step in build.zig:
			--   const check = b.step("check", "Check step if the project & tests compile, used by LSP");
			--   check.dependOn(&exe.step);
			--   check.dependOn(&exe_tests.step);
			enable_build_on_save = true,
			build_on_save_step = "check",
		},
	},
})

vim.lsp.config("gopls", {
	cmd = { "gopls" },
	filetypes = { "go", "gomod", "gowork", "gotmpl" },
	root_markers = { ".git", "go.work", "go.mod" },
})

vim.lsp.config("tinymist", {
	cmd = { "tinymist" },
	filetypes = { "typst" },
	root_markers = { ".git" },
	settings = {
		exportPdf = "onSave",
		formatterMode = "typstyle",
	},
})

vim.lsp.config("html", {
	cmd = { "vscode-html-language-server", "--stdio" },
	filetypes = { "html", "jinja" },
	root_markers = { ".git" },
	init_options = {
		provideFormatter = true,
		embeddedLanguages = { css = true, javascript = true },
		configurationSection = { "html", "css", "javascript" },
	},
})

vim.lsp.config("ts_ls", {
	cmd = { "typescript-language-server", "--stdio" },
	filetypes = { "javascript", "javascriptreact", "typescript", "typescriptreact", "jinja" },
	root_markers = { "package.json", "tsconfig.json", "jsconfig.json", ".git" },
})

vim.lsp.enable({ "lua_ls", "clangd", "pyrefly", "ruff", "zls", "gopls", "tinymist", "html", "ts_ls" })

-- [[ Formatting: conform ]] --
require("conform").setup({
	formatters_by_ft = {
		lua = { "stylua" },
		python = { "ruff_organize_imports", "ruff_format" },
		html = { "prettier" },
		css = { "prettier" },
		javascript = { "prettier" },
		typescript = { "prettier" },
		markdown = { "prettier" },
		jinja = { "djlint" },
		sql = { "sql_formatter" },
		zig = { "zigfmt" },
	},
	formatters = {
		prettier = {
			inherit = false,
			command = "prettier",
			args = { "--stdin-filepath", "$FILENAME", "--print-width", "100", "--prose-wrap", "always" },
		},
		djlint = {
			prepend_args = { "--line-break-after-multiline-tag", "--max-attribute-length", "3" },
		},
		sql_formatter = {
			args = { "--language", "sqlite", "--config", '{"keywordCase":"upper"}' },
		},
	},
})

map("n", "<leader>cf", function()
	require("conform").format({ lsp_format = "fallback", async = true })
end, { desc = "[C]ode [F]ormat" })

-- [[ File explorer: nvim-tree ]] --
require("nvim-tree").setup({
	disable_netrw = true,
	hijack_netrw = true,
	sync_root_with_cwd = true,
	view = {
		width = 35,
		relativenumber = false,
	},
	renderer = {
		group_empty = true,
		highlight_opened_files = "all",
	},
	filters = {
		dotfiles = false,
	},
	actions = {
		open_file = { resize_window = true },
	},
	git = {
		ignore = false, -- show .gitignore-d files
	},
})

map("n", "<leader>we", "<cmd>NvimTreeToggle<CR>", { desc = "[W]indow [E]xplorer Toggle" })
map("n", "<leader>fe", "<cmd>NvimTreeFindFile<CR>", { desc = "[F]ind in [E]xplorer" })

-- [[ Debugging: DAP ]] --
local dap = require("dap")
local dap_widgets = require("dap.ui.widgets")

local function dap_map(lhs, rhs, desc)
	map("n", lhs, rhs, { silent = true, desc = "DAP: " .. desc })
end

dap_map("<F5>", dap.continue, "Start / Continue")
dap_map("<F10>", dap.step_over, "Step Over")
dap_map("<F11>", dap.step_into, "Step Into")
dap_map("<F12>", dap.step_out, "Step Out")
dap_map("<leader>db", dap.toggle_breakpoint, "Toggle Breakpoint")
dap_map("<leader>dc", dap.clear_breakpoints, "Clear All Breakpoints")
dap_map("<leader>dh", dap_widgets.hover, "Hover Variable Value")
dap_map("<leader>ds", function()
	dap_widgets.sidebar(dap_widgets.scopes).open()
end, "Scopes Sidebar")
dap_map("<leader>df", function()
	dap_widgets.centered_float(dap_widgets.frames)
end, "Call Stack (<CR> jumps to frame)")

dap.adapters.python = function(callback, config)
	if config.request == "launch" then
		local venv = os.getenv("VIRTUAL_ENV")
		callback({
			type = "executable",
			command = venv and (venv .. "/bin/python") or "python3",
			args = { "-m", "debugpy.adapter" },
		})
	end
end

dap.configurations.python = {
	{
		type = "python",
		request = "launch",
		name = "Launch Current File (Active Venv)",
		program = "${file}",
		pythonPath = function()
			local venv_python = vim.fn.getcwd() .. "/.venv/bin/python"
			if vim.fn.executable(venv_python) == 1 then
				return venv_python
			end
			return "/usr/bin/python3"
		end,
		console = "externalTerminal",
	},
}

dap.adapters.lldb = {
	type = "executable",
	command = "lldb-dap", -- lldb-vscode on older LLVM
	name = "lldb",
}

local function test_name_at_cursor()
	local line_nr = vim.fn.search([[^\s*test\s\+"]], "bnW")
	if line_nr == 0 then
		vim.notify("No test found", vim.log.levels.WARN)
		return nil
	end
	return vim.fn.getline(line_nr):match('test%s+"(.-)"')
end

dap.configurations.zig = {
	{
		name = "Debug Zig test",
		type = "lldb",
		request = "launch",
		cwd = "${workspaceFolder}",
		stopOnEntry = false,
		program = function()
			local file = vim.fn.expand("%:p")
			local out = vim.fn.getcwd() .. "/zig-out/dap-test"
			local filter = test_name_at_cursor() or vim.fn.input("Test filter: ")

			local cmd = { "zig", "test", file, "--test-no-exec", "-fllvm", "-femit-bin=" .. out }
			if filter ~= "" then
				vim.list_extend(cmd, { "--test-filter", filter })
			end

			local res = vim.system(cmd, { text = true }):wait()
			if res.code ~= 0 then
				vim.notify(res.stderr, vim.log.levels.ERROR)
				return dap.ABORT
			end
			return out
		end,
	},
}

-- [[ Jumping: hop ]] --
local hop = require("hop")
local hop_treesitter = require("hop-treesitter")

hop.setup({
	keys = "wertyuiopasdfghjklcvnmx",
	multi_windows = true,
})

-- Words split on case/underscores, plus numbers.
-- Test cases: camelCase test_PascalCase snake_case 0.12 -0.23 A AA       b  b 1 123
local function hop_word_pattern()
	hop.hint_patterns({}, "\\v\\u\\l+|\\u+(\\l)@!|\\l+|\\d[0-9.]*")
end

-- ; hops words; while hinting, ; switches to lines and : to treesitter nodes
local function hop_word_or_line_or_node()
	local start_pos = vim.api.nvim_win_get_cursor(0)
	hop_word_pattern()
	local end_pos = vim.api.nvim_win_get_cursor(0)
	local jumped = start_pos[1] ~= end_pos[1] or start_pos[2] ~= end_pos[2]

	-- not jumped and a key is queued (hop cancelled on it)
	if not jumped and vim.fn.getchar(1) ~= 0 then
		local c = vim.fn.getchar()
		local key = type(c) == "number" and vim.fn.nr2char(c) or c

		if key == ";" then
			vim.cmd("redraw")
			hop.hint_lines()
		elseif key == ":" then
			vim.cmd("redraw")
			hop_treesitter.hint_nodes()
		else
			-- not ours: hand it back as if hop's cancel had passed it on
			vim.fn.feedkeys(key, "n")
		end
	end
end

map(nvo, ";", hop_word_or_line_or_node, { desc = "Hop Words (;; for Lines) (;: for nodes)" })

-- [[ Custom plugins (lua/custom/*) ]] --
-- Each entry is (re)loaded by load_custom_plugins(); <leader>rp reloads all of them.
local custom_plugins = {
	floaterm = function(floaterm)
		floaterm.setup()
		map({ "n", "t" }, "<leader>wt", "<cmd>FloaTermToggle<CR>", { desc = "Toggle [W]indow [T]erminal" })
		map({ "n", "t" }, "<C-Space>", "<cmd>FloaTermToggle<CR>", { desc = "Toggle [W]indow [T]erminal" })
		map("t", "<leader>q", "<cmd>close<CR>", { desc = "Quit window in terminal mode" })
		map("n", "<leader>fq", "<cmd>FloaTermQuickfix<CR>", { desc = "[F]ind [Q]uickfix" })
		map("n", "<leader>rr", function()
			floaterm.send_cmd_to_terminal("!!")
		end, { desc = "Rerun last command in terminal" })
	end,

	picker = function(picker)
		picker.setup()
		vim.ui.select = picker.ui_select

		-- picker test scaffolding
		local test_items = {
			"Apples",
			"Apples 2",
			"Apples 3",
			"Blah Apples",
			"Blah Apples 2",
			"Blah Apples 3",
			"Cherries",
			"Bananas",
		}
		map("n", "<leader>ft", function()
			picker.ui_select(test_items, {}, function(item, idx)
				print("Selected: " .. vim.inspect(item) .. ", " .. vim.inspect(idx))
			end)
		end, { desc = "Custom picker (test)" })
		map("n", "<leader>kt", function()
			picker.generic_select(test_items, {
				prompt = "Choose something",
				on_action = {
					["<CR>"] = function(items)
						print("selected: " .. vim.inspect(items))
					end,
				},
			})
		end, { desc = "Custom generic picker (test)" })

		map("n", "<leader>fs", picker.find_symbols, { desc = "[F]ind [S]ymbols" })
		map("n", "<leader>fd", picker.find_diagnostics, { desc = "[F]ind [D]iagnostics" })
		map("n", "<leader>ff", picker.find_files, { desc = "[F]ind [F]iles" })
		map("n", "<leader>fg", picker.live_grep, { desc = "[F]ind Live [G]rep" })
		map("n", "<leader>fo", picker.find_buffers, { desc = "[F]ind [O]pen Buffers" })
		map("n", "<leader>fu", picker.find_references, { desc = "[F]ind [U]sages" })
		map("n", "gd", picker.find_definitions, { desc = "Goto definition" })
		map("n", "gi", picker.find_implementations, { desc = "Goto implementation" })
		map("n", "gD", picker.find_declarations, { desc = "Goto declaration" })
		map("n", "gt", picker.find_typedefs, { desc = "Goto type definition" })
	end,

	statusline = function(statusline)
		statusline.setup()
	end,

	bufinfo = function(bufinfo)
		map("n", "<leader>i", bufinfo.show, { desc = "Buffer [I]nfo" })
	end,

	tabline = function(tabline)
		tabline.setup()
		map("n", "<leader>tl", tabline.open_next_buffer, { desc = "[T]ab Next" })
		map("n", "<leader>th", tabline.open_prev_buffer, { desc = "[T]ab Prev" })
		map("n", "<leader>tj", tabline.jump_mode, { desc = "[T]ab [J]ump Mode" })
		map("n", "<leader>;", tabline.jump_mode, { desc = "[T]ab [J]ump Mode" })

		map("n", "<leader>fl", tabline.open_next_buffer, { desc = "[T]ab Next" })
		map("n", "<leader>fh", tabline.open_prev_buffer, { desc = "[T]ab Prev" })
	end,

	projects = function(projects)
		projects.setup({})
		map("n", "<leader>pa", projects.add, { desc = "[P]rojects [A]dd" })
		map("n", "<leader>pr", projects.remove, { desc = "[P]rojects [R]emove" })
		map("n", "<leader>ps", projects.switch, { desc = "[P]rojects [S]witch" })
	end,

	doaswrite = function(doaswrite)
		doaswrite.setup({ keymap = false })
		map("n", "<leader>W", doaswrite.write, { desc = "doas [W]rite" })
	end,

	gitview = function(gitview)
		gitview.setup({ keymap = false })
		map("n", "<leader>gg", gitview.toggle_ui, { desc = "[G]it View" })
		map("n", "<leader>gh", gitview.file_history, { desc = "[G]it File [H]istory" })
	end,
}

local function load_custom_plugins()
	for name, on_load in pairs(custom_plugins) do
		local module = "custom." .. name
		package.loaded[module] = nil
		local ok, plugin = pcall(require, module)
		if ok then
			on_load(plugin)
		else
			vim.notify("Failed to load " .. module .. ": " .. tostring(plugin), vim.log.levels.ERROR)
		end
	end
end

load_custom_plugins()
map("n", "<leader>rp", load_custom_plugins, { desc = "[R]eload custom [P]lugins" })

-- [[ Typst + Zathura ]] --
map("n", "<leader>rt", function()
	local file = vim.api.nvim_buf_get_name(0)
	if not file:match("%.typ$") then
		vim.notify("Current buffer is not a .typ file", vim.log.levels.WARN)
		return
	end
	local pdf = file:gsub("%.typ$", ".pdf")

	-- typst watch live-updates the pdf; killed when zathura closes
	local cmd = string.format(
		"typst watch %s & PID=$! ; zathura %s ; kill $PID",
		vim.fn.shellescape(file),
		vim.fn.shellescape(pdf)
	)
	vim.fn.jobstart({ "sh", "-c", cmd }, { detach = true })
	vim.notify("Started Typst & Zathura", vim.log.levels.INFO)
end, { desc = "[R]un [T]ypst watch and Zathura" })
