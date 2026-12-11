--- Lifecycle of a kernel session as an explicit state machine, so "is it
--- safe to send a command right now" has one answer instead of being inferred
--- from several flags:
---
---   idle -> starting -> active -> stopping -> idle
---              \          \
---               +----------+--> error -> stopping -> idle
---
--- The live session is kept by its notebook buffer, one at a time.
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

local Session = {}
Session.__index = Session
M.Session = Session

--- bufnr -> its live (starting, active or error) Session
local by_buf = {}
-- shared by every session, so an id is never handed out twice
local last_id = 0

local function transition(sess, to)
  assert(TRANSITIONS[sess.state][to], ("invalid session transition %s -> %s"):format(sess.state, to))
  sess.state = to
end

--- idle -> starting for `bufnr`. Returns the new Session, or nil and a
--- reason: "same-buffer" when `bufnr` already has one, "other-buffer" when
--- another notebook has one.
function M.begin(bufnr)
  if by_buf[bufnr] then
    return nil, "same-buffer"
  end
  if next(by_buf) then
    return nil, "other-buffer"
  end
  last_id = last_id + 1
  local sess = setmetatable({
    id = last_id,
    bufnr = bufnr,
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
    --- run all / run slice chain: cell index -> waiter, and the generation that
    --- a new chain or a cancel bumps
    run = { waiters = {}, generation = 0 },
    --- key of the last cursor position sent to the preview
    last_cursor = nil,
  }, Session)
  transition(sess, "starting")
  by_buf[bufnr] = sess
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

--- The session whose state every buffer shows: the one running, if any.
function M.shown()
  local _, sess = next(by_buf)
  return sess
end

--- The runtime the buffers show, or an empty one when no session runs.
function M.runtime_of()
  local sess = M.shown()
  return sess and sess.runtime or EMPTY_RUNTIME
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
