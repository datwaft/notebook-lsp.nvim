-- notebook-lsp.nvim: LSP for jupytext Markdown notebooks, through the LSP
-- notebook protocol (notebookDocument/*).
--
-- Servers extended to notebooks also attach to jupytext notebooks in their
-- language, through the same clients .py files use: Neovim attaches them, and
-- the plugin translates what concerns notebook buffers on the client itself.
-- Everything else passes through untouched.
local jupytext = require("notebook_lsp.jupytext")
local Notebook = require("notebook_lsp.notebook")
local translate = require("notebook_lsp.translate")

local M = {}

-- Neovim's filetype for kernel languages whose jupytext name differs from it
local FILETYPES = { R = "r", ["c++"] = "cpp", csharp = "cs" }

-- NotebookCellKind.Code
local CODE = 2

-- The notebook type of Jupyter notebooks, as servers name it
local NOTEBOOK_TYPE = "jupyter-notebook"

--- Notebook buffers, by the URI Neovim sends their messages with.
---@type table<string, notebook_lsp.Notebook>
local notebooks = {}

-- A wiped buffer's notebook is gone with its cells, also for what servers say
-- about them after
vim.api.nvim_create_autocmd("BufWipeout", {
  group = vim.api.nvim_create_augroup("notebook_lsp.notebooks", {}),
  desc = "notebook-lsp: forget the buffer's notebook",
  callback = function(args)
    for uri, notebook in pairs(notebooks) do
      if notebook.bufnr == args.buf then
        notebooks[uri] = nil
      end
    end
  end,
})

--- Clients the plugin sits on, by id.
---@type table<integer, true>
local intercepted = {}

--- Whether `filter`, a notebook type or a NotebookDocumentFilter, names `notebook`.
---@param filter string|lsp.NotebookDocumentFilter
---@param notebook notebook_lsp.Notebook
local function names(filter, notebook)
  if type(filter) == "string" then
    return filter == "*" or filter == NOTEBOOK_TYPE
  end
  local pattern = filter.pattern
  if type(pattern) == "table" then -- a RelativePattern
    local base = pattern.baseUri
    pattern = vim.uri.to_fname(type(base) == "string" and base or base.uri) .. "/" .. pattern.pattern
  end ---@cast pattern string?
  return (filter.notebookType == nil or filter.notebookType == NOTEBOOK_TYPE)
    and (filter.scheme == nil or vim.startswith(notebook.notebook_uri, filter.scheme .. ":"))
    and (pattern == nil or vim.glob.to_lpeg(pattern):match(vim.uri.to_fname(notebook.notebook_uri)) ~= nil)
end

--- Whether the server syncs `notebook`. A selector without cells is for all
--- of them, prose included: the plugin syncs those it knows, the code cells in
--- the kernel's language.
---@param client vim.lsp.Client
---@param notebook notebook_lsp.Notebook
local function syncs_notebooks(client, notebook)
  local sync = client.server_capabilities.notebookDocumentSync
  for _, selector in ipairs(sync and sync.notebookSelector or {}) do
    local cells = selector.cells ---@type {language: string}[]?
    local in_language = cells == nil
    for _, cell in ipairs(cells or {}) do
      in_language = in_language or cell.language == notebook.filetype
    end
    if in_language and (selector.notebook == nil or names(selector.notebook, notebook)) then
      return true
    end
  end
  return false
end

--- Whether Neovim tells the server about the buffers it attaches to, as it
--- opens, changes and closes them: what the plugin tells it about notebooks
--- follows that.
---@param client vim.lsp.Client
local function syncs_text(client)
  local change = vim.tbl_get(client.server_capabilities, "textDocumentSync", "change")
  return client:supports_method("textDocument/didOpen")
    and change ~= nil
    and change ~= vim.lsp.protocol.TextDocumentSyncKind.None
end

--- The cell `uri` names, among the notebooks' cells.
---@type notebook_lsp.Locate
local function locate(uri)
  for _, notebook in pairs(notebooks) do
    local cell = notebook:cell_of(uri)
    if cell == false then
      return false, notebook
    elseif cell then
      return { notebook = notebook, cell = cell }
    end
  end
  -- Only the plugin makes cell URIs: this one is of a cell or notebook that's gone
  if vim.startswith(uri, "vscode-notebook-cell:") then
    return false
  end
end

--- The notebook of the buffer whose name is now `uri`, under that URI. After
--- `:saveas`, Neovim closes the document with the buffer's old name and opens
--- it with the new one, without attaching the buffer again.
---@param uri string
---@return notebook_lsp.Notebook?
local function renamed(uri)
  for old, notebook in pairs(notebooks) do
    if vim.api.nvim_buf_is_valid(notebook.bufnr) and vim.uri.from_buf(notebook.bufnr) == uri then
      notebooks[old] = nil
      notebooks[uri] = Notebook.new(notebook.bufnr, notebook.language, notebook.filetype)
      return notebooks[uri]
    end
  end
end

-- Requests that resolve an item of an earlier result, and the results that carry such
-- items (besides completions, whose items are recorded their own way: see to_client)
local RESOLVE = {
  ["completionItem/resolve"] = true,
  ["codeAction/resolve"] = true,
  ["codeLens/resolve"] = true,
  ["inlayHint/resolve"] = true,
  ["documentLink/resolve"] = true,
}
local RESOLVABLE = {
  ["textDocument/codeAction"] = true,
  ["textDocument/codeLens"] = true,
  ["textDocument/inlayHint"] = true,
  ["textDocument/documentLink"] = true,
}

-- Requests about an item of a call or type hierarchy, and the results that carry such items
local HIERARCHY = {
  ["callHierarchy/incomingCalls"] = true,
  ["callHierarchy/outgoingCalls"] = true,
  ["typeHierarchy/supertypes"] = true,
  ["typeHierarchy/subtypes"] = true,
}
local HIERARCHY_ITEMS = {
  ["textDocument/prepareCallHierarchy"] = true,
  ["textDocument/prepareTypeHierarchy"] = true,
  ["typeHierarchy/supertypes"] = true,
  ["typeHierarchy/subtypes"] = true,
}

--- The hierarchy items in a result of `method`, each recording the item as the
--- server gave it if it's in a cell: the requests about an item get it back as
--- it was, in its cell.
---@param method string
---@param result any
local function tag_hierarchy(method, result)
  local function tagged(item)
    if type(item) ~= "table" or type(item.uri) ~= "string" or not locate(item.uri) then
      return item
    end
    local copy = vim.tbl_extend("force", {}, item)
    translate.tag(copy, item.uri, item)
    return copy
  end
  if type(result) ~= "table" then
    return result
  elseif method == "callHierarchy/incomingCalls" or method == "callHierarchy/outgoingCalls" then
    local key = method == "callHierarchy/incomingCalls" and "from" or "to"
    return vim.tbl_map(function(call)
      return vim.tbl_extend("force", call, { [key] = tagged(call[key]) })
    end, result)
  elseif HIERARCHY_ITEMS[method] then
    return vim.tbl_map(tagged, result)
  end
  return result
end

--- The result of `method` from the server, about `where`, for Neovim: where
--- the cell is now, or nil if it's gone since. Items that may be resolved
--- later record their cell, so they resolve in it.
---@param method string
---@param result any
---@param where notebook_lsp.Where
---@param context notebook_lsp.Context
local function to_client(method, result, where, context)
  local cell_uri = where.notebook:cell_uri(where.cell.id)
  local now = locate(cell_uri)
  if not now then
    return nil
  end
  if method == "textDocument/diagnostic" and type(result) == "table" and result.items then
    -- Neovim gives the diagnostics back in code action requests, where the server gets its own
    local tagged = vim.tbl_map(function(diagnostic)
      local copy = vim.tbl_extend("force", {}, diagnostic)
      translate.tag(copy, cell_uri, diagnostic)
      return copy
    end, result.items)
    result = vim.tbl_extend("force", result, { items = tagged })
  end
  if
    (method == "textDocument/semanticTokens/full" or method == "textDocument/semanticTokens/range")
    and type(result) == "table"
    and result.data
  then
    -- In the cell as the server had it, which its tokens are about
    result =
      vim.tbl_extend("force", result, { data = translate.clamp_tokens(result.data, where.cell, context.encoding()) })
  end
  if method == "textDocument/completion" and type(result) == "table" then
    local translated = translate.to_client(result, now, context) --[[@as table]]
    -- Completion engines fill the items in with the list's defaults, each its
    -- own way, and give them back to resolve as they made them: the items
    -- record only their cell, and the row it started at, to go back to its lines
    for _, item in ipairs(translated.items or translated) do
      translate.tag_completion(item, cell_uri, now.cell.start)
    end
    return translated
  end
  if RESOLVABLE[method] and type(result) == "table" then
    -- Tagged before translating, which drops the items about cells that are gone
    local tagged = {}
    for i, original in ipairs(result) do
      tagged[i] = original
      -- A code action may be a Command, which has nothing to resolve
      if type(original) == "table" and type(original.command) ~= "string" then
        tagged[i] = vim.tbl_extend("force", {}, original)
        translate.tag(tagged[i], cell_uri, original)
      end
    end
    result = tagged
  end
  return translate.to_client(tag_hierarchy(method, result), now, context)
end

---@class (private) notebook_lsp.Target a cell a request goes to, and the request as that cell's
---@field where notebook_lsp.Where
---@field params table
---@field indexes? integer[] for a request with several positions: which of them are the cell's, in its params' order

--- The cells a request about `notebook` goes to: the cell of its position,
--- the cells of its positions, the cells its range or ranges overlap (clipped
--- to each), or every cell.
---@param notebook notebook_lsp.Notebook
---@param params table
---@return notebook_lsp.Target[]
local function targets(notebook, params)
  local function target(cell, range)
    local where = { notebook = notebook, cell = cell }
    local cell_params = translate.shift(vim.tbl_extend("force", params, { range = range }), -cell.start)
    cell_params.textDocument = vim.tbl_extend("force", cell_params.textDocument, { uri = notebook:cell_uri(cell.id) })
    local diagnostics = vim.tbl_get(params, "context", "diagnostics")
    if type(diagnostics) == "table" then
      -- A code action request for a cell is about the cell's own diagnostics
      cell_params.context.diagnostics = translate.cell_diagnostics(diagnostics, where, function(uri)
        return notebooks[uri]
      end)
    end
    return { where = where, params = cell_params }
  end
  local function before(a, b)
    return a.line < b.line or (a.line == b.line and a.character < b.character)
  end
  --- The part of `range` in the cell's code, if any. A range ends before its
  --- end: it has some of the cell if it ends after the cell's start, or if
  --- it's a position, at it.
  local function clip(cell, range)
    local start = { line = cell.start, character = 0 }
    local finish = { line = cell.start + #cell.lines, character = 0 } -- just after the cell's code
    local position = not before(range.start, range["end"])
    local ends_in = before(start, range["end"]) or (position and not before(range["end"], start))
    if before(range.start, finish) and ends_in then
      return {
        start = before(range.start, start) and start or range.start,
        ["end"] = before(finish, range["end"]) and finish or range["end"],
      }
    end
  end

  if params.position then
    local cell = notebook:cell_at(params.position.line)
    return cell and { target(cell) } or {}
  end
  local found = {}
  if params.positions then
    local by_cell = {} ---@type table<integer, notebook_lsp.Target>
    for i, position in ipairs(params.positions) do
      local cell = notebook:cell_at(position.line)
      if cell then
        if not by_cell[cell.id] then
          by_cell[cell.id] = target(cell)
          by_cell[cell.id].params.positions, by_cell[cell.id].indexes = {}, {}
          table.insert(found, by_cell[cell.id])
        end
        table.insert(by_cell[cell.id].params.positions, translate.shift(position, -cell.start))
        table.insert(by_cell[cell.id].indexes, i)
      end
    end
    return found
  end
  for _, cell in ipairs(notebook:read()) do
    if params.ranges then
      local ranges = {}
      for _, range in ipairs(params.ranges) do
        local clipped = clip(cell, range)
        if clipped then
          table.insert(ranges, clipped)
        end
      end
      if #ranges > 0 then
        local cell_target = target(cell)
        cell_target.params.ranges = translate.shift(ranges, -cell.start)
        table.insert(found, cell_target)
      end
    elseif params.range then
      local clipped = clip(cell, params.range)
      if clipped then
        table.insert(found, target(cell, clipped))
      end
    else
      table.insert(found, target(cell))
    end
  end
  return found
end

--- The semantic tokens of the cells (LSP's encoding: five numbers per token,
--- its line and start relative to the token before it) as the notebook's.
---@param results any[] by target
---@param targets_ notebook_lsp.Target[]
---@return integer[]
local function merge_tokens(results, targets_)
  local data, last_line, last_start = {}, 0, 0
  for i, target in ipairs(targets_) do
    local tokens = results[i] and results[i].data or {}
    local line, start = 0, 0 -- in the cell
    for j = 1, #tokens, 5 do
      line = line + tokens[j]
      start = tokens[j] == 0 and start + tokens[j + 1] or tokens[j + 1]
      local row = target.where.cell.start + line
      vim.list_extend(data, {
        row - last_line,
        row == last_line and start - last_start or start,
        tokens[j + 2],
        tokens[j + 3],
        tokens[j + 4],
      })
      last_line, last_start = row, start
    end
  end
  return data
end

--- One result of `method` for the notebook out of the results for its cells.
---@param method string
---@param params table the request for the notebook
---@param results any[] by target; nil for no result
---@param targets_ notebook_lsp.Target[]
local function merge(method, params, results, targets_)
  local count = #targets_
  if method == "textDocument/selectionRange" then
    if count == 0 then
      return nil
    end
    -- One range per position, in their order: outside cells, the position itself
    local ranges = {}
    for i, target in ipairs(targets_) do
      for j, index in ipairs(target.indexes) do
        ranges[index] = results[i] and results[i][j]
      end
    end
    for i, position in ipairs(params.positions) do
      ranges[i] = ranges[i] or { range = { start = position, ["end"] = position } }
    end
    return ranges
  end
  if method == "textDocument/semanticTokens/full" or method == "textDocument/semanticTokens/range" then
    -- Without a result id: the next request can't be for the changes since this one
    return { data = merge_tokens(results, targets_) }
  end

  -- A full report of the notebook's diagnostics: the cells' reports were full
  -- too. With the related reports of the cells' about other files
  if method == "textDocument/diagnostic" then
    local items, related = {}, nil ---@type lsp.Diagnostic[], table<string, any>?
    for i = 1, count do
      local report = results[i]
      if report then
        assert(report.kind == "full", "notebook-lsp: a cell's diagnostic report is not full")
        vim.list_extend(items, report.items)
        for uri, other in pairs(report.relatedDocuments or {}) do
          related = related or {}
          related[uri] = other
        end
      end
    end
    return { kind = "full", items = items, relatedDocuments = related }
  end

  local merged
  for i = 1, count do
    local result = results[i]
    if result ~= nil and result ~= vim.NIL then
      assert(
        type(result) == "table" and vim.islist(result),
        ("notebook-lsp: can't combine the results of %s for several cells"):format(method)
      )
      merged = vim.list_extend(merged or {}, result)
    end
  end

  -- A code action of a `notebook.` kind is for the whole notebook, which each
  -- cell offers: the first cell's stands for all of them
  if method == "textDocument/codeAction" and merged then
    local seen = {} ---@type table<string, true>
    merged = vim.tbl_filter(function(action)
      local kind = type(action) == "table" and action.kind
      if type(kind) ~= "string" or not vim.startswith(kind, "notebook.") then
        return true
      end
      local key = kind .. "\0" .. tostring(action.title)
      local first = not seen[key]
      seen[key] = true
      return first
    end, merged)
  end
  return merged
end

-- Ids of the requests the plugin answers itself or sends to several cells:
-- negative, so that they never clash with the ids of the client's requests
local last_request_id = 0

---@class (private) notebook_lsp.Synced what a server was told about a notebook
---@field notebook_uri string
---@field version integer
---@field cells notebook_lsp.SyncedCell[]

---@class (private) notebook_lsp.SyncedCell
---@field id integer
---@field uri string
---@field text string
---@field version integer

--- Puts the plugin between `client` and its server, once per client: Neovim's
--- messages about notebook buffers become notebookDocument/* messages, and
--- messages about other documents pass through as they are.
---@param client vim.lsp.Client
local function intercept(client)
  if intercepted[client.id] then
    return
  end
  intercepted[client.id] = true
  local language = client.get_language_id
  client.get_language_id = function(bufnr, ft)
    local book = notebooks[vim.uri.from_buf(bufnr)]
    if book and book.bufnr == bufnr then
      return book.filetype
    end
    return language(bufnr, ft)
  end
  local rpc = client.rpc

  -- By the Markdown buffer's URI
  local rejected = {} ---@type table<string, true>
  local synced = {} ---@type table<string, notebook_lsp.Synced>
  -- Whether the server was ever told about a notebook, and so knows of cells
  -- it may name in answers about other documents, also once they're gone
  local knows_cells = false
  -- What the server last published for each cell, in the cell's lines, by cell id
  local pushed = {} ---@type table<string, table<integer, lsp.Diagnostic[]>>

  ---@diagnostic disable-next-line: invisible
  local notification = client._notification

  --- Detaches the server from the notebook, which it isn't told about.
  ---@param notebook notebook_lsp.Notebook
  local function reject(notebook)
    rejected[notebook.uri] = true
    vim.schedule(function()
      vim.lsp.buf_detach_client(notebook.bufnr, client.id)
    end)
  end

  -- Neovim doesn't open buffers for servers that don't sync text documents,
  -- and the notebook isn't opened for them either: it's rejected once attached
  vim.api.nvim_create_autocmd("LspAttach", {
    group = vim.api.nvim_create_augroup(("notebook_lsp.attach.%d"):format(client.id), {}),
    desc = "notebook-lsp: detach from notebooks the server wasn't told about",
    callback = function(event)
      if client:is_stopped() then
        return true
      end
      local uri = vim.uri.from_buf(event.buf)
      local notebook = notebooks[uri]
      if event.data.client_id == client.id and notebook and not synced[uri] and not rejected[uri] then
        reject(notebook)
      end
    end,
  })

  ---@type notebook_lsp.Context
  local context = {
    locate = locate,
    encoding = function()
      return client.offset_encoding
    end,
    current = function(where, version)
      local state = synced[where.notebook.uri]
      for _, cell in ipairs(state and state.cells or {}) do
        if cell.id == where.cell.id then
          return cell.version == version and cell.text == where.cell.text
        end
      end
      return false
    end,
    skip = function(uri)
      print("Buffer ", uri, " newer than edits.") -- what Neovim prints when it skips a document's edits
    end,
  }

  --- Shows the diagnostics the server published for the notebook's cells,
  --- where the cells are now. Those of cells that are gone go with them.
  ---@param notebook notebook_lsp.Notebook
  local function show_diagnostics(notebook)
    local by_cell = pushed[notebook.uri]
    if not by_cell then
      return
    end
    local current, diagnostics = {}, {}
    for _, cell in ipairs(notebook:read()) do
      current[cell.id] = by_cell[cell.id]
      for _, diagnostic in ipairs(by_cell[cell.id] or {}) do
        local shown = translate.to_client(diagnostic, { notebook = notebook, cell = cell }, context)
        if shown ~= nil then
          -- Neovim gives it back in code action requests, where the server gets its own
          translate.tag(shown, notebook:cell_uri(cell.id), diagnostic)
          table.insert(diagnostics, shown)
        end
      end
    end
    pushed[notebook.uri] = current
    notification(client, "textDocument/publishDiagnostics", { uri = notebook.uri, diagnostics = diagnostics })
  end

  ---@param notebook notebook_lsp.Notebook
  ---@param cell notebook_lsp.SyncedCell
  local function cell_document(notebook, cell)
    return { uri = cell.uri, languageId = notebook.filetype, version = cell.version, text = cell.text }
  end

  -- Declared here for open(), which tells the server about saves
  local change ---@type fun(notebook: notebook_lsp.Notebook): boolean

  ---@param notebook notebook_lsp.Notebook
  local function open(notebook)
    knows_cells = true
    local state = { notebook_uri = notebook.notebook_uri, version = 1, cells = {} } ---@type notebook_lsp.Synced
    for _, cell in ipairs(notebook:read()) do
      table.insert(state.cells, { id = cell.id, uri = notebook:cell_uri(cell.id), text = cell.text, version = 1 })
    end
    synced[notebook.uri] = state

    -- Neovim tells servers about saves if they want them for text documents
    -- (textDocumentSync.save), while notebooks have their own option
    vim.api.nvim_create_autocmd("BufWritePost", {
      buffer = notebook.bufnr,
      group = vim.api.nvim_create_augroup(("notebook_lsp.save.%d"):format(client.id), { clear = false }),
      desc = "notebook-lsp: notebookDocument/didSave",
      callback = function()
        if synced[notebook.uri] ~= state or client:is_stopped() then
          return true -- the notebook is closed since
        end
        if vim.tbl_get(client.server_capabilities, "notebookDocumentSync", "save") then
          change(notebook) -- the changes Neovim hasn't sent yet go first
          rpc.notify("notebookDocument/didSave", { notebookDocument = { uri = state.notebook_uri } })
        end
      end,
    })

    return rpc.notify("notebookDocument/didOpen", {
      notebookDocument = {
        uri = state.notebook_uri,
        notebookType = NOTEBOOK_TYPE,
        version = state.version,
        cells = vim.tbl_map(function(cell)
          return { kind = CODE, document = cell.uri }
        end, state.cells),
      },
      cellTextDocuments = vim.tbl_map(function(cell)
        return cell_document(notebook, cell)
      end, state.cells),
    })
  end

  --- Tells the server how the cells changed since it was last told, if they did.
  ---@param notebook notebook_lsp.Notebook
  function change(notebook)
    local state = assert(synced[notebook.uri], "notebook-lsp: a change to a notebook the server doesn't have open")
    local old, new = state.cells, notebook:read()

    -- The cells that differ, as one change to the array of cells: what is
    -- left between the cells that are the same at the start and at the end
    local first, old_last, new_last = 1, #old, #new
    while first <= old_last and first <= new_last and old[first].id == new[first].id do
      first = first + 1
    end
    while old_last >= first and new_last >= first and old[old_last].id == new[new_last].id do
      old_last, new_last = old_last - 1, new_last - 1
    end

    local before, inserted = {}, {} ---@type table<integer, notebook_lsp.SyncedCell>, table<integer, true>
    for _, cell in ipairs(old) do
      before[cell.id] = cell
    end
    local structure
    if first <= old_last or first <= new_last then
      structure =
        { array = { start = first - 1, deleteCount = old_last - first + 1, cells = {} }, didOpen = {}, didClose = {} }
      for i = first, new_last do
        local cell = new[i]
        inserted[cell.id] = true
        table.insert(structure.array.cells, { kind = CODE, document = notebook:cell_uri(cell.id) })
        if not before[cell.id] then
          table.insert(
            structure.didOpen,
            cell_document(notebook, { id = cell.id, uri = notebook:cell_uri(cell.id), text = cell.text, version = 1 })
          )
        end
      end
      for i = first, old_last do
        if not inserted[old[i].id] then
          table.insert(structure.didClose, { uri = old[i].uri })
        end
      end
    end

    -- The new text of the cells that were already open: the lines that changed,
    -- or all of it if the server asks for that
    local incremental = vim.tbl_get(client.server_capabilities, "textDocumentSync", "change")
      == vim.lsp.protocol.TextDocumentSyncKind.Incremental
    local cells, text_content = {}, {}
    for _, cell in ipairs(new) do
      local known = before[cell.id]
      local version = known and known.version or 1
      if known and known.text ~= cell.text then
        version = version + 1
        local changes = { { text = cell.text } }
        if incremental then
          -- Each change applies to the text the ones before it left: the last lines go first
          local edits = translate.line_edits(known.text, cell.text)
          changes = {}
          for i = #edits, 1, -1 do
            table.insert(changes, { range = edits[i].range, text = edits[i].newText })
          end
        end
        table.insert(text_content, {
          document = { uri = notebook:cell_uri(cell.id), version = version },
          changes = changes,
        })
      end
      table.insert(cells, { id = cell.id, uri = notebook:cell_uri(cell.id), text = cell.text, version = version })
    end
    state.cells = cells

    if not structure and #text_content == 0 then
      return true
    end
    state.version = state.version + 1
    return rpc.notify("notebookDocument/didChange", {
      notebookDocument = { uri = notebook.notebook_uri, version = state.version },
      change = { cells = { structure = structure, textContent = #text_content > 0 and text_content or nil } },
    })
  end

  --- Closes the notebook the server has open for the buffer with `uri`, as
  --- it was told about it: the buffer may have another name since.
  ---@param uri string
  local function close(uri)
    local state = assert(synced[uri], "notebook-lsp: closing a notebook the server doesn't have open")
    synced[uri] = nil
    pushed[uri] = nil
    return rpc.notify("notebookDocument/didClose", {
      notebookDocument = { uri = state.notebook_uri },
      cellTextDocuments = vim.tbl_map(function(cell)
        return { uri = cell.uri }
      end, state.cells),
    })
  end

  ---@class (private) notebook_lsp.CellRequest a request about a cell
  ---@field ended boolean whether it has ended: answered, cancelled, or never sent
  ---@field id? integer the server's request id, once sent

  -- The requests about cells behind each of the plugin's own request ids
  local fanned_out = {} ---@type table<integer, notebook_lsp.CellRequest[]>

  --- Answers `callback` with `result` without asking the server, under a
  --- request id of the plugin's own.
  local function answer(result, callback, notify_reply)
    last_request_id = last_request_id - 1
    local id = last_request_id
    vim.schedule(function()
      if notify_reply then
        notify_reply(id)
      end
      callback(nil, result, id)
    end)
    return true, id
  end

  --- Sends `method` to `targets`, and answers `callback` with their results
  --- combined, under a request id of the plugin's own.
  ---@param method string
  ---@param params table the request for the notebook
  ---@param targets_ notebook_lsp.Target[]
  local function fan_out(method, params, targets_, callback, notify_reply)
    if #targets_ == 0 then
      return answer(merge(method, params, {}, targets_), callback, notify_reply)
    elseif rpc.is_closing() then
      return false
    end
    last_request_id = last_request_id - 1
    local id, results, answered, ended, failure = last_request_id, {}, 0, 0, nil
    -- About one position or range in one cell, like a hover: the cell's answer is the notebook's
    local one = #targets_ == 1 and (params.position or params.range)

    local requests = {} ---@type notebook_lsp.CellRequest[]
    fanned_out[id] = requests
    for i, target in ipairs(targets_) do
      local cell_request = { ended = false } ---@type notebook_lsp.CellRequest
      table.insert(requests, cell_request)
      -- Each ends before its answer, or without one once cancelled
      local function end_request()
        cell_request.ended = true
        ended = ended + 1
        if ended == #targets_ then
          fanned_out[id] = nil
          if notify_reply then
            notify_reply(id)
          end
        end
      end
      local sent, request_id = rpc.request(method, target.params, function(err, result)
        failure = failure or err
        results[i] = result and to_client(method, result, target.where, context)
        answered = answered + 1
        if answered < #targets_ then
          return
        elseif failure then
          callback(failure, nil, id)
        else
          callback(nil, one and results[1] or merge(method, params, results, targets_), id)
        end
      end, end_request)
      if not sent then -- the transport is closing
        end_request()
      elseif not cell_request.ended then
        cell_request.id = request_id
      end
    end
    return true, id
  end

  --- Sends a request about another document as it is. Its result may still be
  --- about cells, like a rename's edits, which become the notebook's.
  local function pass_through(method, params, callback, notify_reply)
    return rpc.request(method, params, function(err, result, id)
      if result ~= nil and knows_cells then
        result = translate.to_client(tag_hierarchy(method, result), nil, context)
      end
      callback(err, result, id)
    end, notify_reply)
  end

  client.rpc = setmetatable({
    request = function(method, params, callback, notify_reply)
      -- A hierarchy item from a cell goes back as the server gave it
      if HIERARCHY[method] and type(params) == "table" and type(params.item) == "table" then
        local cell_uri, item = translate.untag(params.item)
        local where = cell_uri and locate(cell_uri) or nil
        if cell_uri and not where then
          return answer(nil, callback, notify_reply) -- nothing to ask about an item of a cell that's gone
        end
        local sent = cell_uri and vim.tbl_extend("force", params, { item = item }) or params
        return rpc.request(method, sent, function(err, result, id)
          -- Where the item's cell is now
          local now = cell_uri and locate(cell_uri) or nil
          if cell_uri and not now then
            return callback(err, nil, id)
          end
          callback(err, result and translate.to_client(tag_hierarchy(method, result), now, context), id)
        end, notify_reply)
      end

      -- An item of an earlier result resolves in the cell it came from
      if RESOLVE[method] and type(params) == "table" then
        local completion = method == "completionItem/resolve"
        local cell_uri, item = (completion and translate.untag_completion or translate.untag)(params)
        if not cell_uri then
          return pass_through(method, params, callback, notify_reply)
        end
        local where = locate(cell_uri)
        if not where then
          return answer(params, callback, notify_reply) -- nothing to resolve in a cell that's gone
        end
        return rpc.request(method, item, function(err, result, id)
          -- Where the item's cell is now
          local now = locate(cell_uri)
          if not now then
            return callback(err, params, id)
          end
          local resolved = result and translate.to_client(result, now, context)
          if type(resolved) == "table" and completion then
            translate.tag_completion(resolved, cell_uri, now.cell.start)
          elseif type(resolved) == "table" then
            translate.tag(resolved, cell_uri, result)
          end
          callback(err, resolved, id)
        end, notify_reply)
      end

      local document = type(params) == "table" and params.textDocument or nil
      local notebook = type(document) == "table" and notebooks[document.uri]
      if not notebook then
        return pass_through(method, params, callback, notify_reply)
      end
      if method == "textDocument/willSaveWaitUntil" then
        -- Cells are saved with their notebook, which the protocol has no "will save" for
        return answer(nil, callback, notify_reply)
      end
      if not synced[notebook.uri] then
        return answer(nil, callback, notify_reply) -- nothing to ask about cells the server doesn't have
      end
      -- The request is about the cells as they are now, which the server must
      -- know first. Neovim flushes its pending changes, but not for buffer 0
      change(notebook)
      if method == "textDocument/diagnostic" then
        -- The notebook's previous report says nothing of the cells' reports
        params = vim.deepcopy(params)
        params.previousResultId = nil
      end
      return fan_out(method, params, targets(notebook, params), callback, notify_reply)
    end,

    notify = function(method, params)
      if method == "$/cancelRequest" and type(params.id) == "number" and params.id < 0 then
        for _, cell_request in ipairs(fanned_out[params.id] or {}) do
          if not cell_request.ended and cell_request.id then
            rpc.notify("$/cancelRequest", { id = cell_request.id })
          end
        end
        return true
      end

      local document = type(params) == "table" and params.textDocument or nil
      local uri = document and document.uri ---@type string?
      local notebook = uri and notebooks[uri]
      if uri and not notebook and method == "textDocument/didOpen" then
        notebook = renamed(uri)
      elseif uri and not notebook and method == "textDocument/didClose" and (synced[uri] or rejected[uri]) then
        -- A notebook whose buffer was renamed, which another client reopened under the new name first
        rejected[uri] = nil
        return synced[uri] and close(uri) or true
      end
      if not uri or not notebook then
        return rpc.notify(method, params)
      end

      -- Neovim opens an attached buffer once the server is initialized, which
      -- is when the server tells whether it syncs notebooks
      if method == "textDocument/didOpen" and not (syncs_notebooks(client, notebook) and syncs_text(client)) then
        reject(notebook)
      end
      if rejected[uri] then
        if method == "textDocument/didClose" then
          rejected[uri] = nil
        end
        return true
      end

      if method == "textDocument/didOpen" then
        return open(notebook)
      elseif method == "textDocument/didChange" then
        -- Also when only lines outside cells changed: the cells may have moved
        show_diagnostics(notebook)
        return change(notebook)
      elseif method == "textDocument/didClose" then
        return close(uri)
      end
      -- Nothing else about the Markdown file concerns the server, saves included: see open()
      return true
    end,
  }, { __index = rpc })

  -- Notifications from the server: diagnostics of cells are shown where the
  -- cells are. Like _server_request below, the dispatchers look it up on the client
  ---@diagnostic disable-next-line: duplicate-set-field, invisible
  function client._notification(self, method, params)
    if method == "textDocument/publishDiagnostics" and type(params) == "table" then
      local where = locate(params.uri)
      if where == false then
        return -- for a cell that's gone
      elseif where and client:supports_method("textDocument/diagnostic", where.notebook.bufnr) then
        return -- the server answers pull requests for the notebook, which give the same diagnostics
      elseif where then
        pushed[where.notebook.uri] = pushed[where.notebook.uri] or {}
        pushed[where.notebook.uri][where.cell.id] = params.diagnostics
        return show_diagnostics(where.notebook)
      end
    end
    return notification(self, method, params)
  end

  -- Requests from the server: edits to cells are edits to their notebook buffer,
  -- and cells to show are shown in it.
  -- The client's dispatchers look this method up on the client when a request
  -- arrives, which makes it the one place to see them before Neovim does
  ---@diagnostic disable-next-line: invisible
  local server_request = client._server_request
  ---@diagnostic disable-next-line: duplicate-set-field, invisible
  function client._server_request(self, method, params)
    if method == "workspace/applyEdit" and type(params) == "table" then
      -- The server can be told: rather than skip part of the edit, refuse it all
      local skipped = nil ---@type string?
      local edit = translate.to_client(
        params.edit,
        nil,
        vim.tbl_extend("force", context, {
          skip = function(uri)
            skipped = skipped or uri
          end,
        })
      )
      if skipped then
        return { applied = false, failureReason = skipped .. " changed since the server made the edit" }
      end
      params = vim.tbl_extend("force", params, { edit = edit })
    elseif method == "window/showDocument" and type(params) == "table" then
      local shown = translate.to_client(params, nil, context)
      if shown == nil then
        return { success = false } -- a cell that's gone
      end
      params = shown
    end
    return server_request(self, method, params)
  end
end

-- Only eligible notebooks reach the user's project resolver.
local function kernel(bufnr, filetypes)
  local enabled = vim.b[bufnr].notebook_lsp
  assert(enabled == nil or enabled == false, "notebook-lsp: vim.b.notebook_lsp must be false or unset")
  local read = enabled ~= false and jupytext.read(vim.api.nvim_buf_get_lines(bufnr, 0, -1, true))
  if not read then
    notebooks[vim.uri.from_buf(bufnr)] = nil
    return
  end
  local ft = FILETYPES[read.language] or read.language
  if vim.list_contains(filetypes, ft) then
    return read.language, ft
  end
end

-- Neovim resolves runtime files, wildcard defaults and user overrides.
-- Keep the unmodified resolver to recognize superseded async results.
local servers = {}
local resolve

local function attach(config, bufnr, root, language, filetype)
  local uri = vim.uri.from_buf(bufnr)
  local notebook = notebooks[uri]
  if not notebook or notebook.bufnr ~= bufnr or notebook.language ~= language then
    notebooks[uri] = Notebook.new(bufnr, language, filetype)
  end

  local start = vim.deepcopy(config)
  start.root_dir = root or (config.root_markers and vim.fs.root(bufnr, config.root_markers))
  -- Select exactly once, using the same policy as Neovim's automatic start.
  -- Install the middleware between selection and the first didOpen.
  local id = vim.lsp.start(start, { bufnr = bufnr, attach = false, reuse_client = config.reuse_client })
  if id then
    intercept(assert(vim.lsp.get_client_by_id(id)))
    vim.lsp.buf_attach_client(bufnr, id)
  end
end

-- Users may copy a resolved config, modify it and assign it back.
-- Unwrap our own root callback in that case, even if the original was nil.
local originals = setmetatable({}, { __mode = "k" })

local function extend_config(name, base, defaults)
  local filetypes = vim.list_slice(base.filetypes or defaults)
  if not vim.list_contains(filetypes, "markdown") then
    table.insert(filetypes, "markdown")
  end
  local config = vim.tbl_extend("force", base, {
    filetypes = filetypes,
    capabilities = vim.tbl_deep_extend("force", base.capabilities or {}, {
      notebookDocument = { synchronization = { dynamicRegistration = false, executionSummarySupport = false } },
    }),
  })
  local original = originals[base.root_dir] or base
  local root = original.root_dir
  config.root_dir = function(bufnr, on_dir)
    local ready = on_dir
    if vim.bo[bufnr].filetype == "markdown" then
      local language, ft = kernel(bufnr, filetypes)
      if not language then
        return
      end
      local tick = vim.api.nvim_buf_get_changedtick(bufnr)
      local path = vim.api.nvim_buf_get_name(bufnr)
      -- root_dir may defer its answer, or decline by never answering.
      -- For notebooks we finish attachment ourselves, so on_dir must not
      -- start a second client. Ordinary buffers take Neovim's original path.
      ready = vim.schedule_wrap(function(dir)
        if
          not vim.api.nvim_buf_is_loaded(bufnr)
          or vim.bo[bufnr].filetype ~= "markdown"
          or vim.b[bufnr].notebook_lsp == false
          or vim.api.nvim_buf_get_name(bufnr) ~= path
          or not vim.lsp.is_enabled(name)
          -- Another resolver can return a fresh copy for the same settings.
          or not vim.deep_equal(resolve(vim.lsp.config, name), base)
        then
          return
        end
        if vim.api.nvim_buf_get_changedtick(bufnr) ~= tick and kernel(bufnr, filetypes) ~= language then
          return
        end
        -- A wrapper installed after ours may add settings to a copy. Use
        -- the complete chain for startup, including those outer wrappers.
        attach(assert(vim.lsp.config[name]), bufnr, dir, language, ft)
      end)
    end
    if type(root) == "function" then
      root(bufnr, ready)
    else
      ready(root)
    end
  end
  originals[config.root_dir] = original
  return config
end

--- Extend the resolved config without writing defaults back over user settings.
---@param name string
---@param filetypes string[]
function M.extend(name, filetypes)
  assert(name ~= "*", "notebook-lsp: extend() takes a server's name, not a wildcard")
  servers[name] = filetypes
  if resolve then
    return
  end
  -- Experimental Neovim 0.13 hook. Delegate reads for every other name,
  -- and leave both assignment and vim.lsp.config(name, opts) alone.
  local mt = getmetatable(vim.lsp.config)
  local previous = mt.__index
  if type(previous) == "table" then
    resolve = function(_, key)
      return previous[key]
    end
  else
    resolve = previous
  end
  mt.__index = function(self, key)
    local base = resolve(self, key)
    if servers[key] then
      return extend_config(key, base or { name = key }, servers[key])
    end
    return base
  end
end

---@class notebook_lsp.CellInfo a code cell of a notebook buffer
---@field id integer stays with the cell while lines are added or removed around it
---@field start integer 0-based row of the cell's first line of code
---@field lines string[] the cell's lines of code, none for an empty cell

--- The notebook the plugin serves in buffer `bufnr`, if any.
---@param bufnr? integer 0 or nil for the current buffer
---@return notebook_lsp.Notebook?
local function notebook_in(bufnr)
  bufnr = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr --[[@as integer]]
  local notebook = vim.api.nvim_buf_is_valid(bufnr) and notebooks[vim.uri.from_buf(bufnr)] or nil
  return notebook and notebook.bufnr == bufnr and notebook or nil
end

--- The cell for users, apart from the plugin's own.
---@param cell notebook_lsp.Cell
---@return notebook_lsp.CellInfo
local function cell_info(cell)
  return { id = cell.id, start = cell.start, lines = vim.deepcopy(cell.lines) }
end

--- Whether buffer `bufnr` is a jupytext notebook the plugin serves: one in the
--- language of a server it extends, from the moment its filetype is set.
---@param bufnr? integer 0 or nil for the current buffer
---@return boolean
function M.is_notebook(bufnr)
  return notebook_in(bufnr) ~= nil
end

--- The code cells of notebook buffer `bufnr`, in order: the cells servers see.
--- Fails for a buffer that isn't a notebook (see `is_notebook()`).
---@param bufnr? integer 0 or nil for the current buffer
---@return notebook_lsp.CellInfo[]
function M.cells(bufnr)
  local notebook = assert(notebook_in(bufnr), "notebook-lsp: the buffer isn't a notebook")
  return vim.tbl_map(cell_info, notebook:read())
end

--- The code cell of notebook buffer `bufnr` whose code has row `row`, if any.
--- Fails for a buffer that isn't a notebook (see `is_notebook()`).
---@param bufnr? integer 0 or nil for the current buffer
---@param row integer 0-based
---@return notebook_lsp.CellInfo?
function M.cell_at(bufnr, row)
  local notebook = assert(notebook_in(bufnr), "notebook-lsp: the buffer isn't a notebook")
  local cell = notebook:cell_at(row)
  return cell and cell_info(cell)
end

return M
