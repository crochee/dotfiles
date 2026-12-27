return {
	"nvim-tree/nvim-tree.lua",
	dependencies = { "nvim-tree/nvim-web-devicons" },
	cmd = { "NvimTreeToggle", "NvimTreeFocus", "NvimTreeOpen", "NvimTreeFindFile" },
	keys = {
		{ "<leader>ll", "<cmd>NvimTreeToggle<cr>", desc = "Toggle file tree" },
	},
	init = function()
		-- disable netrw early so nvim-tree fully takes over
		vim.g.loaded_netrw = 1
		vim.g.loaded_netrwPlugin = 1
	end,
	opts = {
		git = { enable = false },
		update_focused_file = {
			enable = true,
		},
		filters = {
			dotfiles = true,
			custom = { "node_modules", ".idea", "__pycache__" },
		},
		view = {
			width = 40,
			side = "left",
			number = false,
			relativenumber = false,
			signcolumn = "yes",
		},
		actions = {
			open_file = {
				resize_window = true,
				quit_on_open = true,
			},
		},
	},
}
