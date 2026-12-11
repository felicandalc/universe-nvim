local phase = os.getenv("HEALTH_PHASE") or "report"
local out_dir = assert(os.getenv("OUT_DIR"), "OUT_DIR not set")
local samples_dir = assert(os.getenv("SAMPLES_DIR"), "SAMPLES_DIR not set")
local samples = { "sample.lua", "sample.ts", "sample.go", "sample.json", "sample.yaml" }

local POLL_MS = 10000
local STABLE_POLLS = 4
local INSTALL_TIMEOUT_MS = 25 * 60 * 1000
local HEALTH_TIMEOUT_MS = 5 * 60 * 1000

local function log(msg)
	io.stdout:write(("[health:%s] %s\n"):format(phase, msg))
	io.stdout:flush()
end

local function write(name, lines)
	vim.fn.writefile(type(lines) == "table" and lines or vim.split(lines, "\n"), vim.fs.joinpath(out_dir, name))
end

local function load_all_plugins()
	local plugins = vim.tbl_keys(require("lazy.core.config").plugins)
	require("lazy").load({ plugins = plugins })
end

local function mason_installing()
	local ok, registry = pcall(require, "mason-registry")
	if not ok then
		return {}
	end
	return vim.iter(registry.get_all_packages())
		:filter(function(pkg)
			return pkg:is_installing()
		end)
		:map(function(pkg)
			return pkg.name
		end)
		:totable()
end

local MASON_ATTEMPTS = 2
local MASON_REFRESH_TIMEOUT_MS = 2 * 60 * 1000

local function mason_wanted_names()
	local plugin = require("lazy.core.config").plugins["mason.nvim"]
	local opts = plugin and require("lazy.core.plugin").values(plugin, "opts", false) or {}
	return vim.fn.uniq(vim.fn.sort(vim.deepcopy(opts.ensure_installed or {})))
end

-- Packages that utils/mason.lua would install: known to the registry, buildable here, toolchain present.
local function mason_expected(registry)
	local missing_toolchain = require("universenvim.utils.mason").mason.missing_toolchain
	return vim.iter(mason_wanted_names())
		:filter(function(name)
			if not registry.has_package(name) then
				log(("mason: %s is not in the registry, skipped"):format(name))
				return false
			end
			local pkg = registry.get_package(name)
			return pkg:is_installable() and not missing_toolchain(pkg)
		end)
		:totable()
end

local function mason_tracker()
	local registry = require("mason-registry")
	local failed, attempts, relinked = {}, {}, {}
	registry:on("package:install:failed", function(pkg, err)
		failed[pkg.name] = tostring(err)
		log(("mason: install of %s failed: %s"):format(pkg.name, failed[pkg.name]))
	end)
	local refreshed = false
	registry.refresh(function()
		refreshed = true
	end)
	if not vim.wait(MASON_REFRESH_TIMEOUT_MS, function()
		return refreshed
	end, 200) then
		error("mason registry did not refresh within " .. MASON_REFRESH_TIMEOUT_MS / 1000 .. "s")
	end
	local expected = mason_expected(registry)
	log(("mason: waiting for %d ensure_installed tools: %s"):format(#expected, table.concat(expected, ",")))

	-- One sweep: queue what nothing queued, retry what failed. Returns tools still pending and tools given up on.
	local function sweep()
		local pending, gave_up = {}, {}
		for _, name in ipairs(expected) do
			local pkg = registry.get_package(name)
			if pkg:is_installed() then
				goto continue
			elseif pkg:is_installing() then
				pending[#pending + 1] = name
			elseif (attempts[name] or 0) >= MASON_ATTEMPTS then
				gave_up[#gave_up + 1] = ("%s: %s"):format(name, failed[name] or "never installed")
			else
				if (failed[name] or ""):find("already linked", 1, true) and not relinked[name] then
					relinked[name] = true
					attempts[name] = math.max((attempts[name] or 1) - 1, 0)
					log(("mason: %s hit a stale bin link (installed=%s); uninstalling it before one more attempt"):format(
						name,
						tostring(pkg:is_installed())
					))
					pcall(pkg.uninstall, pkg, { bypass_prompts = true })
					vim.wait(2000)
				end
				attempts[name] = (attempts[name] or 0) + 1
				failed[name] = nil
				log(("mason: queueing %s (attempt %d)"):format(name, attempts[name]))
				pkg:install()
				pending[#pending + 1] = name
			end
			::continue::
		end
		return pending, gave_up
	end
	return sweep
end

local function parser_count()
	local ok, ts = pcall(require, "nvim-treesitter")
	return ok and #ts.get_installed() or 0
end

local function open_samples()
	vim.cmd.cd(samples_dir)
	for _, file in ipairs(samples) do
		vim.cmd.edit(vim.fs.joinpath(samples_dir, file))
		vim.wait(3000)
	end
end

local function wait_idle(timeout_ms)
	local deadline = vim.uv.now() + timeout_ms
	local stable, last = 0, -1
	while vim.uv.now() < deadline do
		vim.wait(POLL_MS)
		local busy = mason_installing()
		local parsers = parser_count()
		log(("mason installing=%d [%s] parsers=%d"):format(#busy, table.concat(busy, ","), parsers))
		stable = (#busy == 0 and parsers == last) and stable + 1 or 0
		last = parsers
		if stable >= STABLE_POLLS then
			return true
		end
	end
	return false
end

local function wait_mason_tools(sweep, timeout_ms)
	local deadline = vim.uv.now() + timeout_ms
	while vim.uv.now() < deadline do
		local pending, gave_up = sweep()
		log(("mason tools pending=%d [%s] gave up=%d"):format(#pending, table.concat(pending, ","), #gave_up))
		if #pending == 0 then
			return gave_up
		end
		vim.wait(POLL_MS)
	end
	error("mason tools still installing after " .. timeout_ms / 1000 .. "s: " .. table.concat(sweep(), ","))
end

local function install_phase()
	load_all_plugins()
	local sweep = mason_tracker()
	open_samples()
	local gave_up = wait_mason_tools(sweep, INSTALL_TIMEOUT_MS)
	log("idle=" .. tostring(wait_idle(INSTALL_TIMEOUT_MS)))
	open_samples()
	log("idle(second pass)=" .. tostring(wait_idle(INSTALL_TIMEOUT_MS)))
	gave_up = wait_mason_tools(sweep, INSTALL_TIMEOUT_MS)
	if #gave_up > 0 then
		write("mason-failures.txt", gave_up)
		error("mason tools failed to install: " .. table.concat(gave_up, "; "))
	end

	local installed = require("mason-registry").get_installed_package_names()
	table.sort(installed)
	write("mason-installed.txt", installed)
	local parsers = require("nvim-treesitter").get_installed()
	table.sort(parsers)
	write("parsers-installed.txt", parsers)
end

local function lsp_report()
	local lines = {}
	for _, file in ipairs(samples) do
		vim.cmd.edit(vim.fs.joinpath(samples_dir, file))
		local buf = vim.api.nvim_get_current_buf()
		vim.wait(60000, function()
			return #vim.lsp.get_clients({ bufnr = buf }) > 0
		end, 500)
		vim.wait(5000)
		local names = vim.tbl_map(function(c)
			return c.name
		end, vim.lsp.get_clients({ bufnr = buf }))
		table.sort(names)
		local highlight = vim.treesitter.highlighter.active[buf] and "ts=on" or "ts=off"
		lines[#lines + 1] = ("%s ft=%s %s clients=[%s]"):format(file, vim.bo[buf].filetype, highlight, table.concat(names, ","))
	end
	write("lsp-clients.txt", lines)
	vim.iter(lines):each(log)
end

local function health_report()
	vim.cmd("checkhealth")
	local buf = vim.fn.bufnr("health://")
	local done = vim.wait(HEALTH_TIMEOUT_MS, function()
		return buf ~= -1 and vim.api.nvim_buf_is_valid(buf) and not vim.bo[buf].modifiable
	end, 500)
	if not done then
		error("checkhealth did not finish within " .. HEALTH_TIMEOUT_MS / 1000 .. "s")
	end
	write("checkhealth.txt", vim.api.nvim_buf_get_lines(buf, 0, -1, false))
	write("messages.txt", vim.api.nvim_exec2("messages", { output = true }).output)
end

local function report_phase()
	load_all_plugins()
	vim.cmd.cd(samples_dir)
	lsp_report()
	health_report()
end

local ok, err = xpcall(phase == "install" and install_phase or report_phase, debug.traceback)
if not ok then
	log("FAILED: " .. tostring(err))
	write("error-" .. phase .. ".txt", tostring(err))
	vim.cmd("cquit 1")
end
for _, client in ipairs(vim.lsp.get_clients()) do
	client:stop(true)
end
for _, chan in ipairs(vim.api.nvim_list_chans()) do
	if chan.stream == "job" then
		pcall(vim.fn.jobstop, chan.id)
	end
end
vim.cmd("qa!")
