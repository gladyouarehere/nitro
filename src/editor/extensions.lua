-- Public extension API v1. The host calls only protected Lua entry points.
editor = { api_version = 1, settings = { vim = false, caret_blink = true }, _commands = {}, _bindings = {}, _languages = {}, _events = {} }
-- Data root: XDG on POSIX; %LOCALAPPDATA% on Windows. Lua's package.config
-- first byte is the platform directory separator, which is the portable way
-- to tell the two apart.
if package.config:sub(1, 1) == "\\" then
  editor._server_bin = (os.getenv("LOCALAPPDATA") or "") .. "/nitro/lsp/node_modules/.bin/"
else
  editor._server_bin = (os.getenv("XDG_DATA_HOME") or ((os.getenv("HOME") or "") .. "/.local/share")) .. "/nitro/lsp/node_modules/.bin/"
end
local pending = {}
local function action(kind, text)
  pending[#pending + 1] = { kind = kind, text = text }
end
function editor.command(name, callback)
  assert(type(name) == "string" and #name > 0, "command needs a readable name")
  assert(type(callback) == "function", "command needs a function")
  editor._commands[name] = callback
end
function editor.bind(keys, command, options)
  assert(type(keys) == "string" and type(command) == "string", "bind(keys, command_name)")
  options = options or {}
  local vim_mode = options.vim_mode or options.mode or "any"
  if vim_mode == "general" then vim_mode = "any" end
  local language = options.language or "any"
  if language == "general" then language = "any" end
  editor._bindings[#editor._bindings + 1] = {
    keys = keys,
    command = command,
    vim_mode = vim_mode,
    -- Keep the original field for configs/tools written against API v1.
    mode = vim_mode,
    language = language,
  }
end
function editor.on(event, callback)
  assert(event == "file_opened" or event == "file_saved", "unknown event: " .. tostring(event))
  assert(type(callback) == "function", "event handler needs a function")
  local list = editor._events[event] or {}
  list[#list + 1] = callback
  editor._events[event] = list
end
function editor.language(name, options)
  assert(type(name) == "string" and type(options.extensions) == "table", "language needs a name and extensions")
  options.name = name
  editor._languages[#editor._languages + 1] = options
end
function editor.insert(text) assert(type(text) == "string"); action("insert", text) end
function editor.notify(text) action("notify", tostring(text)) end
function editor.run(name) action("run", name) end
function editor.replace(start, finish, text)
  assert(math.type(start) == "integer" and math.type(finish) == "integer" and type(text) == "string")
  pending[#pending + 1] = { kind = "replace", start = start, finish = finish, text = text }
end
function editor._invoke(name, context, is_event)
  pending = {}
  if is_event then
    for _, callback in ipairs(editor._events[name] or {}) do callback(context) end
  else
    local callback = assert(editor._commands[name], "unknown command: " .. name)
    callback(context)
  end
  return pending
end
-- Surface commands are intentionally routed back through the host's bounded
-- InputEvent table; Lua never mutates pane, terminal, or chat state directly.
editor.command("inline ai prompt", function() editor.run("inline ai prompt") end)
editor.command("chat", function() editor.run("chat") end)
editor.command("toggle file tree", function() editor.run("toggle file tree") end)
editor.command("toggle terminal", function() editor.run("toggle terminal") end)
editor.command("new terminal tab", function() editor.run("new terminal tab") end)
editor.command("fullscreen pane", function() editor.run("fullscreen pane") end)
editor.command("split pane vertical", function() editor.run("split pane vertical") end)
editor.command("split pane horizontal", function() editor.run("split pane horizontal") end)
editor.command("close pane", function() editor.run("close pane") end)
-- Trusted, explicitly installed local packages. No project directory auto-loading.
function editor._load_config()
  local root
  if package.config:sub(1, 1) == "\\" then
    root = os.getenv("APPDATA")
  else
    root = os.getenv("XDG_CONFIG_HOME") or ((os.getenv("HOME") or "") .. "/.config")
  end
  local directory = root .. "/nitro"
  package.path = directory .. "/?.lua;" .. directory .. "/plugins/?.lua;" .. directory .. "/plugins/?/init.lua;" .. package.path
  local path = directory .. "/init.lua"
  local file = io.open(path, "r")
  if not file then return end
  file:close()
  local chunk, err = loadfile(path)
  if not chunk then error(err) end
  chunk()
end
