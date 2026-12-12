-- Run from the repository root with nvim --clean -l spec/benchmark.lua
package.path = "lua/?.lua;lua/?/init.lua;spec/?.lua;" .. package.path
dofile("spec/helpers/init.lua")
local p = require("helpers.protocol")
local notebook = require("notebook_lsp.notebook")
local api, clock = vim.api, vim.uv.hrtime

local function measure(name, count, edit)
  local samples = {}
  for i = 1, 110 do
    local elapsed = edit(i)
    if i > 10 then
      samples[#samples + 1] = elapsed / 1000
    end
  end
  table.sort(samples)
  io.write(("%s,%d,%.3f,%.3f\n"):format(name, count, samples[50], samples[95]))
end

local function fixture(count)
  local body = {}
  for i = 1, count do
    vim.list_extend(body, { "", "Cell " .. i, "", "```python", "x = " .. i, "```" })
  end
  return p.notebook(body)
end

local function reads(count)
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(buf, 0, -1, true, fixture(count))
  local doc = notebook.new(buf, "python", "python")
  local cells = doc:read()
  assert(#cells == count)
  local index = math.ceil(count / 2)
  local row = cells[index].start

  measure("replace line", count, function(i)
    local line = "y = " .. i
    local start = clock()
    api.nvim_buf_set_lines(buf, row, row + 1, true, { line })
    local current = doc:read()
    local elapsed = clock() - start
    assert(#current == count and current[index].text == line .. "\n")
    return elapsed
  end)

  measure("insert/delete line", count, function(i)
    local insert = i % 2 == 1
    local lines = insert and { "z = 1" } or {}
    local start = clock()
    api.nvim_buf_set_lines(buf, row, insert and row or row + 1, true, lines)
    local current = doc:read()
    local elapsed = clock() - start
    assert(#current == count and #current[index].lines == (insert and 2 or 1))
    return elapsed
  end)
  api.nvim_buf_delete(buf, { force = true })
end

local function sync(count)
  local env = p.start()
  local buf = p.open(env, "bench.md", fixture(count))
  local client = p.wait_attached(env, buf)
  local opened = env.server:wait_for("notebookDocument/didOpen")
  local msg = { textDocument = { uri = vim.uri.from_buf(buf) }, contentChanges = {} }
  local docs = opened.cellTextDocuments
  assert(#docs == count)
  measure("sync", count, function(i)
    local index = (i * 733) % count + 1
    local row = #p.header + (index - 1) * 6 + 4
    local line = "y = " .. i
    local before = #env.server.messages
    local start = clock()
    api.nvim_buf_set_lines(buf, row, row + 1, true, { line })
    -- Enter the middleware directly to exclude Neovim's debounce and diff.
    assert(client.rpc.notify("textDocument/didChange", msg))
    local elapsed = clock() - start

    local message = env.server.messages[before + 1]
    assert(message.method == "notebookDocument/didChange")
    local change = message.params.change.cells
    assert(not change.structure and #change.textContent == 1)
    local part, doc = change.textContent[1], docs[index]
    assert(part.document.uri == doc.uri and part.document.version == doc.version + 1)
    assert(p.apply_changes(doc.text, part.changes) == line .. "\n")
    return elapsed
  end)
  p.stop()
end

io.write("operation,cells,p50_us,p95_us\n")
for _, count in ipairs({ 250, 1000 }) do
  reads(count)
  sync(count)
end
