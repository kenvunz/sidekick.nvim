local Config = require("sidekick.config")
local Util = require("sidekick.util")

---@class sidekick.cli.muxer.Rex: sidekick.cli.Session
---@field rex_block_id string
---@field rex_session_id string
---@field rex_pid number
local M = {}
M.__index = M

-- One `rex do` call lists every terminal block on the server with the pid of
-- its program, so session discovery costs a single process per refresh.
local PANES_SCRIPT = [[
local terminal = "com.superlogical.terminal"
local panes = {}
for _, s in ipairs(rex.call("session.list").sessions or {}) do
  local attached = rex.call("session.attach", { session_id = s.session_id })
  local view = type(attached) == "table" and attached.view or {}
  for _, w in ipairs(view.windows or {}) do
    for _, layer in ipairs(w.layers or {}) do
      for _, b in ipairs(layer.blocks or {}) do
        if b.creator_name == terminal then
          local target = { session_id = s.session_id, block_id = b.block_id }
          local ok, proc = pcall(rex.block.call, terminal, "process", target)
          if ok and type(proc) == "table" and proc.child then
            panes[#panes + 1] = {
              session_id = s.session_id,
              session = view.label or s.label or "",
              block_id = b.block_id,
              pid = proc.child.pid,
              cwd = (proc.foreground or {}).cwd,
            }
          end
        end
      end
    end
  end
end
return panes
]]

---@return sidekick.cli.terminal.Cmd?
function M:attach() end

function M:init()
  if self.started then
    self.external = true
  else
    self.external = Config.cli.mux.create ~= "terminal"
    self.mux_session = vim.env.REX_SESSION
  end
  self.priority = self.external and 10 or 50
end

---@return sidekick.cli.terminal.Cmd?
function M:start()
  if not self.external then
    return { cmd = self.tool.cmd, env = self.tool.env }
  end

  local cmd ---@type string[]
  if Config.cli.mux.create == "window" then
    cmd = { "rex", "window", "new", self.tool.name, "--focus=false", "-c", self.cwd, "--json" }
  else
    local split = type(Config.cli.mux.create) == "function" and Config.cli.mux.create() or {}
    local vertical = split.vertical == nil and Config.cli.mux.split.vertical or split.vertical
    local size = split.size or Config.cli.mux.split.size
    local percent = size <= 1 and math.floor(size * 100 + 0.5) or size
    cmd = {
      "rex", "split",
      "-b", split.target or vim.env.REX_BLOCK,
      "--split", vertical and "right" or "below",
      "--ratio", tostring(percent),
      "--label", self.tool.name,
      "--focus=false",
      "-c", self.cwd,
      "--json",
    }
  end
  cmd[#cmd + 1] = "--"
  self:add_cmd(cmd)

  local lines = Util.exec(cmd, { notify = true })
  local created = lines and vim.json.decode(table.concat(lines, "\n"))
  local block_id = created and created.block_ids and created.block_ids[1]
  if not block_id then
    return
  end
  self.rex_block_id = block_id
  self.rex_session_id = vim.env.REX_SESSION
  self.rex_pid = M.block_pid(block_id)
  self.id = "rex " .. block_id
  self.started = true
  Util.info(("Started **%s** in a new Rex %s"):format(self.tool.name, Config.cli.mux.create == "window" and "tab" or "split"))
end

-- `rex` has no flag for a program's environment, so set it with env(1).
---@param ret string[]
function M:add_cmd(ret)
  local env = self.tool.env or {}
  if next(env) then
    ret[#ret + 1] = "env"
    for key, value in pairs(env) do
      if value == false then
        vim.list_extend(ret, { "-u", key })
      else
        ret[#ret + 1] = ("%s=%s"):format(key, tostring(value))
      end
    end
  end
  vim.list_extend(ret, self.tool.cmd)
end

---@param block_id string
---@return number?
function M.block_pid(block_id)
  local _, out = Util.exec({ "rex", "block", "call", "-b", block_id, "process" }, { notify = false })
  local ok, proc = pcall(vim.json.decode, out or "")
  return ok and type(proc) == "table" and proc.child and proc.child.pid or nil
end

function M:is_running()
  return self.rex_pid ~= nil and vim.api.nvim_get_proc(self.rex_pid) ~= nil
end

function M.panes()
  local _, out = Util.exec({ "rex", "do", "-e", PANES_SCRIPT }, { notify = false })
  local ok, panes = pcall(vim.json.decode, out or "")
  return ok and type(panes) == "table" and panes or {}
end

function M.sessions()
  local ret = {} ---@type sidekick.cli.session.State[]
  local tools = Config.tools()
  local Procs = require("sidekick.cli.procs")
  local procs = Procs.new()

  for _, pane in ipairs(M.panes()) do
    procs:walk(pane.pid, function(proc)
      for _, tool in pairs(tools) do
        if tool:is_proc(proc) then
          ret[#ret + 1] = {
            id = "rex " .. pane.block_id,
            cwd = proc.cwd or pane.cwd,
            tool = tool,
            rex_block_id = pane.block_id,
            rex_session_id = pane.session_id,
            rex_pid = pane.pid,
            mux_session = pane.session,
            pids = Procs.pids(pane.pid),
          }
          return true
        end
      end
    end)
  end

  return ret
end

function M:focus()
  Util.exec({ "rex", "focus", self.rex_block_id })
end

---@param event table
function M:event(event)
  local payload = vim.json.encode({ block_id = self.rex_block_id, event = event })
  Util.exec({ "rex", "api", "call", "-s", self.rex_session_id, "block.event", "-" }, { stdin = payload })
end

function M:send(text)
  local function send()
    self:event({ type = "paste", payload = { text = text } })
  end

  if self.tool.mux_focus then
    -- Some TUIs (e.g. qwen) ignore input until they see a focus-in event.
    self:event({ type = "focus", payload = { action = "in" } })
    vim.defer_fn(send, 50)
  else
    send()
  end
end

function M:submit()
  Util.exec({ "rex", "send-key", "-b", self.rex_block_id, "enter" })
end

function M:dump()
  local _, ret = Util.exec({ "rex", "capture", "-b", self.rex_block_id, "--format=vt" })
  return ret
end

return M
