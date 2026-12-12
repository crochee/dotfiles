-- codelldb 适配器（mason 安装）；供 nvim-dap 与 rustaceanvim 共用。
-- 直接拼 stdpath("data")，避免 mason.nvim 延迟加载前 $MASON 未设置。
local extension_path = vim.fs.joinpath(vim.fn.stdpath("data"), "mason", "packages", "codelldb", "extension")
local codelldb_path = vim.fs.joinpath(extension_path, "adapter", "codelldb")
local liblldb_path
if vim.fn.has("win32") == 1 then
	codelldb_path = codelldb_path .. ".exe"
	liblldb_path = vim.fs.joinpath(extension_path, "lldb", "bin", "liblldb.dll")
elseif vim.fn.has("mac") == 1 then
	liblldb_path = vim.fs.joinpath(extension_path, "lldb", "lib", "liblldb.dylib")
else
	liblldb_path = vim.fs.joinpath(extension_path, "lldb", "lib", "liblldb.so")
end

return {
	type = "server",
	port = "${port}",
	executable = {
		command = codelldb_path,
		args = { "--liblldb", liblldb_path, "--port", "${port}" },
		detached = vim.fn.has("win32") == 0,
	},
}
