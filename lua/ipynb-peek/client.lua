--- Requests to one Server plus the debounce/throttle timers of the session
--- that owns it; every session has its own Client, so keys never collide.
local M = {}
local uv = vim.uv or vim.loop

local Client = {}
Client.__index = Client
M.Client = Client

function M.new(srv)
  return setmetatable({
    server = srv,
    timers = {},
    throttled = {},
    key_generations = {},
    cancel_generation = 0,
  }, Client)
end

--- Sends a command to the server over its stdio pipe (see Server:send).
--- The server pushes rendered/execution state to connected browser clients
--- over SSE; the response here only carries { ok, error }.
function Client:request(command_type, fields, on_result)
  self.server:send(command_type, fields, on_result)
end

local function close_timer(timer)
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

--- Cancels any pending debounced callback for a single `key`.
function Client:cancel_key(key)
  self.key_generations[key] = (self.key_generations[key] or 0) + 1
  self.throttled[key] = nil
  local existing = self.timers[key]
  self.timers[key] = nil
  close_timer(existing)
end

--- Debounces arbitrary work by `key` so rapid bursts coalesce cleanly.
function Client:debounce(key, delay, callback)
  self:cancel_key(key)
  local generation = self.key_generations[key]
  local scheduled_cancel = self.cancel_generation
  local timer = uv.new_timer()
  self.timers[key] = timer
  timer:start(delay, 0, function()
    close_timer(timer)
    if self.timers[key] == timer then
      self.timers[key] = nil
    end
    vim.schedule(function()
      if self.cancel_generation ~= scheduled_cancel or self.key_generations[key] ~= generation then
        return
      end
      callback()
    end)
  end)
end

--- Runs `callback` at once, then at most once per `delay` ms: calls landing
--- inside the window collapse into one trailing run of the newest callback.
function Client:throttle(key, delay, callback)
  if self.timers[key] then
    self.throttled[key] = callback
    return
  end
  callback()
  self:debounce(key, delay, function()
    local trailing = self.throttled[key]
    if trailing then
      self:throttle(key, delay, trailing)
    end
  end)
end

function Client:debounced_request(key, delay, command_type, fields, on_result)
  self:debounce(key, delay, function()
    self:request(command_type, fields, on_result)
  end)
end

--- Cancels every pending debounce and throttle of this client.
function Client:cancel_all()
  self.cancel_generation = self.cancel_generation + 1
  self.throttled = {}
  for key, timer in pairs(self.timers) do
    self.timers[key] = nil
    close_timer(timer)
  end
end

return M
