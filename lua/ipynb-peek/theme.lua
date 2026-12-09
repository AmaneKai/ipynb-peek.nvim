--- Colorscheme palette for the preview page (theme = "nvim").
local M = {}

-- palette key -> highlight groups, the first one that sets a foreground wins
local UI = {
  fg = { "Normal" },
  accent = { "@function", "Function" },
  link = { "@markup.link.url", "Underlined", "@function", "Function" },
  active = { "FloatBorder", "WinSeparator", "@function", "Function" },
  ok = { "DiagnosticOk", "String" },
  warn = { "DiagnosticWarn", "WarningMsg" },
  err = { "DiagnosticError", "ErrorMsg" },
  raw = { "@markup.raw.markdown_inline", "@markup.raw" },
}
for level = 1, 6 do
  local heading = "@markup.heading." .. level
  UI["h" .. level] = { heading .. ".markdown", heading, "@markup.heading", "Title" }
end

-- code tokens, keyed by the pygments class the page colors with them
local CODE = {
  k = { "@keyword", "Keyword", "Statement" },
  kn = { "@keyword.import", "Include", "@keyword", "Keyword" },
  ow = { "@keyword.operator", "@keyword", "Keyword" },
  kc = { "@boolean", "Boolean", "@constant.builtin", "Constant" },
  kt = { "@type.builtin", "Type" },
  s = { "@string", "String" },
  sd = { "@string.documentation", "@string", "String" },
  sr = { "@string.regexp", "@string", "String" },
  se = { "@string.escape", "SpecialChar", "Special" },
  si = { "@punctuation.special", "Special" },
  c = { "@comment", "Comment" },
  m = { "@number", "Number" },
  mf = { "@number.float", "Float", "@number", "Number" },
  nf = { "@function", "Function" },
  nc = { "@type", "Type" },
  nb = { "@function.builtin", "Special" },
  bp = { "@variable.builtin", "Special" },
  ne = { "@type.builtin", "Type" },
  nn = { "@module", "@namespace" },
  nd = { "@attribute", "PreProc" },
  vm = { "@constant.builtin", "Constant" },
  n = { "@variable", "Identifier" },
  fc = { "@function.call", "@function", "Function" },
  o = { "@operator", "Operator" },
  p = { "@punctuation.delimiter", "Delimiter" },
  pb = { "@punctuation.bracket", "Delimiter" },
  -- classes the page adds where pygments is coarser than treesitter
  pa = { "@variable.parameter" },
  ct = { "@constructor" },
  cb = { "@constant.builtin", "@constant", "Constant" },
  kfn = { "@keyword.function" },
  kty = { "@keyword.type" },
  kre = { "@keyword.return" },
  kif = { "@keyword.conditional", "Conditional" },
  klo = { "@keyword.repeat", "Repeat" },
  kex = { "@keyword.exception", "Exception" },
  kco = { "@keyword.coroutine" },
  no = { "@constant", "Constant" },
  ty = { "@type", "Type" },
}

-- the code highlighter tries @group.lang before @group, and so do we
local function with_lang(groups, lang)
  local out = {}
  for _, name in ipairs(groups) do
    if lang and name:sub(1, 1) == "@" then
      out[#out + 1] = name .. "." .. lang
    end
    out[#out + 1] = name
  end
  return out
end

local function resolve(groups, attr, unless)
  for _, name in ipairs(groups) do
    local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
    if ok and hl[attr] then
      local value = string.format("#%06x", hl[attr])
      if value ~= unless then
        return value, hl
      end
    end
  end
end

local function is_color(value)
  return type(value) == "string" and value:match("^#%x%x%x%x%x%x$") ~= nil
end

--- Splits theme_colors into the valid part and the names of rejected entries.
--- Values must be "#rrggbb"; `dark` and `light` hold per-background tables.
function M.clean(colors)
  local clean, bad = {}, {}
  local function walk(src, dst, prefix)
    for key, value in pairs(src) do
      local by_background = prefix == "" and (key == "dark" or key == "light")
      if by_background and type(value) == "table" then
        dst[key] = {}
        walk(value, dst[key], key .. ".")
      elseif not by_background and type(key) == "string" and is_color(value) then
        dst[key] = value
      else
        bad[#bad + 1] = prefix .. tostring(key)
      end
    end
  end
  if type(colors) == "table" then
    walk(colors, clean, "")
  elseif colors ~= nil then
    bad[1] = "theme_colors"
  end
  table.sort(bad)
  return clean, bad
end

--- Returns { mode, colors, italic, bold } for the server's theme command.
--- `overrides` are theme_colors: `bg` only fills in for a transparent Normal,
--- other keys win over the colorscheme; a `dark`/`light` table applies on that
--- background only. `lang` (the buffer filetype) picks @group.lang captures.
function M.collect(overrides, lang)
  local mode = vim.o.background == "light" and "light" or "dark"
  local forced = {}
  local by_mode = (overrides or {})[mode]
  for _, src in ipairs({ overrides or {}, type(by_mode) == "table" and by_mode or {} }) do
    for key, value in pairs(src) do
      if is_color(value) then
        forced[key] = value
      end
    end
  end
  local colors, italic, bold = {}, {}, {}
  local function take(key, groups)
    local value, hl = resolve(groups, "fg")
    if value then
      colors[key] = value
      if hl.italic then
        italic[#italic + 1] = key
      end
      if hl.bold then
        bold[#bold + 1] = key
      end
    end
  end
  for key, groups in pairs(UI) do
    take(key, groups)
  end
  for key, groups in pairs(CODE) do
    take(key, with_lang(groups, lang))
  end
  colors.bg = resolve({ "Normal" }, "bg") or forced.bg or resolve({ "NormalFloat" }, "bg")
  colors.surface = resolve({ "NormalFloat", "Pmenu", "StatusLine", "CursorLine" }, "bg", colors.bg)
  colors.code_bg = resolve({ "RenderMarkdownCode", "CursorLine", "ColorColumn" }, "bg", colors.bg)
  for key, value in pairs(forced) do
    if key ~= "bg" then
      colors[key] = value
    end
  end
  table.sort(italic)
  table.sort(bold)
  return { mode = mode, colors = colors, italic = italic, bold = bold }
end

return M
