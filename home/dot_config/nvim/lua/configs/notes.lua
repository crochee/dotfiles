local M = {}

local active = {}
local augroup = vim.api.nvim_create_augroup("user_notes", { clear = true })
local path = vim.fn.stdpath("data") .. "/notes/scratch.md"

local function save(buf)
	if buf and vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].modified then
		vim.api.nvim_buf_call(buf, function()
			vim.cmd("silent write")
		end)
	end
end

local function close()
	local win, buf = active.win, active.buf
	active.win, active.buf = nil, nil
	if win and vim.api.nvim_win_is_valid(win) then
		save(buf)
		vim.api.nvim_win_close(win, true)
	end
end

function M.toggle()
	if active.win and vim.api.nvim_win_is_valid(active.win) then
		close()
		return
	end

	vim.fn.mkdir(vim.fs.dirname(path), "p")
	if not vim.uv.fs_stat(path) then
		vim.fn.writefile({}, path)
	end

	local buf = vim.fn.bufadd(path)
	vim.fn.bufload(buf)
	if vim.bo[buf].filetype == "" then
		vim.bo[buf].filetype = "markdown"
	end

	local width = math.max(20, math.floor(vim.o.columns * 0.8))
	local height = math.max(5, math.floor(vim.o.lines * 0.8))
	active.win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		width = width,
		height = height,
		row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
		col = math.max(0, math.floor((vim.o.columns - width) / 2)),
		style = "minimal",
		border = "rounded",
		title = " scratch ",
		title_pos = "center",
	})
	active.buf = buf
	vim.wo[active.win].wrap = true
	vim.wo[active.win].linebreak = true
	vim.wo[active.win].spell = true
	vim.keymap.set("n", "q", close, { buffer = buf, silent = true, desc = "Close note" })
end

function M.search()
	if not vim.uv.fs_stat(path) then
		vim.notify("No scratch note yet", vim.log.levels.INFO)
		return
	end
	require("telescope.builtin").live_grep({
		cwd = vim.fs.dirname(path),
		prompt_title = "Scratch note",
	})
end

function M.setup()
	vim.keymap.set("n", "<leader>nn", M.toggle, { desc = "Toggle scratch note", silent = true })
	vim.keymap.set("n", "<leader>nf", M.search, { desc = "Search scratch note", silent = true })

	vim.api.nvim_create_autocmd("BufLeave", {
		group = augroup,
		callback = function(ev)
			if active.buf == ev.buf then
				save(ev.buf)
			end
		end,
	})
	vim.api.nvim_create_autocmd("VimLeavePre", {
		group = augroup,
		callback = function()
			save(active.buf)
		end,
	})
end

return M
