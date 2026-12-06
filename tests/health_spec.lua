local plugin = require("ipynb-peek")
local health = require("ipynb-peek.health")

describe("health.check", function()
  it("reports a configured python that is missing", function()
    local errors, orig_error, orig_python = {}, vim.health.error, plugin.config.python
    vim.health.error = function(msg)
      table.insert(errors, msg)
    end
    plugin.config.python = "/nonexistent/bin/python3"
    local ok, err = pcall(health.check)
    vim.health.error = orig_error
    plugin.config.python = orig_python
    assert.is_true(ok, err)
    assert.is_truthy(errors[1]:find("/nonexistent/bin/python3", 1, true))
  end)
end)
