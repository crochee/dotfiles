-- On WSL2, bash-language-server's executables.fromPath() scans every PATH entry.
-- Filtering out slow /mnt/* Windows 9p mounts cuts startup from ~8s to ~200ms.
local cmd_env
if vim.fn.has("wsl") == 1 and vim.env.PATH then
	local dirs = vim.tbl_filter(function(dir)
		return not vim.startswith(dir, "/mnt/")
	end, vim.split(vim.env.PATH, ":", { plain = true, trimempty = true }))
	cmd_env = { PATH = table.concat(dirs, ":") }
end

return {
	cmd_env = cmd_env,
	filetypes = { "bash", "sh", "zsh" },
}
