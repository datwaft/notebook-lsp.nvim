local p = require("helpers.protocol")

describe("notebook client reuse", function()
  after_each(function()
    p.stop()
  end)

  it("opens one notebook when client reuse is disabled", function()
    local env = p.start({ enable = false })
    vim.lsp.config(env.name, {
      reuse_client = function()
        return false
      end,
    })
    vim.lsp.enable(env.name)
    local buf = p.open(env, "test.md", p.notebook(p.example.body))
    p.wait_attached(env, buf)
    assert.equal(1, #env.server:received("initialize"))
    assert.equal(1, #env.server:received("notebookDocument/didOpen"))
    assert.equal(0, #env.server:received("textDocument/didOpen"))
  end)
end)
