-- ty on a notebook of many cells: Neovim asks about the notebook as soon as ty
-- attaches, and the plugin sends ty a request about every cell at once. Before
-- 0.0.87, ty stops answering at all if 41 arrive before it has its settings
-- (https://github.com/astral-sh/ty/issues/4707).
local child_process = require("helpers.child")
local project = require("helpers.project")
local protocol = require("helpers.protocol")

local CELLS = 50

describe("ty on a notebook of many cells", function()
  local child ---@type Child
  local dir ---@type string

  before_each(function()
    dir = project.copy("python")
    local body = {}
    for i = 1, CELLS do
      vim.list_extend(body, { "", "```python", ("x%d = %d"):format(i, i), "```" })
    end
    vim.fn.writefile(protocol.notebook(body), dir .. "/many.md")
    child = child_process.start()
    child:call("setup", { "ty" })
    child:call("edit", dir .. "/many.md")
    -- generous: the first run downloads the server
    assert(child:wait_for(120000, "attached_exactly", { "ty" }), "ty did not attach to the notebook")
  end)

  after_each(function()
    local errors = child:call("errors")
    child:stop()
    vim.fn.delete(dir, "rf")
    assert.same({}, errors, "errors were printed")
  end)

  it("keeps answering after the requests about every cell", function()
    assert.matches("Literal%[50%]", child:call("hover", "ty", "x50 ="))
  end)
end)
