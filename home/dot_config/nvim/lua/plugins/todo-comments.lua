return {
	"folke/todo-comments.nvim",
	event = "VeryLazy",
	keys = {
		{
			"<leader>ft",
			function()
				vim.cmd("TodoTelescope")
			end,
			desc = "TODO comments",
		},
	},
	config = function()
		require("todo-comments").setup({
			signs = false,
			keywords = { FIXME = { alt = { "FIX", "BUG" } } },
		})
	end,
}