local M = {}

---@class ESP32Opts
local defaults = {
  build_dir = "build.clang",
  baudrate = 115200,
  clangd_args = {},
  idf_cmd = nil,
}

local targets

M.options = vim.deepcopy(defaults)
M.state = {
  last_port = nil,
}

--- Load snacks and register the shared window style of esp32.nvim terminals
---
--- Size, border and position live in the style rather than at the call sites
--- so users can adjust them through snacks: `opts.styles.esp32_terminal`.
--- Snacks merges user values over these defaults regardless of whether
--- registration runs before or after the user's snacks setup.
local terminal_style_registered = false
local function get_snacks()
  local Snacks = require("snacks")

  if not terminal_style_registered then
    terminal_style_registered = true

    -- Snacks' own terminal style carries no geometry or border, so any such
    -- keys in it are terminal-wide user preferences. Our style outranks it,
    -- so inherit them as defaults instead of shadowing them.
    local terminal_style = (Snacks.config.styles or {}).terminal or {}
    local border = terminal_style.border
    if border == nil then
      -- Only a bordered window can render its title; `true` follows
      -- vim.o.winborder and falls back to rounded.
      border = true
    end

    Snacks.config.style("esp32_terminal", {
      position = terminal_style.position or "float",
      width = terminal_style.width or 0.6,
      height = terminal_style.height or 0.7,
      border = border,
      -- Only a bordered float can render a title: snacks drops it when the
      -- user opts out of borders, and splits cannot have one at all. Show
      -- it in the winbar instead of losing it. Lives in the style rather
      -- than at the call sites so users can replace it.
      on_win = function(self)
        if self.opts.title and (not self:is_floating() or not self:has_border()) then
          vim.wo[self.win].winbar = "%=" .. self.opts.title .. "%="
        end
      end,
    })
  end

  return Snacks
end

local function make_clangd_capabilities()
  local capabilities = vim.lsp.protocol.make_client_capabilities()

  -- clangd moved from the custom offsetEncoding extension to the standard
  -- positionEncodings capability in LSP 3.17.
  if capabilities.general then
    capabilities.general.positionEncodings = { "utf-16" }
  else
    capabilities.offsetEncoding = { "utf-16" }
  end

  return capabilities
end

local function is_windows()
  return vim.fn.has("win32") == 1
end

local function get_home()
  return vim.env.HOME or vim.fn.expand("~")
end

local function join_path(...)
  return table.concat({ ... }, "/")
end

local function shellescape(value)
  return vim.fn.shellescape(tostring(value))
end

local function executable_path(path)
  return path and vim.fn.executable(path) == 1
end

--- Candidate ESP-IDF tools directories, most specific first
local function idf_tools_dirs()
  local dirs = {}
  local seen = {}

  local function add(dir)
    if dir and dir ~= "" and not seen[dir] then
      seen[dir] = true
      table.insert(dirs, dir)
    end
  end

  if vim.env.IDF_TOOLS_PATH and vim.env.IDF_TOOLS_PATH ~= "" then
    -- EIM points IDF_TOOLS_PATH at the tools dir itself, classic
    -- idf_tools.py points it at the .espressif root with tools/ inside.
    add(vim.env.IDF_TOOLS_PATH)
    add(join_path(vim.env.IDF_TOOLS_PATH, "tools"))
  end

  add(join_path(get_home(), ".espressif", "tools"))

  if is_windows() then
    -- EIM's default install location on Windows
    add("C:/Espressif/tools")
  end

  return dirs
end

--- Find the Python interpreter of an ESP-IDF virtualenv
local function find_venv_python(env_path)
  local candidates
  if is_windows() then
    candidates = {
      join_path(env_path, "Scripts", "python.exe"),
      join_path(env_path, "python.exe"),
    }
  else
    candidates = { join_path(env_path, "bin", "python") }
  end

  for _, python in ipairs(candidates) do
    if executable_path(python) then
      return python
    end
  end
end

function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", M.options or {}, opts or {})
end

--- List available serial ports
---
--- Items carry `text` as well as `port`, because the picker's matcher filters
--- on `text`.
function M.list_ports()
  local scandir = vim.uv.fs_scandir("/dev")
  local ports = {}
  local patterns = {
    "^cu%.",
    "^ttyUSB%d+$",
    "^ttyACM%d+$",
    "^tty%.usb",
    "^tty%.wchusbserial",
  }

  if scandir then
    while true do
      local name = vim.uv.fs_scandir_next(scandir)
      if not name then
        break
      end

      for _, pattern in ipairs(patterns) do
        if name:match(pattern) then
          local port = "/dev/" .. name
          table.insert(ports, { text = port, port = port })
          break
        end
      end
    end
  end

  table.sort(ports, function(a, b)
    return a.port < b.port
  end)

  return ports
end

--- Whether tool version directory a sorts after b
---
--- Compares digit runs as numbers, so esp-19.1.10_… sorts after esp-19.1.2_….
function M.version_newer(a, b)
  local function parts(name)
    local list = {}
    for digits, text in name:gmatch("(%d*)(%D*)") do
      if digits ~= "" then
        table.insert(list, tonumber(digits))
      end
      if text ~= "" then
        table.insert(list, text)
      end
    end
    return list
  end

  local pa, pb = parts(a), parts(b)
  for i = 1, math.max(#pa, #pb) do
    local x, y = pa[i], pb[i]
    if x == nil or y == nil then
      return y == nil
    end
    if x ~= y then
      if type(x) == type(y) then
        return x > y
      end
      -- A number sorts after text, so "1.2" > "1.rc".
      return type(x) == "number"
    end
  end

  return false
end

--- Find the ESP-IDF specific clangd
function M.find_esp_clangd()
  -- if clangd is on the path, check if it is from espressif using.
  -- if so, we are done
  if vim.fn.executable("clangd") == 1 then
    -- use `clangd --version` to check if it is from espressif
    local clangd_version = vim.fn.system("clangd --version")
    if clangd_version:match("espressif") then
      -- return the absolute path to clangd
      return vim.fn.exepath("clangd")
    end
  end

  -- ESP-IDF v6.1 ships clangd as its own esp-clangd tool; older releases
  -- bundle it with esp-clang. Prefer esp-clangd so a leftover esp-clang
  -- from an earlier release does not shadow the newer clangd.
  local tools = { "esp-clangd", "esp-clang" }

  for _, tools_dir in ipairs(idf_tools_dirs()) do
    for _, tool in ipairs(tools) do
      local base = join_path(tools_dir, tool)
      local scandir = vim.uv.fs_scandir(base)
      if scandir then
        local latest
        local latest_key
        while true do
          local name = vim.uv.fs_scandir_next(scandir)
          if not name then
            break
          end
          if name:match("^esp%-.+") then
            local candidate = join_path(base, name, tool, "bin", "clangd")
            if vim.fn.executable(candidate) == 1 and (not latest_key or M.version_newer(name, latest_key)) then
              latest = candidate
              latest_key = name
            end
          end
        end
        if latest then
          return latest
        end
      end
    end
  end

  return nil
end

--- Resolve argv that can run idf.py without involving a shell
function M.resolve_idf_argv()
  if type(M.options.idf_cmd) == "table" and #M.options.idf_cmd > 0 then
    return vim.deepcopy(M.options.idf_cmd)
  end

  if type(M.options.idf_cmd) == "string" and M.options.idf_cmd ~= "" then
    return { M.options.idf_cmd }
  end

  if executable_path("idf.py") then
    return { "idf.py" }
  end

  if vim.env.IDF_PATH then
    local idf_py = join_path(vim.env.IDF_PATH, "tools", "idf.py")
    if vim.fn.filereadable(idf_py) == 1 then
      if vim.env.IDF_PYTHON_ENV_PATH then
        local venv_python = find_venv_python(vim.env.IDF_PYTHON_ENV_PATH)
        if venv_python then
          return { venv_python, idf_py }
        end
      end
    end
  end

  return { "idf.py" }
end

--- Whether the resolved idf.py command can be started
---
--- Commands spawned without a shell fail with a raw error when the executable
--- is missing, so check before spawning.
function M.idf_available()
  return executable_path(M.resolve_idf_argv()[1])
end

local function notify_idf_missing()
  vim.notify(
    "[ESP32] idf.py not found. Activate ESP-IDF before starting Neovim or set idf_cmd."
      .. "\nRun :ESPInfo for details.",
    vim.log.levels.ERROR
  )
end

--- Escape argv as a command line for terminal-backed commands
function M.resolve_idf_cmd()
  local argv = M.resolve_idf_argv()
  local escaped = {}

  for _, arg in ipairs(argv) do
    -- Keep ordinary command names and paths readable. Anything containing
    -- whitespace or shell syntax must stay one argument in the terminal.
    local unsafe = tostring(arg):gsub("[%w%._/%-]", ""):gsub(":", ""):gsub("\\", "")
    table.insert(escaped, #argv == 1 and unsafe == "" and tostring(arg) or shellescape(arg))
  end

  return table.concat(escaped, " ")
end

--- Root markers of an ESP-IDF project, most specific first
local root_markers = { "sdkconfig", "CMakeLists.txt" }

--- Whether a directory's CMakeLists.txt is an ESP-IDF project file
---
--- Every component has a CMakeLists.txt too, so the file alone does not mark a
--- project. Project files include ESP-IDF's tools/cmake scripts; component
--- files register through idf_component_register. Plain project() does not
--- tell them apart, because third-party components such as LVGL call it for
--- their non-ESP-IDF builds.
local function is_idf_project_cmakelists(dir)
  local file = io.open(join_path(dir, "CMakeLists.txt"), "r")
  if not file then
    return false
  end

  local content = file:read("*a") or ""
  file:close()

  content = content:gsub("#[^\n]*", "")
  return content:find("tools/cmake[%w_]*/") ~= nil
end

--- Search upwards for the ESP-IDF project a path belongs to
local function find_project_root(source)
  -- sdkconfig only exists at a project root, so it wins wherever it is.
  local root = vim.fs.root(source, "sdkconfig")
  if root then
    return root
  end

  -- A fresh clone has no sdkconfig yet (it is usually gitignored): take the
  -- nearest CMakeLists.txt that is a project file rather than a component's.
  local start = vim.fn.isdirectory(source) == 1 and source or vim.fs.dirname(source)
  if start and start ~= "" then
    start = vim.fs.normalize(start)
    if is_idf_project_cmakelists(start) then
      return start
    end
    for dir in vim.fs.parents(start) do
      if is_idf_project_cmakelists(dir) then
        return dir
      end
    end
  end

  -- Unusual layouts keep the previous behaviour: the nearest marker.
  return vim.fs.root(source, root_markers)
end

--- Whether a directory is the root of an ESP-IDF project
function M.is_project_root(dir)
  return vim.uv.fs_stat(join_path(dir, "sdkconfig")) ~= nil or is_idf_project_cmakelists(dir)
end

--- Whether a buffer belongs to the framework components of the active ESP-IDF
---
--- Files there are part of the current application's compilation database, but
--- each component has its own CMakeLists.txt. Treating that file as a project
--- marker would start a second clangd with a nonexistent component-local build
--- directory.
local function is_idf_component_buffer(bufnr)
  if not vim.env.IDF_PATH or vim.env.IDF_PATH == "" then
    return false
  end

  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return false
  end

  local components = vim.fs.normalize(join_path(vim.env.IDF_PATH, "components"))
  name = vim.fs.normalize(name)

  if is_windows() then
    components = components:lower()
    name = name:lower()
  end

  return name:sub(1, #components + 1) == components .. "/"
end

--- Resolve the project client which led into an ESP-IDF component buffer
local function previous_clangd_root()
  local previous = vim.fn.bufnr("#")
  if previous < 1 then
    return nil
  end

  local clients = vim.lsp.get_clients({ name = "clangd", bufnr = previous })
  if #clients == 1 then
    return clients[1].root_dir
  end
end

--- Resolve the project of a buffer from its path alone
---
--- ESP-IDF framework components belong to the application which opened them,
--- so they resolve to that application's clangd root (or nil without one)
--- instead of to their own CMakeLists.txt.
local function buffer_project_root(bufnr)
  if is_idf_component_buffer(bufnr) then
    return previous_clangd_root()
  end

  local name = vim.api.nvim_buf_get_name(bufnr)
  return find_project_root(name ~= "" and name or vim.fn.getcwd())
end

--- Resolve the ESP-IDF project a buffer belongs to
---
--- Prefers the root an attached clangd resolved, so commands act on the same
--- project the LSP does, and falls back to searching upwards for a marker.
--- Returns nil when nothing looks like a project, leaving callers on Neovim's
--- working directory.
function M.project_root(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()

  for _, client in ipairs(vim.lsp.get_clients({ name = "clangd", bufnr = bufnr })) do
    if client.root_dir then
      return client.root_dir
    end
  end

  return buffer_project_root(bufnr)
end

--- Resolve build_dir against a project root
---
--- build_dir is relative by default, and Neovim's working directory is not
--- necessarily the project, so anything that has a root should pass it.
local function build_dir_for(root)
  local dir = M.options.build_dir
  local is_absolute = dir:match("^[/\\]") or dir:match("^%a:[/\\]")

  if root and not is_absolute then
    dir = join_path(root, dir)
  end

  return dir
end

--- Locate the compile database of a project
local function compile_commands_path(root)
  return join_path(build_dir_for(root), "compile_commands.json")
end

--- Create an idf.py command line
---
--- The terminal inherits Neovim's working directory, which is not necessarily
--- the project, so point idf.py at the resolved root with -C when there is one.
function M.make_idf_command(cmd, port, opts)
  local root = M.project_root()
  local full_cmd = M.resolve_idf_cmd()

  if root then
    full_cmd = full_cmd .. " -C " .. shellescape(root)
  end

  full_cmd = full_cmd .. " -B " .. shellescape(build_dir_for(root))

  local selected_port = not (opts and opts.include_port == false) and (port or M.state.last_port)
  if selected_port then
    full_cmd = full_cmd .. " -p " .. shellescape(selected_port)
  end

  return full_cmd .. " " .. cmd
end

--- Create idf.py argv for shell-independent process execution
function M.make_idf_argv(args, port, opts)
  local root = M.project_root()
  local argv = M.resolve_idf_argv()

  if root then
    vim.list_extend(argv, { "-C", root })
  end

  vim.list_extend(argv, { "-B", build_dir_for(root) })

  local selected_port = not (opts and opts.include_port == false) and (port or M.state.last_port)
  if selected_port then
    vim.list_extend(argv, { "-p", selected_port })
  end

  vim.list_extend(argv, args or {})
  return argv
end

--- Build systems prefix the real compiler with these, so skip past them
local compiler_launchers = {
  ccache = true,
  sccache = true,
  distcc = true,
  icecc = true,
  buildcache = true,
}

--- Split a command line into arguments, honouring quoted paths
---
--- Windows toolchain paths contain spaces often enough that splitting on
--- whitespace alone misreads the compiler.
local function split_command(command)
  local args = {}
  local index = 1

  while index <= #command do
    local char = command:sub(index, index)

    if char == " " or char == "\t" then
      index = index + 1
    elseif char == '"' then
      local closing = command:find('"', index + 1, true)
      if not closing then
        break
      end
      table.insert(args, command:sub(index + 1, closing - 1))
      index = closing + 1
    else
      local stop = command:find("[ \t]", index) or (#command + 1)
      table.insert(args, command:sub(index, stop - 1))
      index = stop
    end
  end

  return args
end

--- Reduce a compiler path to a comparable basename
local function compiler_name(path)
  local name = (path:match("([^/\\]+)$") or path):lower()
  -- Drop .exe and version suffixes such as gcc-14.2.0 or clang-19.
  return (name:gsub("%.exe$", ""):gsub("%-[%d%.]+$", ""))
end

--- Classify the compiler of a compile database entry
---
--- Accepts either the "command" string or the "arguments" list of an entry.
--- Returns "clang", "gcc", or nil when the name is not recognised.
function M.classify_compiler(command)
  local args
  if type(command) == "table" then
    args = command
  elseif type(command) == "string" and command ~= "" then
    args = split_command(command)
  else
    return nil
  end

  local index = 1

  -- ESP-IDF enables ccache when it is available, which puts the launcher
  -- rather than the compiler in the first position.
  while args[index] and compiler_launchers[compiler_name(args[index])] do
    index = index + 1
  end

  local name = args[index] and compiler_name(args[index])
  if not name then
    return nil
  end

  if name:match("clang%+?%+?$") then
    return "clang"
  end

  -- Covers xtensa-esp32-elf-gcc, riscv32-esp-elf-g++, plain gcc/g++ and the
  -- cc/c++ aliases.
  if name:match("g?cc$") or name:match("g?%+%+$") then
    return "gcc"
  end

  return nil
end

--- Identify the compiler a compile database was generated for
---
--- Returns "clang", "gcc", or nil when the database is missing or the compiler
--- cannot be recognised. A database written for the GCC toolchain drives clangd
--- into reporting unknown arguments and missing headers, because the ESP-IDF
--- GCC flags and newlib headers have no clang equivalent.
function M.compile_commands_toolchain(root)
  local path = compile_commands_path(root)
  if vim.fn.filereadable(path) == 0 then
    return nil
  end

  -- The database grows with the project, so read only far enough to reach the
  -- first entry rather than loading the whole file, then let the JSON decoder
  -- deal with escaping instead of matching quotes by hand.
  local head = table.concat(vim.fn.readfile(path, "", 200), "\n")
  local entry = head:match("%b{}")
  if not entry then
    return nil
  end

  local ok, decoded = pcall(vim.json.decode, entry)
  if not ok or type(decoded) ~= "table" then
    return nil
  end

  return M.classify_compiler(decoded.arguments or decoded.command)
end

--- Ensure compile_commands.json exists and was generated for clang
function M.ensure_compile_commands(root)
  local path = compile_commands_path(root)
  if vim.fn.filereadable(path) == 0 then
    -- clangd drops --compile-commands-dir at startup when the directory is
    -- absent ("The argument will be ignored"), so creating it later is not
    -- enough on its own: the server has to be started again.
    vim.notify(
      "[ESP32] ⚠️ Missing compile_commands.json in " .. path
        .. "\nclangd has already discarded the build directory for this session."
        .. "\nRun :ESPReconfigure, which regenerates it and restarts clangd.",
      vim.log.levels.WARN
    )
    return
  end

  if M.compile_commands_toolchain(root) == "gcc" then
    vim.notify(
      "[ESP32] ⚠️ " .. path .. " was generated for the GCC toolchain."
        .. "\nclangd will report unknown arguments and missing headers."
        .. "\nRun :ESPReconfigure to regenerate it with IDF_TOOLCHAIN=clang.",
      vim.log.levels.WARN
    )
  end
end

--- Restart the clangd clients of a project
---
--- Used after the build directory changes, because clangd only reads
--- --compile-commands-dir at startup.
function M.restart_clangd(root)
  local restarted = false

  for _, client in ipairs(vim.lsp.get_clients({ name = "clangd" })) do
    if not root or client.root_dir == root then
      local buffers = vim.tbl_keys(client.attached_buffers or {})
      table.sort(buffers)

      if client.config and #buffers > 0 then
        local config = client.config
        local stopped_id = client.id
        client:stop()
        restarted = true

        -- The first valid buffer creates the replacement; subsequent buffers
        -- reuse that client without replaying unrelated FileType autocmds or
        -- relying on an arbitrary delay. reuse_client excludes the old client,
        -- which some Neovim versions still list until it exits.
        vim.schedule(function()
          for _, bufnr in ipairs(buffers) do
            if vim.api.nvim_buf_is_valid(bufnr) then
              local client_id = vim.lsp.start(config, {
                bufnr = bufnr,
                reuse_client = function(candidate, candidate_config)
                  return candidate.id ~= stopped_id
                    and candidate.name == candidate_config.name
                    and candidate.root_dir == candidate_config.root_dir
                end,
              })
              if not client_id then
                vim.notify("[ESP32] Failed to restart clangd.", vim.log.levels.ERROR)
                return
              end
            end
          end
        end)
      end
    end
  end

  return restarted
end

--- Projects already reported on, so one bad build dir warns once per session
local checked_roots = {}

--- Check the compile database of a project clangd just attached to
---
--- Hooked to LspAttach rather than to opening a buffer because that is where
--- the resolved project root is available, and because the warnings only
--- describe how clangd behaves.
function M.check_attached_client(client_id)
  local client = vim.lsp.get_client_by_id(client_id)
  if not client or client.name ~= "clangd" then
    return
  end

  local root = client.root_dir
  if not root or checked_roots[root] then
    return
  end

  checked_roots[root] = true

  -- Users may switch clangd configs per project; build.clang only matters
  -- in ESP-IDF projects.
  if not M.is_project_root(root) then
    return
  end

  M.ensure_compile_commands(root)
end

vim.api.nvim_create_autocmd("LspAttach", {
  group = vim.api.nvim_create_augroup("Esp32CheckCompileCommands", { clear = true }),
  callback = function(args)
    M.check_attached_client(args.data and args.data.client_id)
  end,
})

--- Whether the job of a terminal buffer is still running
local function terminal_job_running(bufnr)
  local job = vim.b[bufnr].terminal_job_id
  if not job then
    return false
  end
  return vim.fn.jobwait({ job }, 0)[1] == -1
end

--- Open a Snacks terminal for idf.py command
---
--- cmd holds the idf.py arguments, e.g. "flash" or "erase-flash monitor". The
--- command runs as argv, so no shell parses the paths, whatever 'shell' is.
function M.command(cmd, port)
  local Snacks = get_snacks()
  local argv = M.make_idf_argv(vim.split(cmd, "%s+", { trimempty = true }), port)
  local is_monitor = cmd == "monitor"

  local terminal_opts = {
    win = {
      style = "esp32_terminal",
      -- Ctrl+] is idf.py monitor's exit key; other commands stop with Ctrl+C.
      title = is_monitor and "ESP-IDF monitor · Ctrl + ] to exit" or ("ESP-IDF " .. cmd),
    },
  }

  if is_monitor then
    -- Snacks keeps the buffer of a failed monitor (board unplugged, port
    -- busy), and toggling would only show that dead terminal again.
    local existing = Snacks.terminal.get(argv, vim.tbl_extend("force", terminal_opts, { create = false }))
    if existing and existing.buf and vim.api.nvim_buf_is_valid(existing.buf)
      and not terminal_job_running(existing.buf) then
      vim.api.nvim_buf_delete(existing.buf, { force = true })
    end
    Snacks.terminal.toggle(argv, terminal_opts)
  else
    Snacks.terminal.open(argv, terminal_opts)
  end
end

--- Run idf.py build
function M.build()
  M.command("build")
end

-- Setup build command for Neovim
vim.api.nvim_create_user_command("ESPBuild", function()
  M.build()
end, {})

--- Extract target names from `idf.py --list-targets` output
function M.parse_targets(output)
  local items = {}

  -- Only keep bare target names from the external command. Anything else would
  -- become a picker entry and, via confirm(), reach a terminal shell.
  for line in (output or ""):gmatch("[^\r\n]+") do
    local target = line:match("^%s*(esp%w+)%s*$")
    if target then
      table.insert(items, { text = target })
    end
  end

  if #items == 0 then
    return nil
  end

  return items
end

--- List the targets supported by the installed ESP-IDF
---
--- idf.py checks its environment on every run, which takes long enough to be
--- noticeable, so this runs in the background and hands the parsed targets (or
--- nil) to on_targets on the main loop.
function M.get_targets(on_targets)
  local cmd = M.resolve_idf_argv()
  table.insert(cmd, "--list-targets")

  local ok = pcall(vim.system, cmd, { text = true }, function(result)
    -- idf.py reports environment problems on stderr; only stdout can hold
    -- targets.
    local parsed = M.parse_targets(result.stdout)
    vim.schedule(function()
      on_targets(parsed)
    end)
  end)

  -- vim.system raises when the executable cannot be spawned.
  if not ok then
    vim.schedule(function()
      on_targets(nil)
    end)
  end
end

local function open_target_picker()
  local Snacks = get_snacks()
  Snacks.picker.pick({
    ui_select = true,
    items = targets,
    layout = {
      layout = {
        box = "horizontal",
        width = 0.2,
        height = 0.3,
        {
          box = "vertical",
          border = "single",
          title = "Select ESP32 target",
          { win = "input", height = 1,     border = "bottom" },
          { win = "list",  border = "none" },
        },
      },
    },
    format = function(item)
      return { { item.text } }
    end,
    confirm = function(picker, item)
      picker:close()
      if not item then
        return
      end
      M.change_target(item.text)
    end,
  })
end

--- Pick a target and run idf.py set-target
function M.set_target()
  -- Cached for the session: the target list only changes with the ESP-IDF
  -- install, and querying it starts a full idf.py.
  if targets then
    open_target_picker()
    return
  end

  if not M.idf_available() then
    notify_idf_missing()
    return
  end

  M.get_targets(function(found)
    if not found then
      vim.notify("[ESP32] No targets found.", vim.log.levels.WARN)
      return
    end

    targets = found
    open_target_picker()
  end)
end

--- Create Snacks picker for port and run idf.py command
function M.pick(cmd)
  local Snacks = get_snacks()
  Snacks.picker.pick({
    prompt = "Select ESP32 port",
    ui_select = true,
    focus = "list",
    finder = M.list_ports,
    layout = {
      layout = {
        box = "horizontal",
        width = 0.2,
        height = 0.2,
        {
          box = "vertical",
          border = "single",
          title = "USB Serial Ports",
          { win = "input", height = 1,     border = "bottom" },
          { win = "list",  border = "none" },
        },
      },
    },
    format = function(item)
      local a = Snacks.picker.util.align
      return { { a(item.port, 20, { align = "left" }) } }
    end,
    confirm = function(picker, item)
      picker:close()
      if not item then
        return
      end
      M.state.last_port = item.port
      M.command(cmd, item.port)
    end,
  })
end

--- Finish an idf.py operation that replaces the clang compile database
local function complete_project_change(root, status, terminal, failure_label, success_message)
  if status ~= 0 then
    vim.notify(
      "[ESP32] " .. failure_label .. " failed with exit code " .. tostring(status) .. ".\nCheck the terminal output.",
      vim.log.levels.ERROR
    )
    return false
  end

  if terminal and type(terminal.close) == "function" then
    terminal:close()
  end
  vim.cmd.checktime()

  -- Without a resolved root idf.py ran in the working directory; restart
  -- only that project's clients rather than every clangd.
  if M.restart_clangd(root or vim.fs.normalize(vim.fn.getcwd())) then
    vim.notify("[ESP32] " .. success_message .. ", restarting clangd.", vim.log.levels.INFO)
  end

  return true
end

--- Finish an idf.py reconfigure after its terminal exits
---
--- clangd only reads --compile-commands-dir at startup, so a regenerated build
--- directory does not reach a running server. Restart it once idf.py succeeds.
function M.complete_reconfigure(root, status, terminal)
  return complete_project_change(root, status, terminal, "Reconfigure", "Reconfigured")
end

--- Finish an idf.py set-target after its terminal exits
function M.complete_target_change(root, status, terminal)
  return complete_project_change(root, status, terminal, "Set target", "Target changed")
end

--- Change the project target while keeping a clang compile database
function M.change_target(target)
  if type(target) ~= "string" or not target:match("^esp%w+$") then
    vim.notify("[ESP32] Invalid target.", vim.log.levels.ERROR)
    return false
  end

  if not M.idf_available() then
    notify_idf_missing()
    return false
  end

  local Snacks = get_snacks()
  local root = M.project_root()

  -- set-target clears and regenerates the build directory, so let the new
  -- clangd client check it again.
  checked_roots = {}

  local terminal = Snacks.terminal.open(
    M.make_idf_argv({ "-D", "IDF_TOOLCHAIN=clang", "set-target", target }, nil, { include_port = false }),
    {
      auto_close = false,
      win = { style = "esp32_terminal", title = "ESP-IDF Set Target" },
    }
  )

  local bufnr = type(terminal) == "table" and terminal.buf
  if not bufnr then
    return false
  end

  vim.api.nvim_create_autocmd("TermClose", {
    buffer = bufnr,
    once = true,
    callback = function()
      M.complete_target_change(root, vim.v.event.status, terminal)
    end,
  })

  return true
end

--- Run idf.py reconfigure for build.clang
---
--- Keep the terminal alive until our TermClose handler sees the exit status.
--- Snacks otherwise removes a successful terminal before later handlers run.
function M.reconfigure()
  local Snacks = get_snacks()
  local root = M.project_root()

  -- The build dir is about to change, so let it be reported on again.
  checked_roots = {}

  local terminal = Snacks.terminal.open(M.make_idf_argv({ "-D", "IDF_TOOLCHAIN=clang", "reconfigure" }), {
    auto_close = false,
    win = { style = "esp32_terminal", title = "ESP-IDF Reconfigure" },
  })

  local bufnr = type(terminal) == "table" and terminal.buf
  if not bufnr then
    return
  end

  vim.api.nvim_create_autocmd("TermClose", {
    buffer = bufnr,
    once = true,
    callback = function()
      M.complete_reconfigure(root, vim.v.event.status, terminal)
    end,
  })
end

--- Build the clangd command for a project root
---
--- Public so the resolved command stays inspectable: lsp_config() passes cmd as
--- a function, which :checkhealth reports only as <function>.
function M.clangd_cmd(root, opts)
  local clangd = M.find_esp_clangd()
  if not clangd then
    -- Reporting belongs to starting a server, not to inspecting the command.
    if not (opts and opts.silent) then
      vim.notify("[ESP32] No esp-clangd found. Falling back to system clangd.", vim.log.levels.WARN)
    end
    clangd = "clangd"
  end

  local cmd = {
    clangd,
    -- Absolute where a root is known: clangd resolves this against its own
    -- working directory, which Neovim documents as unrelated to root_dir.
    "--compile-commands-dir=" .. build_dir_for(root),
    "--background-index",
    "--clang-tidy",
    "--header-insertion=iwyu",
    "--completion-style=detailed",
    -- clangd 20 rejects the bare flag and wants an explicit boolean.
    "--function-arg-placeholders=true",
    "--fallback-style=llvm",
  }

  vim.list_extend(cmd, M.options.clangd_args or {})

  return cmd
end

--- Set up ESP32 LSP configuration
function M.lsp_config()
  return {
    -- A function rather than a list so the build directory can be resolved
    -- against the project root, which is only known once a client is created
    -- for it. Same shape as nvim-lspconfig's own jsonls and ruby_lsp configs.
    cmd = function(dispatchers, config)
      -- Neovim versions that call cmd without the config argument still
      -- start from the buffer being attached, which is the current one.
      local root
      if config then
        root = config.root_dir
      else
        root = M.project_root()
      end

      return vim.lsp.rpc.start(M.clangd_cmd(root), dispatchers, {
        cwd = (config and config.cmd_cwd) or root,
        env = config and config.cmd_env,
        detached = config and config.detached,
      })
    end,
    -- Framework component sources belong to the application which opened
    -- them. Reuse that client's root instead of treating the component's own
    -- CMakeLists.txt as another project. Without an originating client, skip
    -- activation rather than start clangd with a bogus component build dir.
    root_dir = function(bufnr, on_dir)
      local root = buffer_project_root(bufnr)
      if root then
        on_dir(root)
        return
      end

      -- A component without a unique originating client would get a bogus
      -- component build dir: skip activation.
      if is_idf_component_buffer(bufnr) then
        return
      end

      -- Outside any project, e.g. a toolchain header reached through
      -- go-to-definition: join the client that led here rather than start a
      -- second, rootless clangd. Stray files with no such client keep the
      -- single-file behaviour.
      on_dir(previous_clangd_root())
    end,
    -- Informational only: root_dir takes precedence over root_markers, and
    -- project detection also checks that a CMakeLists.txt is a project file.
    root_markers = root_markers,
    filetypes = { "c", "cpp", "objc", "objcpp", "cuda" },
    capabilities = make_clangd_capabilities(),
    init_options = {
      usePlaceholders = true,
      completeUnimported = true,
      clangdFileStatus = true,
    },
  }
end

--- Show ESP32 setup info
function M.info()
  local messages = {}

  -- clangd check
  if M.find_esp_clangd() then
    table.insert(messages, "✓ Found esp-clangd")
  else
    table.insert(messages, "✗ ESP-specific clangd missing")
  end

  -- compile_commands.json check, against the same project the LSP uses
  local root = M.project_root()
  local path = compile_commands_path(root)
  if vim.fn.filereadable(path) == 1 then
    local toolchain = M.compile_commands_toolchain(root)
    if toolchain == "clang" then
      table.insert(messages, "✓ compile_commands.json exists")
    elseif toolchain == "gcc" then
      table.insert(messages, "✗ compile_commands.json was generated for GCC, run :ESPReconfigure")
    else
      -- Unrecognised is not the same as healthy; say so rather than imply a
      -- clang database.
      table.insert(messages, "? compile_commands.json exists, unrecognised compiler")
    end
  else
    table.insert(messages, "✗ compile_commands.json missing in " .. path)
  end

  table.insert(messages, "Project root: " .. (root or "✗ not found, using " .. vim.fn.getcwd()))
  table.insert(messages, "clangd: " .. table.concat(M.clangd_cmd(root, { silent = true }), " "))

  -- Check ESP-IDF environment
  local function check_bin(bin)
    return vim.fn.executable(bin) == 1 and "✓" or "✗"
  end

  table.insert(messages, (M.idf_available() and "✓" or "✗") .. " idf.py")
  table.insert(messages, check_bin("llvm-ar") .. " llvm-ar")
  table.insert(messages, "IDF_PATH: " .. (vim.env.IDF_PATH or "✗ not set"))

  if vim.env.IDF_PATH == nil then
    table.insert(messages, "⚠️ Source an ESP-IDF environment before launching Neovim:")
    if is_windows() then
      table.insert(messages, [[. C:\Espressif\tools\Microsoft.vX.Y.Z.PowerShell_profile.ps1]])
    else
      table.insert(messages, "source ~/.espressif/tools/activate_idf_vX.Y.Z.sh")
      table.insert(messages, "or source ~/esp/esp-idf/export.sh")
    end
  end

  vim.notify(table.concat(messages, "\n"), vim.log.levels.INFO)
end

-- Setup custom commands for Neovim
vim.api.nvim_create_user_command("ESPReconfigure", function()
  M.reconfigure()
end, {})

vim.api.nvim_create_user_command("ESPInfo", function()
  M.info()
end, {})

vim.api.nvim_create_user_command("ESPSetTarget", function()
  M.set_target()
end, {})

return M
