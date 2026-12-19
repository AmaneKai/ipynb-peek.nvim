local M = {}
local uv = vim.uv or vim.loop

local server = require("ipynb-peek.server")
local client = require("ipynb-peek.client")
local cells = require("ipynb-peek.cells")
local ipynb = require("ipynb-peek.ipynb")
local browser = require("ipynb-peek.browser")
local status = require("ipynb-peek.status")
local session = require("ipynb-peek.session")
local textobjects = require("ipynb-peek.textobjects")
local float = require("ipynb-peek.float")
local theme = require("ipynb-peek.theme")
local output = require("ipynb-peek.output")

local function plugin_root()
  local source = debug.getinfo(1, "S").source
  local file = source:match("^@(.*)$") or source
  local lua_ipynb_peek_dir = vim.fn.fnamemodify(file, ":h")
  return vim.fn.fnamemodify(lua_ipynb_peek_dir, ":h:h")
end

M.config = {
  server_script = plugin_root() .. "/python/server.py",
  --- Optional explicit Python executable path/name (defaults to python3 / python).
  python = nil,
  debounce_ms = 60,
  cursor_debounce_ms = 50,
  --- "off": the preview follows the cursor cell. "forward": it follows the cursor
  --- line. "both": also, scrolling or clicking the preview moves the cursor, and a
  --- double click focuses the notebook window (User event IpynbPeekFocus).
  line_sync = "off",
  sync_debounce_ms = 150,
  startup_timeout_ms = 10000,
  --- Run commands with no session running start one without a preview, then run.
  start_on_run = false,
  --- Every notebook runs its own session: server, kernel and preview. Off, one
  --- session runs at a time and a second notebook waits for :IpynbPeekClose.
  kernel_per_notebook = false,
  --- Run-and-advance on the last cell appends an empty code cell and moves
  --- into it, unless the last cell is itself empty.
  new_cell_on_advance = false,
  inline_status = true,
  --- "auto": the page follows the browser's light/dark setting; "nvim": it takes
  --- its colors from the colorscheme and follows :colorscheme changes.
  theme = "auto",
  --- Colors for theme = "nvim": `bg` fills in when Normal has no background (a
  --- transparent colorscheme), other keys are forced; `dark`/`light` subtables
  --- apply on that background only.
  theme_colors = {},
  --- "default" (vim.ui.open), "app" (own window in brave/chromium/google-chrome),
  --- command table like { "surf" } or { "chromium", "--app={url}" } ("{url}" is
  --- replaced, otherwise the URL is appended), or false (headless/SSH).
  browser = "default",
  --- Executable for browser = "app" (nil picks the first installed one).
  app_browser = nil,
  --- With browser = false, also copy the URL to the local clipboard over OSC 52.
  copy_url = false,
  --- Render raw HTML in markdown cells (sanitized) and serve images from anywhere
  --- in the project (the nearest folder holding .git) instead of only the
  --- notebook's folder.
  preview_html = false,
  --- Embed local apps (Gradio, IPython IFrame) that a cell run shows, in
  --- sandboxed frames; saved outputs and exports link to them instead.
  preview_apps = false,
  --- Fixed preview port (nil = random). Forward it over SSH with
  --- `ssh -L PORT:127.0.0.1:PORT host` and open the notified URL locally.
  port = nil,
  keymaps = {
    open = "<leader>jo",
    start = false,
    close = "<leader>jc",
    run_cell = "<leader>jr",
    run_cell_advance = "<leader>jn",
    run_all = "<leader>jR",
    run_affected = "<leader>ja",
    run_slice = "<leader>js",
    deps = "<leader>jd",
    audit = "<leader>jA",
    restart_kernel = "<leader>jK",
    interrupt_kernel = "<leader>ji",
    next_cell = "<leader>jj",
    prev_cell = "<leader>jk",
    goto_cell = "<leader>jg",
    toggle_output = false,
    open_output = false,
  },
  text_objects = {},
  --- Markdown cells as markdown in the buffer (needs the python and markdown parsers).
  markdown = {
    enable = false,
    conceal_prefix = true,
  },
  --- Cell outputs as virtual lines under each code cell, saved ones included.
  --- Images and HTML show as one-line stand-ins for the preview.
  output = {
    enable = false,
    --- Rows an output block takes at most; one "... N more lines" row stands
    --- for the rest, which opens in full with :IpynbPeekOutputOpen.
    max_lines = 12,
    --- "inline" draws PNG images in the block in kitty or ghostty (tmux too),
    --- through snacks.nvim; elsewhere they keep the "placeholder" line.
    images = "placeholder",
    --- Rows an inline image takes at most; image rows do not count toward
    --- max_lines.
    image_lines = 20,
    --- Drawn before every row of a block.
    gutter = "│ ",
    --- false, or function(width, info) giving a row drawn above each block:
    --- a string or a list of { text, hl_group } chunks, nil for none. {width}
    --- is the window's text width; {info} has cell (1-based), execution_count
    --- (nil when unknown) and running. The row is not counted in max_lines.
    header = false,
    --- Pads every row to the window's text width and draws
    --- IpynbPeekOutputBlock over the block, so a background set on that group
    --- shows as a solid band.
    fill = false,
    --- Blank rows between a cell's last line and its block, each the block's
    --- full width in IpynbPeekOutputGap, so a background set on that group
    --- shows as a solid row.
    gap = 0,
    --- false, a { text, hl_group } chunk, or function(info) giving one or nil:
    --- the chunk ends every row of a block in the window's last text column.
    --- {info} has bufnr, cell (1-based) and row, the 1-based line the block
    --- hangs under. require("ipynb-peek.output").restyle(bufnr) asks again.
    edge = false,
    --- Columns left free at the right of every block, e.g. for a scrollbar in
    --- the window's last column.
    margin = 0,
  },
}

local aug = vim.api.nvim_create_augroup("IpynbPeek", { clear = true })

ipynb.setup_autocmds()

function M.setup(opts)
  opts = opts or {}
  if type(opts.markdown) == "boolean" then
    opts = vim.tbl_extend("force", opts, { markdown = { enable = opts.markdown } })
  end
  if type(opts.output) == "boolean" then
    opts = vim.tbl_extend("force", opts, { output = { enable = opts.output } })
  end
  M.config = vim.tbl_deep_extend("force", M.config, opts)
  if M.config.keymaps == false then
    M.config.keymaps = {}
  end
  session.per_notebook = M.config.kernel_per_notebook == true
  local colors, bad = theme.clean(M.config.theme_colors)
  M.config.theme_colors = colors
  if #bad > 0 then
    vim.notify(
      "[ipynb-peek] theme_colors: ignoring " .. table.concat(bad, ", ") .. ' (expected "#rrggbb")',
      vim.log.levels.WARN
    )
  end
  ipynb.setup_autocmds()
  if M.config.markdown and M.config.markdown.enable then
    require("ipynb-peek.markdown").setup(M.config.markdown)
  end
  output.setup(M.config.output, M.config.keymaps.open_output or nil)
end

local close_all

vim.api.nvim_create_autocmd("VimLeavePre", {
  group = aug,
  callback = function()
    close_all()
  end,
})

local function sync_mode()
  local mode = M.config.line_sync
  return (mode == "forward" or mode == "both") and mode or "off"
end

local function is_notebook(bufnr)
  return vim.api.nvim_buf_get_name(bufnr):match("%.ipynb$") ~= nil
end

--- True, with the reason notified, when `bufnr` shows an unreadable .ipynb as text.
local function refuse_raw_text(bufnr)
  if not vim.b[bufnr].ipynb_read_error then
    return false
  end
  vim.notify(
    "[ipynb-peek] this notebook could not be read and shows as plain text; fix the file and reload it",
    vim.log.levels.WARN
  )
  return true
end

--- True when `bufnr` is a notebook that gets a session of its own.
local function own_session(bufnr)
  return session.per_notebook and is_notebook(bufnr)
end

--- True while `sess` is active and its notebook buffer still exists.
local function is_live(sess)
  return sess:is_active() and vim.api.nvim_buf_is_valid(sess.bufnr)
end

--- File name of `sess`'s notebook while several sessions run, else nil, so
--- messages from one notebook alone read as they always did. A closed session
--- keeps the name it had when its close began.
local function notebook_name(sess)
  if not sess:is_current() then
    return sess.closed_name
  end
  if session.count() > 1 and vim.api.nvim_buf_is_valid(sess.bufnr) then
    return vim.fn.fnamemodify(vim.api.nvim_buf_get_name(sess.bufnr), ":t")
  end
end

local function labeled(sess, message)
  local name = notebook_name(sess)
  return "[ipynb-peek] " .. (name and (name .. ": ") or "") .. message
end

--- Notifies a message that comes from `sess`, named after its notebook.
local function say(sess, message, level)
  vim.notify(labeled(sess, message), level)
end

--- Port for `sess`: slot k takes `port + k - 1`, so a lone notebook keeps `port`.
local function slot_port(sess)
  local port = M.config.port
  if type(port) == "number" and port ~= 0 then
    return port + sess.slot - 1
  end
  return port
end

--- The first render of a session sends the queued runs after it: it sets the
--- kernel's working directory, and a render reaching the server after a run
--- resets the running cell.
local function schedule_render(sess, delay)
  sess.client:debounce("render", delay == nil and M.config.debounce_ms or delay, function()
    if not is_live(sess) then
      return
    end
    local bufnr = sess.bufnr
    local path = vim.api.nvim_buf_get_name(bufnr)
    local dir = vim.fn.fnamemodify(path, ":h")
    local content = ipynb.buffer_to_json(bufnr)
    sess.synced_cells = #cells.parse(bufnr)
    sess.client:request("render", { notebook = content, dir = dir, path = path }, function(decoded)
      if not decoded.ok then
        say(sess, "render error: " .. tostring(decoded.error), vim.log.levels.ERROR)
      end
    end)
    if not sess.rendered then
      sess.rendered = true
      local queued = sess.ready_queue
      sess.ready_queue = {}
      for _, fn in ipairs(queued) do
        fn(sess)
      end
    end
  end)
end

local function send_theme(sess)
  if not sess:is_active() then
    return
  end
  local lang = vim.bo[sess.bufnr].filetype
  local palette = theme.collect(M.config.theme_colors, lang ~= "" and lang or nil)
  sess.client:request("theme", palette, function(decoded)
    if not decoded.ok then
      say(sess, "theme error: " .. tostring(decoded.error), vim.log.levels.ERROR)
    end
  end)
end

vim.api.nvim_create_autocmd("ColorScheme", {
  group = aug,
  callback = function()
    if M.config.theme == "nvim" then
      -- scheduled so plugins that redefine their groups on ColorScheme go first
      vim.schedule(function()
        for _, sess in ipairs(session.list()) do
          send_theme(sess)
        end
      end)
    end
  end,
})

local function send_sync_payload(sess)
  if not is_live(sess) then
    return
  end
  local parsed, lines = cells.snapshot(sess.bufnr)
  local live_cells = {}
  for _, cell in ipairs(parsed) do
    table.insert(live_cells, {
      cell_type = cell.cell_type,
      source = cells.display_source_from_lines(lines, cell),
    })
  end
  -- the server moves its cell indices with this sync; reports that reach us
  -- before its cells_status may still name the old ones
  local remap = sess.synced_cells ~= nil and #parsed ~= sess.synced_cells and { cells = #parsed } or nil
  sess.synced_cells = #parsed
  if remap then
    table.insert(sess.remaps, remap)
  end
  sess.client:request("sync", { cells = live_cells }, function(decoded)
    -- the server answers after that cells_status; a sync that sent none
    -- leaves nothing to place the held reports by
    if remap and vim.tbl_contains(sess.remaps, remap) then
      while table.remove(sess.remaps, 1) ~= remap do
      end
      if #sess.remaps == 0 then
        sess.held = {}
      end
    end
    if not decoded.ok then
      say(sess, "sync error: " .. tostring(decoded.error), vim.log.levels.ERROR)
    end
  end)
end

--- Cancels any pending debounced sync and pushes the latest buffer immediately.
local function sync_now(sess)
  sess.client:cancel_key("sync")
  send_sync_payload(sess)
end

--- Syncs at once when cells were added or deleted since the last sync, as
--- indices sent or received meanwhile point at the wrong cells.
local function sync_if_moved(sess)
  if sess.synced_cells ~= nil and #cells.parse(sess.bufnr) ~= sess.synced_cells then
    sync_now(sess)
    return true
  end
  return false
end

local function schedule_sync(sess)
  sess.client:debounce("sync", M.config.sync_debounce_ms, function()
    send_sync_payload(sess)
  end)
end

--- Warns when `parsed` holds no cells; with `sess`, named after its notebook.
local function warn_if_unparseable(parsed, sess)
  if #parsed == 0 then
    local message = "found no `# %%` cells in this buffer"
    vim.notify(sess and labeled(sess, message) or "[ipynb-peek] " .. message, vim.log.levels.WARN)
    return true
  end
  return false
end

--- `bufnr`'s session when its server is ready, else nil with the reason notified.
local function require_session(bufnr)
  if refuse_raw_text(bufnr) then
    return nil
  end
  local sess = session.get(bufnr)
  if not sess then
    if session.count() == 0 then
      vim.notify(
        "[ipynb-peek] no notebook session is running - :IpynbPeekStart or :IpynbPeekOpen first",
        vim.log.levels.WARN
      )
    elseif own_session(bufnr) then
      vim.notify(
        "[ipynb-peek] no session is running for this notebook - :IpynbPeekStart or :IpynbPeekOpen first",
        vim.log.levels.WARN
      )
    else
      vim.notify(
        "[ipynb-peek] this command belongs to the notebook with the running session",
        vim.log.levels.WARN
      )
    end
    return nil
  end
  if not sess:is_active() then
    vim.notify("[ipynb-peek] server not ready", vim.log.levels.WARN)
    return nil
  end
  return sess
end

local start_session

--- Calls `fn(sess)` now when `bufnr`'s server is ready and has had its first
--- render, or queues it until then (starting the server first with
--- `start_on_run`). False when the request was refused, with the reason notified.
local function with_session(bufnr, fn)
  if refuse_raw_text(bufnr) then
    return false
  end
  local sess = session.get(bufnr)
  if session.owns(bufnr) and not sess.rendered then
    table.insert(sess.ready_queue, fn)
    return true
  end
  if not sess and M.config.start_on_run and (session.count() == 0 or own_session(bufnr)) then
    local started = start_session(bufnr)
    if not started then
      return false
    end
    vim.notify("[ipynb-peek] starting the kernel…", vim.log.levels.INFO)
    table.insert(started.ready_queue, fn)
    return true
  end
  sess = require_session(bufnr)
  if not sess then
    return false
  end
  fn(sess)
  return true
end

--- Moves to the cell after `index`. On the last cell `new_cell_on_advance`
--- appends an empty code cell first. The separator line goes in even after a
--- trailing blank, so the last cell's source stays as it was.
local function advance_from(win, bufnr, parsed, lines, index)
  if not cells.cell_after(parsed, index) then
    if not M.config.new_cell_on_advance or not vim.bo[bufnr].modifiable then
      return
    end
    if cells.source_from_lines(lines, parsed[index + 1]):match("^%s*$") then
      return
    end
    vim.api.nvim_buf_set_lines(bufnr, #lines, #lines, false, { "", "# %%", "" })
  end
  cells.jump_to_cell_in_window(win, bufnr, index + 1, 1, false)
end

-- marks the marker row of a cell whose run is queued, so the run follows the
-- cell through edits instead of keeping its index
local anchor_ns = vim.api.nvim_create_namespace("ipynb-peek-run")

--- The mark spans the row's line break, so deleting the row loses it and
--- retyping the marker does not.
local function anchor_cell(bufnr, cell)
  local row = cell.start_line - 1
  return vim.api.nvim_buf_set_extmark(bufnr, anchor_ns, row, 0, {
    end_row = row + 1,
    end_col = 0,
    invalidate = true,
    strict = false,
  })
end

local function drop_anchor(bufnr, anchor)
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_del_extmark(bufnr, anchor_ns, anchor)
  end
end

--- Index of the code cell queue entry `entry` runs, or nil once that cell is
--- deleted or no longer a code cell. An anchor lost to a rewrite of the whole
--- buffer (:e!, a formatter) moves to the cell at the entry's last index when
--- that cell still has the source the run was asked for.
local function entry_index(bufnr, entry)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, anchor_ns, entry.anchor, { details = true })
  local parsed, lines = cells.snapshot(bufnr)
  if mark[1] ~= nil and not mark[3].invalid then
    for pos, cell in ipairs(parsed) do
      if cell.start_line - 1 == mark[1] then
        if cell.cell_type ~= "code" then
          return nil
        end
        entry.index = pos - 1
        return entry.index
      end
    end
  end
  local cell = parsed[entry.index + 1]
  if not cell or cell.cell_type ~= "code" or cells.source_from_lines(lines, cell) ~= entry.source then
    return nil
  end
  drop_anchor(bufnr, entry.anchor)
  entry.anchor = anchor_cell(bufnr, cell)
  return entry.index
end

function M.run_cell(advance)
  local bufnr = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  local line = vim.api.nvim_win_get_cursor(win)[1]
  if refuse_raw_text(bufnr) then
    return
  end
  local parsed, lines = cells.snapshot(bufnr)
  local index, cell = cells.cell_index_at(parsed, line)
  -- stepping over a markdown or raw cell runs nothing, so it needs no server
  if advance and cell and cell.cell_type ~= "code" then
    advance_from(win, bufnr, parsed, lines, index)
    return
  end
  if warn_if_unparseable(parsed) then
    return
  end
  if index == nil then
    vim.notify("[ipynb-peek] cursor is not inside a cell", vim.log.levels.WARN)
    return
  end
  if cell.cell_type ~= "code" then
    vim.notify("[ipynb-peek] current cell is not a code cell", vim.log.levels.WARN)
    return
  end
  local source = cells.source_from_lines(lines, cell)
  -- an empty cell runs nothing and keeps no count, as in Jupyter
  if source:match("^%s*$") then
    if advance then
      advance_from(win, bufnr, parsed, lines, index)
    end
    return
  end
  local entry = { anchor = anchor_cell(bufnr, cell), index = index, source = source }
  local accepted = with_session(bufnr, function(sess)
    local current = entry_index(bufnr, entry)
    drop_anchor(bufnr, entry.anchor)
    if current == nil then
      say(sess, "run skipped: its cell was deleted", vim.log.levels.WARN)
      return
    end
    sync_if_moved(sess)
    sess.client:request("execute", { index = current, code = source }, function(decoded)
      if not decoded.ok then
        say(sess, "execute error: " .. tostring(decoded.error), vim.log.levels.ERROR)
      end
    end)
  end)
  if not accepted then
    drop_anchor(bufnr, entry.anchor)
  end
  if accepted and advance then
    advance_from(win, bufnr, parsed, lines, index)
  end
end

function M.run_cell_and_advance()
  M.run_cell(true)
end

local function first_code_cell_index(parsed)
  for pos, cell in ipairs(parsed) do
    if cell.cell_type == "code" then
      return pos - 1
    end
  end
  return nil
end

local function jump_cell(direction)
  local win = vim.api.nvim_get_current_win()
  local bufnr = vim.api.nvim_get_current_buf()
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local parsed = cells.parse(bufnr)
  if warn_if_unparseable(parsed) then
    return
  end
  local index = cells.cell_index_at(parsed, line)
  if index == nil then
    local first_idx = direction == "next" and first_code_cell_index(parsed) or nil
    if first_idx ~= nil then
      cells.jump_to_cell_in_window(win, bufnr, first_idx, 1, false)
    end
    return
  end

  local target_idx = index
  local remaining = vim.v.count1
  local delta = direction == "next" and 1 or -1
  while remaining > 0 do
    local stepped = direction == "next" and cells.cell_after(parsed, index)
      or cells.cell_before(parsed, index)
    if not stepped then
      break
    end
    index = index + delta
    if stepped.cell_type == "code" then
      target_idx = index
      remaining = remaining - 1
    end
  end
  cells.jump_to_cell_in_window(win, bufnr, target_idx, 1, false)
end

function M.jump_to_next_cell()
  jump_cell("next")
end

function M.jump_to_previous_cell()
  jump_cell("previous")
end

function M.jump_to_cell(target)
  local win = vim.api.nvim_get_current_win()
  local bufnr = vim.api.nvim_get_current_buf()
  local parsed = cells.parse(bufnr)
  if warn_if_unparseable(parsed) then
    return
  end

  local function land(raw)
    local number = tonumber(raw)
    if not number or number < 1 or number ~= math.floor(number) or not parsed[number] then
      vim.notify(
        "[ipynb-peek] no cell " .. tostring(raw) .. " - this notebook has " .. #parsed .. " cells",
        vim.log.levels.WARN
      )
      return
    end
    cells.jump_to_cell_in_window(win, bufnr, number - 1, 1, false)
  end

  if target ~= nil then
    land(target)
    return
  end
  if vim.v.count > 0 then
    land(vim.v.count)
    return
  end

  vim.ui.input({ prompt = "ipynb-peek: jump to cell # " }, function(input)
    if input ~= nil and input ~= "" then
      land(input)
    end
  end)
end

local function drop_chain(sess)
  for _, entry in ipairs(sess.run.queue) do
    drop_anchor(sess.bufnr, entry.anchor)
  end
  sess.run.queue = {}
end

local function cancel_run_all(sess, message)
  local run = sess.run
  local had_waiters = next(run.waiters) ~= nil
  run.generation = run.generation + 1
  run.waiters = {}
  drop_chain(sess)
  if had_waiters and message then
    local text = labeled(sess, "run canceled: " .. message)
    vim.schedule(function()
      vim.notify(text, vim.log.levels.WARN)
    end)
  end
end

--- Anchors the code cells at `indices` with the source each has now; each
--- one's index is read again when its turn comes.
local function build_exec_queue(bufnr, indices)
  local parsed, lines = cells.snapshot(bufnr)
  local queue = {}
  for _, idx in ipairs(indices) do
    local cell = parsed[idx + 1]
    local source = cell and cell.cell_type == "code" and cells.source_from_lines(lines, cell)
    if source and not source:match("^%s*$") then
      table.insert(queue, { anchor = anchor_cell(bufnr, cell), index = idx, source = source })
    end
  end
  return queue
end

local function step_queue(sess, queue, position, generation, label)
  local run = sess.run
  if generation ~= run.generation or not sess:is_current() then
    return
  end
  local entry = queue[position]
  if not entry then
    drop_chain(sess)
    return
  end
  local index = entry_index(sess.bufnr, entry)
  if index == nil then
    -- deleted since the run was asked for
    step_queue(sess, queue, position + 1, generation, label)
    return
  end

  local waiter = { label = label }
  waiter.done = function(status_info)
    if generation ~= run.generation then
      return
    end
    if status_info.aborted then
      say(sess, label .. " stopped: the kernel did not run cell " .. (status_info.index + 1), vim.log.levels.WARN)
      drop_chain(sess)
      return
    end
    if status_info.has_error then
      say(sess, label .. " stopped: cell " .. (status_info.index + 1) .. " errored", vim.log.levels.WARN)
      drop_chain(sess)
      return
    end
    step_queue(sess, queue, position + 1, generation, label)
  end
  run.waiters[entry] = waiter

  sync_if_moved(sess)
  sess.client:request("execute", { index = index, code = entry.source }, function(decoded)
    if decoded.ok then
      waiter.sent = true
      return
    end
    if generation == run.generation then
      run.waiters[entry] = nil
      drop_chain(sess)
    end
    say(sess, "execute error: " .. tostring(decoded.error), vim.log.levels.ERROR)
  end)
end

local function start_chain(sess, queue, label)
  if not sess:is_current() then
    return
  end
  if #queue == 0 then
    vim.notify("[ipynb-peek] " .. label .. ": no code cells to run", vim.log.levels.INFO)
    return
  end
  local run = sess.run
  run.generation = run.generation + 1
  run.waiters = {}
  drop_chain(sess)
  run.queue = queue
  step_queue(sess, queue, 1, run.generation, label)
end

local function run_indices(sess, indices, label)
  if sess:is_current() then
    start_chain(sess, build_exec_queue(sess.bufnr, indices), label)
  end
end

local function stop_lost_chain(sess, waiter)
  say(sess, waiter.label .. " stopped: its running cell was deleted or replaced", vim.log.levels.WARN)
  cancel_run_all(sess)
end

--- Hands an idle report to the chain waiter of the cell now at its index.
local function settle_waiter(sess, status_info)
  for entry, waiter in pairs(sess.run.waiters) do
    local index = entry_index(sess.bufnr, entry)
    if index == nil then
      stop_lost_chain(sess, waiter)
      return
    end
    if index == status_info.index then
      sess.run.waiters[entry] = nil
      waiter.done(status_info)
      return
    end
  end
end

--- The server reports every cell after each sync, under the new indices. A
--- waiter whose cell finished while its index moved settles here, and one
--- whose cell was deleted ends the chain.
local function settle_waiter_from_all(sess, list)
  for entry, waiter in pairs(sess.run.waiters) do
    if waiter.sent then
      local index = entry_index(sess.bufnr, entry)
      if index == nil then
        stop_lost_chain(sess, waiter)
        return
      end
      for _, info in ipairs(list) do
        if type(info) == "table" and info.index == index and info.status == "idle" then
          sess.run.waiters[entry] = nil
          waiter.done(info)
          return
        end
      end
    end
  end
end

function M.run_all()
  local bufnr = vim.api.nvim_get_current_buf()
  if refuse_raw_text(bufnr) then
    return
  end
  local parsed = cells.parse(bufnr)
  if warn_if_unparseable(parsed) then
    return
  end
  local indices = {}
  for position, cell in ipairs(parsed) do
    if cell.cell_type == "code" and not vim.tbl_contains(cell.tags or {}, "skip-run-all") then
      table.insert(indices, position - 1)
    end
  end
  local queue = build_exec_queue(bufnr, indices)
  local accepted = with_session(bufnr, function(sess)
    start_chain(sess, queue, "run all")
  end)
  if not accepted then
    for _, entry in ipairs(queue) do
      drop_anchor(bufnr, entry.anchor)
    end
  end
end

local function current_code_cell_index(bufnr)
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local parsed = cells.parse(bufnr)
  if warn_if_unparseable(parsed) then
    return nil
  end
  local index, cell = cells.cell_index_at(parsed, line)
  if index == nil then
    vim.notify("[ipynb-peek] cursor is not inside a cell", vim.log.levels.WARN)
    return nil
  end
  if cell.cell_type ~= "code" then
    vim.notify("[ipynb-peek] current cell is not a code cell", vim.log.levels.WARN)
    return nil
  end
  return index
end

local function run_dag_slice(kind, label)
  local bufnr = vim.api.nvim_get_current_buf()
  local index = current_code_cell_index(bufnr)
  if index == nil then
    return
  end
  with_session(bufnr, function(sess)
    sync_now(sess)
    sess.client:request("dag_query", { kind = kind, index = index }, function(decoded)
      if not decoded.ok then
        vim.notify("[ipynb-peek] " .. label .. ": " .. tostring(decoded.error), vim.log.levels.ERROR)
        return
      end
      run_indices(sess, decoded.indices or {}, label)
    end)
  end)
end

function M.run_affected()
  run_dag_slice("affected", "run affected")
end

function M.run_slice()
  run_dag_slice("upstream", "run slice")
end

local function sorted_numeric_keys(tbl)
  local keys = {}
  for k in pairs(tbl or {}) do
    local n = tonumber(k)
    if n ~= nil then
      table.insert(keys, { key = k, num = n })
    end
  end
  table.sort(keys, function(a, b)
    return a.num < b.num
  end)
  return keys
end

local function append_dep_section(lines, row_targets, heading, arrow, map)
  table.insert(lines, "")
  table.insert(lines, heading)
  local entries = sorted_numeric_keys(map)
  if #entries == 0 then
    table.insert(lines, "  (none)")
    return
  end
  for _, entry in ipairs(entries) do
    local syms = table.concat(map[entry.key] or {}, ", ")
    table.insert(lines, string.format("  %s #%d  (%s)", arrow, entry.num + 1, syms))
    row_targets[#lines] = entry.num
  end
end

local function format_deps_lines(index, decoded)
  local lines, row_targets = {}, {}
  local defs = decoded.defs or {}
  local reads = decoded.reads or {}
  local muts = decoded.mutations or {}

  table.insert(lines, string.format("Cell #%d dataflow", index + 1))
  row_targets[1] = index
  table.insert(lines, "  Defines  : " .. (#defs > 0 and table.concat(defs, ", ") or "(none)"))
  table.insert(lines, "  Reads    : " .. (#reads > 0 and table.concat(reads, ", ") or "(none)"))
  if #muts > 0 then
    table.insert(lines, "  Mutates  : " .. table.concat(muts, ", "))
  end
  append_dep_section(
    lines,
    row_targets,
    "Upstream producers (<CR> to jump):",
    "←",
    decoded.upstream
  )
  append_dep_section(
    lines,
    row_targets,
    "Downstream consumers (<CR> to jump):",
    "→",
    decoded.downstream
  )
  return lines, row_targets
end

function M.deps()
  local bufnr = vim.api.nvim_get_current_buf()
  local sess = require_session(bufnr)
  if not sess then
    return
  end
  local origin = vim.api.nvim_get_current_win()
  local index = current_code_cell_index(bufnr)
  if index == nil then
    return
  end
  sync_now(sess)
  sess.client:request("dag_query", { kind = "deps", index = index }, function(decoded)
    if not decoded.ok then
      vim.notify("[ipynb-peek] deps: " .. tostring(decoded.error), vim.log.levels.ERROR)
      return
    end
    local lines, row_targets = format_deps_lines(index, decoded)
    float.open({
      title = string.format("Cell #%d Dependencies", index + 1),
      lines = lines,
      on_select = function(selected)
        local target_idx = row_targets[selected]
        if target_idx ~= nil then
          cells.jump_to_cell_in_window(origin, bufnr, target_idx, 1, true)
        end
      end,
    })
  end)
end

function M.audit()
  local bufnr = vim.api.nvim_get_current_buf()
  local sess = require_session(bufnr)
  if not sess then
    return
  end
  local origin = vim.api.nvim_get_current_win()
  sync_now(sess)
  sess.client:request("dag_query", { kind = "audit" }, function(decoded)
    if not decoded.ok then
      vim.notify("[ipynb-peek] audit: " .. tostring(decoded.error), vim.log.levels.ERROR)
      return
    end
    local issues = decoded.issues or {}
    if #issues == 0 then
      vim.notify("[ipynb-peek] audit clean: no reproducibility issues found", vim.log.levels.INFO)
      return
    end
    local lines = {}
    for _, issue in ipairs(issues) do
      local kind = tostring(issue.kind or "issue")
      local msg = tostring(issue.message or "")
      table.insert(lines, string.format("[%s] %s", kind, msg))
    end
    float.open({
      title = "Notebook Audit",
      lines = lines,
      on_select = function(selected)
        local issue = issues[selected]
        if issue and type(issue.cell) == "number" then
          cells.jump_to_cell_in_window(origin, bufnr, issue.cell, 1, true)
        end
      end,
    })
  end)
end

--- Shows the output block of the current notebook "on", "off" or, with
--- "toggle" or nil, the other way.
function M.set_output(mode)
  output.set(vim.api.nvim_get_current_buf(), mode)
end

function M.open_output()
  output.open(vim.api.nvim_get_current_buf(), vim.api.nvim_win_get_cursor(0)[1])
end

function M.outline()
  require("ipynb-peek.outline").open()
end

function M.variables()
  local sess = require_session(vim.api.nvim_get_current_buf())
  if not sess then
    return
  end
  vim.notify("[ipynb-peek] reading kernel variables…", vim.log.levels.INFO)
  sess.client:request("variables", nil, function(decoded)
    if not decoded.ok then
      local message = tostring(decoded.error)
      local busy = message:find("kernel is busy", 1, true)
      vim.notify("[ipynb-peek] variables: " .. message, busy and vim.log.levels.WARN or vim.log.levels.ERROR)
      return
    end
    require("ipynb-peek.variables").show(decoded.variables or {})
  end)
end

function M.select_kernel()
  local sess = require_session(vim.api.nvim_get_current_buf())
  if not sess then
    return
  end
  sess.client:request("kernels", nil, function(decoded)
    if not decoded.ok then
      vim.notify("[ipynb-peek] kernels: " .. tostring(decoded.error), vim.log.levels.ERROR)
      return
    end
    local kernels = decoded.kernels or {}
    vim.ui.select(kernels, {
      prompt = "Jupyter kernel",
      format_item = function(kernel)
        local cur = kernel.name == decoded.current and "  (current)" or ""
        return string.format("%s  [%s]%s", kernel.display_name, kernel.name, cur)
      end,
    }, function(choice)
      if not choice or choice.name == decoded.current then
        return
      end
      cancel_run_all(sess, "kernel was changed")
      sess.client:request("select_kernel", { name = choice.name }, function(result)
        if result.ok then
          vim.notify("[ipynb-peek] kernel set to " .. choice.name, vim.log.levels.INFO)
        else
          vim.notify("[ipynb-peek] " .. tostring(result.error), vim.log.levels.ERROR)
        end
      end)
    end)
  end)
end

function M.export(kind, path)
  local sess = require_session(vim.api.nvim_get_current_buf())
  if not sess then
    return
  end
  if kind == "pdf" then
    sess.client:request("print", nil, function(decoded)
      if not decoded.ok then
        vim.notify("[ipynb-peek] " .. tostring(decoded.error), vim.log.levels.ERROR)
      end
    end)
    return
  end
  if kind ~= "html" and kind ~= "report" then
    vim.notify("[ipynb-peek] export kind must be html, report or pdf", vim.log.levels.ERROR)
    return
  end
  sess.client:request("export", { mode = kind, path = path }, function(decoded)
    if decoded.ok then
      vim.notify("[ipynb-peek] exported " .. decoded.path, vim.log.levels.INFO)
    else
      vim.notify("[ipynb-peek] export failed: " .. tostring(decoded.error), vim.log.levels.ERROR)
    end
  end)
end

function M.restart_kernel()
  local sess = require_session(vim.api.nvim_get_current_buf())
  if not sess then
    return
  end
  cancel_run_all(sess, "kernel was restarted")
  sess.client:request("restart", nil, function(decoded)
    if not decoded.ok then
      vim.notify("[ipynb-peek] restart error: " .. tostring(decoded.error), vim.log.levels.ERROR)
      return
    end
    local message = "kernel restarted"
    if decoded.started == false then
      message = "kernel stopped; it starts on the next run (" .. tostring(decoded.error) .. ")"
    end
    local cut = {}
    for _, index in ipairs(type(decoded.stopped) == "table" and decoded.stopped or {}) do
      table.insert(cut, tostring(index + 1))
    end
    if #cut > 0 then
      message = message .. "; cell " .. table.concat(cut, ", ") .. " did not complete"
    end
    local quiet = decoded.started ~= false and #cut == 0
    vim.notify("[ipynb-peek] " .. message, quiet and vim.log.levels.INFO or vim.log.levels.WARN)
  end)
end

function M.interrupt_kernel()
  local sess = require_session(vim.api.nvim_get_current_buf())
  if not sess then
    return
  end
  sess.client:request("interrupt", nil, function(decoded)
    if not decoded.ok then
      vim.notify("[ipynb-peek] interrupt error: " .. tostring(decoded.error), vim.log.levels.ERROR)
    end
  end)
end

local status_ns = vim.api.nvim_create_namespace("ipynb-peek-status")

local function apply_cell_status(sess, status_info, parsed)
  if not M.config.inline_status or type(status_info) ~= "table" then
    return
  end
  local bufnr = sess.bufnr
  if type(bufnr) ~= "number" or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local idx = status_info.index
  if type(idx) ~= "number" then
    return
  end
  parsed = parsed or cells.parse(bufnr)
  local cell = parsed[idx + 1]
  if not cell then
    return
  end

  local stale_info = sess.runtime.stale[idx]
  local icon = status.icon_for(status_info, stale_info)
  if not icon then
    vim.api.nvim_buf_del_extmark(bufnr, status_ns, idx + 1)
    return
  end

  local virt = status.virt_text_for(status_info, stale_info)
  local is_stale_hl = stale_info and not status_info.has_error and status_info.status ~= "busy"
  vim.api.nvim_buf_set_extmark(bufnr, status_ns, cell.start_line - 1, 0, {
    id = idx + 1,
    sign_text = icon.sign_text,
    sign_hl_group = icon.hl_group,
    virt_text = virt ~= "" and { { virt, is_stale_hl and "DiagnosticWarn" or "Comment" } } or nil,
    -- the label takes the line's background, so a tinted line stays tinted under it
    hl_mode = "combine",
  })
end

local function apply_cells_status(sess, cells_status)
  local bufnr = sess.bufnr
  if not M.config.inline_status or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  vim.api.nvim_buf_clear_namespace(bufnr, status_ns, 0, -1)
  local parsed = cells.parse(bufnr)
  local seen = {}
  for _, status_info in ipairs(type(cells_status) == "table" and cells_status or {}) do
    if type(status_info) == "table" and type(status_info.index) == "number" then
      seen[status_info.index] = true
      apply_cell_status(sess, status_info, parsed)
    end
  end
  for idx in pairs(sess.runtime.stale) do
    if not seen[idx] then
      apply_cell_status(sess, sess.runtime.cells[idx] or { index = idx, status = "idle" }, parsed)
    end
  end
end

local function refresh_all_statuses(sess)
  local list = {}
  for _, info in pairs(sess.runtime.cells) do
    table.insert(list, info)
  end
  apply_cells_status(sess, list)
end

local function open_file_at(path, line)
  if type(path) ~= "string" or vim.fn.filereadable(path) ~= 1 then
    vim.notify("[ipynb-peek] can't open " .. tostring(path), vim.log.levels.WARN)
    return
  end
  vim.cmd("split " .. vim.fn.fnameescape(path))
  if type(line) == "number" then
    pcall(vim.api.nvim_win_set_cursor, 0, { math.max(1, line), 0 })
    vim.cmd("normal! zz")
  end
end

--- Cursor position in `win` for the preview, and a key that tells repeats apart.
local function cursor_fields(bufnr, win)
  local row = vim.api.nvim_win_get_cursor(win)[1]
  local index, line, lines = cells.line_in_cell(cells.parse(bufnr), row)
  if index == nil then
    return nil
  end
  local mode = sync_mode()
  if mode == "off" then
    return { index = index }, tostring(index)
  end
  local view = vim.api.nvim_win_call(win, function()
    return { vim.fn.winline(), vim.fn.winheight(0) }
  end)
  -- middle of the cursor row as a fraction of the window height
  local ratio = math.floor((view[1] - 0.5) / view[2] * 1000 + 0.5) / 1000
  local fields = { index = index, line = line, lines = lines, ratio = ratio }
  fields.follow = mode == "both" or nil
  return fields, table.concat({ index, line, lines, ratio }, ":")
end

--- `from = "preview"` marks a move the preview asked for: the page marks the line
--- but does not scroll back at the reader. `from = "click"` confirms a click and goes
--- out even when the cursor was already there.
local function send_cursor(sess, win, from)
  local fields, position = cursor_fields(sess.bufnr, win)
  if not fields or (position == sess.last_cursor and from ~= "click") then
    return
  end
  sess.last_cursor = position
  fields.from = from
  sess.client:request("cursor", fields)
end

--- The current window if it shows the notebook, else the first one that does.
local function notebook_win(bufnr)
  local win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_buf(win) == bufnr then
    return win
  end
  win = vim.fn.bufwinid(bufnr)
  return win ~= -1 and win or nil
end

local function follow_preview(sess, decoded)
  local bufnr = sess.bufnr
  local mode = vim.api.nvim_get_mode()
  if sync_mode() ~= "both" or mode.mode ~= "n" or mode.blocking or type(decoded.index) ~= "number" then
    return
  end
  local win = notebook_win(bufnr)
  if not win or not cells.place_line(win, bufnr, decoded.index, decoded.line, decoded.tail, decoded.ratio) then
    return
  end
  local click = decoded.source == "click"
  if click and vim.api.nvim_get_current_win() ~= win then
    vim.api.nvim_set_current_win(win)
  end
  send_cursor(sess, win, click and "click" or "preview")
end

--- The given window, or when it floats (hover, picker, terminal) the first one in
--- the tabpage that does not.
local function normal_win(win)
  if vim.api.nvim_win_get_config(win).relative == "" then
    return win
  end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(w).relative == "" then
      return w
    end
  end
end

--- A double click in the preview with line_sync = "both": the notebook window becomes
--- current, from another tabpage too, with the cursor on the clicked line as a click
--- places it, then IpynbPeekFocus lets the user's config raise the terminal. An
--- insert begun in another buffer ends there instead of moving into the notebook.
--- A notebook on no window opens in the current one, or in a normal one when the
--- current one floats. On the command line, at a prompt or with an operator
--- pending nothing moves, and the event still fires.
local function focus_preview(sess, decoded)
  local bufnr = sess.bufnr
  local row = cells.line_row(bufnr, decoded.index, decoded.line, decoded.tail)
  if sync_mode() ~= "both" or not row then
    return
  end
  local mode = vim.api.nvim_get_mode()
  -- a pending operator would take its motion in the notebook
  if not mode.blocking and not mode.mode:match("^[cr]") and not mode.mode:match("^no") then
    local cur = vim.api.nvim_get_current_win()
    local win = notebook_win(bufnr) or vim.fn.win_findbuf(bufnr)[1]
    if win ~= cur and mode.mode:match("^[iR]") then
      vim.cmd.stopinsert()
    end
    if not win then
      win = normal_win(cur)
      -- 'winfixbuf' or the cmdline window can refuse the switch
      if win and not pcall(vim.api.nvim_win_set_buf, win, bufnr) then
        win = nil
      end
    end
    if win and win ~= cur then
      pcall(vim.api.nvim_set_current_win, win)
    end
    if win and cells.place_line(win, bufnr, decoded.index, decoded.line, decoded.tail, decoded.ratio) then
      send_cursor(sess, win, "click")
    end
  end
  vim.api.nvim_exec_autocmds("User", {
    pattern = "IpynbPeekFocus",
    modeline = false,
    data = { bufnr = bufnr, cell = decoded.index + 1, line = row },
  })
end

--- Asks for the kernel's input() or getpass here, as the preview does. The server
--- takes the first answer from either side and drops the other. A canceled prompt
--- answers "", as Jupyter frontends do, so the cell goes on.
local function ask_input(sess, request)
  sess.input_request = request
  if sess.input_prompt_open then
    return
  end
  sess.input_prompt_open = true
  local function answer(value)
    sess.input_prompt_open = false
    if not sess:is_current() then
      return
    end
    if sess.input_request == request then
      sess.input_request = nil
      sess.client:request("input", { value = value or "", request = request.request })
      return
    end
    if value ~= nil then
      say(sess, "input was answered elsewhere; this answer was not sent", vim.log.levels.WARN)
    end
    if sess.input_request then
      ask_input(sess, sess.input_request)
    end
  end
  local prompt = type(request.prompt) == "string" and request.prompt or ""
  if request.password then
    local ok, value = pcall(vim.fn.inputsecret, prompt)
    answer(ok and value or nil)
  else
    vim.ui.input({ prompt = prompt }, answer)
  end
end

local function take_cell_status(sess, decoded)
  local was_busy = sess.runtime:is_busy(decoded.index)
  sess.runtime:set_cell(decoded)
  apply_cell_status(sess, decoded)
  if sess.runtime:is_busy(decoded.index) ~= was_busy then
    output.running_changed(sess.bufnr)
  end
  if decoded.status == "idle" then
    settle_waiter(sess, decoded)
  end
end

--- Index of the cell a held report belongs to: the one `list` gives its
--- execution count, else its own.
local function held_index(report, list)
  local count, found = report.execution_count, nil
  for _, info in ipairs(type(count) == "number" and list or {}) do
    if type(info) == "table" and info.execution_count == count then
      if info.index == report.index then
        return report.index
      end
      found = found == nil and info.index or false
    end
  end
  return found or report.index
end

--- Applies the reports held while the server moved its cell indices, now that
--- `list`, its statuses after the move, has come. A held status that ended a
--- run `list` still shows busy came after the list was taken.
local function release_held(sess, list)
  local held, last = sess.held, {}
  sess.held = {}
  for _, report in ipairs(held) do
    report.index = held_index(report, list)
    if report.type == "cell_outputs" then
      ipynb.update_cell_outputs(sess.bufnr, report.index, report.execution_count, report.outputs)
    elseif type(report.index) == "number" then
      last[report.index] = report
    end
  end
  for _, info in ipairs(list) do
    local report = type(info) == "table" and last[info.index]
    if
      report
      and report.status == "idle"
      and info.status == "busy"
      and report.execution_count == info.execution_count
    then
      take_cell_status(sess, report)
    end
  end
end

local function handle_event(sess, decoded)
  local bufnr = sess.bufnr
  if type(decoded) ~= "table" or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local etype = decoded.type
  if etype == "jump_cell_line" then
    cells.jump_to_cell_in_window(notebook_win(bufnr), bufnr, decoded.cell_index, decoded.line_offset, true)
  elseif etype == "preview_line" and decoded.source == "focus" then
    focus_preview(sess, decoded)
  elseif etype == "preview_line" then
    follow_preview(sess, decoded)
  elseif etype == "goto_cell" then
    cells.jump_to_cell_in_window(notebook_win(bufnr), bufnr, decoded.index, 1, true)
  elseif etype == "open_file" then
    open_file_at(decoded.path, decoded.line)
  elseif etype == "kernel" then
    sess.runtime:set_kernel(decoded)
  elseif (etype == "cell_outputs" or etype == "cell_status") and (sync_if_moved(sess) or #sess.remaps > 0) then
    -- held: its index may be from before the server's remap
    table.insert(sess.held, decoded)
  elseif etype == "cell_outputs" then
    ipynb.update_cell_outputs(bufnr, decoded.index, decoded.execution_count, decoded.outputs)
  elseif etype == "dag_status" then
    sess.runtime:set_stale(decoded.stale or {})
    refresh_all_statuses(sess)
  elseif etype == "cell_status" and type(decoded.index) == "number" then
    take_cell_status(sess, decoded)
  elseif etype == "cells_status" and type(decoded.cells) == "table" then
    sess.runtime:set_all(decoded.cells)
    apply_cells_status(sess, decoded.cells)
    output.running_changed(bufnr)
    -- the remapping sync's own list: reports after it carry the new indices
    if sess.remaps[1] and sess.remaps[1].cells == #decoded.cells then
      table.remove(sess.remaps, 1)
      if #sess.remaps == 0 then
        release_held(sess, decoded.cells)
      end
    end
    settle_waiter_from_all(sess, decoded.cells)
  elseif etype == "input_request" then
    ask_input(sess, decoded)
  elseif etype == "input_done" then
    if sess.input_request and sess.input_request.request == decoded.request then
      sess.input_request = nil
    end
  end
end

local function stop_startup_timer(sess)
  local timer = sess.startup_timer
  sess.startup_timer = nil
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

--- Tears `sess` down: queued runs, timers, server, preview window and the
--- signs and autocmds on its buffer. A session that is already gone is left alone.
local function close_session(sess)
  if not sess:is_current() then
    return
  end
  -- messages that land after the close still name the notebook
  sess.closed_name = notebook_name(sess)
  sess.ready_queue = {}
  sess.preview_on_ready = false
  cancel_run_all(sess)
  stop_startup_timer(sess)
  sess.client:cancel_all()
  sess.server:stop()
  browser.close(sess.slot)
  local bufnr = sess:finish()
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_clear_autocmds({ group = aug, buffer = bufnr })
    vim.api.nvim_buf_clear_namespace(bufnr, status_ns, 0, -1)
    vim.api.nvim_buf_clear_namespace(bufnr, anchor_ns, 0, -1)
  end
  cells.invalidate(bufnr)
  output.running_changed(bufnr)
end

function close_all()
  local errors = {}
  for _, sess in ipairs(session.list()) do
    local ok, err = pcall(close_session, sess)
    if not ok then
      table.insert(errors, tostring(err))
    end
  end
  if #errors > 0 then
    vim.notify("[ipynb-peek] closing a session failed: " .. table.concat(errors, "; "), vim.log.levels.ERROR)
  end
end

local KEYMAP_ACTIONS = {
  open = {
    fn = function()
      M.open()
    end,
    desc = "ipynb-peek: open preview",
  },
  start = {
    fn = function()
      M.start()
    end,
    desc = "ipynb-peek: start kernel session without preview",
  },
  close = {
    fn = function()
      M.close()
    end,
    desc = "ipynb-peek: stop kernel session and close preview",
  },
  run_cell = { fn = M.run_cell, desc = "ipynb-peek: run cell" },
  run_cell_advance = { fn = M.run_cell_and_advance, desc = "ipynb-peek: run cell and advance" },
  run_all = { fn = M.run_all, desc = "ipynb-peek: run all cells" },
  run_affected = { fn = M.run_affected, desc = "ipynb-peek: run affected downstream cells" },
  run_slice = { fn = M.run_slice, desc = "ipynb-peek: run minimal upstream slice" },
  deps = { fn = M.deps, desc = "ipynb-peek: inspect cell dependencies" },
  audit = { fn = M.audit, desc = "ipynb-peek: audit notebook reproducibility" },
  restart_kernel = { fn = M.restart_kernel, desc = "ipynb-peek: restart kernel" },
  interrupt_kernel = { fn = M.interrupt_kernel, desc = "ipynb-peek: interrupt kernel" },
  next_cell = { fn = M.jump_to_next_cell, desc = "ipynb-peek: jump to next code cell" },
  prev_cell = { fn = M.jump_to_previous_cell, desc = "ipynb-peek: jump to previous code cell" },
  goto_cell = { fn = M.jump_to_cell, desc = "ipynb-peek: jump to cell number" },
  toggle_output = {
    fn = function()
      M.set_output("toggle")
    end,
    desc = "ipynb-peek: toggle cell outputs",
  },
  open_output = { fn = M.open_output, desc = "ipynb-peek: open full cell output" },
}

local function apply_keymaps(bufnr)
  for key, action in pairs(KEYMAP_ACTIONS) do
    local lhs = M.config.keymaps[key]
    if lhs then
      vim.keymap.set("n", lhs, action.fn, { buffer = bufnr, desc = action.desc })
    end
  end
  if M.config.text_objects ~= false then
    textobjects.apply(bufnr, M.config.text_objects)
  end
end

vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter" }, {
  group = aug,
  pattern = "*.ipynb",
  callback = function(args)
    apply_keymaps(args.buf)
    local sess = session.get(args.buf)
    if sess then
      session.touch(sess)
    end
  end,
})

local function register_session_autocmds(sess)
  local bufnr = sess.bufnr
  vim.api.nvim_clear_autocmds({ group = aug, buffer = bufnr })
  local line_sync = sync_mode() ~= "off"
  -- line sync sends while the cursor moves; cell sync waits for it to settle
  local schedule = line_sync and sess.client.throttle or sess.client.debounce

  local function send_cursor_update()
    schedule(sess.client, "cursor", M.config.cursor_debounce_ms, function()
      if not is_live(sess) or vim.api.nvim_get_current_buf() ~= bufnr then
        return
      end
      send_cursor(sess, vim.api.nvim_get_current_win())
    end)
  end

  vim.api.nvim_create_autocmd("BufWritePost", {
    group = aug,
    buffer = bufnr,
    callback = function()
      sync_now(sess)
    end,
  })
  local moved = line_sync and { "CursorMoved", "CursorMovedI", "WinScrolled" } or "CursorMoved"
  vim.api.nvim_create_autocmd(moved, {
    group = aug,
    buffer = bufnr,
    callback = send_cursor_update,
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = aug,
    buffer = bufnr,
    callback = function()
      if not sync_if_moved(sess) then
        schedule_sync(sess)
      end
    end,
  })
  vim.api.nvim_create_autocmd("InsertEnter", {
    group = aug,
    buffer = bufnr,
    callback = function()
      local _, cell = cells.cell_index_at(cells.parse(bufnr), vim.api.nvim_win_get_cursor(0)[1])
      if cell and not cell.editable then
        vim.cmd("stopinsert")
        vim.notify(
          "[ipynb-peek] this cell is marked read-only (editable: false)",
          vim.log.levels.WARN
        )
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
    group = aug,
    buffer = bufnr,
    callback = function()
      close_session(sess)
    end,
  })
end

--- Starts the server for `bufnr`; the kernel follows on the first run. Returns
--- the new Session, or nil when nothing was started, plus "same-buffer" or
--- "other-buffer" when a session already exists.
function start_session(bufnr)
  if not is_notebook(bufnr) then
    vim.notify("[ipynb-peek] the current buffer is not an .ipynb notebook", vim.log.levels.ERROR)
    return nil
  end
  local sess, reason = session.begin(bufnr)
  if not sess then
    return nil, reason
  end
  sess.server = server.new()
  sess.client = client.new(sess.server)

  local function fail_open(message)
    -- named before the close, while this session still counts
    local text = labeled(sess, message)
    sess:fail(message)
    close_session(sess)
    vim.notify(text, vim.log.levels.ERROR)
  end

  local function on_ready()
    if not sess:activate() then
      return
    end
    stop_startup_timer(sess)
    if M.config.theme == "nvim" then
      send_theme(sess)
    end
    if sess.preview_on_ready then
      sess.preview_on_ready = false
      sess.preview_open = true
      browser.open(sess.server.url, M.config.browser, M.config, sess.slot)
    end
    -- a notebook readied behind another buffer says which one it is
    warn_if_unparseable(cells.parse(bufnr), vim.api.nvim_get_current_buf() ~= bufnr and sess or nil)
    schedule_render(sess, 0)
    -- with line sync the page lands on the cursor line before the cursor first moves
    if sync_mode() ~= "off" and vim.api.nvim_get_current_buf() == bufnr then
      send_cursor(sess, vim.api.nvim_get_current_win())
    end
  end

  local started = sess.server:start({
    server_script = M.config.server_script,
    python = M.config.python,
    preview_html = M.config.preview_html,
    line_sync = sync_mode() ~= "off",
    preview_apps = M.config.preview_apps,
    live_outputs = M.config.output.enable,
    port = slot_port(sess),
    label = function()
      return notebook_name(sess)
    end,
    on_ready = on_ready,
    on_event = function(event)
      if sess:is_current() then
        handle_event(sess, event)
      end
    end,
    on_exit = function()
      if not sess:is_current() then
        return
      end
      if sess:is_active() then
        sess:fail(sess.server.error)
        close_session(sess)
      else
        fail_open(sess.server.error)
      end
    end,
  })
  if started == false then
    fail_open(tostring(sess.server.error))
    return nil
  end

  local timer = uv.new_timer()
  sess.startup_timer = timer
  timer:start(M.config.startup_timeout_ms, 0, function()
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
    if sess.startup_timer == timer then
      sess.startup_timer = nil
    end
    vim.schedule(function()
      if sess:is_current() and not sess:is_active() then
        fail_open("server timed out after " .. M.config.startup_timeout_ms .. "ms")
      end
    end)
  end)

  register_session_autocmds(sess)
  apply_keymaps(bufnr)
  return sess
end

--- Opens the notebook's preview, starting its session first when it has none.
function M.open()
  local bufnr = vim.api.nvim_get_current_buf()
  if refuse_raw_text(bufnr) then
    return
  end
  if session.owns(bufnr) then
    local sess = session.get(bufnr)
    if sess.preview_on_ready or (sess.preview_open and M.config.browser ~= "app") then
      vim.notify(
        "[ipynb-peek] preview already open for this notebook - :IpynbPeekClose first",
        vim.log.levels.WARN
      )
    elseif sess:is_active() then
      -- with browser = "app" this brings back a closed preview window
      sess.preview_open = true
      browser.open(sess.server.url, M.config.browser, M.config, sess.slot)
    else
      sess.preview_on_ready = true
    end
    return
  end
  local sess, reason = start_session(bufnr)
  if sess then
    sess.preview_on_ready = true
  elseif reason == "other-buffer" then
    vim.notify(
      "[ipynb-peek] a preview is already open for another notebook - :IpynbPeekClose first",
      vim.log.levels.ERROR
    )
  end
end

--- Starts the session without a preview; M.open() adds one later.
function M.start()
  local bufnr = vim.api.nvim_get_current_buf()
  if refuse_raw_text(bufnr) then
    return
  end
  if session.owns(bufnr) then
    vim.notify("[ipynb-peek] the session for this notebook is already running", vim.log.levels.INFO)
    return
  end
  local sess, reason = start_session(bufnr)
  if sess then
    vim.notify("[ipynb-peek] starting the session…", vim.log.levels.INFO)
  elseif reason == "other-buffer" then
    vim.notify(
      "[ipynb-peek] a session is already running for another notebook - :IpynbPeekClose first",
      vim.log.levels.ERROR
    )
  end
end

--- Closes the current notebook's session. Elsewhere, or with one session for
--- all notebooks, it closes the only one running.
function M.close()
  local bufnr = vim.api.nvim_get_current_buf()
  local sess = session.get(bufnr)
  if sess then
    close_session(sess)
    return
  end
  local list = session.list()
  if #list == 0 then
    return
  end
  if own_session(bufnr) then
    vim.notify("[ipynb-peek] no session is running for this notebook", vim.log.levels.WARN)
  elseif #list == 1 then
    close_session(list[1])
  else
    vim.notify(
      "[ipynb-peek] several notebook sessions are running - close one from its notebook, or :IpynbPeekCloseAll",
      vim.log.levels.WARN
    )
  end
end

--- Closes every notebook's session.
function M.close_all()
  close_all()
end

vim.api.nvim_create_user_command("IpynbPeekOpen", M.open, {})
vim.api.nvim_create_user_command("IpynbPeekStart", M.start, {})
vim.api.nvim_create_user_command("IpynbPeekClose", M.close, {})
vim.api.nvim_create_user_command("IpynbPeekCloseAll", function()
  M.close_all()
end, {})
vim.api.nvim_create_user_command("IpynbPeekRunCell", function()
  M.run_cell()
end, {})
vim.api.nvim_create_user_command("IpynbPeekRunCellAndAdvance", M.run_cell_and_advance, {})
vim.api.nvim_create_user_command("IpynbPeekRunAll", M.run_all, {})
vim.api.nvim_create_user_command("IpynbPeekRunAffected", M.run_affected, {})
vim.api.nvim_create_user_command("IpynbPeekRunSlice", M.run_slice, {})
vim.api.nvim_create_user_command("IpynbPeekDeps", M.deps, {})
vim.api.nvim_create_user_command("IpynbPeekAudit", M.audit, {})
vim.api.nvim_create_user_command("IpynbPeekRestartKernel", M.restart_kernel, {})
vim.api.nvim_create_user_command("IpynbPeekInterruptKernel", M.interrupt_kernel, {})
vim.api.nvim_create_user_command("IpynbPeekNextCodeCell", M.jump_to_next_cell, {})
vim.api.nvim_create_user_command("IpynbPeekPreviousCodeCell", M.jump_to_previous_cell, {})
vim.api.nvim_create_user_command("IpynbPeekOutline", M.outline, {})
vim.api.nvim_create_user_command("IpynbPeekOutput", function(opts)
  M.set_output(opts.args)
end, {
  nargs = "?",
  complete = function()
    return { "on", "off", "toggle" }
  end,
})
vim.api.nvim_create_user_command("IpynbPeekOutputOpen", M.open_output, {})
vim.api.nvim_create_user_command("IpynbPeekVariables", M.variables, {})
vim.api.nvim_create_user_command("IpynbPeekSelectKernel", M.select_kernel, {})
vim.api.nvim_create_user_command("IpynbPeekExport", function(opts)
  local kind, path = opts.fargs[1], opts.fargs[2]
  M.export(kind or "html", path and vim.fn.fnamemodify(path, ":p") or nil)
end, {
  nargs = "*",
  complete = function(_, line)
    return #vim.split(line, "%s+") <= 2 and { "html", "report", "pdf" } or {}
  end,
})
vim.api.nvim_create_user_command("IpynbPeekGotoCell", function(opts)
  M.jump_to_cell(opts.args ~= "" and opts.args or nil)
end, { nargs = "?" })

return M
