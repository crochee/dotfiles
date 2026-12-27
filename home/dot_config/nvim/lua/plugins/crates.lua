-- crates.nvim: attach the in-process LSP on Cargo.toml; autoupdate stays off so saves
-- never rewrite dependency versions.
return {
	"Saecki/crates.nvim",
	event = { "BufRead Cargo.toml" },
	keys = {
		{ "<leader>cP", "<cmd>Crates show_popup<cr>", desc = "Crate popup" },
		{ "<leader>cu", "<cmd>Crates update<cr>", desc = "Update crate" },
	},
	config = function()
		require("crates").setup({
			autoload = true,
			autoupdate = false,
			lsp = { enabled = true, actions = true, completion = true, hover = true },
		})
	end,
}