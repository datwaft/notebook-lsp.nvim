local process = require("helpers.child")
local project = require("helpers.project")

describe("client sharing after a late config change", function()
  local child ---@type Child
  local dir ---@type string
  local servers = { "ruff", "ty" }
  before_each(function()
    dir = project.copy("python")
    child = process.start()
    child:call("setup", servers)
  end)
  after_each(function()
    local errors = child:call("errors")
    child:stop()
    vim.fn.delete(dir, "rf")
    assert.same({}, errors)
  end)
  local function open(file)
    child:call("edit", dir .. "/" .. file)
    assert(child:wait_for(30000, "attached_exactly", servers))
    if file == "analysis.md" then
      assert.matches("def helper%(n: int%) %-> str", child:call("hover", "ty", 'helper("not'))
      assert(child:wait_for(15000, "has_diagnostic", "import os", "`os` imported but unused"))
    end
    return child:lua([[
      local ids={}
      for _,client in ipairs(vim.lsp.get_clients({bufnr=0})) do
        ids[client.name]=client.id
      end
      return ids
    ]])
  end
  for _, first in ipairs({ "utils.py", "analysis.md" }) do
    it("keeps both server IDs with " .. first .. " opened first", function()
      local ids = open(first)
      child:lua(
        [[
        local root=...
        for _,name in ipairs({"ty","ruff"}) do
          vim.lsp.config(name,{
            filetypes={"python"},
            root_dir=function(_,cb) vim.schedule(function() cb(root) end) end,
          })
        end
      ]],
        dir
      )
      local second = first == "utils.py" and "analysis.md" or "utils.py"
      assert.same(ids, open(second))
      assert.equal(2, child:call("client_count"))
      -- A second process could see the same files on disk. Only a shared
      -- workspace sees this unsaved Python signature from the notebook.
      if second ~= "utils.py" then
        child:call("edit", dir .. "/utils.py")
      end
      child:call("set_lines", 0, 1, { "def helper(n: bytes) -> str:" })
      child:call("edit", dir .. "/analysis.md")
      assert(child:wait_for(10000, "attached_exactly", servers))
      assert(
        vim.wait(5000, function()
          local hover = child:call("hover", "ty", 'helper("not')
          return hover and hover:find("n: bytes", 1, true) ~= nil
        end, 100),
        "ty did not see the unsaved signature"
      )
      assert.equal("def helper(n: int) -> str:", vim.fn.readfile(dir .. "/utils.py")[1])
      assert.equal(2, child:call("client_count"))
    end)
  end
end)
