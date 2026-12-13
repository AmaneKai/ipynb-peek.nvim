--- One Python preview/kernel server process (`python/server.py`) per Server;
--- each session owns its own.
local M = {}

local Server = {}
Server.__index = Server
M.Server = Server

function M.new()
  return setmetatable({
    job = nil,
    next_request_id = 0,
    pending = {},
    stopping = false,
    port = nil,
    url = nil,
    ready = false,
    error = nil,
    token = nil,
  }, Server)
end

--- Resolves the Python executable to launch `python/server.py`.
function M.find_python(configured)
  if type(configured) == "string" and configured ~= "" then
    return configured
  end
  if vim.fn.executable("python3") == 1 then
    return "python3"
  end
  if vim.fn.executable("python") == 1 then
    return "python"
  end
  return nil
end

--- Pure helper: the server command line for `opts` (see M.start), or nil plus an
--- error when `opts.port` is not nil, 0 or an integer in 1..65535.
function M.command(python, opts)
  local cmd = { python, "-u", opts.server_script }
  if opts.preview_html then
    cmd[#cmd + 1] = "--preview-html"
  end
  if opts.line_sync then
    cmd[#cmd + 1] = "--line-sync"
  end
  if opts.preview_apps then
    cmd[#cmd + 1] = "--preview-apps"
  end
  if opts.live_outputs then
    cmd[#cmd + 1] = "--live-outputs"
  end
  local port = opts.port
  if port == nil or port == 0 then
    return cmd
  end
  if type(port) ~= "number" or port ~= math.floor(port) or port < 1 or port > 65535 then
    return nil, "invalid port " .. vim.inspect(port) .. " (expected 1-65535 or nil)"
  end
  vim.list_extend(cmd, { "--port", tostring(port) })
  return cmd
end

--- "[ipynb-peek] " plus the label `opts.label()` gives (the notebook name
--- while several run), so a background notebook's message says where it is from.
local function prefixed(opts, text)
  local label = opts.label and opts.label()
  return "[ipynb-peek] " .. (label and (label .. ": ") or "") .. text
end

-- kernel log lines that every start or interrupt prints, with nothing to act on
local quiet_stderr = {
  "Kernel is running over TCP without encryption",
  "KeyboardInterrupt caught in kernel",
}

local function is_quiet(line)
  for _, text in ipairs(quiet_stderr) do
    if line:find(text, 1, true) then
      return true
    end
  end
  return false
end

local function handle_line(self, line, opts)
  if line == "" then
    return
  end
  local ok, msg = pcall(vim.json.decode, line)
  if not ok or type(msg) ~= "table" then
    local message = prefixed(opts, "received malformed server output: " .. line)
    vim.schedule(function()
      vim.notify(message, vim.log.levels.WARN)
    end)
    return
  end
  if msg.type == "ready" then
    self.token = msg.token
    self.url = msg.url
    self.port = msg.port
    self.ready = self.token ~= nil and self.url ~= nil and self.port ~= nil
    if self.ready and opts.on_ready then
      vim.schedule(opts.on_ready)
    end
  elseif msg.type == "fatal" then
    self.error = msg.error
  elseif msg.type == "response" then
    local callback = self.pending[msg.id]
    self.pending[msg.id] = nil
    if callback then
      vim.schedule(function()
        callback(msg)
      end)
    end
  elseif opts.on_event then
    vim.schedule(function()
      opts.on_event(msg)
    end)
  end
end

--- Starts the server process.
--- opts.server_script: absolute path to `python/server.py`
--- opts.python: optional Python executable path/name
--- opts.preview_html: render raw HTML in markdown cells
--- opts.line_sync: anchor source lines in the preview and load its scroll sync
--- opts.preview_apps: embed local apps from kernel outputs in sandboxed frames
--- opts.port: optional fixed port (random when nil)
--- opts.on_ready(), opts.on_event(event), opts.on_exit()
--- opts.label(): optional, a name for stderr and exit notifications, or nil
function Server:start(opts)
  opts = opts or {}
  if self.job then
    return true
  end

  local python = M.find_python(opts.python)
  if not python then
    self.error = "python3 not found on PATH"
    return false
  end

  local cmd, cmd_error = M.command(python, opts)
  if not cmd then
    self.error = cmd_error
    return false
  end

  self.port = nil
  self.url = nil
  self.ready = false
  self.error = nil
  self.token = nil
  self.stopping = false

  local stdout_partial = ""
  local stderr_partial = ""
  local started_job_id
  -- jobstart throws instead of returning <= 0 when the executable cannot run
  local spawned, result = pcall(vim.fn.jobstart, cmd, {
    stdout_buffered = false,
    on_stdout = function(_, data)
      if self.job ~= started_job_id then
        return
      end
      data[1] = stdout_partial .. data[1]
      stdout_partial = table.remove(data)
      for _, line in ipairs(data) do
        handle_line(self, line, opts)
      end
    end,
    on_stderr = function(_, data)
      if self.job ~= started_job_id then
        return
      end
      -- a line can arrive in pieces; { "" } alone is the end of the stream
      local eof = #data == 1 and data[1] == ""
      data[1] = stderr_partial .. data[1]
      stderr_partial = eof and "" or table.remove(data)
      for _, line in ipairs(data) do
        if line ~= "" and not is_quiet(line) then
          local message = prefixed(opts, line)
          vim.schedule(function()
            vim.notify(message, vim.log.levels.WARN)
          end)
        end
      end
    end,
    on_exit = function(_, exit_code)
      if self.job ~= started_job_id then
        return
      end
      local was_ready = self.ready
      self.job = nil
      self:fail_pending("preview server exited")
      self.ready = false
      self.url = nil
      self.port = nil
      self.token = nil
      if not self.stopping then
        self.error = (not was_ready and self.error)
          or ("preview server exited unexpectedly (exit " .. exit_code .. ")")
        if was_ready then
          local message = prefixed(opts, self.error)
          vim.schedule(function()
            vim.notify(message, vim.log.levels.ERROR)
          end)
        end
        if opts.on_exit then
          vim.schedule(opts.on_exit)
        end
      end
    end,
  })
  if not spawned then
    self.error = "failed to start Python preview server (" .. tostring(result) .. ")"
    self.port = nil
    self.token = nil
    return false
  end
  started_job_id = result
  if started_job_id <= 0 then
    self.error = "failed to start Python preview server (jobstart returned " .. started_job_id .. ")"
    self.port = nil
    self.token = nil
    return false
  end
  self.job = started_job_id
  return true
end

function Server:send(command_type, fields, on_result)
  if not self.job or not self.ready then
    vim.notify("[ipynb-peek] server not running", vim.log.levels.WARN)
    return false
  end
  local msg = vim.tbl_extend("force", fields or {}, { type = command_type })
  if on_result then
    self.next_request_id = self.next_request_id + 1
    msg.id = self.next_request_id
    self.pending[msg.id] = on_result
  end
  local ok = pcall(vim.fn.chansend, self.job, vim.json.encode(msg) .. "\n")
  if not ok then
    if msg.id then
      self.pending[msg.id] = nil
    end
    vim.notify("[ipynb-peek] failed to write to the preview server", vim.log.levels.WARN)
    return false
  end
  return true
end

function Server:fail_pending(reason)
  local callbacks = self.pending
  self.pending = {}
  for _, callback in pairs(callbacks) do
    vim.schedule(function()
      callback({ ok = false, error = reason })
    end)
  end
end

function Server:stop()
  self.stopping = true
  -- a stop on purpose drops its pending replies; only an exit fails them
  self.pending = {}
  if self.job then
    pcall(vim.fn.chanclose, self.job, "stdin")
    vim.fn.jobstop(self.job)
    self.job = nil
    self.ready = false
    self.url = nil
  end
  self.port = nil
  self.token = nil
  self.error = nil
end

return M
