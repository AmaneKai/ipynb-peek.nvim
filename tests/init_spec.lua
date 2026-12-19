local server_start_calls = 0
local last_start_opts = nil
local requests = {}
local cancelled_keys = {}

local server_stub = {
  port = 1,
  ready = true,
  url = "http://127.0.0.1:1/?token=t",
  start = function(_, opts)
    server_start_calls = server_start_calls + 1
    last_start_opts = opts
    return true
  end,
  stop = function(self)
    self.stopped = true
  end,
}
server_stub.new = function()
  return setmetatable({}, { __index = server_stub })
end
package.loaded["ipynb-peek.server"] = server_stub
local browser_calls = {}
package.loaded["ipynb-peek.browser"] = {
  open = function(url, mode)
    table.insert(browser_calls, { url, mode })
  end,
  close = function() end,
}
local client_stub = {
  request = function(self, cmd, fields, cb)
    table.insert(requests, { cmd = cmd, fields = fields, cb = cb, server = self.server })
  end,
  debounce = function(_, _, _, callback)
    callback()
  end,
  throttle = function(_, _, _, callback)
    callback()
  end,
  debounced_request = function() end,
  cancel_key = function(_, key)
    table.insert(cancelled_keys, key)
  end,
  cancel_all = function() end,
}
client_stub.new = function(srv)
  return setmetatable({ server = srv }, { __index = client_stub })
end
package.loaded["ipynb-peek.client"] = client_stub

local M = require("ipynb-peek")
local session = require("ipynb-peek.session")

-- the session that runs, when one does
local function live()
  return session.list()[1]
end

local function make_buffer(lines, name)
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  if name then
    vim.api.nvim_buf_set_name(bufnr, name)
  end
  vim.api.nvim_set_current_buf(bufnr)
  return bufnr
end

describe("M.jump_to_next_cell / M.jump_to_previous_cell", function()
  local lines = { "# %%", "1", "", "# %%", "2", "", "# %%", "3", "", "# %%", "4" }

  before_each(function()
    local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
    vim.api.nvim_feedkeys(esc, "x", false)
  end)

  it("jumps forward and backward and stops cleanly at ends", function()
    make_buffer(lines)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.jump_to_next_cell()
    assert.are.equal(5, vim.api.nvim_win_get_cursor(0)[1])
    M.jump_to_previous_cell()
    assert.are.equal(2, vim.api.nvim_win_get_cursor(0)[1])
    M.jump_to_previous_cell()
    assert.are.equal(2, vim.api.nvim_win_get_cursor(0)[1])
    vim.api.nvim_win_set_cursor(0, { 11, 0 })
    M.jump_to_next_cell()
    assert.are.equal(11, vim.api.nvim_win_get_cursor(0)[1])
  end)

  it("honors counts via mapped keys and skips markdown cells", function()
    local mixed = {
      "# %% [markdown]",
      "# Heading 1",
      "# %%",
      "code1",
      "# %% [markdown]",
      "# Heading 2",
      "# %%",
      "code2",
    }
    local bufnr = make_buffer(mixed)
    vim.keymap.set("n", "]j", M.jump_to_next_cell, { buffer = bufnr })
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.api.nvim_feedkeys("2]j", "x", false)
    assert.are.equal(8, vim.api.nvim_win_get_cursor(0)[1])
  end)

  it("moves the current window when the notebook shows in a split", function()
    make_buffer(lines)
    local other = vim.api.nvim_get_current_win()
    vim.cmd("belowright split")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.jump_to_next_cell()
    M.jump_to_cell(4)
    assert.are.equal(11, vim.api.nvim_win_get_cursor(0)[1])
    assert.are.equal(1, vim.api.nvim_win_get_cursor(other)[1])
    vim.cmd("only")
  end)
end)

describe("M.jump_to_cell", function()
  local lines = { "# %%", "1", "", "# %%", "2", "", "# %%", "3" }

  before_each(function()
    local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
    vim.api.nvim_feedkeys(esc, "x", false)
  end)

  it("jumps directly when given a valid target", function()
    make_buffer(lines)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.jump_to_cell(3)
    assert.are.equal(8, vim.api.nvim_win_get_cursor(0)[1])
  end)

  it("warns instead of prompting on explicit invalid targets (0, -1, 'foo')", function()
    make_buffer(lines)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    local prompted = false
    local warnings = {}
    local orig_input = vim.ui.input
    local orig_notify = vim.notify
    vim.ui.input = function()
      prompted = true
    end
    vim.notify = function(msg)
      table.insert(warnings, msg)
    end

    M.jump_to_cell(0)
    M.jump_to_cell(-1)
    M.jump_to_cell("foo")

    vim.ui.input = orig_input
    vim.notify = orig_notify

    assert.is_false(prompted)
    assert.are.equal(3, #warnings)
    assert.are.equal(2, vim.api.nvim_win_get_cursor(0)[1])
  end)
end)

describe("M.run_cell_and_advance", function()
  local mixed = {
    "# %% [markdown]",
    "# Title",
    "# %%",
    "x = 1",
    "# %% [raw]",
    "raw text",
    "# %% [markdown]",
    "# End",
  }

  after_each(function()
    vim.cmd("silent! only")
  end)

  it("steps over markdown and raw cells without a session", function()
    make_buffer(mixed, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell_and_advance()
    assert.are.equal(4, vim.api.nvim_win_get_cursor(0)[1])
    vim.api.nvim_win_set_cursor(0, { 6, 0 })
    M.run_cell_and_advance()
    assert.are.equal(8, vim.api.nvim_win_get_cursor(0)[1])
  end)

  it("moves the current window when the notebook shows in a split", function()
    make_buffer(mixed, vim.fn.tempname() .. ".ipynb")
    local other = vim.api.nvim_get_current_win()
    vim.cmd("belowright split")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell_and_advance()
    assert.are.equal(4, vim.api.nvim_win_get_cursor(0)[1])
    assert.are.equal(1, vim.api.nvim_win_get_cursor(other)[1])
  end)
end)

describe("M.open / M.close regressions", function()
  before_each(function()
    M.close()
    requests = {}
    cancelled_keys = {}
    server_start_calls = 0
  end)

  after_each(function()
    M.close()
  end)

  it("clears buffer-local autocmds on M.close() so old buffer delete keeps new session", function()
    local first = make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    assert.is_true(live():is_active())
    M.close()

    local second = make_buffer({ "# %%", "y = 2" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    assert.is_true(live():is_active())
    assert.are.equal(second, live().bufnr)

    vim.api.nvim_buf_delete(first, { force = true })
    assert.is_true(live():is_active())
    assert.are.equal(second, live().bufnr)
  end)

  it("starts nothing for a notebook that could not be read", function()
    local bufnr = make_buffer({ '{"cells": [' }, vim.fn.tempname() .. ".ipynb")
    vim.b[bufnr].ipynb_read_error = "invalid JSON"
    local orig_notify = vim.notify
    local warned = {}
    vim.notify = function(msg)
      table.insert(warned, msg)
    end
    M.open()
    M.start()
    M.run_all()
    vim.notify = orig_notify
    assert.are.equal(0, server_start_calls)
    assert.are.equal(3, #warned)
    assert.is_truthy(warned[1]:find("could not be read", 1, true))
  end)

  it("does not trigger render on BufEnter or BufWritePost (uses sync on save)", function()
    local bufnr = make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    requests = {}

    vim.api.nvim_exec_autocmds("BufEnter", { buffer = bufnr })
    assert.are.equal(0, #requests)

    vim.api.nvim_exec_autocmds("BufWritePost", { buffer = bufnr })
    assert.are.equal(1, #requests)
    assert.are.equal("sync", requests[1].cmd)
  end)

  it("flushes sync_now before dag_query in run_affected, run_slice, deps, audit", function()
    local lines = { "# %%", "a = 1", "# %%", "b = 2", "# %%", "c = a + 3" }
    make_buffer(lines, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    requests = {}
    cancelled_keys = {}

    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_affected()
    assert.are.equal("sync", cancelled_keys[1])
    assert.are.equal("sync", requests[1].cmd)
    assert.are.equal("dag_query", requests[2].cmd)
    assert.are.equal("affected", requests[2].fields.kind)
    assert.are.equal(0, requests[2].fields.index)

    requests[2].cb({ ok = true, indices = { 0, 2 } })
    assert.are.equal("execute", requests[3].cmd)
    assert.are.equal(0, requests[3].fields.index)

    last_start_opts.on_event({
      type = "cell_status",
      index = 0,
      status = "idle",
      execution_count = 1,
      has_error = false,
    })
    assert.are.equal("execute", requests[4].cmd)
    assert.are.equal(2, requests[4].fields.index)

    -- run_slice
    requests = {}
    vim.api.nvim_win_set_cursor(0, { 6, 0 })
    M.run_slice()
    assert.are.equal("sync", requests[1].cmd)
    assert.are.equal("dag_query", requests[2].cmd)
    assert.are.equal("upstream", requests[2].fields.kind)

    -- deps & audit
    requests = {}
    M.deps()
    assert.are.equal("sync", requests[1].cmd)
    assert.are.equal("dag_query", requests[2].cmd)
    assert.are.equal("deps", requests[2].fields.kind)

    requests = {}
    M.audit()
    assert.are.equal("sync", requests[1].cmd)
    assert.are.equal("dag_query", requests[2].cmd)
    assert.are.equal("audit", requests[2].fields.kind)
  end)

  it("sends no empty code cell to the kernel", function()
    make_buffer({ "# %%", "", "# %%", "x = 1", "# %%", "  " }, vim.fn.tempname() .. ".ipynb")
    M.start()
    last_start_opts.on_ready()
    requests = {}
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell_and_advance()
    assert.are.equal(4, vim.api.nvim_win_get_cursor(0)[1])
    M.run_all()
    local sent = {}
    for _, req in ipairs(requests) do
      if req.cmd == "execute" then
        table.insert(sent, req.fields.index)
      end
    end
    assert.are.same({ 1 }, sent)
  end)

  it("a run queued while the server starts follows its cell when cells are added", function()
    local bufnr = make_buffer({ "# %%", "a = 1", "# %%", "b = 2" }, vim.fn.tempname() .. ".ipynb")
    M.start()
    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    M.run_cell()
    vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "# %%", "z = 0" })
    requests = {}
    last_start_opts.on_ready()
    local execute = vim.tbl_filter(function(req)
      return req.cmd == "execute"
    end, requests)[1]
    assert.are.same({ index = 2, code = "b = 2" }, execute.fields)
  end)

  it("run all goes on when a cell is added above the running one", function()
    local bufnr = make_buffer({ "# %%", "1", "# %%", "2" }, vim.fn.tempname() .. ".ipynb")
    M.start()
    last_start_opts.on_ready()
    requests = {}
    M.run_all()
    requests[#requests].cb({ ok = true })
    vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "# %%", "0" })
    -- the server moved the running cell along with the sync
    last_start_opts.on_event({ type = "cell_status", index = 1, status = "idle" })
    last_start_opts.on_event({
      type = "cells_status",
      cells = { { index = 0, status = "idle" }, { index = 1, status = "idle" }, { index = 2, status = "idle" } },
    })
    local sent = {}
    for _, req in ipairs(requests) do
      if req.cmd == "execute" then
        table.insert(sent, req.fields)
      end
    end
    assert.are.same({ { index = 0, code = "1" }, { index = 2, code = "2" } }, sent)
  end)

  it("a running cell's outputs stay on it when a cell is added above", function()
    local bufnr = make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    M.start()
    last_start_opts.on_ready()
    vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "# %%", "y = 2" })
    local out = { output_type = "stream", name = "stdout", text = "hi\n" }
    -- sent before the server heard of the new cell, so under the old index
    last_start_opts.on_event({ type = "cell_outputs", index = 0, execution_count = 5, outputs = { out } })
    last_start_opts.on_event({
      type = "cells_status",
      cells = { { index = 0, status = "idle" }, { index = 1, status = "busy", execution_count = 5 } },
    })
    local saved = vim.b[bufnr].ipynb_state.cells
    assert.are.same({}, saved[1].outputs)
    assert.are.equal("hi\n", table.concat(saved[2].outputs[1].text))
  end)

  it("asks for input() in Neovim and sends the answer for that request", function()
    make_buffer({ "# %%", "input()" }, vim.fn.tempname() .. ".ipynb")
    M.start()
    last_start_opts.on_ready()
    requests = {}
    local orig_input = vim.ui.input
    local asked
    vim.ui.input = function(opts, on_confirm)
      asked = opts.prompt
      on_confirm("Ada")
    end
    last_start_opts.on_event({ type = "input_request", request = "r1", prompt = "name? ", password = false })
    vim.ui.input = orig_input
    assert.are.equal("name? ", asked)
    assert.are.equal("input", requests[1].cmd)
    assert.are.same({ value = "Ada", request = "r1" }, requests[1].fields)
  end)

  it("run all stops at a cell the kernel aborted", function()
    make_buffer({ "# %%", "1", "# %%", "2" }, vim.fn.tempname() .. ".ipynb")
    M.start()
    last_start_opts.on_ready()
    requests = {}
    M.run_all()
    local function executes()
      return vim.tbl_filter(function(req)
        return req.cmd == "execute"
      end, requests)
    end
    assert.are.equal(1, #executes())
    local orig_notify = vim.notify
    local warned = {}
    vim.notify = function(msg)
      table.insert(warned, msg)
    end
    last_start_opts.on_event({ type = "cell_status", index = 0, status = "idle", aborted = true })
    vim.notify = orig_notify
    assert.are.equal(1, #executes())
    assert.is_truthy(warned[1]:find("did not run cell 1", 1, true))
  end)

  it("says what a restart did to the kernel and to running cells", function()
    make_buffer({ "# %%", "1", "# %%", "2" }, vim.fn.tempname() .. ".ipynb")
    M.start()
    last_start_opts.on_ready()
    requests = {}
    local notifications = {}
    local orig_notify = vim.notify
    vim.notify = function(msg)
      table.insert(notifications, msg)
    end
    M.restart_kernel()
    requests[1].cb({ ok = true, started = true, stopped = {} })
    M.restart_kernel()
    requests[2].cb({ ok = true, started = false, error = "no kernel", stopped = { 1 } })
    vim.notify = orig_notify
    assert.are.equal("restart", requests[1].cmd)
    assert.are.equal("[ipynb-peek] kernel restarted", notifications[1])
    assert.are.equal(
      "[ipynb-peek] kernel stopped; it starts on the next run (no kernel); cell 2 did not complete",
      notifications[2]
    )
  end)

  it("rejects a second notebook while one preview is open", function()
    local first = make_buffer({ "# %%", "1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    make_buffer({ "# %%", "2" }, vim.fn.tempname() .. ".ipynb")
    local notifications = {}
    local orig_notify = vim.notify
    vim.notify = function(msg)
      table.insert(notifications, msg)
    end
    M.open()
    vim.notify = orig_notify
    assert.are.equal(1, server_start_calls)
    assert.is_truthy(notifications[1]:find("already open for another notebook", 1, true))
    assert.are.equal(first, live().bufnr)
  end)

  it("tears down cleanly on unexpected server exit while active", function()
    make_buffer({ "# %%", "1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    assert.is_true(live():is_active())

    last_start_opts.on_exit()
    assert.is_nil(live())
  end)
end)

describe("line_sync", function()
  after_each(function()
    M.close()
    M.config.line_sync = "off"
    vim.cmd("silent! only")
  end)

  local function cursor_after_move(mode)
    M.config.line_sync = mode or M.config.line_sync
    local bufnr = make_buffer({ "# %%", "a = 1", "b = 2" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    requests = {}
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = bufnr })
    return requests[#requests].fields
  end

  it("is off by default: the preview gets the cursor cell only", function()
    assert.are.same({ index = 0 }, cursor_after_move())
    assert.is_false(last_start_opts.line_sync)
    last_start_opts.on_event({ type = "preview_line", source = "scroll", index = 0, line = 1, ratio = 0.5 })
    assert.are.equal(3, vim.api.nvim_win_get_cursor(0)[1])
  end)

  it("sends the cursor line and follows preview scrolls with both", function()
    local fields = cursor_after_move("both")
    assert.are.equal(2, fields.line)
    assert.is_true(fields.follow)
    assert.is_true(last_start_opts.line_sync)
    last_start_opts.on_event({ type = "preview_line", source = "scroll", index = 0, line = 1, ratio = 0.5 })
    assert.are.equal(2, vim.api.nvim_win_get_cursor(0)[1])
    assert.are.equal("preview", requests[#requests].fields.from)
  end)

  it("focuses the notebook window on a double click with both, not by default", function()
    local fired = {}
    vim.api.nvim_create_autocmd("User", {
      pattern = "IpynbPeekFocus",
      callback = function(ev)
        table.insert(fired, ev.data)
      end,
    })
    local focus = { type = "preview_line", source = "focus", index = 0, line = 1, ratio = 0.5 }
    local bufnr = make_buffer({ "# %%", "a = 1", "b = 2" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    last_start_opts.on_event(focus)
    assert.are.equal(0, #fired)
    M.close()

    M.config.line_sync = "both"
    M.open()
    last_start_opts.on_ready()
    vim.cmd("vsplit | enew")
    last_start_opts.on_event(focus)
    assert.are.equal(bufnr, vim.api.nvim_get_current_buf())
    assert.are.equal(2, vim.api.nvim_win_get_cursor(0)[1])
    assert.are.same({ bufnr = bufnr, cell = 1, line = 2 }, fired[1])
  end)
end)

describe("M.start and start_on_run", function()
  local orig_notify = vim.notify
  local notifications

  local function sent()
    return vim.tbl_map(function(r)
      return r.cmd
    end, requests)
  end

  before_each(function()
    M.close()
    requests = {}
    server_start_calls = 0
    browser_calls = {}
    notifications = {}
    vim.notify = function(msg)
      table.insert(notifications, msg)
    end
  end)

  after_each(function()
    vim.notify = orig_notify
    M.close()
    M.config.start_on_run = false
  end)

  it("starts a session without a preview and opens one on request", function()
    make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    M.start()
    last_start_opts.on_ready()
    assert.is_true(live():is_active())
    assert.are.same({}, browser_calls)

    requests = {}
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    assert.are.same({ "execute" }, sent())

    M.open()
    assert.are.same({ { server_stub.url, "default" } }, browser_calls)
    M.open()
    assert.are.equal(1, #browser_calls)
    assert.are.equal(1, server_start_calls)
  end)

  it("starts the session on the first run and sends queued runs behind the render", function()
    M.config.start_on_run = true
    make_buffer({ "# %%", "x = 1", "# %%", "y = x + 1" }, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell_and_advance()
    M.run_cell()
    assert.are.equal(1, server_start_calls)
    assert.are.same({}, requests)

    last_start_opts.on_ready()
    assert.are.same({ "render", "execute", "execute" }, sent())
    assert.are.same({ 0, "x = 1" }, { requests[2].fields.index, requests[2].fields.code })
    assert.are.same({ 1, "y = x + 1" }, { requests[3].fields.index, requests[3].fields.code })
    assert.are.same({}, browser_calls)
  end)

  it("holds a run made before the startup render until the render has gone out", function()
    local client = package.loaded["ipynb-peek.client"]
    local debounce, render = client.debounce, nil
    client.debounce = function(_, _, _, callback)
      render = callback
    end
    make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    client.debounce = debounce
    assert.are.same({}, sent())
    render()
    assert.are.same({ "render", "execute" }, sent())
  end)
end)

describe("new_cell_on_advance", function()
  before_each(function()
    M.config.new_cell_on_advance = true
  end)

  after_each(function()
    M.config.new_cell_on_advance = false
    M.close()
  end)

  it("appends a code cell after the last one and moves into it", function()
    local bufnr = make_buffer({ "# %%", "x = 1", "# %%", "y = 2" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    M.run_cell_and_advance()
    assert.are.same({ "# %%", "x = 1", "# %%", "y = 2", "", "# %%", "" }, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
    assert.are.equal(7, vim.api.nvim_win_get_cursor(0)[1])

    -- the empty cell it landed on does not grow another one
    M.run_cell_and_advance()
    assert.are.equal(7, vim.api.nvim_buf_line_count(bufnr))
  end)
end)

describe("kernel_per_notebook", function()
  local orig_notify = vim.notify
  local notifications

  before_each(function()
    M.close_all()
    requests = {}
    server_start_calls = 0
    notifications = {}
    vim.notify = function(msg)
      table.insert(notifications, msg)
    end
  end)

  after_each(function()
    vim.notify = orig_notify
    M.close_all()
    M.setup({ kernel_per_notebook = false })
    M.config.port = nil
  end)

  it("is off by default: the running session belongs to its notebook only", function()
    assert.is_false(M.config.kernel_per_notebook)
    make_buffer({ "# %%", "1" }, vim.fn.tempname() .. ".ipynb")
    M.start()
    last_start_opts.on_ready()
    make_buffer({ "# %%", "2" }, vim.fn.tempname() .. ".ipynb")
    requests = {}
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    assert.are.same({}, requests)
    assert.are.equal(
      "[ipynb-peek] this command belongs to the notebook with the running session",
      notifications[#notifications]
    )

    M.close()
    assert.is_nil(live())
  end)

  it("gives every notebook its own server, port and runs", function()
    M.setup({ kernel_per_notebook = true })
    M.config.port = 8900
    make_buffer({ "# %%", "1" }, vim.fn.tempname() .. ".ipynb")
    M.start()
    local a_opts = last_start_opts
    a_opts.on_ready()

    local b = make_buffer({ "# %%", "2" }, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    assert.are.equal(
      "[ipynb-peek] no session is running for this notebook - :IpynbPeekStart or :IpynbPeekOpen first",
      notifications[#notifications]
    )
    M.start()
    local b_opts = last_start_opts
    b_opts.on_ready()
    assert.are.equal(2, server_start_calls)
    assert.are.same({ 8900, 8901 }, { a_opts.port, b_opts.port })

    requests = {}
    M.run_cell()
    assert.are.equal("execute", requests[1].cmd)
    assert.are.equal(session.get(b).server, requests[1].server)
    requests[1].cb({ ok = false, error = "boom" })
    local name = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(b), ":t")
    assert.are.equal("[ipynb-peek] " .. name .. ": execute error: boom", notifications[#notifications])
  end)

  it("closes the current notebook's session and leaves the others running", function()
    M.setup({ kernel_per_notebook = true })
    local a = make_buffer({ "# %%", "1" }, vim.fn.tempname() .. ".ipynb")
    M.start()
    last_start_opts.on_ready()
    local b = make_buffer({ "# %%", "2" }, vim.fn.tempname() .. ".ipynb")
    M.start()
    last_start_opts.on_ready()

    M.close()
    assert.is_nil(session.get(b))
    assert.is_true(session.get(a):is_active())

    M.close_all()
    assert.is_nil(live())
  end)
end)

describe("setup keymaps = false", function()
  it("sets no default keys instead of raising", function()
    local saved = vim.deepcopy(M.config)
    M.setup({ keymaps = false })
    local bufnr = make_buffer({ "# %%", "1" }, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_exec_autocmds("BufEnter", { buffer = bufnr })
    M.config = saved
    for _, map in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "n")) do
      assert.is_nil((map.desc or ""):match("^ipynb%-peek: run"))
    end
  end)
end)
