local server = require("ipynb-peek.server")

describe("server.command", function()
  it("passes --preview-html only when preview_html is set", function()
    local opts = { server_script = "/p/server.py" }
    assert.are.same({ "python3", "-u", "/p/server.py" }, server.command("python3", opts))
    opts.preview_html = true
    assert.are.same(
      { "python3", "-u", "/p/server.py", "--preview-html" },
      server.command("python3", opts)
    )
  end)

  it("passes --line-sync when line_sync is set", function()
    local cmd = server.command("py", { server_script = "/s.py", line_sync = true })
    assert.are.same({ "py", "-u", "/s.py", "--line-sync" }, cmd)
  end)

  it("passes --live-outputs when live_outputs is set", function()
    local cmd = server.command("py", { server_script = "/s.py", live_outputs = true })
    assert.are.same({ "py", "-u", "/s.py", "--live-outputs" }, cmd)
  end)

  it("passes a fixed port and rejects invalid ones", function()
    local cmd = server.command("py", { server_script = "/s.py", port = 8899 })
    assert.are.same({ "py", "-u", "/s.py", "--port", "8899" }, cmd)
    for _, bad in ipairs({ -1, 65536, 80.5, "8899" }) do
      local none, err = server.command("py", { server_script = "/s.py", port = bad })
      assert.is_nil(none)
      assert.is_truthy(err:find("invalid port", 1, true))
    end
  end)
end)

describe("Server:stop", function()
  it("drops pending replies without failing them", function()
    local srv = server.new()
    local calls = 0
    srv.pending[1] = function()
      calls = calls + 1
    end
    srv:stop()
    vim.wait(20)
    assert.are.same({}, srv.pending)
    assert.are.equal(0, calls)
  end)
end)

describe("Server stderr", function()
  it("joins split lines and leaves out the kernel's routine log lines", function()
    local script = vim.fn.tempname() .. ".py"
    vim.fn.writefile({
      "import sys, time",
      "sys.stderr.write('Kernel is running over TCP without encryption\\nhalf a ')",
      "sys.stderr.flush()",
      "time.sleep(0.2)",
      "sys.stderr.write('line\\n')",
    }, script)
    local notified = {}
    local orig_notify = vim.notify
    vim.notify = function(msg)
      table.insert(notified, msg)
    end
    local srv = server.new()
    srv:start({ server_script = script, python = "python3" })
    vim.wait(5000, function()
      return srv.job == nil
    end)
    vim.wait(50)
    vim.notify = orig_notify
    assert.are.same({ "[ipynb-peek] half a line" }, notified)
  end)
end)
