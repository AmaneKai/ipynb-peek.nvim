local markdown = require("ipynb-peek.markdown")
local ipynb = require("ipynb-peek.ipynb")
local peek = require("ipynb-peek")

-- Parsers come from the runtimepath, or from IPYNB_PEEK_PARSER_DIR for local
-- runs (e.g. ~/.local/share/nvim/site/parser).
local parser_dir = vim.env.IPYNB_PEEK_PARSER_DIR
if parser_dir and parser_dir ~= "" then
  vim.opt.runtimepath:append(vim.fn.fnamemodify(parser_dir, ":p:h:h"))
end

local function has_parser(lang)
  local ok, added = pcall(vim.treesitter.language.add, lang)
  return ok and added == true
end

local available = has_parser("python") and has_parser("markdown") and has_parser("markdown_inline")

local lines = {
  "# %% [markdown]",
  "# # Title",
  "#",
  "# Some **bold** text",
  "",
  "# %%",
  "# a code comment",
  "x = 1",
}

local function make_buffer(name, text)
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(bufnr, vim.fn.tempname() .. name)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, text or lines)
  if name == ".ipynb" then
    markdown.attach(bufnr)
  end
  vim.treesitter.start(bufnr, "python")
  local parser = vim.treesitter.get_parser(bufnr, "python")
  parser:parse(true)
  return bufnr, parser
end

local function has_capture(bufnr, row, col, wanted)
  for _, cap in ipairs(vim.treesitter.get_captures_at_pos(bufnr, row, col)) do
    if cap.capture == wanted then
      return true
    end
  end
  return false
end

describe("markdown option", function()
  it("is off by default", function()
    peek.setup({})
    assert.is_false(peek.config.markdown.enable)
    assert.is_nil(vim.o.runtimepath:find("markdown-cells", 1, true))
    assert.is_false(pcall(vim.api.nvim_get_autocmds, { group = "IpynbPeekMarkdown" }))
  end)
end)

describe("markdown cells", function()
  if not available then
    pending("needs the python, markdown and markdown_inline parsers")
    return
  end

  peek.setup({ markdown = true })

  it("highlights markdown cells and conceals their prefix", function()
    local bufnr, parser = make_buffer(".ipynb")
    assert.is_not_nil(parser:children().ipynb_markdown)
    assert.is_true(has_capture(bufnr, 1, 4, "markup.heading.1"))
    assert.is_true(has_capture(bufnr, 3, 9, "markup.strong"))
    assert.is_true(has_capture(bufnr, 1, 0, "conceal"))
    assert.is_false(has_capture(bufnr, 6, 4, "markup.heading.1"))
  end)

  it("leaves plain python buffers alone", function()
    local bufnr, parser = make_buffer(".py")
    assert.is_nil(parser:children().ipynb_markdown)
    assert.is_false(has_capture(bufnr, 1, 0, "conceal"))
    assert.is_false(has_capture(bufnr, 1, 4, "ipynb_peek.markdown"))
  end)

  it("keeps the injection when a notebook is read and reloaded", function()
    local path = vim.fn.tempname() .. ".ipynb"
    vim.fn.writefile({ ipynb.encode_notebook(ipynb.from_lines(lines)) }, path)
    vim.wo.foldmethod = "expr"
    vim.wo.foldexpr = "v:lua.vim.treesitter.foldexpr()"
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local bufnr = vim.api.nvim_get_current_buf()
    for _, cmd in ipairs({ "", "edit!" }) do
      vim.cmd(cmd)
      vim.treesitter.start(bufnr, "python")
      local parser = vim.treesitter.get_parser(bufnr, "python")
      parser:parse(true)
      assert.is_not_nil(parser:children().ipynb_markdown)
      assert.is_true(has_capture(bufnr, 1, 4, "markup.heading.1"))
    end
    vim.wo.foldmethod = "manual"
    vim.cmd("bwipeout! " .. bufnr)
  end)

  it("adds no markdown folds across code cells", function()
    local bufnr = make_buffer(".ipynb", { "# %% [markdown]", "# # Title", "", "# %%", "x = 1" })
    assert.is_nil(vim.treesitter.query.get("ipynb_markdown", "folds"))
    vim.api.nvim_set_current_buf(bufnr)
    assert.are.equal("0", vim.treesitter.foldexpr(5))
  end)
end)
