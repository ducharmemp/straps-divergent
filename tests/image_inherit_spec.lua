local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local straps = vim.env.STRAPS_ROOT or vim.env.STRAPS_DIR or vim.fn.fnamemodify(root, ":h") .. "/straps"
vim.opt.rtp:prepend(straps)
vim.opt.rtp:prepend(root)
if vim.fn.filereadable(straps .. "/lua/straps/attachments.lua") == 0 then
  pending("Image inheritance requires Straps with attachment support")
  return
end
local dir = vim.fn.tempname()
vim.env.XDG_CONFIG_HOME, vim.env.XDG_DATA_HOME = dir .. "/config", dir .. "/data"
require("straps").setup({ session_dir = dir .. "/sessions", provider = "openai" })
require("straps-divergent").setup()
local attachments, store = require("straps.attachments"), require("straps.attachment_store")
local state, reg = require("straps.state"), require("straps.registry")
local source, image, before
local read = store.read

local function record(raw)
  local id = vim.fn.sha256(raw):sub(1, 32)
  return { id = id, digest = vim.fn.sha256(raw), bytes = #raw, width = 1, height = 1, origin = "user", dest = {},
    media_type = "image/png", receipt = "[straps image " .. id .. ": image.png]" }
end

before_each(function()
  source = state.new_session()
  state.seed_user(source, "inspect")
  before = vim.api.nvim_buf_get_lines(source, 0, -1, false)
  image = record("one")
  state.append(source, "user", nil, image.receipt)
  image.block = #state.list_blocks(source)
  store.add(source, image, "one")
end)

after_each(function()
  store.read = read
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.b[b].straps_session then vim.api.nvim_buf_delete(b, { force = true }) end
  end
end)

teardown(function() vim.fn.delete(dir, "rf") end)

local function fork()
  return reg.call("fn.fork", source, { relation = "peer", start = false })
end

it("refuses a full fork after the user deletes the final active image block", function()
  vim.api.nvim_buf_set_lines(source, 0, -1, false, before)
  local ok, err = pcall(fork)
  assert(not ok and tostring(err):find("Source image receipt changed", 1, true), tostring(err))
end)

it("ignores filename edits to released images during replay and fork", function()
  attachments.release(source, image.id)
  local lines = vim.api.nvim_buf_get_lines(source, 0, -1, false)
  for i, line in ipairs(lines) do lines[i] = line:gsub("image%.png", "changed.png") end
  vim.api.nvim_buf_set_lines(source, 0, -1, false, lines)
  assert(attachments.prepare({ bufnr = source }) == nil, "source replay included a released image")
  local child = fork()
  assert(store.list(child)[1].retired, "fork lost release state")
  assert(attachments.prepare({ bufnr = child }) == nil, "fork replay included a released image")
end)

local function target()
  local child = state.new_session()
  vim.api.nvim_buf_set_lines(child, 0, -1, false, vim.api.nvim_buf_get_lines(source, 0, -1, false))
  return child
end

it("preserves a writer's attachment if reading the source fails before the first copy", function()
  local child, other = target(), record("two")
  store.read = function()
    store.add(child, other, "two")
    error("source unavailable")
  end
  local ok, err = pcall(attachments.inherit, source, child)
  assert(not ok and tostring(err):find("source unavailable", 1, true), tostring(err))
  assert(read(child, other) == "two", "rollback deleted the writer's image")
end)

it("refuses to copy into a destination that changed during the source read", function()
  local child, other = target(), record("two")
  store.read = function(...)
    store.add(child, other, "two")
    return read(...)
  end
  local ok, err = pcall(attachments.inherit, source, child)
  assert(not ok and tostring(err):find("attachment store changed", 1, true), tostring(err))
  assert(#store.list(child) == 1, "copy added an image to a changed destination")
  assert(read(child, other) == "two", "copy replaced the writer's image")
end)

it("refuses rollback after another writer changes the destination", function()
  local child, other = target(), record("two")
  local undo = attachments.inherit(source, child)
  store.add(child, other, "two")
  assert(not pcall(undo), "rollback accepted a changed destination")
  assert(read(child, other) == "two", "rollback deleted the writer's image")
end)

it("refuses stale rollback after purging and replacing a scratch copy", function()
  local child, other = target(), record("two")
  vim.bo[child].buftype = "nofile"
  local undo = attachments.inherit(source, child)
  store.purge(child)
  store.add(child, other, "two")
  local accepted = pcall(undo)
  assert(not accepted and read(child, other) == "two", "stale rollback accepted or replacement lost")
end)

it("removes the copy when the destination has not changed", function()
  local child = target()
  local undo = attachments.inherit(source, child)
  assert(read(child, image) == "one", "missing copy")
  undo()
  assert(#store.list(child) == 0, "rollback left a copy")
end)
