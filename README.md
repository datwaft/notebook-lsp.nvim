# notebook-lsp.nvim

Language servers for [jupytext](https://jupytext.readthedocs.io) Markdown
notebooks in Neovim, through the LSP notebook protocol (`notebookDocument/*`).

You edit the notebook as one Markdown buffer. Your language servers (ty, ruff,
basedpyright, ...) see a notebook whose cells are the code cells jupytext would
produce, so diagnostics, completion, hover, code actions, formatting, rename
and the rest work inside cells, and names are shared across them.

Unlike [otter.nvim](https://github.com/jmbuhr/otter.nvim), there are no hidden
buffers for servers to attach to, and no extra clients: the servers that serve
your `.py` files serve your notebooks too, through the protocol editors such
as VS Code use for Jupyter notebooks.

> [!NOTE]
> Early, and used by its author for now: it isn't announced yet, and may change
> without notice.

## Requirements

- Neovim 0.13.0 with LuaJIT (for `table.new`)
- Language servers that support the LSP notebook protocol: the plugin knows
  [ty](https://github.com/astral-sh/ty), [ruff](https://github.com/astral-sh/ruff),
  [basedpyright](https://github.com/DetachHead/basedpyright) and
  [pyright](https://github.com/microsoft/pyright), configured for example by
  [nvim-lspconfig](https://github.com/neovim/nvim-lspconfig)

## Installation

With `vim.pack`:

```lua
vim.pack.add({ "https://github.com/datwaft/notebook-lsp.nvim" })
```

Or with [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{ "datwaft/notebook-lsp.nvim", lazy = false }
```

Don't lazy-load it: it must extend the servers' configs before they attach.
Loading it only does that.

## Usage

There is nothing to set up: enable the servers with `vim.lsp.enable()` as
usual. When you open a jupytext Markdown notebook, the ones for its kernel's
language attach to it, through the same clients that serve your `.py` files.

The plugin adds Markdown to the server's resolved filetypes and advertises
notebook synchronization. Only matching notebooks reach the server's root
resolver. A resolver can decline attachment, and a custom `reuse_client`
policy can keep clients separate. Ordinary files retain their language IDs.

### Configuration compatibility

> [!WARNING]
> This experimental implementation wraps the shared `__index` hook on
> the metatable of `vim.lsp.config`. It delegates to the previous resolver.
> A plugin that replaces the hook without delegating can bypass notebook
> support. Plugins that cache results, rely on table identity or wrap the
> same callbacks may conflict in either load order.

Use `vim.lsp.config("ty", { ... })` to merge changes or assign a complete
config with `vim.lsp.config.ty = { ... }`. Treat the resolved table as
read-only. Direct field edits such as `vim.lsp.config.ty.root_dir = root`
may disappear on the next lookup. Some nested tables are shared, so
mutating those can affect other consumers. Updates apply to future attachments.
Restart running clients to change startup options or negotiated capabilities.

## Configuration

### Servers

`vim.g.notebook_lsp.servers` adds servers to the ones the plugin extends, by
their `vim.lsp.config` name, and leaves out the ones set to `false`:

```lua
vim.g.notebook_lsp = {
  servers = {
    my_pyright = { "python" }, -- the server's own filetypes
    pyright = false,
  },
}
```

The listed filetypes are a fallback when the resolved server config has no
filetypes. The effective list determines which kernel languages can attach.
The server must support the LSP notebook protocol: one that doesn't is detached from
notebooks without seeing them.

The plugin reads `vim.g.notebook_lsp` when it loads, so set it before then:
early in your config, or in the `init` function of a lazy.nvim spec. Assign it
as a whole: Neovim can't change a field of a table in `vim.g`
(`vim.g.notebook_lsp.servers = ...` does nothing). Unknown options and invalid
values are errors.

To extend a server later, call the function the plugin uses:

```lua
require("notebook_lsp").extend("my_pyright", { "python" })
```

It affects the notebooks that attach afterwards.

### Notebooks

To keep the servers away from a notebook, set `vim.b.notebook_lsp = false` in
it before its filetype is set, for example in `after/ftplugin/markdown.lua`:

```lua
if vim.api.nvim_buf_get_name(0):match("/private/") then
  vim.b.notebook_lsp = false
end
```

Neovim enables filetype plugins before it loads your config, so they run
before `vim.lsp.enable()` attaches servers. Setting it later doesn't detach
servers that are already attached.

### Disabling the plugin

`vim.g.loaded_notebook_lsp = true` before the plugin loads disables it.

## Lua API

For your own mappings and commands, such as a text object for a cell or a code
action on save:

```lua
local notebook_lsp = require("notebook_lsp")

-- Whether the plugin serves the buffer as a notebook: one in the language of a
-- server it extends, once its filetype is set
notebook_lsp.is_notebook(bufnr)

-- The notebook's code cells, in order, each as { id, start, lines }: `start`
-- is the 0-based row of its first line of code, and `id` stays with the cell
-- while lines are added or removed around it
notebook_lsp.cells(bufnr)

-- The cell whose code has the 0-based `row`, or nil
notebook_lsp.cell_at(bufnr, row)
```

`bufnr` can be 0 or nil for the current buffer. `cells()` and `cell_at()` fail
for a buffer that isn't a notebook.

## Known issues

See the [open issues](https://github.com/datwaft/notebook-lsp.nvim/issues).

## Development

See [DEVELOPMENT.md](DEVELOPMENT.md) to work on it, and
[ARCHITECTURE.md](ARCHITECTURE.md) for how it works.

## License

[MIT](LICENSE). The notebook cell reader is ported from
[jupytext](https://github.com/mwouts/jupytext) (MIT, © Marc Wouts); see
[THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES).
