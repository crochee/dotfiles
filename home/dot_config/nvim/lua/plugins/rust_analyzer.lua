-- rustaceanvim: manages rust-analyzer (installed via `rustup component add rust-analyzer`
-- / mise rust components) and reuses the shared Mason codelldb DAP adapter.
return {
	"mrcjkb/rustaceanvim",
	version = "^9",
	ft = { "rust" },
	init = function()
		vim.g.rustaceanvim = function()
			return {
				server = {
					on_attach = function(client, bufnr)
						if client:supports_method("textDocument/codeLens") then
							vim.lsp.codelens.enable(true, { bufnr = bufnr })
						end
						if client:supports_method("textDocument/documentHighlight") then
							local group = vim.api.nvim_create_augroup("user_rust_doc_hl_" .. bufnr, { clear = true })
							vim.api.nvim_create_autocmd("CursorHold", {
								group = group,
								buf = bufnr,
								callback = vim.lsp.buf.document_highlight,
							})
							vim.api.nvim_create_autocmd({ "CursorMoved", "InsertEnter" }, {
								group = group,
								buf = bufnr,
								callback = vim.lsp.buf.clear_references,
							})
							vim.api.nvim_create_autocmd("LspDetach", {
								group = group,
								buf = bufnr,
								once = true,
								callback = function()
									vim.lsp.buf.clear_references()
									vim.api.nvim_del_augroup_by_id(group)
								end,
							})
						end
					end,
					settings = function(project_root)
						local ra = require("rustaceanvim.config.server")
						return ra.load_rust_analyzer_settings(project_root, {
							settings_file_pattern = "rust-analyzer.json",
						})
					end,
					default_settings = {
						["rust-analyzer"] = {
							cargo = {
								allFeatures = true,
								loadOutDirsFromCheck = true,
								runBuildScripts = true,
								buildScripts = {
									enable = true,
								},
							},
							checkOnSave = true,
							procMacro = {
								enable = true,
							},
						},
					},
				},
				dap = {
					adapter = require("dap.adapters.codelldb"),
				},
				tools = {
					test_executor = "termopen",
				},
			}
		end
	end,
}
