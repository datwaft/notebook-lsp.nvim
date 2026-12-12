local p = require("helpers.protocol")
describe("server synchronization across skipped reads", function()
  local env
  before_each(function()
    env = p.start()
  end)
  after_each(function()
    p.stop()
  end)
  it("sends changes in both cells when the client misses an intermediate read", function()
    local b, uris = p.open_example(env)
    for _, row in ipairs({ 18, 29 }) do
      vim.api.nvim_buf_set_lines(b, row, row + 1, true, { "x = " .. row })
      assert.equal("x = " .. row, require("notebook_lsp").cell_at(b, row).lines[2])
    end
    local delta = env.server:wait_for("notebookDocument/didChange").change.cells.textContent
    assert.equal(2, #delta)
    for i, part in ipairs(delta) do
      assert.equal(uris[i], part.document.uri)
      assert.equal(2, part.document.version)
    end
  end)
end)
