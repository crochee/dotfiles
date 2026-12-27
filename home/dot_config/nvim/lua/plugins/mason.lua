return {
	{
		"mason-org/mason.nvim",
		cmd = "Mason",
		opts = {
			ui = {
				icons = {
					package_installed = "✓",
					package_pending = "➜",
					package_uninstalled = "✗",
				},
			},
			pip = { use_uv = true },
		},
	},
	{
		"WhoIsSethDaniel/mason-tool-installer.nvim",
		dependencies = { "mason-org/mason.nvim" },
		event = "VeryLazy",
		opts = {
			-- Mason package names (LSP servers + formatters/linters + DAP).
			ensure_installed = {
				-- LSP (lspconfig name → mason name)
				"gopls", -- gopls
				"lua-language-server", -- lua_ls
				"bash-language-server", -- bashls
				"json-lsp", -- jsonls
				"pyright", -- pyright
				"vim-language-server", -- vimls
				"css-lsp", -- cssls
				"html-lsp", -- html
				"eslint-lsp", -- eslint
				"typescript-language-server", -- ts_ls
				"tombi", -- tombi (replaces deprecated taplo)
				"yaml-language-server", -- yamlls
				-- formatters / linters (对应 conform.nvim + nvim-lint 引用)
				"stylua",
				"shfmt",
				"gofumpt",
				"goimports-reviser",
				"sqlfmt",
				"ruff", -- python: ruff_format + ruff_organize_imports
				"clang-format", -- c/cpp
				"prettier", -- markdown
				"biome", -- js/ts/json/yaml/css/html
				"shellcheck",
				"codespell",
				"yamllint",
				"stylelint",
				"sqlfluff",
				-- DAP
				"delve",
				"codelldb",
				"debugpy",
				"js-debug-adapter",
			},
		},
		config = function(_, opts)
			require("mason-tool-installer").setup(opts)
			-- Must run explicitly: VeryLazy lands after VimEnter, when mti's own hook has already passed.
			require("mason-tool-installer").run_on_start()
		end,
	},
}
