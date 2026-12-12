-- Each ordering needs a fresh config metatable and a fresh plugin instance.
local process = require("helpers.child")

describe("other vim.lsp.config hooks", function()
  local child ---@type Child
  before_each(function()
    child = process.start()
  end)
  after_each(function()
    child:stop()
  end)

  for _, order in ipairs({ "before", "after", "before via table" }) do
    it("delegates through a copying resolver installed " .. order .. " notebook-lsp", function()
      local result = child:lua(
        [[
        local order = ...
        vim.cmd("filetype on")
        local mt = getmetatable(vim.lsp.config)
        local call, write = mt.__call, mt.__newindex
        local function wrap()
          local previous = mt.__index
          mt.__index = function(self, key)
            local base = previous(self, key)
            if base and key:match("^fake_") then
              local copy = vim.deepcopy(base)
              copy.other_plugin = true
              return copy
            end
            return base
          end
        end
        if order == "before" then
          wrap()
        elseif order == "before via table" then
          wrap()
          local lookup = mt.__index
          mt.__index = setmetatable({}, {
            __index = function(_, key) return lookup(vim.lsp.config, key) end,
          })
        end
        local p = require("helpers.protocol")
        local env = p.start({ enable = false })
        if order == "after" then wrap() end
        vim.lsp.enable(env.name)
        local b = p.open(env, "book.md", p.notebook(p.example.body))
        local ok = vim.wait(1000, function()
          return #env.server:received("notebookDocument/didOpen") > 0
        end, 5)
        local config = vim.lsp.config[env.name]
        local result = {
          opened = ok,
          marked = config.other_plugin,
          delivered = ok and p.wait_attached(env, b).config.other_plugin or false,
          writers = call == mt.__call and write == mt.__newindex,
          text = #env.server:received("textDocument/didOpen"),
        }
        p.stop()
        return result
      ]],
        order
      )
      assert.same({ opened = true, marked = true, delivered = true, writers = true, text = 0 }, result)
    end)
  end
end)
