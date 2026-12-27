return {
	{
		"folke/trouble.nvim",
		dependencies = { "nvim-tree/nvim-web-devicons", "folke/todo-comments.nvim" },
		cmd = "Trouble",
		keys = {
			{
				"<leader>xx",
				function()
					require("trouble").toggle({ mode = "diagnostics" })
				end,
				desc = "Diagnostics (Trouble)",
			},
			{
				"<leader>xX",
				function()
					require("trouble").toggle({ mode = "diagnostics", filter = { buf = 0 } })
				end,
				desc = "Buffer Diagnostics (Trouble)",
			},
			{
				"<leader>xl",
				function()
					require("trouble").toggle({ mode = "loclist" })
				end,
				desc = "Location List (Trouble)",
			},
			{
				"<leader>xq",
				function()
					require("trouble").toggle({ mode = "quickfix" })
				end,
				desc = "Quickfix List (Trouble)",
			},
		},
		-- v3 open_no_results default false: empty list at open hides DiagnosticChanged arrivals.
		-- Keep the empty window so late diagnostics fill in.
		opts = {
			auto_open = false,
			auto_close = false,
			auto_preview = false,
			open_no_results = true,
		},
		config = function(_, opts)
			require("trouble").setup(opts)
		end,
	},
	-- Profile.nvim: async-aware profiler (Chrome trace JSON; speedscope-compatible).
	-- Plugin ships no :Profile command; we define one and lazy-load the module.
	{
		"stevearc/profile.nvim",
		lazy = true,
		init = function()
			vim.api.nvim_create_user_command("Profile", function(e)
				local profile = require("profile")
				local sub = e.fargs[1] or (profile.is_recording() and "stop" or "start")
				if sub == "start" then
					profile.start(e.fargs[2] or "*")
					vim.notify("profile: recording started")
				elseif sub == "stop" then
					local dir = vim.fn.stdpath("state") .. "/profile"
					vim.fn.mkdir(dir, "p")
					local out = e.fargs[2] or (dir .. "/nvim-profile.json")
					profile.stop(out)
					vim.notify("profile: wrote " .. out)
				elseif sub == "status" then
					vim.notify("recording=" .. tostring(profile.is_recording()))
				end
			end, { nargs = "*", desc = "Profile start/stop/status" })
		end,
	},
}