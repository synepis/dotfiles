-- doas_write.lua: write the current buffer through doas
--
-- Put in ~/.config/nvim/lua/doas_write.lua, then:
--   require("doas_write").setup()                      -- <leader>W + :DoasWrite
--   require("doas_write").setup({ keymap = "<leader>w!" })
--   require("doas_write").setup({ keymap = false })    -- command only

local M = {}

local function open_float(buf)
	local width = math.floor(vim.o.columns * 0.6)
	local height = 6
	return vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		width = width,
		height = height,
		row = math.floor((vim.o.lines - height) / 2),
		col = math.floor((vim.o.columns - width) / 2),
		style = "minimal",
		border = "rounded",
		title = " doas write ",
		title_pos = "center",
	})
end

function M.write()
	local src_buf = vim.api.nvim_get_current_buf()
	local target = vim.api.nvim_buf_get_name(src_buf)
	if target == "" then
		vim.notify("doas_write: buffer has no file name", vim.log.levels.ERROR)
		return
	end
	target = vim.fn.fnamemodify(target, ":p")

	-- dump the buffer to a temp file we own; honours fileformat/eol/encoding,
	-- and doesn't rename the buffer or clear 'modified'
	local tmp_file = vim.fn.tempname()
	vim.api.nvim_buf_call(src_buf, function()
		vim.cmd("silent noautocmd keepalt write! " .. vim.fn.fnameescape(tmp_file))
	end)

	-- doas needs a real tty for the password prompt, so run it in a terminal.
	-- tee writes into the existing file, keeping its owner and mode.
	local term_buf = vim.api.nvim_create_buf(false, true)
	local win = open_float(term_buf)

	local job_id = vim.fn.termopen({ "sh", "-c", 'doas tee -- "$1" < "$2" > /dev/null', "sh", target, tmp_file }, {
		on_exit = function(_, code)
			vim.schedule(function()
				os.remove(tmp_file)
				if code ~= 0 then
					vim.notify("doas_write: failed (exit " .. code .. ")", vim.log.levels.ERROR)
					return
				end
				if vim.api.nvim_win_is_valid(win) then
					vim.api.nvim_win_close(win, true)
				end
				if vim.api.nvim_buf_is_valid(term_buf) then
					vim.api.nvim_buf_delete(term_buf, { force = true })
				end
				if vim.api.nvim_buf_is_valid(src_buf) then
					vim.api.nvim_buf_call(src_buf, function()
						vim.cmd("silent edit!")
					end)
					vim.notify("doas_write: wrote " .. target)
				end
			end)
		end,
	})

	if job_id <= 0 then
		os.remove(tmp_file)
		vim.notify("doas_write: could not start doas", vim.log.levels.ERROR)
		return
	end
	vim.cmd.startinsert()
end

function M.setup(opts)
	opts = opts or {}
end

return M
