-- Bootstrap lazy.nvim + 基础配置.
local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
if not vim.uv.fs_stat(lazypath) then
	vim.fn.system({
		"git",
		"clone",
		"--filter=blob:none",
		"git@github.com:folke/lazy.nvim.git",
		"--branch=stable",
		lazypath,
	})
end
vim.opt.rtp:prepend(lazypath)

-- nvim-dap-go still calls vim.lsp.buf_get_clients (removed in 0.13). Forward with
-- the original signature: buf_get_clients(bufnr?) -> get_clients({ bufnr = bufnr or 0 }).
vim.lsp.buf_get_clients = function(bufnr)
	return vim.lsp.get_clients({ bufnr = bufnr or 0 })
end

require("configs.options")
require("configs.keymaps")
require("configs.autocmds")
require("configs.wezterm-osc").setup()

require("lazy").setup({
	"folke/lazy.nvim",
	{ import = "plugins" },
}, require("configs.lazynvim"))