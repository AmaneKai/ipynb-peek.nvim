--- Execution & DAG staleness state reported by the server, kept apart from
--- session lifecycle (session.lua) and buffer state so text-objects, outline,
--- status signs, and statusline can read it cleanly. One Runtime per session.
local M = {}

local uv = vim.uv or vim.loop

local Runtime = {}
Runtime.__index = Runtime
M.Runtime = Runtime

function M.new()
  return setmetatable({
    --- 0-based cell index -> { status, execution_count, duration_ms, has_error }
    cells = {},
    --- 0-based cell index -> uv.now() when it was last seen turning busy
    busy_since = {},
    --- 0-based cell index -> { edited = bool, reasons = [{ from, symbols, kind }] }
    stale = {},
    --- { name = string|nil, running = boolean, starting = boolean }
    kernel = { name = nil, running = false, starting = false },
  }, Runtime)
end

function Runtime:set_cell(info)
  local previous = self.cells[info.index]
  self.cells[info.index] = info
  if info.status == "busy" then
    if not previous or previous.status ~= "busy" then
      self.busy_since[info.index] = uv.now()
    end
  else
    self.busy_since[info.index] = nil
  end
end

function Runtime:set_all(list)
  local busy_since = self.busy_since
  self.cells = {}
  self.busy_since = {}
  for _, info in ipairs(list) do
    self.cells[info.index] = info
    if info.status == "busy" then
      self.busy_since[info.index] = busy_since[info.index] or uv.now()
    end
  end
end

--- Replaces the stale map (accepts numeric or string keys from JSON).
function Runtime:set_stale(stale_map)
  self.stale = {}
  if type(stale_map) ~= "table" then
    return
  end
  for k, v in pairs(stale_map) do
    local idx = tonumber(k)
    if idx ~= nil and type(v) == "table" then
      self.stale[idx] = v
    end
  end
end

function Runtime:is_stale(index)
  return self.stale[index] ~= nil
end

function Runtime:stale_count()
  local count = 0
  for _ in pairs(self.stale) do
    count = count + 1
  end
  return count
end

function Runtime:set_kernel(info)
  self.kernel = { name = info.name, running = info.running == true, starting = info.starting == true }
end

function Runtime:busy()
  local oldest_index, oldest_since
  for index, since in pairs(self.busy_since) do
    if not oldest_since or since < oldest_since then
      oldest_index, oldest_since = index, since
    end
  end
  if oldest_index == nil then
    return nil
  end
  return oldest_index, uv.now() - oldest_since
end

function Runtime:is_busy(index)
  return self.busy_since[index] ~= nil
end

function Runtime:has_error(index)
  local info = self.cells[index]
  return info ~= nil and info.has_error == true
end

return M
