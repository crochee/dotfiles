return {
	"MeanderingProgrammer/render-markdown.nvim",
	event = { "BufReadPost *.md", "BufReadPost *.markdown", "BufNewFile *.md", "BufNewFile *.markdown" },
	dependencies = { "nvim-treesitter/nvim-treesitter", "nvim-tree/nvim-web-devicons" },
	opts = {
		latex = { enabled = false }, -- default settings
	},
}
