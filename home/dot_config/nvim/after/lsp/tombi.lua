-- SchemaStore is rejected by tombi's network policy here; trust only its exact hosts.
return {
	cmd_env = { TOMBI_SCHEMA_TRUSTED_HOSTS = "www.schemastore.org,schemastore.org" },
	-- Tombi 1.12.6 advertises pull diagnostics but rejects Neovim's requests; use its push mode.
	capabilities = { textDocument = { diagnostic = { dynamicRegistration = false } } },
	-- Keep document diagnostics; avoid scanning the whole workspace on every project open.
	settings = { tombi = { lsp = { ["workspace-diagnostic"] = { enabled = false } } } },
	root_markers = { "tombi.toml", "pyproject.toml", "Cargo.toml", ".git" },
}
