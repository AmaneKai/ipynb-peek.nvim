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
