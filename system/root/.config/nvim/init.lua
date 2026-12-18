vim.g.mapleader = " "
vim.g.maplocalleader = " "

-- [[ Options ]] --
vim.o.tabstop = 4
vim.o.shiftwidth = 4
vim.o.expandtab = true
vim.o.smartindent = true
vim.o.wrap = false
vim.o.breakindent = true
vim.o.number = true
vim.o.undofile = true
vim.o.confirm = true

vim.o.ignorecase = true
vim.o.smartcase = true

vim.o.timeoutlen = 300
vim.o.splitright = true
vim.o.splitbelow = true

vim.o.cursorline = true
vim.o.scrolloff = 10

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

-- Pasting over a selection doesn't replace the register
map("x", "p", [["_dP]])

-- More natural redo
map("n", "U", "<C-r>")

-- [[ Autocommands ]] --
vim.api.nvim_create_autocmd("TextYankPost", {
	desc = "Highlight when yanking text",
	group = vim.api.nvim_create_augroup("highlight-yank", { clear = true }),
	callback = function()
		vim.hl.on_yank()
	end,
})
