local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local straps = vim.env.STRAPS_ROOT or vim.env.STRAPS_DIR or vim.fn.fnamemodify(root, ":h") .. "/straps"
vim.opt.rtp:prepend(straps)
vim.opt.rtp:prepend(root)
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
local dir = vim.fn.tempname()
require("straps").setup({ session_dir = dir, provider = "openai" })
require("straps-divergent").setup()
local state = require("straps.state")
local reg = require("straps.registry")
local loop = require("straps.loop")
local ui = require("straps.ui")
local start, show = loop.start, ui.show_session
local attachments, archive = package.loaded["straps.attachments"], package.loaded["straps.context_archive"]
local receipt = "[straps image " .. string.rep("ab", 16) .. ": image.png]"
local source, events
local n = 0
local function check(condition, message)
  n = n + 1
  if tonumber(vim.env.STRAPS_FORK_IMAGE_COUNTERFACTUAL) == n then condition = not condition end
  assert(condition, "image assertion " .. n .. ": " .. message)
end

before_each(function()
  source = state.new_session()
  state.seed_user(source, "inspect")
  events = {}
  loop.start = function() events[#events + 1] = "start" end
  ui.show_session = function() events[#events + 1] = "show" end
end)

after_each(function()
  loop.start, ui.show_session = start, show
  package.loaded["straps.attachments"], package.loaded["straps.context_archive"] = attachments, archive
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.b[b].straps_session then vim.api.nvim_buf_delete(b, { force = true }) end
  end
end)

teardown(function() vim.fn.delete(dir, "rf") end)

it("passes the cutoff and the fork's model and grants before showing or starting either fork", function()
  state.append(source, "user", nil, receipt)
  local cutoff = #state.list_blocks(source)
  state.append(source, "assistant", nil, "excluded")
  vim.b[source].straps_provider = "openai"
  reg.grant(source, "cap:edit")
  local seen
  package.loaded["straps.attachments"] = { inherit = function(parent, fork, upto)
    events[#events + 1] = "images"
    seen = { parent, fork, upto, vim.b[fork].straps_openai_model, reg.granted(fork) }
    return function() events[#events + 1] = "undo" end
  end }
  for _, relation in ipairs({ "child", "peer" }) do
    local gated = relation == "child"
    events = {}
    local fork = reg.call("fn.fork", source, { relation = relation, model = "other", upto = cutoff, readonly = gated,
      task = "inspect", split = "split", start = gated })
    check(seen[1] == source and seen[2] == fork and seen[3] == cutoff, "wrong source, target or cutoff")
    check(seen[4] == "other", "model override missing")
    check(seen[5][gated and "spawn:gated" or "cap:edit"] == true, "grant missing")
    check(table.concat(events, ",") == (gated and "images,show,start" or "images,show"), "wrong call order")
  end
end)

it("refuses user and tool receipts without image support and permits earlier text", function()
  package.loaded["straps.attachments"] = {}
  state.append(source, "assistant", nil, receipt)
  state.append(source, "user", nil, "example: " .. receipt)
  local cutoff = #state.list_blocks(source)
  for _, kind in ipairs({ "tool_result", "user" }) do
    state.append(source, kind, kind == "tool_result" and { id = "x" } or nil, "caption\n" .. receipt)
    local before = #vim.api.nvim_list_bufs()
    local ok, err = pcall(reg.call, "fn.fork", source, { start = false })
    check(not ok and tostring(err):find("straps.attachments.inherit", 1, true), "missing refusal")
    check(#vim.api.nvim_list_bufs() == before, "allocated a fork")
    local b = state.list_blocks(source)
    vim.api.nvim_buf_set_lines(source, b[#b].marker_lnum - 1, -1, false, {})
  end
  state.append(source, "user", nil, receipt)
  local fork = reg.call("fn.fork", source, { upto = cutoff, start = false })
  check(vim.api.nvim_buf_is_valid(fork), "earlier text fork missing")
end)

it("removes rejected forks and rolls back image inheritance on later failures", function()
  state.append(source, "user", nil, receipt)
  state.append(source, "assistant", nil, "Assistant summary of archived assistant claims and tool evidence [straps-context:test]")
  for _, failure in ipairs({ "image", "archive", "start" }) do
    local child, path
    events = {}
    package.loaded["straps.attachments"] = { inherit = function(_, fork)
      child, path = fork, vim.api.nvim_buf_get_name(fork)
      if failure == "image" then error("image rejected") end
      return function() events[#events + 1] = "undo" end
    end }
    package.loaded["straps.context_archive"] = {
      referenced = function() return { "test" } end,
      inherit = function()
        events[#events + 1] = "archive"
        if failure == "archive" then return nil, "archive rejected" end
        return true
      end,
    }
    loop.start = function() error("start rejected") end
    local ok, err = pcall(reg.call, "fn.fork", source, { task = "inspect", split = "split" })
    check(not ok and tostring(err):find(failure .. " rejected", 1, true), "missing failure reason")
    check(child and not vim.api.nvim_buf_is_valid(child), "fork buffer survived")
    check(vim.fn.filereadable(path) == 0, "fork file survived")
    local expected = { image = "", archive = "archive,undo", start = "archive,show,undo" }
    check(table.concat(events, ",") == expected[failure], "wrong rollback order")
  end
end)
