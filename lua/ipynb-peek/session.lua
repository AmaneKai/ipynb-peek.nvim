--- Lifecycle of a kernel session as an explicit state machine, so "is it
--- safe to send a command right now" has one answer instead of being inferred
--- from several flags:
---
---   idle -> starting -> active -> stopping -> idle
---              \          \
---               +----------+--> error -> stopping -> idle
---
--- Live sessions are kept by notebook buffer: one at a time, or with
--- `per_notebook` one for each notebook.
--- Every begin() hands out a new Session with a fresh id. Async callbacks
--- (server ready, events, timers) capture the Session they were created under
--- and drop themselves via is_current() once it is gone - a stale callback
--- from a closed session can never act on a later one.
---
--- Pure state: touches no buffers, processes, or timers. init.lua attaches
--- each session's server and client.
local runtime = require("ipynb-peek.runtime")

local M = {}

local TRANSITIONS = {
  idle = { starting = true },
  starting = { active = true, error = true, stopping = true },
  active = { error = true, stopping = true },
  error = { stopping = true },
  stopping = { idle = true },
}

-- read for buffers without a session; never written to
local EMPTY_RUNTIME = runtime.new()

--- Set from the kernel_per_notebook option.
M.per_notebook = false

local Session = {}
Session.__index = Session
M.Session = Session

--- bufnr -> its live (starting, active or error) Session
local by_buf = {}
-- shared by every session, so an id is never handed out twice
local last_id = 0
local last_use = 0

local function transition(sess, to)
  assert(TRANSITIONS[sess.state][to], ("invalid session transition %s -> %s"):format(sess.state, to))
  sess.state = to
end

--- Lowest slot number no live session holds.
local function free_slot()
  local taken = {}
  for _, sess in pairs(by_buf) do
    taken[sess.slot] = true
  end
  local slot = 1
  while taken[slot] do
    slot = slot + 1
  end
  return slot
end

--- idle -> starting for `bufnr`. Returns the new Session, or nil and a
--- reason: "same-buffer" when `bufnr` already has one, "other-buffer" when
--- another notebook has one and sessions are not per notebook.
function M.begin(bufnr)
  if by_buf[bufnr] then
    return nil, "same-buffer"
  end
  if not M.per_notebook and next(by_buf) then
    return nil, "other-buffer"
  end
  last_id = last_id + 1
  local sess = setmetatable({
    id = last_id,
    bufnr = bufnr,
    slot = free_slot(),
    state = "idle",
    --- Why the session entered "error"; kept on the object after it finished.
    error = nil,
    runtime = runtime.new(),
    --- run requests made while the session starts, sent behind its first render
    ready_queue = {},
    rendered = false,
    preview_on_ready = false,
    preview_open = false,
    startup_timer = nil,
    --- run all / run slice chain: queue entry of the running cell -> waiter, the
    --- anchored queue, and the generation that a new chain or a cancel bumps
    run = { waiters = {}, queue = {}, generation = 0 },
    --- number of cells in the last render or sync sent, the syncs that changed
    --- it whose cells_status has not come yet, and the reports held meanwhile
    synced_cells = nil,
    remaps = {},
    held = {},
    --- key of the last cursor position sent to the preview
    last_cursor = nil,
    used = 0,
  }, Session)
  transition(sess, "starting")
  by_buf[bufnr] = sess
  M.touch(sess)
  return sess
end

--- starting -> active. False (and no change) if the session is no longer current.
function Session:activate()
  if not self:is_current() or self.state ~= "starting" then
    return false
  end
  transition(self, "active")
  return true
end

--- starting|active -> error. False if the session is stale or already past that.
function Session:fail(message)
  if not self:is_current() or (self.state ~= "starting" and self.state ~= "active") then
    return false
  end
  transition(self, "error")
  self.error = message
  return true
end

--- Any live state -> stopping -> idle, and out of the registry. Returns the
--- buffer the session belonged to (nil if it had finished already), so the
--- caller can clean it up.
function Session:finish()
  if self.state == "idle" then
    return nil
  end
  transition(self, "stopping")
  if by_buf[self.bufnr] == self then
    by_buf[self.bufnr] = nil
  end
  transition(self, "idle")
  return self.bufnr
end

function Session:is_active()
  return self.state == "active"
end

function Session:is_starting()
  return self.state == "starting"
end

--- True while this is still the live session of its buffer.
function Session:is_current()
  return by_buf[self.bufnr] == self and self.state ~= "idle" and self.state ~= "stopping"
end

--- The live session of `bufnr`, if any.
function M.get(bufnr)
  if bufnr == nil then
    return nil
  end
  return by_buf[bufnr]
end

--- Live sessions, oldest first.
function M.list()
  local list = {}
  for _, sess in pairs(by_buf) do
    table.insert(list, sess)
  end
  table.sort(list, function(a, b)
    return a.id < b.id
  end)
  return list
end

function M.count()
  local count = 0
  for _ in pairs(by_buf) do
    count = count + 1
  end
  return count
end

--- True while a session for `bufnr` is starting or active.
function M.owns(bufnr)
  local sess = M.get(bufnr)
  return sess ~= nil and (sess.state == "starting" or sess.state == "active")
end

--- The runtime of `bufnr`'s session, or an empty one when it has none.
function M.runtime_of(bufnr)
  local sess = M.get(bufnr)
  return sess and sess.runtime or EMPTY_RUNTIME
end

--- Marks `sess` as the most recently used session.
function M.touch(sess)
  last_use = last_use + 1
  sess.used = last_use
end

--- The most recently used live session (the only one while one runs).
function M.recent()
  local recent
  for _, sess in pairs(by_buf) do
    if not recent or sess.used > recent.used then
      recent = sess
    end
  end
  return recent
end

--- Test helper: drops every session. Ids keep counting, so a Session from
--- before the reset never matches a later one.
function M._reset()
  for _, sess in pairs(by_buf) do
    sess.state = "idle"
  end
  by_buf = {}
end

return M
