local function augroup(name)
	return vim.api.nvim_create_augroup("user_" .. name, { clear = true })
end

-- LSP setup lives in lua/plugins/lsp.lua (nvim-lspconfig + native after/lsp/*.lua).

vim.filetype.add({
	extension = {
		part = "html",
	},
})

vim.api.nvim_create_autocmd({ "FocusGained", "TermClose", "TermLeave" }, {
	group = augroup("checktime"),
	command = "checktime",
})

vim.api.nvim_create_autocmd("TextYankPost", {
	group = augroup("highlight_yank"),
	callback = function()
		vim.hl.hl_op()
	end,
})

vim.api.nvim_create_autocmd("BufReadPost", {
	group = augroup("last_loc"),
	callback = function(ev)
		if vim.list_contains({ "gitcommit", "gitrebase" }, vim.bo[ev.buf].filetype) then
			return
		end
		local mark = vim.api.nvim_buf_get_mark(ev.buf, '"')
		local win = vim.fn.bufwinid(ev.buf)
		if win ~= -1 and mark[1] > 1 and mark[1] <= vim.api.nvim_buf_line_count(ev.buf) then
			pcall(vim.api.nvim_win_set_cursor, win, mark)
		end
	end,
})

vim.api.nvim_create_autocmd("FileType", {
	group = augroup("close_with_q"),
	pattern = {
		"PlenaryTestPopup",
		"help",
		"lspinfo",
		"qf",
		"query",
		"checkhealth",
		"neotest-output",
		"neotest-summary",
		"neotest-output-panel",
		"man",
	},
	callback = function(ev)
		vim.keymap.set("n", "q", vim.cmd.close, { buf = ev.buf, silent = true })
	end,
})

vim.api.nvim_create_autocmd({ "VimResized" }, {
	group = augroup("resize_splits"),
	callback = function()
		local current_tab = vim.fn.tabpagenr()
		vim.cmd("tabdo wincmd =")
		vim.cmd("tabnext " .. current_tab)
	end,
})

vim.api.nvim_create_autocmd("FileType", {
	group = augroup("wrap_spell"),
	pattern = { "text", "plaintex", "typst", "gitcommit", "markdown" },
	callback = function()
		vim.opt_local.wrap = true
		vim.opt_local.linebreak = true
		vim.opt_local.spell = true
	end,
})

vim.api.nvim_create_autocmd("BufEnter", {
	group = augroup("no_auto_comment"),
	callback = function()
		vim.opt_local.formatoptions:remove({ "c", "r", "o" })
	end,
})

-- Deleted secrets must not survive in undo files or swap.
vim.api.nvim_create_autocmd("BufReadPre", {
	group = augroup("no_persist_secrets"),
	callback = function(ev)
		local name = vim.fn.fnamemodify(ev.match, ":t"):lower()
		if
			name == ".env"
			or name:match("%.env$")
			or name:match("^%.env%.")
			or name:match("credential")
			or name:match("kubeconfig")
			or name:match("%.pem$")
			or name:match("secret")
		then
			vim.bo[ev.buf].undofile = false
			vim.bo[ev.buf].swapfile = false
		end
	end,
})

vim.api.nvim_create_autocmd({ "BufWritePre" }, {
	group = augroup("auto_create_dir"),
	callback = function(event)
		if event.match:match("^%w%w+://") then
			return
		end
		local file = vim.uv.fs_realpath(event.match) or event.match
		local dir = vim.fs.dirname(file)
		if not vim.uv.fs_stat(dir) then
			vim.fs.mkdir(dir, { parents = true })
		end
	end,
})
