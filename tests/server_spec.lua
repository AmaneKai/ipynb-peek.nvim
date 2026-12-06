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
end)
