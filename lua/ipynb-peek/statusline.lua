--- Statusline component for lualine / heirline / plain 'statusline'.
local session = require("ipynb-peek.session")

local M = {}

local uv = vim.uv or vim.loop
local redraw_timer = nil

--- Pure formatting. `state`: { active, name, running, starting, busy_ms, stale_count }.
function M.format(state)
  if not state.active then
    return ""
  end
  local name = state.name or "kernel"
  if state.busy_ms ~= nil then
    return string.format("● %s (busy: %.1fs)", name, state.busy_ms / 1000)
  end
  local stale = state.stale_count or 0
  local stale_suffix = stale > 0 and string.format(", %d stale", stale) or ""
  if state.running then
    return string.format("○ %s (idle%s)", name, stale_suffix)
  end
  if state.starting then
    return string.format("◌ %s (starting%s)", name, stale_suffix)
  end
  return string.format("◌ %s (not started%s)", name, stale_suffix)
end

local function stop_timer(timer)
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
  if redraw_timer == timer then
    redraw_timer = nil
  end
end

--- True while any active session has a cell running.
local function any_busy()
  for _, sess in ipairs(session.list()) do
    if sess:is_active() and sess.runtime:busy() ~= nil then
      return true
    end
  end
  return false
end

local function ensure_redraw_timer(busy)
  if busy and not redraw_timer then
    local timer = uv.new_timer()
    redraw_timer = timer
    timer:start(1000, 1000, function()
      vim.schedule(function()
        if not timer or timer:is_closing() then
          return
        end
        if not any_busy() then
          stop_timer(timer)
        end
        -- with a session per notebook, every window, so a busy notebook
        -- beside the current one ticks too
        vim.cmd.redrawstatus({ bang = session.per_notebook })
      end)
    end)
  elseif not busy and redraw_timer then
    stop_timer(redraw_timer)
  end
end

--- The buffer a component is drawn for: `bufnr` when given, else the buffer of
--- the window whose statusline is being drawn, else the current one.
local function drawn_buf(bufnr)
  -- statusline plugins call components with their own tables
  if type(bufnr) == "number" then
    return bufnr
  end
  local win = vim.g.statusline_winid
  if type(win) == "number" and vim.api.nvim_win_is_valid(win) then
    return vim.api.nvim_win_get_buf(win)
  end
  return vim.api.nvim_get_current_buf()
end

--- A notebook shows its own session (none when it has none); any other buffer
--- shows the most recently used one.
local function shown(bufnr)
  bufnr = drawn_buf(bufnr)
  local own = session.get(bufnr)
  if own or not vim.api.nvim_buf_is_valid(bufnr) then
    return own
  end
  if vim.api.nvim_buf_get_name(bufnr):match("%.ipynb$") then
    return nil
  end
  return session.recent()
end

--- Kernel state of `bufnr`'s session (default: the buffer being drawn).
function M.kernel_status(bufnr)
  local sess = shown(bufnr)
  ensure_redraw_timer(any_busy())
  if not (sess and sess:is_active()) then
    return M.format({ active = false })
  end
  local rt = sess.runtime
  local _, busy_ms = rt:busy()
  return M.format({
    active = true,
    name = rt.kernel.name,
    running = rt.kernel.running,
    starting = rt.kernel.starting,
    busy_ms = busy_ms,
    stale_count = rt:stale_count(),
  })
end

function M.is_active(bufnr)
  local sess = shown(bufnr)
  return sess ~= nil and sess:is_active()
end

return M
