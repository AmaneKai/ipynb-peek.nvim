# ipynb-peek.nvim

Edit and run `.ipynb` notebooks in Neovim, with a live preview in your browser.

The plugin also finds **stale cells**. A cell is stale when its code, or code that it depends on, changed after its last run.

## Features

- **Edit notebooks as text.** Neovim shows an `.ipynb` file as `# %%` cells and saves it back as `.ipynb`.
- **See a live preview.** The browser follows your edits, your cursor and the cell outputs.
- **Find stale cells.** The plugin reads your Python code without running it.
- **Run only what you need.** Run one cell, all cells, or the cells that depend on each other.
- **Stay small.** You do not need Node.js, `jupytext` or other Neovim plugins.

## Requirements

- Neovim 0.10 or later
- Python 3
- `jupyter_client` and `ipykernel`, to run code (`pip install ipykernel`)

Optional: `pygments` adds code colors. `latex2mathml` improves math display.

## Quick start

1. Install the plugin with [lazy.nvim](https://github.com/folke/lazy.nvim):

   ```lua
   { "AmaneKai/ipynb-peek.nvim", opts = {} }
   ```

2. Check your setup with `:checkhealth ipynb-peek`.
3. Open a notebook: `nvim notebook.ipynb`.
4. Start the preview with `<leader>jo`.
5. Move the cursor into a code cell. Run it with `<leader>jr`.

## How it works

Neovim starts one Python process, the server. The server sends HTML to your browser and sends your code to the Jupyter kernel (the program that runs the code).

![Neovim talks to server.py. The server talks to the Jupyter kernel and the browser, and uses dag.py and render.py.](docs/architecture.svg)

- Neovim and the server exchange one JSON message per line.
- The server updates the browser with Server-Sent Events (SSE), a one-way live stream.
- The server accepts connections only from your computer (`127.0.0.1`). The preview address contains a secret token.

## Commands

| Command | Key | Action |
| --- | --- | --- |
| **Preview** | | |
| `:IpynbPeekOpen` | `<leader>jo` | Start the server and open the preview |
| `:IpynbPeekClose` | `<leader>jc` | Stop the server and the kernel |
| `:IpynbPeekStart` | | Start the kernel without the preview |
| `:IpynbPeekCloseAll` | | Stop every notebook's server and kernel |
| **Run** | | |
| `:IpynbPeekRunCell` | `<leader>jr` | Run the current cell |
| `:IpynbPeekRunCellAndAdvance` | `<leader>jn` | Run the current cell and go to the next cell |
| `:IpynbPeekRunAll` | `<leader>jR` | Run all code cells, except cells tagged `skip-run-all` |
| `:IpynbPeekRunAffected` | `<leader>ja` | Run the current cell and all cells that depend on it |
| `:IpynbPeekRunSlice` | `<leader>js` | Run the current cell and only the cells that it needs |
| **Outputs** | | |
| `:IpynbPeekOutput [on\|off\|toggle]` | | Show cell outputs in the buffer |
| `:IpynbPeekOutputOpen` | | Open the full output of the current cell |
| **Inspect** | | |
| `:IpynbPeekDeps` | `<leader>jd` | Show what the cell needs and what uses it |
| `:IpynbPeekAudit` | `<leader>jA` | Find problems that can change results on a new run |
| `:IpynbPeekOutline` | | List headings and code cells |
| `:IpynbPeekVariables` | | List kernel variables |
| **Kernel** | | |
| `:IpynbPeekRestartKernel` | `<leader>jK` | Restart the kernel. Cells it stops show as not completed |
| `:IpynbPeekInterruptKernel` | `<leader>ji` | Stop the running code |
| `:IpynbPeekSelectKernel` | | Choose another kernel |
| **Move and export** | | |
| `:IpynbPeekNextCodeCell` | `<leader>jj` | Go to the next code cell |
| `:IpynbPeekPreviousCodeCell` | `<leader>jk` | Go to the previous code cell |
| `:IpynbPeekGotoCell [n]` | `<leader>jg` | Go to cell number `n`, starting at 1 |
| `:IpynbPeekExport {html\|report\|pdf} [path]` | | Export the notebook. `pdf` opens the print window |

### Motions and text objects

| Key | Action |
| --- | --- |
| `ic` / `ac` | Select inside the cell / the whole cell |
| `]c` / `[c` | Go to the next / previous cell |
| `]e` / `[e` | Go to the next / previous cell with an error |
| `]s` / `[s` | Go to the next / previous stale cell |

## Configuration

All settings are optional. These are the defaults:

```lua
require("ipynb-peek").setup({
  python = nil,              -- path to Python; nil uses python3, then python
  browser = "default",       -- "default", "app", a command such as { "surf" }, or false (SSH)
  app_browser = nil,         -- browser for "app"; nil picks Brave, Chromium or Chrome
  copy_url = false,          -- with browser = false, also copy the preview address
  port = nil,                -- preview port; nil picks a free one
  preview_html = false,      -- show raw HTML in markdown cells
  preview_apps = false,      -- show local apps such as Gradio inside the preview
  theme = "auto",            -- "auto" or "nvim" (see Preview colors)
  theme_colors = {},         -- colors for theme = "nvim"
  markdown = {
    enable = false,          -- show markdown cells as markdown in Neovim
    conceal_prefix = true,   -- hide the "# " at the start of their lines
  },
  inline_status = true,      -- show run and stale marks in the buffer
  text_objects = {},         -- false turns off the motions and text objects
  debounce_ms = 60,          -- the *_ms settings are delays in milliseconds
  cursor_debounce_ms = 50,
  sync_debounce_ms = 150,
  startup_timeout_ms = 10000,
  line_sync = "off",         -- "off", "forward" or "both" (see Scroll sync)
  start_on_run = false,      -- a run with no session starts the kernel without the preview
  kernel_per_notebook = false, -- each notebook gets its own server and kernel
  new_cell_on_advance = false, -- run and advance on the last cell adds a new code cell
  output = {
    enable = false,          -- show outputs under code cells (see Outputs in Neovim)
    max_lines = 12,          -- rows per output block
    images = "placeholder",  -- "inline" draws PNG images in kitty or ghostty
    image_lines = 20,        -- rows an inline image takes at most
    gutter = "│ ",           -- text before every output row
    header = false,          -- function(width, info) for a row above each block
    fill = false,            -- pad rows to the full width
    gap = 0,                 -- blank rows between a cell and its outputs
    edge = false,            -- text at the right end of every output row
    margin = 0,              -- columns left free at the right
  },
  keymaps = {                -- false turns off all of these
    open = "<leader>jo",
    close = "<leader>jc",
    run_cell = "<leader>jr",
    run_cell_advance = "<leader>jn",
    run_all = "<leader>jR",
    run_affected = "<leader>ja",
    run_slice = "<leader>js",
    deps = "<leader>jd",
    audit = "<leader>jA",
    restart_kernel = "<leader>jK",
    interrupt_kernel = "<leader>ji",
    next_cell = "<leader>jj",
    prev_cell = "<leader>jk",
    goto_cell = "<leader>jg",
    start = false,           -- these three have no key by default
    toggle_output = false,
    open_output = false,
  },
})
```

### Preview window

`browser = "app"` opens the preview in its own window, without tabs or an address bar. It needs Brave, Chromium or Chrome. On macOS, set `app_browser` to the full path of the program, for example `"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"`.

A command of your own can use `{url}`, for example `{ "chromium", "--app={url}" }`. Without `{url}`, the address goes at the end.

### Scroll sync

By default the preview follows the cell under the cursor.

- `line_sync = "forward"`: the preview follows the cursor line and keeps it at the same height as in the Neovim window.
- `line_sync = "both"`: scrolling or clicking in the preview also moves the cursor. A double click on a line focuses the notebook window and fires the `User IpynbPeekFocus` event (`data = { bufnr, cell, line }`), so your config can bring the terminal to the front.

Markdown cells follow by block (heading, paragraph, list item). Links, buttons and selected text are left alone. `scrolloff` limits how high or low a clicked line can sit in Neovim. The setting is read when the preview opens.

### Over SSH

Set `browser = false` and a fixed port such as `port = 8899`. On your own computer, run `ssh -L 8899:127.0.0.1:8899 host`. Then open the address that Neovim shows. With `copy_url = true`, the address also goes to your clipboard.

### Several notebooks

By default one session runs at a time. To start one in another notebook, close the first with `:IpynbPeekClose`.

With `kernel_per_notebook = true`, every notebook gets its own session: its own server, kernel and preview. Several notebooks run at the same time and keep their own variables. Each one is another Python server and kernel in memory.

- Commands act on the notebook in the current buffer. `:IpynbPeekClose` stops only that notebook's session. `:IpynbPeekCloseAll` stops all of them.
- With `start_on_run = true`, a run in a notebook without a session starts its own.
- With a fixed `port`, the first session uses `port`, the next ones `port + 1`, `port + 2` and so on. Over SSH, forward each of them.
- With `browser = "app"`, each notebook gets its own window.
- While more than one runs, messages from a session start with the notebook's file name.
- The statusline shows the kernel of the notebook in its window. Other windows show the notebook used last.

### HTML in markdown cells

With `preview_html = true`, the preview shows raw HTML in markdown cells and removes scripts and other unsafe parts. Images can then come from anywhere in the project (the folder with `.git`).

### Apps in the preview

With `preview_apps = true`, a cell that shows a local web app, such as a Gradio demo or an IPython `IFrame`, shows it inside the preview in a sandboxed frame. Only addresses on your own computer (`localhost` or `127.0.0.1`) are allowed. Outputs saved in the notebook and exported pages show a link to the app instead. In recent Chrome, Chromium and Brave a running app keeps its state when the page updates; other browsers reload it.

### Preview colors

By default the preview follows the browser's light or dark setting. With `theme = "nvim"`, it takes its colors from your colorscheme and changes with `:colorscheme`.

`theme_colors` sets single colors as `"#rrggbb"`. `bg` is used only when the colorscheme has no background (a transparent one). Other keys, such as `fg`, `accent`, `link` or `code_bg`, always win over the colorscheme. A `dark` or `light` table applies only on that background:

```lua
theme = "nvim",
theme_colors = { bg = "#0b0e12", light = { accent = "#005f87" } },
```

### Outputs in Neovim

With `output = true`, each code cell shows its outputs below it as virtual lines, saved outputs included, and they update while the cell runs. A block shows at most `max_lines` rows. A last "... N more lines" row stands for the rest, and `:IpynbPeekOutputOpen` opens the full output in a split.

Images and HTML show as one-line placeholders. With `images = "inline"`, PNG images are drawn in the block in kitty or ghostty, also inside tmux. This needs [snacks.nvim](https://github.com/folke/snacks.nvim).

`:IpynbPeekOutput` turns the blocks on or off for the current buffer. Without `output.enable` in `setup()`, outputs then appear when a cell finishes, not while it runs.

With `start_on_run = true`, a run command starts the kernel when no session is running, without opening the preview. `:IpynbPeekOpen` opens it later.

When a cell calls `input()` or `getpass`, Neovim asks for the answer, and so does the preview when it is open. The first answer goes to the kernel.

### Markdown cells in Neovim

With `markdown = true`, markdown cells get markdown highlighting in the buffer. The `# ` at the start of each line is hidden, and normally shows again on the cursor line. The saved file does not change.

This needs the `python`, `markdown` and `markdown_inline` treesitter parsers (`html` for HTML blocks), and treesitter highlighting for Python. `:checkhealth ipynb-peek` tells you what is missing. Call `setup()` when Neovim starts. To turn the option off again, restart Neovim.

All markdown cells are read as one document. A code fence or HTML comment left open in one cell runs on into the next markdown cell.

### Statusline

To show the kernel state in [lualine](https://github.com/nvim-lualine/lualine.nvim):

```lua
local peek = require("ipynb-peek.statusline")

require("lualine").setup({
  sections = {
    lualine_x = { { peek.kernel_status, cond = peek.is_active } },
  },
})
```

The statusline shows text such as `● python3 (busy: 2.1s)`, `○ python3 (idle, 2 stale)` or `◌ python3 (starting)`.

## Limits of stale cell detection

The plugin reads code without running it, so it can miss some dependencies:

- Names that code creates while it runs (`exec`, `eval`, `globals()[k] = v`, `from mod import *`).
- Changes outside Python variables, such as files, databases, random seeds and environment variables.
- Changes through a second name. In `b = a; b.append(1)`, the plugin marks only `b` as changed, not `a`.

To be sure of your results, run `:IpynbPeekRestartKernel` and then `:IpynbPeekRunAll`.

## Development

```sh
make test      # Lua and Python tests
make testlua   # Lua tests in headless Neovim (uses plenary.nvim)
make testpy    # Python tests
make teste2e   # tests with a real Jupyter kernel
make diagram   # rebuild docs/architecture.svg (needs Typst)
```

## License

MIT. See [LICENSE](LICENSE).
