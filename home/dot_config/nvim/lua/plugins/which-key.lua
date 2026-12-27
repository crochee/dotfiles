return {
	"folke/which-key.nvim",
	event = "VeryLazy",
	config = function()
		local wk = require("which-key")
		wk.setup({
			win = { border = "rounded", padding = { 0, 1 } },
			layout = {
				-- Cap column width so lists fill columns horizontally before scrolling vertically.
				width = { min = 20, max = 39 },
				spacing = 1,
			},
		})
		wk.add({
			{ "<leader>c", group = "buffer / crates" },
			{ "<leader>d", group = "debug" },
			{ "<leader>dg", group = "debug Go test" },
			{ "<leader>f", group = "find / replace / format" },
			{ "<leader>g", group = "lsp / git" },
			{ "<leader>i", group = "interface / inlay" },
			{ "<leader>l", group = "tree / context / send" },
			{ "<leader>n", group = "notes" },
			{ "<leader>o", group = "terminal" },
			{ "<leader>r", group = "flash remote" },
			{ "<leader>t", group = "test" },
			{ "<leader>x", group = "trouble" },
			{ "gr", group = "lsp actions" },
			{ "gs", group = "surround" },
			{ "<C-\\>", desc = "Toggle terminal" },
		})
	end,
}
