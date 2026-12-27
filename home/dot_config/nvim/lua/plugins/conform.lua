return {
	"stevearc/conform.nvim",
	event = { "BufReadPre", "BufNewFile" },
	cmd = "ConformInfo",
	keys = {
		{
			"<leader>fm",
			function()
				require("conform").format({ async = true, lsp_format = "fallback" }, function(err)
					if err then
						vim.notify("format error: " .. tostring(err), vim.log.levels.WARN)
					end
				end)
			end,
			mode = { "n", "v" },
			desc = "Format code",
		},
	},
	init = function()
		vim.o.formatexpr = "v:lua.require'conform'.formatexpr()"
	end,
	config = function()
		require("conform").setup({
			formatters = {
				-- Biome only where the project opts in; otherwise prettier formats.
				biome = {
					condition = function(_, ctx)
						return vim.fs.root(ctx.buf, { "biome.json", "biome.jsonc" }) ~= nil
					end,
				},
				-- SchemaStore is rejected by tombi's network policy here; trust only its exact hosts.
				tombi_trusted = {
					command = "tombi",
					args = { "format", "--stdin-filename", "$FILENAME", "-" },
					stdin = true,
					env = { TOMBI_SCHEMA_TRUSTED_HOSTS = "www.schemastore.org,schemastore.org" },
				},
			},
			formatters_by_ft = {
				lua = { "stylua" },
				go = { "gofumpt", "goimports-reviser" },
				rust = { "rustfmt" },
				sql = { "sqlfmt" },
				python = { "ruff_organize_imports", "ruff_format" },
				javascript = { "biome", "prettier", stop_after_first = true },
				typescript = { "biome", "prettier", stop_after_first = true },
				javascriptreact = { "biome", "prettier", stop_after_first = true },
				typescriptreact = { "biome", "prettier", stop_after_first = true },
				css = { "biome", "prettier", stop_after_first = true },
				html = { "biome", "prettier", stop_after_first = true },
				json = { "biome", "prettier", stop_after_first = true },
				jsonc = { "biome", "prettier", stop_after_first = true },
				-- yaml: no formatter; biome mangles Helm templates and reflows manifests.
				sh = { "shfmt" },
				zsh = { "shfmt" },
				markdown = { "prettier", "injected" },
				toml = { "tombi_trusted" },
				c = { "clang-format" },
				cpp = { "clang-format" },
				["_"] = { "trim_whitespace", "trim_newlines" },
			},
			format_on_save = {
				timeout_ms = 500,
				lsp_format = "fallback",
			},
		})
	end,
}
