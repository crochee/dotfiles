return {
	{
		"mfussenegger/nvim-dap",
		dependencies = {
			"leoluz/nvim-dap-go",
			"theHamsta/nvim-dap-virtual-text",
			"rcarriga/nvim-dap-ui",
			"nvim-neotest/nvim-nio",
		},
		keys = {
			{ "<leader>dc", function() require("dap").continue() end, desc = "DAP continue" },
			{ "<leader>dC", function() require("dap").run_to_cursor() end, desc = "DAP run to cursor" },
			{
				"<leader>de",
				function()
					require("dap").close()
					require("dap").terminate()
					require("dap.repl").close()
					require("dapui").close()
				end,
				desc = "DAP terminate",
			},
			{ "<leader>dt", function() require("dap").toggle_breakpoint() end, desc = "DAP toggle breakpoint" },
			{ "<leader>dn", function() require("dap").step_over() end, desc = "DAP step over" },
			{ "<leader>do", function() require("dap").step_out() end, desc = "DAP step out" },
			{ "<leader>di", function() require("dap").step_into() end, desc = "DAP step into" },
			{ "<leader>dl", function() require("dap").run_last() end, desc = "DAP run last" },
			{
				"<leader>dh",
				function()
					local exp = vim.fn.input("expression: ")
					if exp ~= "" then
						require("dapui").eval(exp, {})
					end
				end,
				desc = "DAP evaluate expression",
			},
			{ "<leader>df", function() require("dapui").float_element() end, desc = "DAP float element" },
			{ "<leader>du", function() require("dapui").toggle() end, desc = "DAP toggle UI" },
			{ "<leader>dgt", function() require("dap-go").debug_test() end, desc = "Debug go test" },
			{ "<leader>dgl", function() require("dap-go").debug_last_test() end, desc = "Debug last go test" },
		},
		config = function()
			local dap = require("dap")

			dap.adapters.codelldb = require("dap.adapters.codelldb")
			local llvm = require("dap.configurations.llvm")
			dap.configurations.c = llvm.c
			dap.configurations.cpp = llvm.cpp
			dap.configurations.rust = llvm.rust
			require("dap-go").setup()

			local mason_bin = vim.fn.stdpath("data") .. "/mason/bin/"
			dap.adapters.python = {
				type = "executable",
				command = mason_bin .. "debugpy-adapter",
				args = {},
			}
			dap.configurations.python = {
				{
					type = "python",
					request = "launch",
					name = "Launch file",
					program = "${file}",
					pythonPath = function()
						local cwd = vim.fn.getcwd()
						for _, venv in ipairs({ "venv", ".venv" }) do
							local p = cwd .. "/" .. venv .. "/bin/python"
							if vim.fn.executable(p) == 1 then
								return p
							end
						end
						return vim.fn.exepath("python3") ~= "" and vim.fn.exepath("python3") or "python3"
					end,
					cwd = "${workspaceFolder}",
				},
			}

			dap.adapters["pwa-node"] = {
				type = "server",
				host = "localhost",
				port = "${port}",
				executable = {
					command = mason_bin .. "js-debug-adapter",
					args = { "${port}" },
				},
			}
			local js_configs = {
				{
					type = "pwa-node",
					request = "launch",
					name = "Launch file",
					program = "${file}",
					cwd = "${workspaceFolder}",
					sourceMaps = true,
					skipFiles = { "<node_internals>/**" },
				},
				{
					type = "pwa-node",
					request = "attach",
					name = "Attach to process",
					processId = require("dap.utils").pick_process,
					cwd = "${workspaceFolder}",
				},
			}
			for _, ft in ipairs({ "javascript", "typescript", "javascriptreact", "typescriptreact" }) do
				dap.configurations[ft] = js_configs
			end

			require("nvim-dap-virtual-text").setup({ commented = true })
			vim.fn.sign_define("DapBreakpoint", { text = ">", texthl = "DiagnosticError" })
			vim.fn.sign_define("DapBreakpointCondition", { text = "?", texthl = "DiagnosticError" })
			vim.fn.sign_define("DapLogPoint", { text = ">", texthl = "DiagnosticInfo" })
			vim.fn.sign_define("DapStopped", { text = ">", texthl = "Constant", linehl = "debugPC" })
			vim.fn.sign_define("DapBreakpointRejected", { text = "X" })

			local dapui = require("dapui")
			dapui.setup({
				icons = { expanded = "v", collapsed = ">", current_frame = ">" },
				mappings = {
					expand = { "<CR>", "<2-LeftMouse>" },
					open = "o",
					remove = "d",
					edit = "e",
					repl = "r",
					toggle = "t",
				},
				layouts = {
					{
						elements = { "scopes", "breakpoints", "stacks", "watches" },
						size = 40,
						position = "left",
					},
					{
						elements = { "repl", "console" },
						size = 10,
						position = "bottom",
					},
				},
				controls = {
					enabled = true,
					element = "repl",
					icons = {
						pause = "||",
						play = ">",
						step_into = "->",
						step_over = ">>",
						step_out = "<-",
						step_back = "<<",
						run_last = "R",
						terminate = "X",
					},
				},
				floating = {
					border = "single",
					mappings = { close = { "q", "<Esc>" } },
				},
				windows = { indent = 1 },
			})
			dap.listeners.before.attach.dapui_config = function()
				dapui.open()
			end
			dap.listeners.before.launch.dapui_config = function()
				dapui.open()
			end
			dap.listeners.before.event_terminated.dapui_config = function()
				dapui.close()
			end
			dap.listeners.before.event_exited.dapui_config = function()
				dapui.close()
			end
		end,
	},
}
