local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(script, ":p"), ":h:h")
local straps_dir = vim.env.STRAPS_ROOT or vim.env.STRAPS_DIR or vim.fn.fnamemodify(root, ":h") .. "/straps"
assert(vim.fn.isdirectory(straps_dir .. "/lua/straps") == 1,
  "straps checkout not found at " .. straps_dir .. " (set STRAPS_ROOT)")
vim.opt.runtimepath:prepend(straps_dir)
vim.opt.runtimepath:prepend(root)
package.path = straps_dir .. "/lua/?.lua;" .. straps_dir .. "/lua/?/init.lua;" .. root .. "/lua/?.lua;"
  .. root .. "/lua/?/init.lua;" .. package.path
require("straps").setup({ session_dir = vim.fn.tempname() })
local registry = require("straps.registry")
local state = require("straps.state")
local instructions = require("straps.instructions")
local receipts
require("straps.provider").install_prompt_receipts(function(callbacks) receipts = callbacks end)
local original = vim.fn.getcwd()
local temporary = vim.fn.tempname()
vim.fn.mkdir(temporary, "p")
local file = assert(io.open(temporary .. "/AGENTS.md", "w"))
file:write("Preserve task constraints.")
file:close()
local function snapshot() return instructions.discover() end
local function construct(opts, scope)
  local session, token = receipts.construct(opts, scope)
  assert.is_number(session, token)
  registry.ensure_scope(session)
  assert.is_true(receipts.commit(token, session))
  return session
end
local function redefine(session, name, source)
  registry.ensure_scope(session)
  local previous = registry.set_active_scope(session)
  registry.define({ name = name, kind = "fn", source = source })
  registry.set_active_scope(previous)
end
before_each(function()
  vim.cmd.cd(temporary)
  registry.set_active_scope(nil)
end)
after_each(function() registry.set_active_scope(nil); vim.cmd.cd(original) end)

it("attests shipped divergent registered after receipt installation", function()
  if vim.env.STRAPS_DIVERGENT_MUTANT == "identity" then
    local text = table.concat(vim.fn.readfile(root .. "/lua/straps-divergent/init.lua"), "\n")
    local old = "entry.identity ~= original.identity or entry.source ~= original.source"
    local first, last = assert(text:find(old, 1, true))
    package.loaded["straps-divergent"] = assert(loadstring(text:sub(1, first - 1)
      .. "entry.source ~= original.source" .. text:sub(last + 1)))()
  end
  require("straps-divergent").setup()
  local session = construct()
  assert.truthy(state.parse(session).system:find("# Forking", 1, true))
  assert.is_true(receipts.validate(session, snapshot()))
end)

it("rejects replacement shipped divergent layers including identical source", function()
  for _, identical in ipairs({ false, true }) do
    local scope = vim.api.nvim_create_buf(false, true)
    local entry = registry.get("fn.system_prompt_layer.divergent")
    redefine(scope, entry.name, identical and entry.source or 'return function() return "custom" end')
    assert.is_nil(receipts.construct(nil, scope))
  end
end)
