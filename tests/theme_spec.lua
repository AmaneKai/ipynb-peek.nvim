local theme = require("ipynb-peek.theme")

describe("theme palette", function()
  local saved_bg

  before_each(function()
    saved_bg = vim.o.background
    vim.o.background = "dark"
    vim.cmd("highlight clear")
    vim.api.nvim_set_hl(0, "Normal", { fg = "#abb2bf" })
    vim.api.nvim_set_hl(0, "NormalFloat", {})
    vim.api.nvim_set_hl(0, "Pmenu", { bg = "#171a1e" })
    vim.api.nvim_set_hl(0, "Comment", { fg = "#974400", italic = true })
    vim.api.nvim_set_hl(0, "Keyword", { fg = "#c678dd", bold = true })
    vim.api.nvim_set_hl(0, "@keyword.import", { link = "Keyword" })
    vim.api.nvim_set_hl(0, "@string", { fg = "#98c379" })
    vim.api.nvim_set_hl(0, "String", { fg = "#00ff00" })
  end)

  after_each(function()
    vim.o.background = saved_bg
  end)

  it("takes the first group that sets a color, bg from theme_colors without one", function()
    local palette = theme.collect({ bg = "#1e2127" })
    assert.are.equal("dark", palette.mode)
    assert.are.equal("#abb2bf", palette.colors.fg)
    assert.are.equal("#1e2127", palette.colors.bg)
    assert.are.equal("#171a1e", palette.colors.surface)
    assert.are.equal("#98c379", palette.colors.s)
    assert.are.equal("#c678dd", palette.colors.kn)
    assert.is_true(vim.tbl_contains(palette.italic, "c"))
    assert.is_true(vim.tbl_contains(palette.bold, "k"))
  end)

  it("rejects theme_colors that are not #rrggbb and names them", function()
    local colors = { bg = "#1e2127", fg = "#abc", k = "red", dark = { s = 5, c = "#5c6370" } }
    local clean, bad = theme.clean(colors)
    assert.are.same({ bg = "#1e2127", dark = { c = "#5c6370" } }, clean)
    assert.are.same({ "dark.s", "fg", "k" }, bad)
    assert.are.same({ {}, { "dark" } }, { theme.clean({ dark = "#000000" }) })
  end)
end)
