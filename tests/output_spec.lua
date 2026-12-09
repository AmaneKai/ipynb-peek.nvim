local output = require("ipynb-peek.output")
local ipynb = require("ipynb-peek.ipynb")

local ns = vim.api.nvim_create_namespace("ipynb-peek-output")

ipynb.setup_autocmds()

local function texts(parts)
  local out = {}
  for _, part in ipairs(parts) do
    for _, line in ipairs(part.lines) do
      out[#out + 1] = line[1]
    end
  end
  return out
end

local function row_text(virt_line)
  local t = {}
  for _, chunk in ipairs(virt_line) do
    t[#t + 1] = chunk[1]
  end
  return table.concat(t)
end

local function code_cell(id, source, outputs)
  return {
    id = id,
    cell_type = "code",
    metadata = vim.empty_dict(),
    execution_count = vim.NIL,
    outputs = outputs or {},
    source = source,
  }
end

local function stream(text, name)
  return { output_type = "stream", name = name or "stdout", text = text }
end

local function open_notebook(nb_cells)
  local path = vim.fn.tempname() .. ".ipynb"
  local text = ipynb.encode_notebook({
    nbformat = 4,
    nbformat_minor = 5,
    metadata = vim.empty_dict(),
    cells = nb_cells,
  })
  vim.fn.writefile(vim.split(text, "\n", { plain = true }), path, "b")
  local bufnr = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_buf_set_name(bufnr, path)
  vim.api.nvim_set_current_buf(bufnr)
  ipynb.read_buffer(bufnr, path)
  return bufnr, path
end

--- { [row] = { "first virt row", ... } } for the output marks of {bufnr}.
local function blocks(bufnr)
  local out = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })) do
    local rows = {}
    for _, line in ipairs(mark[4].virt_lines or {}) do
      rows[#rows + 1] = row_text(line)
    end
    out[mark[2]] = rows
  end
  return out
end

describe("output with enable = false", function()
  -- first in the file: the later specs create the output autocmds
  it("leaves notebooks without marks or autocmds", function()
    output.setup({ enable = false })
    local bufnr = open_notebook({ code_cell("c0", { "1" }, { stream("1\n") }) })
    assert.are.same({}, vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {}))
    local ok, autocmds = pcall(vim.api.nvim_get_autocmds, { group = "IpynbPeekOutput" })
    assert.is_true(not ok or #autocmds == 0)
    vim.cmd("silent! %bwipeout!")
  end)
end)

describe("output.format_outputs", function()
  it("strips ANSI and replays carriage returns, backspaces and tabs", function()
    local parts = output.format_outputs({
      stream("\27[1;31mred\27[0m plain\n"),
      stream({ "\r  0%|  | 0/2\r 50%|# | 1/2", "\r100%|##| 2/2\n" }, "stderr"),
      stream("abcdef\rXY\nab\bc\na\tb\n"),
    })
    assert.are.same({ "red plain", "100%|##| 2/2", "XYcdef", "ac", "a       b" }, texts(parts))
    assert.are.equal("IpynbPeekOutputStderr", parts[2].lines[1][2])
  end)
end)

describe("output blocks in notebook buffers", function()
  local nb_cells

  before_each(function()
    output.setup({ enable = true, max_lines = 12 }, "<leader>jv")
    nb_cells = {
      { id = "m0", cell_type = "markdown", metadata = vim.empty_dict(), source = { "# Title" } },
      code_cell("c1", { "print('a')\n", "\n", "x = 1" }, { stream("a\n") }),
      code_cell("c2", { "y = 2" }, {}),
      code_cell("c3", { "z" }, { stream("z\n") }),
    }
  end)

  after_each(function()
    output.setup({ enable = false })
    vim.cmd("silent! %bwipeout!")
  end)

  it("draws saved outputs under each code cell and saves the file unchanged", function()
    local bufnr, path = open_notebook(nb_cells)
    assert.are.same({ [6] = { "│ a" }, [12] = { "│ z" } }, blocks(bufnr))
    local before = vim.fn.readfile(path, "b")
    ipynb.write_buffer(bufnr, path)
    assert.are.same(before, vim.fn.readfile(path, "b"))
  end)

  it("redraws a cell when a report changes its outputs", function()
    local bufnr = open_notebook(nb_cells)
    ipynb.update_cell_outputs(bufnr, 2, 3, { stream("two\nlines\n") })
    assert.are.same({ "│ two", "│ lines" }, blocks(bufnr)[9])
    ipynb.update_cell_outputs(bufnr, 1, 4, {})
    assert.is_nil(blocks(bufnr)[6])
  end)

  it("toggles per buffer", function()
    local bufnr = open_notebook(nb_cells)
    output.set(bufnr, "off")
    assert.are.same({}, blocks(bufnr))
    output.set(bufnr, "toggle")
    assert.are.same({ [6] = { "│ a" }, [12] = { "│ z" } }, blocks(bufnr))
  end)

  it("caps a block and opens the full output of the cursor cell in a split", function()
    local long = {}
    for i = 1, 30 do
      long[i] = "line " .. i .. "\n"
    end
    nb_cells[2].outputs = { stream(long) }
    local bufnr = open_notebook(nb_cells)
    local rows = blocks(bufnr)[6]
    assert.are.equal(12, #rows)
    assert.are.equal("│ ... 19 more lines: <leader>jv", rows[12])

    local scratch = output.open(bufnr, 5)
    assert.are.equal(scratch, vim.api.nvim_get_current_buf())
    assert.are.equal(30, vim.api.nvim_buf_line_count(scratch))
    assert.are.equal("line 30", vim.api.nvim_buf_get_lines(scratch, 29, 30, false)[1])
    vim.cmd("close")
    assert.is_false(vim.api.nvim_buf_is_valid(scratch))
  end)

  it("draws gap, header and gutter as configured", function()
    output.setup({
      gutter = "┃ ",
      gap = 1,
      header = function(_, info)
        return "out " .. info.cell
      end,
    })
    local bufnr = open_notebook({ code_cell("c0", { "x" }, { stream("a\n") }) })
    local rows = blocks(bufnr)[1]
    assert.are.same({ "out 1", "┃ a" }, { rows[2], rows[3] })
    assert.is_truthy(rows[1]:match("^ +$"))
    output.setup({ gutter = "│ ", gap = 0, header = false })
  end)
end)
