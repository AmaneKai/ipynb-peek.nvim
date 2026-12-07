--- Markdown cells of `.ipynb` buffers read as markdown: the markdown parser is
--- injected into their "# " comment lines, plain text loses the comment color
--- and the "# " prefix is concealed. Buffer text and the saved notebook are
--- untouched. Queries live in extras/markdown-cells and join the runtimepath
--- only when this is enabled; the injection itself goes only into the parsers
--- of notebook buffers.
local cells = require("ipynb-peek.cells")

local M = {}

-- The cells parse with the markdown grammar as ipynb_markdown and their HTML
-- blocks with the html grammar as ipynb_html: same highlights, no folds, since
-- markdown sections and html elements would run on across the code cells.
local LANG = "ipynb_markdown"
local ALIASES = { ipynb_markdown = "markdown", ipynb_html = "html" }

-- Each markdown cell's "# " lines become one combined document; the cell
-- marker contributes only its newline so cells stay separate blocks.
local CELL_INJECTION = [[
((comment) @injection.content
  (#ipynb-peek-markdown? @injection.content)
  (#ipynb-peek-markdown-range! @injection.content "source")
  (#set! injection.language "ipynb_markdown")
  (#set! injection.combined))
]]

local opts = { conceal_prefix = true }
local initialized = false
local registered = false
local indent_patched = false
local row_cache = {}

local function queries_dir()
  local source = debug.getinfo(1, "S").source
  local file = source:match("^@(.*)$") or source
  return vim.fn.fnamemodify(file, ":h:h:h") .. "/extras/markdown-cells"
end

local function register_language()
  if registered then
    return
  end
  for alias, lang in pairs(ALIASES) do
    local path = vim.api.nvim_get_runtime_file("parser/" .. lang .. ".*", false)[1]
    local ok, added = false, false
    if path then
      ok, added = pcall(vim.treesitter.language.add, alias, { path = path, symbol_name = lang })
    end
    if alias == LANG then
      -- Neovim 0.10 returns nothing on success and raises on failure.
      registered = ok and (added == true or vim.fn.has("nvim-0.11") == 0)
    end
  end
end

-- nvim-treesitter's indentexpr indents by the smallest tree whose root spans
-- the line, and the combined cell trees span the code cells between them.
local function skip_in_ts_indent()
  if indent_patched then
    return
  end
  indent_patched = true
  local ok, indent = pcall(require, "nvim-treesitter.indent")
  if ok and type(indent) == "table" and type(indent.comment_parsers) == "table" then
    for alias in pairs(ALIASES) do
      indent.comment_parsers[alias] = true
    end
  end
end

--- Maps 0-based rows of markdown cells to "marker" or "body" plus the width of
--- each body row's comment prefix; false for buffers that are not notebooks.
--- Cached per changedtick, since the predicates below run for every comment
--- node on each parse and redraw.
local function markdown_rows(buf)
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local entry = row_cache[buf]
  if entry and entry.tick == tick then
    return entry.rows, entry.prefix
  end
  local rows, prefix = false, {}
  if vim.api.nvim_buf_get_name(buf):sub(-6) == ".ipynb" then
    register_language()
    rows = {}
    local parsed, lines = cells.snapshot(buf)
    for _, cell in ipairs(parsed) do
      if cell.cell_type == "markdown" then
        rows[cell.start_line - 1] = "marker"
        for row = cell.start_line, cell.end_line - 1 do
          rows[row] = "body"
          prefix[row] = lines[row + 1]:sub(1, 2) == "# " and 2 or 1
        end
      end
    end
  end
  row_cache[buf] = { tick = tick, rows = rows, prefix = prefix }
  return rows, prefix
end

local function first_node(nodes)
  return type(nodes) == "table" and nodes[1] or nodes
end

local function is_markdown(match, _, source, pred)
  local node = first_node(match[pred[2]])
  if not node or type(source) ~= "number" then
    return false
  end
  local row, col = node:range()
  local rows = col == 0 and markdown_rows(source)
  local kind = rows and rows[row]
  if not kind or not registered then
    return false
  end
  local want = pred[3]
  if want == "prefix" then
    return kind == "body" and opts.conceal_prefix
  end
  return want == nil or kind == want
end

--- Narrows a markdown comment node to: "source" (text after the prefix plus
--- the newline, for the injection), "text" (text after the prefix) or
--- "prefix" (the "# " itself).
local function markdown_range(match, _, source, pred, metadata)
  local id = pred[2]
  local node = first_node(match[id])
  if not node then
    return
  end
  local row, _, _, end_col = node:range()
  local mode = pred[3]
  local rows, prefix = markdown_rows(source)
  local start_col = rows[row] == "marker" and end_col or prefix[row]
  local range
  if mode == "prefix" then
    range = { row, 0, row, start_col }
  elseif mode == "text" then
    range = { row, start_col, row, end_col }
  elseif row + 1 < vim.api.nvim_buf_line_count(source) then
    range = { row, start_col, row + 1, 0 }
  else
    range = { row, start_col, row, end_col }
  end
  metadata[id] = metadata[id] or {}
  metadata[id].range = range
end

local function set_highlights()
  local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  vim.api.nvim_set_hl(0, "@ipynb_peek.markdown", {
    fg = normal.fg,
    ctermfg = normal.ctermfg,
    default = true,
  })
  for name in pairs(vim.api.nvim_get_hl(0, {})) do
    for alias, lang in pairs(ALIASES) do
      local base = name:match("^(@.+)%." .. lang .. "$")
      if base then
        vim.api.nvim_set_hl(0, base .. "." .. alias, { link = name, default = true })
      end
    end
  end
end

local function set_window_options(win)
  if vim.wo[win].conceallevel < 2 then
    vim.wo[win][0].conceallevel = 2
  end
end

--- Creates the python parser of notebook buffer {buf} with the cell injection
--- added to its injection query, so later get_parser() calls reuse it. Runs on
--- read before the lines go in: on a reload 'filetype' is still python, and a
--- treesitter foldexpr evaluated on that change would create a parser without
--- the injection first.
function M.attach(buf)
  if not initialized then
    return
  end
  register_language()
  skip_in_ts_indent()
  local source = {}
  for _, file in ipairs(vim.treesitter.query.get_files("python", "injections")) do
    source[#source + 1] = table.concat(vim.fn.readfile(file), "\n")
  end
  source[#source + 1] = CELL_INJECTION
  -- A missing or incompatible python parser must not stop the notebook from opening.
  pcall(vim.treesitter.get_parser, buf, "python", { injections = { python = table.concat(source, "\n") } })
end

function M.setup(user_opts)
  opts = vim.tbl_extend("force", opts, user_opts or {})
  if initialized then
    return
  end
  initialized = true

  vim.treesitter.query.add_predicate("ipynb-peek-markdown?", is_markdown, { force = true })
  vim.treesitter.query.add_directive("ipynb-peek-markdown-range!", markdown_range, { force = true })
  vim.opt.runtimepath:append(queries_dir())
  register_language()

  set_highlights()
  local group = vim.api.nvim_create_augroup("IpynbPeekMarkdown", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = set_highlights })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(args)
      row_cache[args.buf] = nil
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    pattern = "*.ipynb",
    callback = function()
      if opts.conceal_prefix then
        set_window_options(vim.api.nvim_get_current_win())
      end
    end,
  })
end

return M
