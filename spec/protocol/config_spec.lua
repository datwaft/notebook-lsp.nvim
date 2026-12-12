local p = require("helpers.protocol")
local plugin = require("notebook_lsp")
describe("sharing a configured client", function()
  local env
  before_each(function()
    env = p.start({ enable = false })
  end)
  after_each(function()
    p.stop()
  end)
  local function configure(opts)
    vim.lsp.config(env.name, opts)
  end
  local function notebook(name)
    return p.open(env, name or "book.md", p.notebook(p.example.body))
  end
  local function python()
    return p.open(env, "normal.py", { "x = 1" })
  end
  local function client(b)
    return p.wait_attached(env, b)
  end
  local function counts(n)
    assert.equal(n, #env.server:received("initialize"))
    assert.equal(1, #env.server:received("notebookDocument/didOpen"))
    assert.equal(1, #env.server:received("textDocument/didOpen"))
  end
  it("uses a root and language callback defined before extension", function()
    vim.lsp.config[env.name] = {
      cmd = env.server.cmd,
      filetypes = { "python", "cython" },
      root_dir = env.dir,
      get_language_id = function(_, ft)
        return "custom-" .. ft
      end,
    }
    plugin.extend(env.name, { "python" })
    vim.lsp.enable(env.name)
    local py = client(python())
    local nb = client(notebook())
    assert.equal(py.id, nb.id)
    counts(1)
    assert.equal(env.dir, nb.root_dir)
    assert.equal("custom-python", env.server:received("textDocument/didOpen")[1].textDocument.languageId)
    assert.is_true(vim.list_contains(vim.lsp.config[env.name].filetypes, "cython"))
  end)
  it("shares a client after a late filetype list and async root override", function()
    vim.lsp.enable(env.name)
    local roots = {}
    configure({
      filetypes = { "python", "cython" },
      root_dir = function(b, cb)
        roots[b] = true
        vim.schedule(function()
          cb(env.dir)
        end)
      end,
    })
    local md = notebook()
    local a = client(md)
    local py = python()
    local b = client(py)
    assert.equal(a.id, b.id)
    assert.is_true(roots[md] and roots[py])
    counts(1)
  end)
  it("respects a custom policy that selects a Python client from another root", function()
    vim.lsp.enable(env.name)
    local py = client(python())
    local target
    configure({
      root_dir = env.dir .. "/elsewhere",
      reuse_client = function(c, _, b)
        target = b
        return c.id == py.id
      end,
    })
    local md = notebook()
    assert.equal(py.id, client(md).id)
    assert.equal(md, target)
    counts(1)
  end)
  it("keeps clients from different roots separate", function()
    vim.fn.mkdir(env.dir .. "/sub", "p")
    vim.fn.writefile({}, env.dir .. "/sub/pyproject.toml")
    vim.lsp.enable(env.name)
    local py = client(python())
    local other = client(notebook("sub/other.md"))
    assert.is_true(py.id ~= other.id)
    assert.equal(env.dir .. "/sub", other.root_dir)
    counts(2)
  end)
  it("picks up a replacement config after a Python file starts the client", function()
    vim.lsp.enable(env.name)
    local py = client(python())
    vim.lsp.config[env.name] = { cmd = env.server.cmd, filetypes = { "python" }, root_dir = env.dir }
    assert.equal(py.id, client(notebook()).id)
    counts(1)
  end)
  it("keeps late initialization, capability and language settings on a shared client", function()
    vim.lsp.enable(env.name)
    local count = 0
    configure({
      on_init = function()
        count = count + 1
      end,
      capabilities = { experimental = { report = true } },
      get_language_id = function(_, ft)
        return "user-" .. ft
      end,
    })
    local b = notebook()
    local c = client(b)
    assert.equal("python", c.get_language_id(b, "markdown"))
    local py = python()
    assert.equal(c.id, client(py).id)
    assert.equal(1, count)
    counts(1)
    local caps = env.server:received("initialize")[1].capabilities
    assert.is_true(caps.experimental.report)
    assert.is_table(caps.notebookDocument.synchronization)
    assert.equal("user-python", env.server:received("textDocument/didOpen")[1].textDocument.languageId)
  end)

  it("only calls the root resolver for eligible notebooks and respects a veto", function()
    local called = {}
    configure({
      root_dir = function(b, cb)
        called[#called + 1] = b
        if vim.bo[b].filetype == "python" then
          cb(env.dir)
        end
      end,
    })
    vim.lsp.enable(env.name)
    p.open(env, "plain.md", { "# plain" })
    local b = notebook()
    local py = python()
    client(py)
    assert.same({ b, py }, called)
    assert.same({}, vim.lsp.get_clients({ bufnr = b }))
    assert.equal(0, #env.server:received("notebookDocument/didOpen"))
  end)

  it("does not attach after the root callback's buffer was wiped", function()
    local pending
    configure({
      root_dir = function(_, cb)
        pending = cb
      end,
    })
    vim.lsp.enable(env.name)
    local b = notebook()
    vim.api.nvim_buf_delete(b, { force = true })
    pending(env.dir)
    vim.wait(20)
    assert.same({}, env.server.messages)
  end)

  it("ignores an old root answer after configuration replacement", function()
    local pending
    configure({
      root_dir = function(_, cb)
        pending = cb
      end,
    })
    vim.lsp.enable(env.name)
    local b = notebook()
    configure({ root_dir = env.dir })
    pending(env.dir)
    vim.wait(20)
    assert.same({}, env.server.messages)
    vim.bo[b].filetype = "markdown"
    client(b)
    assert.equal(1, #env.server:received("notebookDocument/didOpen"))
  end)

  it("respects a narrowed language list after activation", function()
    vim.lsp.enable(env.name)
    configure({ filetypes = { "julia" } })
    notebook()
    assert.same({}, env.server.messages)
    configure({ filetypes = { "python" } })
    client(notebook("second.md"))
    assert.equal(1, #env.server:received("notebookDocument/didOpen"))
  end)

  it("does not change another server's config", function()
    local name = env.name .. "_ordinary"
    local opts = { cmd = env.server.cmd, filetypes = { "python" }, root_dir = env.dir }
    vim.lsp.config(name, opts)
    local config = assert(vim.lsp.config[name])
    assert.same({ "python" }, config.filetypes)
    assert.equal(env.dir, config.root_dir)
    assert.is_nil(config.capabilities)
  end)
  it("survives writing a resolved configuration back with new settings", function()
    vim.lsp.enable(env.name)
    local copy = vim.deepcopy(assert(vim.lsp.config[env.name]))
    copy.settings = { sample = { value = 21 } }
    vim.lsp.config[env.name] = copy
    local c = client(notebook())
    assert.equal(21, vim.tbl_get(c.settings, "sample", "value"))
    assert.equal(1, #env.server:received("notebookDocument/didOpen"))
  end)
  it("keeps an asynchronous resolver safe when it answers on the libuv loop", function()
    configure({
      root_dir = function(_, cb)
        local timer = assert(vim.uv.new_timer())
        timer:start(1, 0, function()
          timer:close()
          cb(env.dir)
        end)
      end,
    })
    vim.lsp.enable(env.name)
    assert.equal(env.dir, client(notebook()).root_dir)
  end)
  it("does not attach using the wrong kernel while the resolver is pending", function()
    local pending
    configure({
      root_dir = function(_, cb)
        pending = cb
      end,
    })
    vim.lsp.enable(env.name)
    local b = notebook()
    vim.api.nvim_buf_set_lines(b, 10, 11, true, { "    language: julia" })
    pending(env.dir)
    vim.wait(10)
    assert.same({}, env.server.messages)
  end)
  it("does not wrap clients in unrelated projects even with the same server name", function()
    vim.fn.mkdir(env.dir .. "/sub", "p")
    vim.fn.writefile({}, env.dir .. "/sub/pyproject.toml")
    vim.lsp.enable(env.name)
    local py = client(python())
    local rpc, language = py.rpc, py.get_language_id
    local other = client(notebook("sub/other.md"))
    assert.is_true(other.id ~= py.id)
    assert.is_true(rpc == py.rpc and language == py.get_language_id)
  end)
  it("keeps user callbacks and capabilities when a config changes after extension", function()
    local seen = {}
    configure({
      on_attach = function(c, b)
        seen[b] = c.id
      end,
      settings = { sample = { test = true } },
    })
    vim.lsp.enable(env.name)
    local md = notebook()
    local a = client(md)
    configure({ settings = { sample = { test = false } } })
    local py = python()
    local b = client(py)
    assert.equal(a.id, b.id)
    assert.equal(a.id, seen[md])
    assert.equal(a.id, seen[py])
    assert.is_true(vim.tbl_get(a.settings, "sample", "test"))
    assert.is_false(vim.lsp.config[env.name].settings.sample.test)
  end)
end)
