return {
	"Bekaboo/dropbar.nvim",
	event = "VeryLazy",
	init = function()
		-- Cheap stub for restored winbars before dropbar loads on VeryLazy.
		if _G.dropbar == nil then
			_G.dropbar = function() return "" end
		end
	end,
	config = function()
		require("dropbar").setup({})
		local dropbar_api = require("dropbar.api")
		vim.keymap.set("n", "<Leader>;", dropbar_api.pick, { desc = "Pick symbols in winbar" })
		vim.keymap.set("n", "[;", dropbar_api.goto_context_start, { desc = "Go to start of current context" })
		vim.keymap.set("n", "];", dropbar_api.select_next_context, { desc = "Select next context" })
	end,
}