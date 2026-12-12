local client = require("ipynb-peek.client")
local c = client.new()

describe("client.debounce", function()
  after_each(function()
    c:cancel_all()
  end)

  it("runs only the newest callback for a key", function()
    local calls = {}
    c:debounce("test-latest", 5, function()
      table.insert(calls, "old")
    end)
    c:debounce("test-latest", 5, function()
      table.insert(calls, "new")
    end)

    assert.is_true(vim.wait(100, function()
      return #calls == 1
    end))
    assert.are.same({ "new" }, calls)
  end)

  it("does not run work cancelled before its timer fires", function()
    local called = false
    c:debounce("test-cancel", 5, function()
      called = true
    end)

    c:cancel_all()
    vim.wait(30)

    assert.is_false(called)
  end)
end)
