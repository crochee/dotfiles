local FT = {
	"css",
	"scss",
	"less",
	"html",
	"javascript",
	"typescript",
	"javascriptreact",
	"typescriptreact",
	"json",
	"jsonc",
	"yaml",
	"toml",
}

return {
	"catgoose/nvim-colorizer.lua",
	ft = FT,
	config = function()
		require("colorizer").setup({
			filetypes = FT,
			options = {
				parsers = { css = true, css_fn = true },
				display = { mode = "background" },
				debounce_ms = 200,
			},
		})
	end,
}
