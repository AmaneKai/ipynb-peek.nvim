local ipynb = require("ipynb-peek.ipynb")

describe("ipynb pure Lua reader/writer", function()
  it("handles empty/brand-new notebook input with valid nbformat 4.5 skeleton", function()
    local nb = ipynb.decode_notebook("")
    assert.are.equal(4, nb.nbformat)
    assert.are.equal(5, nb.nbformat_minor)
    assert.are.same({}, nb.cells)

    local encoded = ipynb.encode_notebook(nb)
    assert.is_truthy(encoded:find('"metadata": {}', 1, true))
    assert.is_truthy(encoded:find('"cells": []', 1, true))
    -- Pretty-printed across multiple lines
    assert.is_truthy(encoded:find("\n", 1, true))
  end)

  it("generates unique valid nbformat 4.5 cell ids when missing", function()
    local nb = ipynb.from_lines({ "# %%", "a = 1", "", "# %%", "b = 2" }, {})
    assert.are.equal(2, #nb.cells)
    local id1, id2 = nb.cells[1].id, nb.cells[2].id
    assert.is_truthy(type(id1) == "string" and id1:match("^[a-zA-Z0-9%-_]+$"))
    assert.is_truthy(type(id2) == "string" and id2:match("^[a-zA-Z0-9%-_]+$"))
    assert.are_not.equal(id1, id2)

    local encoded = ipynb.encode_notebook(nb)
    local decoded = vim.json.decode(encoded)
    assert.are.equal(id1, decoded.cells[1].id)
    assert.are.equal(id2, decoded.cells[2].id)
  end)

  it("round-trips code, markdown, raw, metadata, tags, editable/deletable, outputs", function()
    local original_json = vim.json.encode({
      nbformat = 4,
      nbformat_minor = 5,
      metadata = {
        kernelspec = { name = "python3", display_name = "Python 3" },
      },
      cells = {
        {
          id = "cell-md",
          cell_type = "markdown",
          metadata = { tags = { "intro" } },
          source = { "# Title\n", "\n", "Some prose" },
        },
        {
          id = "cell-code",
          cell_type = "code",
          execution_count = 3,
          metadata = {
            tags = { "skip-run-all", "a'b" },
            editable = false,
            deletable = false,
            custom_key = "keep-me",
          },
          source = { "# !TODO keep comment\n", "x = 1" },
          outputs = {
            { output_type = "stream", name = "stdout", text = { "hi\n" } },
            {
              output_type = "execute_result",
              execution_count = 3,
              data = { ["text/plain"] = "1" },
              metadata = vim.empty_dict(),
            },
          },
        },
        {
          id = "cell-raw",
          cell_type = "raw",
          metadata = vim.empty_dict(),
          source = { "raw line" },
        },
      },
    })

    local nb = ipynb.decode_notebook(original_json)
    local lines, state = ipynb.to_lines(nb)

    assert.are.equal('# %% [markdown] tags=["intro"]', lines[1])
    assert.are.equal("# # Title", lines[2])
    assert.are.equal("#", lines[3])
    assert.are.equal("# Some prose", lines[4])
    assert.are.equal("", lines[5])
    assert.is_truthy(lines[6]:find("editable=false", 1, true))
    assert.is_truthy(lines[6]:find("deletable=false", 1, true))

    local rebuilt = ipynb.from_lines(lines, state)
    assert.are.equal(3, #rebuilt.cells)
    assert.are.equal("cell-md", rebuilt.cells[1].id)
    assert.are.same({ "# Title\n", "\n", "Some prose" }, rebuilt.cells[1].source)
    assert.are.equal("cell-code", rebuilt.cells[2].id)
    assert.are.equal(3, rebuilt.cells[2].execution_count)
    assert.are.equal("keep-me", rebuilt.cells[2].metadata.custom_key)
    assert.are.same({ "skip-run-all", "a'b" }, rebuilt.cells[2].metadata.tags)
    assert.is_false(rebuilt.cells[2].metadata.editable)
    assert.is_false(rebuilt.cells[2].metadata.deletable)
    assert.are.equal(2, #rebuilt.cells[2].outputs)
    assert.are.equal("raw", rebuilt.cells[3].cell_type)
    assert.are.same({ "raw line" }, rebuilt.cells[3].source)

    local json_out = ipynb.encode_notebook(rebuilt)
    assert.is_nil(json_out:find('"metadata": []', 1, true))
    assert.is_nil(json_out:find('"metadata":[]', 1, true))
    local reparsed = vim.json.decode(json_out)
    assert.are.equal("python3", reparsed.metadata.kernelspec.name)
    assert.are.equal(3, reparsed.cells[2].execution_count)
  end)

  it("preserves buffer on undo after read_buffer and marks modified on output update", function()
    local tmp = vim.fn.tempname() .. ".ipynb"
    local initial = ipynb.encode_notebook({
      nbformat = 4,
      nbformat_minor = 5,
      metadata = vim.empty_dict(),
      cells = {
        {
          id = "c0",
          cell_type = "code",
          metadata = vim.empty_dict(),
          execution_count = vim.NIL,
          outputs = {},
          source = { "a = 1" },
        },
      },
    })
    vim.fn.writefile(vim.split(initial, "\n", { plain = true }), tmp)

    local bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_set_current_buf(bufnr)
    ipynb.read_buffer(bufnr, tmp)
    assert.are.equal("python", vim.bo[bufnr].filetype)
    assert.is_false(vim.bo[bufnr].modified)
    assert.are.same({ "# %%", "a = 1" }, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))

    -- Pressing undo immediately after opening must NOT wipe the buffer
    vim.cmd("silent! undo")
    assert.are.same({ "# %%", "a = 1" }, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))

    -- Updating outputs sets modified = true so :x/:q don't silently drop them
    ipynb.update_cell_outputs(bufnr, 0, 1, {
      { output_type = "stream", name = "stdout", text = "ok\n" },
    })
    assert.is_true(vim.bo[bufnr].modified)

    ipynb.write_buffer(bufnr, tmp)
    assert.is_false(vim.bo[bufnr].modified)

    local saved = table.concat(vim.fn.readfile(tmp), "\n")
    local decoded = vim.json.decode(saved)
    assert.are.equal(1, decoded.cells[1].execution_count)
    assert.are.same({ "ok\n" }, decoded.cells[1].outputs[1].text)
    assert.are.equal("c0", decoded.cells[1].id)
    os.remove(tmp)
  end)

  it("stores kernel outputs as nbformat line lists", function()
    local tmp = vim.fn.tempname() .. ".ipynb"
    local bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_set_current_buf(bufnr)
    ipynb.read_buffer(bufnr, tmp)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "# %%", "print(1)" })
    ipynb.update_cell_outputs(bufnr, 0, 1, {
      { output_type = "stream", name = "stdout", text = "one\r\ntwo\rthree" },
      {
        output_type = "display_data",
        metadata = {},
        data = { ["text/html"] = "<b>\nbold</b>", ["image/png"] = "aGk=\n" },
      },
    })
    ipynb.write_buffer(bufnr, tmp)

    local decoded = vim.json.decode(table.concat(vim.fn.readfile(tmp), "\n"))
    local outputs = decoded.cells[1].outputs
    assert.are.same({ "one\r\n", "two\r", "three" }, outputs[1].text)
    assert.are.same({ "<b>\n", "bold</b>" }, outputs[2].data["text/html"])
    assert.are.equal("aGk=\n", outputs[2].data["image/png"])
    os.remove(tmp)
  end)

  it("leaves the buffer modified and its state alone after :w other.ipynb", function()
    local tmp = vim.fn.tempname() .. ".ipynb"
    local other = vim.fn.tempname() .. ".ipynb"
    local bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_buf_set_name(bufnr, tmp)
    ipynb.read_buffer(bufnr, tmp)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "# %%", "a = 1" })
    local state = vim.b[bufnr].ipynb_state
    ipynb.write_buffer(bufnr, other)
    assert.is_true(vim.bo[bufnr].modified)
    assert.are.same(state, vim.b[bufnr].ipynb_state)
    os.remove(other)
  end)

  it("refuses to append to a notebook or write a range of lines as one", function()
    ipynb.setup_autocmds()
    local own, part = vim.fn.tempname() .. ".ipynb", vim.fn.tempname() .. ".ipynb"
    local original = ipynb.encode_notebook({ cells = {} })
    vim.fn.writefile(vim.split(original, "\n", { plain = true }), own, "b")
    vim.cmd("edit " .. vim.fn.fnameescape(own))
    pcall(vim.cmd, "write >> " .. vim.fn.fnameescape(own))
    pcall(vim.cmd, "1write " .. vim.fn.fnameescape(part))
    assert.are.equal(original, table.concat(vim.fn.readfile(own, "b"), "\n"))
    assert.are.equal(0, vim.fn.filereadable(part))
    vim.cmd("bwipeout!")
    os.remove(own)
  end)
end)

describe("ipynb save keeps the file it replaces", function()
  local dir, bufnr

  before_each(function()
    dir = vim.fn.tempname()
    vim.fn.mkdir(dir .. "/real", "p")
  end)

  after_each(function()
    vim.api.nvim_buf_delete(bufnr, { force = true })
    vim.fn.delete(dir, "rf")
  end)

  local function edit_and_save(path)
    bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_buf_set_name(bufnr, path)
    ipynb.read_buffer(bufnr, path)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "# %%", "edited = 1" })
    ipynb.write_buffer(bufnr, path)
  end

  it("keeps the permission bits", function()
    local path = dir .. "/private.ipynb"
    vim.fn.writefile({}, path)
    vim.fn.setfperm(path, "rw-rw----")
    edit_and_save(path)
    assert.are.equal("rw-rw----", vim.fn.getfperm(path))
  end)

  it("writes through a symlink to its target", function()
    local target, link = dir .. "/real/target.ipynb", dir .. "/link.ipynb"
    vim.fn.writefile({}, target)
    assert.is_truthy(vim.uv.fs_symlink(target, link))
    edit_and_save(link)
    assert.are.equal("link", vim.fn.getftype(link))
    assert.is_truthy(table.concat(vim.fn.readfile(target), "\n"):find("edited = 1", 1, true))
  end)

  it("writes a file in a directory it cannot add files to", function()
    local path = dir .. "/real/locked.ipynb"
    vim.fn.writefile({}, path)
    vim.fn.setfperm(dir .. "/real", "r-xr-xr-x")
    edit_and_save(path)
    vim.fn.setfperm(dir .. "/real", "rwxr-xr-x")
    assert.is_truthy(table.concat(vim.fn.readfile(path), "\n"):find("edited = 1", 1, true))
    assert.is_false(vim.bo[bufnr].modified)
  end)

  it("keeps the file's hard links", function()
    local path, other = dir .. "/a.ipynb", dir .. "/b.ipynb"
    vim.fn.writefile({}, path)
    assert.is_truthy(vim.uv.fs_link(path, other))
    edit_and_save(path)
    assert.are.equal(2, vim.uv.fs_stat(path).nlink)
    assert.is_truthy(table.concat(vim.fn.readfile(other), "\n"):find("edited = 1", 1, true))
  end)
end)

describe("ipynb notebooks older than nbformat 4.5", function()
  it("saves them without cell ids and keeps their minor version", function()
    local nb = ipynb.from_lines({ "# %%", "a = 1" }, { nbformat = 4, nbformat_minor = 4 })
    local saved = vim.json.decode(ipynb.encode_notebook(nb))
    assert.are.equal(4, saved.nbformat_minor)
    assert.is_nil(saved.cells[1].id)
  end)
end)

describe("ipynb empty notebooks", function()
  it("saves an untouched empty notebook with no cells", function()
    local path = vim.fn.tempname() .. ".ipynb"
    local original = ipynb.encode_notebook({ cells = {} })
    vim.fn.writefile(vim.split(original, "\n", { plain = true }), path, "b")
    local bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_set_current_buf(bufnr)
    ipynb.read_buffer(bufnr, path)
    ipynb.write_buffer(bufnr, path)
    assert.are.equal(original, table.concat(vim.fn.readfile(path, "b"), "\n"))
    vim.api.nvim_buf_delete(bufnr, { force = true })
    os.remove(path)
  end)
end)

describe("ipynb text above the first marker", function()
  it("saves as a code cell of its own and keeps the others' outputs", function()
    local path = vim.fn.tempname() .. ".ipynb"
    local out = { output_type = "stream", name = "stdout", text = { "1\n" } }
    local original = ipynb.encode_notebook({
      cells = { { cell_type = "code", source = { "print(1)" }, outputs = { out }, execution_count = 1 } },
    })
    vim.fn.writefile(vim.split(original, "\n", { plain = true }), path, "b")
    local bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_set_current_buf(bufnr)
    ipynb.read_buffer(bufnr, path)
    vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "import os", "" })
    ipynb.write_buffer(bufnr, path)
    local saved = vim.json.decode(table.concat(vim.fn.readfile(path, "b"), "\n")).cells
    assert.are.equal(2, #saved)
    assert.are.same({ "import os" }, saved[1].source)
    assert.are.same({ out }, saved[2].outputs)
    vim.api.nvim_buf_delete(bufnr, { force = true })
    os.remove(path)
  end)
end)

describe("ipynb cell attachments", function()
  it("keeps them on an unchanged save", function()
    local png = { ["image/png"] = "iVBORw0KGgo=" }
    local path = vim.fn.tempname() .. ".ipynb"
    local original = vim.json.encode({
      nbformat = 4,
      nbformat_minor = 5,
      metadata = vim.empty_dict(),
      cells = {
        {
          id = "m0",
          cell_type = "markdown",
          metadata = vim.empty_dict(),
          attachments = { ["image.png"] = png },
          source = { "![img](attachment:image.png)" },
        },
      },
    })
    vim.fn.writefile(vim.split(original, "\n", { plain = true }), path, "b")
    local bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_set_current_buf(bufnr)
    ipynb.read_buffer(bufnr, path)
    ipynb.write_buffer(bufnr, path)
    local saved = vim.json.decode(table.concat(vim.fn.readfile(path, "b"), "\n"))
    assert.are.same({ ["image.png"] = png }, saved.cells[1].attachments)
    vim.api.nvim_buf_delete(bufnr, { force = true })
    os.remove(path)
  end)
end)

describe("ipynb cell metadata the marker shows", function()
  it("keeps editable, deletable and an empty tag list the marker leaves alone", function()
    local path = vim.fn.tempname() .. ".ipynb"
    local metadata = { editable = true, deletable = true, tags = {} }
    local original = ipynb.encode_notebook({
      cells = { { id = "c0", cell_type = "code", metadata = metadata, source = { "x = 1" } } },
    })
    vim.fn.writefile(vim.split(original, "\n", { plain = true }), path, "b")
    local bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_set_current_buf(bufnr)
    ipynb.read_buffer(bufnr, path)
    ipynb.write_buffer(bufnr, path)
    assert.are.equal(original, table.concat(vim.fn.readfile(path, "b"), "\n"))
    vim.api.nvim_buf_delete(bufnr, { force = true })
    os.remove(path)
  end)
end)

describe("ipynb files that cannot be written", function()
  it("opens them 'readonly', like Vim opens other files", function()
    local path = vim.fn.tempname() .. ".ipynb"
    vim.fn.writefile({ '{"cells": []}' }, path)
    vim.fn.setfperm(path, "r--r--r--")
    local bufnr = vim.api.nvim_create_buf(false, false)
    ipynb.read_buffer(bufnr, path)
    assert.is_true(vim.bo[bufnr].readonly)
    vim.api.nvim_buf_delete(bufnr, { force = true })
    os.remove(path)
  end)
end)

describe("ipynb files that cannot be read as notebooks", function()
  for name, text in pairs({
    ["truncated JSON"] = '{\n "cells": [\n',
    ["an nbformat 3 file"] = '{"nbformat": 3, "worksheets": []}\n',
  }) do
    it("shows the text of " .. name .. " and refuses to save over it", function()
      local path = vim.fn.tempname() .. ".ipynb"
      vim.fn.writefile(vim.split(text, "\n", { plain = true }), path, "b")
      local bufnr = vim.api.nvim_create_buf(false, false)
      vim.api.nvim_buf_set_name(bufnr, path)
      vim.api.nvim_set_current_buf(bufnr)
      ipynb.read_buffer(bufnr, path)
      assert.are.same(vim.fn.readfile(path), vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
      vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "x = 1" })
      ipynb.write_buffer(bufnr, path)
      assert.are.equal(text, table.concat(vim.fn.readfile(path, "b"), "\n"))
      vim.api.nvim_buf_delete(bufnr, { force = true })
      os.remove(path)
    end)
  end
end)

describe("ipynb matching buffer cells to stored ones", function()
  -- Buffer lines:
  -- 1 "# %%" 2 "df.head()"        3 ""
  -- 4 "# %%" 5 "df = df.dropna()" 6 ""
  -- 7 "# %%" 8 "df.head()"
  local nb

  local function code(id, source)
    local out = { output_type = "stream", name = "stdout", text = { "OUT-" .. id } }
    return { id = id, cell_type = "code", metadata = vim.empty_dict(), execution_count = 1, outputs = { out }, source = { source } }
  end

  before_each(function()
    nb = { cells = { code("A", "df.head()"), code("B", "df = df.dropna()"), code("C", "df.head()") } }
  end)

  --- Each expected cell is { id, output }; id = false asks for a new id.
  local function assert_saved(saved, expected)
    assert.are.equal(#expected, #saved)
    for i, want in ipairs(expected) do
      local got = saved[i]
      if want[1] then
        assert.are.equal(want[1], got.id, "id of cell " .. i)
      else
        assert.is_nil(({ A = true, B = true, C = true })[got.id], "id of cell " .. i)
      end
      local texts = {}
      for j, out in ipairs(got.outputs) do
        texts[j] = table.concat(out.text)
      end
      assert.are.same(want[2] and { want[2] } or {}, texts, "outputs of cell " .. i)
    end
  end

  local function from_lines(lines)
    local _, state = ipynb.to_lines(nb)
    return ipynb.from_lines(lines, state).cells
  end

  it("keeps the second of two identical cells when the first is deleted", function()
    assert_saved(from_lines({ "# %%", "df = df.dropna()", "", "# %%", "df.head()" }), { { "B", "OUT-B" }, { "C", "OUT-C" } })
  end)

  it("keeps an edited cell's entry when a cell is inserted above it", function()
    assert_saved(
      from_lines({ "# %%", "x = 0", "", "# %%", "df.head(3)", "", "# %%", "df = df.dropna()", "", "# %%", "df.head()" }),
      { { false }, { "A", "OUT-A" }, { "B", "OUT-B" }, { "C", "OUT-C" } }
    )
  end)

  it("saves a report on the cell it ran, after a cell was inserted above", function()
    local bufnr = vim.api.nvim_create_buf(false, true)
    local lines, state = ipynb.to_lines(nb)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.b[bufnr].ipynb_state = state
    vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "# %%", "import pandas as pd", "" })
    -- the dropna cell, now the third one
    ipynb.update_cell_outputs(bufnr, 2, 2, { { output_type = "stream", name = "stdout", text = "NEW\n" } })
    local saved = vim.json.decode(ipynb.buffer_to_json(bufnr)).cells
    assert_saved(saved, { { false }, { "A", "OUT-A" }, { "B", "NEW\n" }, { "C", "OUT-C" } })
  end)
end)
