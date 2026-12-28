-- tests/fork_spec.lua — straps-divergent: fn.fork, fn.fork_section, tool.fork,
-- fn.system_prompt_layer.divergent, hook.after_tool.divergent, hook.on_run_start.divergent
-- and :StrapsFork. Run from the repo root:
--   busted tests/fork_spec.lua
-- straps is located via $STRAPS_ROOT, else $STRAPS_DIR, else ../straps next to this checkout.
-- No network: fn.provider is scripted per case.

local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(script, ":p"), ":h:h")
local straps_dir = vim.env.STRAPS_ROOT or vim.env.STRAPS_DIR or vim.fn.fnamemodify(root, ":h") .. "/straps"
assert(vim.fn.isdirectory(straps_dir .. "/lua/straps") == 1,
  "straps checkout not found at " .. straps_dir .. " (set STRAPS_ROOT)")
vim.opt.runtimepath:prepend(straps_dir)
vim.opt.runtimepath:prepend(root)
package.path = straps_dir .. "/lua/?.lua;" .. straps_dir .. "/lua/?/init.lua;"
  .. root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
straps.config.stop_backstop_ms = 400
require("straps-divergent").setup()

local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")

local function define(name, kind, doc, source)
  registry.define({ name = name, kind = kind, doc = doc, source = source }, { scope = "global" })
end

local function allow_all()
  define("hook.confirm", "hook", "test: allow everything", "return function() return true end")
end
allow_all()

local function text_of(bufnr)
  return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

local function without_draft_marker(text)
  return (text:gsub("\n%%%%%[straps:draft%]%%%%%s*$", ""))
end

local function wait_idle(bufnr, ms)
  assert(vim.wait(ms or 10000, function() return not loop.running(bufnr) end, 10),
    "run did not finish in time")
end

local function provider(src)
  define("fn.provider", "fn", "test provider", src)
end

local unpack = unpack or table.unpack
local function pack(...) return { n = select("#", ...), ... } end
local function drive(thunk, timeout_ms)
  local out, finished, co
  local ctx
  ctx = {
    bufnr = 0,
    await = function(start)
      local resolved = false
      start(function(...)
        if resolved then return end
        resolved = true
        local a = pack(...)
        vim.schedule(function()
          if coroutine.status(co) == "suspended" then
            local ok, e = coroutine.resume(co, unpack(a, 1, a.n))
            if not ok then finished = true; error(e) end
          end
        end)
      end)
      return coroutine.yield()
    end,
  }
  co = coroutine.create(function()
    out = thunk(ctx)
    finished = true
  end)
  local ok, err = coroutine.resume(co)
  if not ok then error(err) end
  vim.wait(timeout_ms or 20000, function() return finished end, 20)
  assert(finished, "drive: thunk did not finish within timeout")
  return out
end

-- A source transcript shaped like a session caught mid-turn, exactly as the
-- loop leaves it while the fork tool runs: every tool_use marker of the batch
-- is already appended, the calls before the fork have results, the fork call
-- and the calls after it do not.
local function mid_turn_source()
  local s = state.new_session()
  vim.api.nvim_buf_set_lines(s, 0, -1, false, {})
  state.append(s, "system", nil, "SYSTEM-PROMPT-TEXT")
  state.append(s, "user", nil, "first request")
  state.append(s, "assistant", nil, "reading")
  state.append(s, "tool_use", { id = "t_a", name = "read_file" }, '{"path": "a.lua"}')
  state.append(s, "tool_result", { id = "t_a", is_error = false }, "contents of a.lua")
  state.append(s, "assistant", nil, "forking now")
  state.append(s, "tool_use", { id = "t_fork", name = "fork" }, '{"task": "do X"}')
  state.append(s, "tool_use", { id = "t_b", name = "grep" }, '{"pattern": "zzz"}')
  return s
end

local function user_texts(parsed)
  local out = {}
  for _, m in ipairs(parsed.messages) do
    if m.role == "user" then
      for _, p in ipairs(m.content) do
        if p.type == "text" then out[#out + 1] = p.text end
      end
    end
  end
  return out
end

local function result_of(parsed, id)
  for _, m in ipairs(parsed.messages) do
    for _, p in ipairs(m.content) do
      if p.type == "tool_result" and p.tool_use_id == id then return p end
    end
  end
  return nil
end

-- --------------------------------------------------------------- registration

do
local assertion = 0
local check = assert
local function assert(condition, message)
  assertion = assertion + 1
  if tonumber(os.getenv("STRAPS_FORK_ARCHIVE_COUNTERFACTUAL")) == assertion then condition = not condition end
  return check(condition, message or ("fork archive assertion " .. assertion))
end

local function summary_receipt(id)
  return "Assistant summary of archived assistant claims and tool evidence [straps-context:" .. id .. "]\nsummary"
end

local function with_archive(module, run)
  local saved = package.loaded["straps.context_archive"]
  package.loaded["straps.context_archive"] = module
  local ok, err = pcall(run)
  package.loaded["straps.context_archive"] = saved
  assert(ok, err)
end

it("literal archive examples fork without archive APIs even when context management is disabled", function()
  with_archive({}, function()
    for _, relation in ipairs({ "child", "peer" }) do
      local s = mid_turn_source()
      vim.b[s].straps_context_management = { enabled = false }
      state.append(s, "system", nil, "Documentation [straps-context:id]")
      state.append(s, "assistant", nil, "[straps-context:" .. string.rep("a", 32) .. "]")
      state.append(s, "user", nil, summary_receipt(string.rep("a", 32)))
      state.append(s, "tool_result", { id = "docs" }, "Examples:\n" .. summary_receipt(string.rep("a", 32)))
      local child = registry.call("fn.fork", s, { relation = relation, task = "legacy", start = false })
      assert(vim.api.nvim_buf_is_valid(child), "literal examples leave ordinary forks available")
    end
  end)
end)

it("context archive inheritance receives the copied cutoff for children and peers", function()
  local calls = {}
  with_archive({ referenced = function() return { "copied" } end, inherit = function(source, child, cutoff)
    calls[#calls + 1] = { source, child, cutoff, text_of(child) }
    return true
  end }, function()
    local s = mid_turn_source()
    state.append(s, "assistant", nil, summary_receipt("copied"))
    local cutoff = #state.list_blocks(s)
    state.append(s, "assistant", nil, summary_receipt("excluded"))
    for _, relation in ipairs({ "child", "peer" }) do
      local child = registry.call("fn.fork", s, { relation = relation, upto = cutoff, task = "t", start = false })
      local call = calls[#calls]
      assert(call[1] == s and call[2] == child and call[3] == cutoff, "inherit receives source, fork, and exact block cutoff")
      assert(call[4]:find("[straps-context:copied]", 1, true), "inherit sees the copied receipt")
      assert(not call[4]:find("[straps-context:excluded]", 1, true), "inherit never sees content after cutoff")
    end
    assert(#calls == 2, "both child and peer forks inherit")
    local child = registry.call("fn.fork", s, { upto = cutoff - 1, task = "before receipt", start = false })
    assert(#calls == 2 and not text_of(child):find("[straps-context:", 1, true), "cut before all receipts skips archive API")
  end)
end)

it("context archive incompatibility refuses structured receipts before allocating a fork", function()
  with_archive({}, function()
    local s = mid_turn_source()
    state.append(s, "assistant", nil, summary_receipt("unknown"))
    local before = #vim.api.nvim_list_bufs()
    local ok, err = pcall(registry.call, "fn.fork", s, { task = "t", start = false })
    assert(not ok and tostring(err):find("compatible straps.context_archive.referenced and inherit APIs", 1, true), "incompatible archive API gives an actionable error")
    assert(#vim.api.nvim_list_bufs() == before, "incompatible archive API creates no fork")
  end)
end)

it("context archive inheritance failure cleans the fork without starting it", function()
  for _, failure in ipairs({ "return", "throw" }) do
    local child, path
    with_archive({ referenced = function() return { "pasted" } end, inherit = function(_, fork)
      child = fork
      path = vim.api.nvim_buf_get_name(fork)
      if failure == "throw" then error("unauthorized receipt") end
      return nil, "unauthorized receipt"
    end }, function()
      local s = mid_turn_source()
      state.append(s, "assistant", nil, summary_receipt("pasted"))
      local original = text_of(s)
      local ok, err = pcall(registry.call, "fn.fork", s, { task = "t" })
      assert(not ok and tostring(err):find("unauthorized receipt", 1, true), "archive rejection reaches the caller")
      assert(child and not vim.api.nvim_buf_is_valid(child), "rejected fork buffer is deleted")
      assert(vim.fn.filereadable(path) == 0, "rejected fork transcript is removed")
      assert(not loop.running(child), "rejected fork never starts")
      assert(text_of(s) == original, "archive failure leaves the source unchanged")
    end)
  end
end)

it("child and peer forks copy session context management overrides independently", function()
  local management = require("straps.context_management")
  for _, enabled in ipairs({ true, false }) do
    local s = mid_turn_source()
    local source = { enabled = enabled, mode = "summary", summary = { max_output_tokens = 71 } }
    vim.b[s].straps_context_management = source
    local forks = {}
    for _, relation in ipairs({ "child", "peer" }) do
      local child = registry.call("fn.fork", s, { relation = relation, task = "t", start = false })
      forks[#forks + 1] = child
      assert(vim.deep_equal(vim.b[child].straps_context_management, source), "fork inherits the complete per-session override")
      assert(management.enabled(child) == enabled, "fork retains source opt-in policy")
    end
    local changed = vim.b[forks[1]].straps_context_management
    changed.summary.max_output_tokens = 99
    vim.b[forks[1]].straps_context_management = changed
    assert(vim.b[s].straps_context_management.summary.max_output_tokens == 71, "child mutation preserves source override")
    assert(vim.b[forks[2]].straps_context_management.summary.max_output_tokens == 71, "child mutation preserves peer override")
  end
end)

it("trusted context archives survive restricted child and peer forks with nested descendants", function()
  local archive = require("straps.context_archive")
  local s = mid_turn_source()
  vim.b[s].straps_context_management = { enabled = false }
  local leaf = assert(archive.create(s, { sources = { { kind = "tool_result", text = "nested-original" } } }))
  local root_id = assert(archive.create(s, { sources = { { kind = "assistant", text = "root-original" } },
    children = { leaf }, summary = "root summary" }))
  state.append(s, "assistant", nil, summary_receipt(root_id))
  local cutoff = #state.list_blocks(s)
  local excluded = assert(archive.create(s, { sources = { { kind = "tool_result", text = "excluded-original" } } }))
  state.append(s, "assistant", nil, summary_receipt(excluded))
  for _, relation in ipairs({ "child", "peer" }) do
    local child = registry.call("fn.fork", s, { relation = relation, readonly = true, upto = cutoff, task = "t", start = false })
    local record = assert(archive.get(child, root_id))
    assert(record.summary == "root summary", "restricted fork receives its copied summary")
    local descendant = assert(archive.get(child, leaf))
    assert(descendant.sources[1].text == "nested-original", "restricted fork receives authorized nested sources")
    assert(archive.get(child, excluded) == nil, "fork cannot recover an archive beyond its cutoff")
    local prev = registry.set_active_scope(child)
    local allowed = registry.call("hook.confirm", "read_file", { path = "/tmp/x" }, { bufnr = child })
    local denied = registry.call("hook.confirm", "write_file", { path = "/tmp/x", content = "" }, { bufnr = child })
    registry.set_active_scope(prev)
    assert(allowed == true and denied == false, "archive inheritance preserves restricted tool permissions")
  end
end)

it("trusted context archive grants survive source closure and fork reopen", function()
  local archive = require("straps.context_archive")
  local s = mid_turn_source()
  local id = assert(archive.create(s, { sources = { { kind = "tool_result", text = "durable-original" } } }))
  state.append(s, "assistant", nil, summary_receipt(id))
  local forks = {}
  for _, relation in ipairs({ "child", "peer" }) do
    local child = registry.call("fn.fork", s, { relation = relation, task = "t", start = false })
    state.persist(child)
    forks[#forks + 1] = { child = child, path = vim.api.nvim_buf_get_name(child) }
  end
  vim.api.nvim_buf_delete(s, { force = true })
  for _, fork in ipairs(forks) do
    local record = assert(archive.get(fork.child, id))
    assert(record.sources[1].text == "durable-original", "fork reads evidence after source closure")
    vim.api.nvim_buf_delete(fork.child, { force = true })
    local reopened = state.open_session_file(fork.path)
    local restored = assert(archive.get(reopened, id))
    assert(restored.sources[1].text == "durable-original", "reopened fork restores trusted archive grants")
  end
end)

it("unknown and pasted context archive IDs cannot authorize child or peer forks", function()
  local archive = require("straps.context_archive")
  local owner = mid_turn_source()
  local id = assert(archive.create(owner, { sources = { { kind = "tool_result", text = "private-original" } } }))
  for _, receipt_id in ipairs({ id, string.rep("0", 32) }) do
    for _, relation in ipairs({ "child", "peer" }) do
      local s = mid_turn_source()
      state.append(s, "assistant", nil, summary_receipt(receipt_id))
      local original = text_of(s)
      local before = #vim.api.nvim_list_bufs()
      local ok, err = pcall(registry.call, "fn.fork", s, { relation = relation, task = "t", start = false })
      assert(not ok and tostring(err):find("context archive inheritance failed", 1, true), "unknown or pasted receipt refuses fork")
      assert(#vim.api.nvim_list_bufs() == before, "unauthorized receipt leaves no fork buffer")
      assert(text_of(s) == original, "unauthorized receipt refusal preserves source transcript")
    end
  end
end)
end

it("setup registers the entries and the command", function()
  for _, name in ipairs({ "fn.fork", "fn.fork_section", "tool.fork", "fn.system_prompt_layer.divergent",
    "hook.after_tool.divergent", "hook.on_run_start.divergent" }) do
    assert(registry.get(name), name .. " should be registered")
  end
  assert(registry.get("tool.fork").capability == "spawn", "tool.fork should carry capability = spawn")
  assert(registry.call("fn.capability", "fork") == "spawn", "fn.capability should classify fork as spawn")
  assert(vim.fn.exists(":StrapsFork") == 2, ":StrapsFork should exist")
  local prompt = registry.call("fn.system_prompt", {})
  assert(prompt:find("\n# Forking\n", 1, true), "the system prompt should carry the # Forking section")
  local core_at = prompt:find("# Subagents", 1, true)
  local fork_at = prompt:find("# Forking", 1, true)
  assert(core_at and fork_at and fork_at > core_at, "# Forking must land after the core layers")
end)

it("the fork tool is listed by fn.build_tools", function()
  local found = false
  for _, t in ipairs(registry.call("fn.build_tools")) do
    if t.name == "fork" then found = true end
  end
  assert(found, "fork missing from the tool list")
end)

-- ----------------------------------------------------------------- fork line

local STARTED = "subagent started — buffer 9, transcript: /tmp/t.straps\ncollect its answer with spawn_wait{buffer=9}"
local FORK_LINE = "\n[fork starts a child that already holds this transcript; "

local function spawn_ctx()
  return { bufnr = state.new_session() }
end

local function read(ctx, path)
  return registry.call("hook.after_tool.divergent", "read_file", { path = path }, "content", true, ctx)
end

local function spawned(ctx, task, ok)
  return registry.call("hook.after_tool.divergent", "spawn", { task = task }, STARTED, ok ~= false, ctx)
end

local function in_files(names, body)
  local dir = vim.uv.fs_realpath(vim.fn.tempname():match("^(.*)/[^/]*$")) .. "/fork-hint-" .. vim.uv.hrtime()
  for _, name in ipairs(names) do
    vim.fn.mkdir(vim.fn.fnamemodify(dir .. "/" .. name, ":h"), "p")
    vim.fn.writefile({ "x" }, dir .. "/" .. name)
  end
  local cwd = vim.fn.getcwd()
  vim.cmd.cd(vim.fn.fnameescape(dir))
  local ok, err = pcall(body, dir)
  vim.cmd.cd(vim.fn.fnameescape(cwd))
  assert(ok, err)
end

local LONG = string.rep("x", 1500)

it("the loop's hook fan-outs list both subscribers", function()
  local function listed(hook, name)
    for _, entry in ipairs(registry.hook_entries(hook)) do
      if entry.name == name then return true end
    end
    return false
  end
  assert(listed("hook.after_tool", "hook.after_tool.divergent"))
  assert(listed("hook.on_run_start", "hook.on_run_start.divergent"))
end)

it("a spawn task that names three files read here gets the fork line", function()
  in_files({ "a.lua", "b.lua", "x-y/c.lua" }, function(dir)
    local ctx = spawn_ctx()
    assert(read(ctx, dir .. "/a.lua") == nil and read(ctx, "b.lua") == nil and read(ctx, "x-y/c.lua") == nil,
      "a read_file result must stay unchanged")
    local out = spawned(ctx, "Review a.lua, then " .. dir .. "/b.lua and x-y/c.lua.")
    assert(out == STARTED .. FORK_LINE .. "this task names 3 files read here]", tostring(out))
  end)
end)

it("a spawn task that names two files read here gets no fork line", function()
  in_files({ "a.lua", "b.lua", "c.lua" }, function()
    local ctx = spawn_ctx()
    read(ctx, "a.lua"); read(ctx, "b.lua"); read(ctx, "c.lua")
    assert(spawned(ctx, "Review a.lua and b.lua.") == nil)
  end)
end)

it("a file name inside a longer name or path does not count as named", function()
  in_files({ "a.lua", "b.lua", "c.lua" }, function()
    local ctx = spawn_ctx()
    read(ctx, "a.lua"); read(ctx, "b.lua"); read(ctx, "c.lua")
    for _, other in ipairs({ "data.lua", "sub/a.lua", ".a.lua", "my-a.lua", "my_a.lua", "a.lua-old", "a.lua_old" }) do
      assert(spawned(ctx, "Review " .. other .. ", b.lua and c.lua") == nil, other .. " counted as a.lua")
    end
    assert(spawned({ bufnr = ctx.bufnr }, "Review data.lua and a.lua, b.lua and c.lua") ~= nil)
    registry.call("hook.on_run_start.divergent", ctx)
    assert(spawned(ctx, "Review a.lua, b.lua and c.luac") == nil)
    assert(spawned(ctx, "Review a.lua, b.lua and c.lua/init") == nil)
    assert(spawned(ctx, "Review a.lua, b.lua and c.lua.bak") == nil)
    assert(spawned(ctx, "Review (a.lua), `b.lua` and c.lua.") ~= nil)
  end)
end)

it("a file whose name has no dot or slash does not count", function()
  in_files({ "a", "b.lua", "c.lua", "sub/d" }, function()
    local ctx = spawn_ctx()
    read(ctx, "a"); read(ctx, "b.lua"); read(ctx, "c.lua")
    assert(spawned(ctx, "this is a task about b.lua and c.lua") == nil)
    read(ctx, "sub/d")
    assert(spawned(ctx, "this is a task about b.lua, c.lua and sub/d") ~= nil)
  end)
end)

it("no fork line when the session's own fork tool is in a category it does not hold", function()
  local ctx = spawn_ctx()
  registry.grant(ctx.bufnr, "spawn:gated")
  registry.grant(ctx.bufnr, "cap:spawn")
  registry.define({ name = "tool.fork", kind = "tool", capability = "lua", doc = "t", input_schema = { type = "object" },
    source = "return function() return 'x' end" }, { scope = ctx.bufnr })
  assert(spawned(ctx, LONG) == nil)
  local other = spawn_ctx()
  registry.grant(other.bufnr, "spawn:gated")
  registry.grant(other.bufnr, "cap:spawn")
  assert(spawned(other, LONG) ~= nil)
end)

it("a file named with a ./ prefix counts", function()
  in_files({ "a.lua", "b.lua", "c.lua" }, function()
    local ctx = spawn_ctx()
    read(ctx, "a.lua"); read(ctx, "b.lua"); read(ctx, "c.lua")
    assert(spawned(ctx, "Review x./a.lua, ./b.lua and ./c.lua") == nil)
    assert(spawned(ctx, "Review ./a.lua, ./b.lua and ./c.lua") ~= nil)
  end)
end)

it("a file read through a symlink counts when the task repeats the path that was read", function()
  in_files({ "real/a.lua", "real/b.lua", "real/c.lua" }, function(dir)
    assert(vim.uv.fs_symlink(dir .. "/real", dir .. "/link"))
    local ctx = spawn_ctx()
    read(ctx, "link/a.lua"); read(ctx, "./link/b.lua"); read(ctx, dir .. "/link/c.lua")
    assert(spawned(ctx, "Review link/a.lua, link/b.lua and other/link/c.lua") == nil)
    assert(spawned(ctx, "Review link/a.lua, link/b.lua and " .. dir .. "/link/c.lua") ~= nil)
  end)
end)

it("a read_file that raised is not recorded", function()
  in_files({ "a.lua", "b.lua", "c.lua" }, function()
    local ctx = spawn_ctx()
    read(ctx, "a.lua"); read(ctx, "b.lua")
    registry.call("hook.after_tool.divergent", "read_file", { path = "c.lua" }, "read_file: no such file", false, ctx)
    assert(spawned(ctx, "Review a.lua, b.lua and c.lua") == nil)
    read(ctx, "c.lua")
    assert(spawned(ctx, "Review a.lua, b.lua and c.lua") ~= nil)
  end)
end)

it("the record stops at 256 files", function()
  local ctx = spawn_ctx()
  for i = 1, 258 do read(ctx, "/fork-hint-cap/f" .. i .. ".lua") end
  assert(vim.tbl_count(vim.b[ctx.bufnr].straps_divergent_read) == 256)
  assert(spawned(ctx, "Review /fork-hint-cap/f256.lua, /fork-hint-cap/f257.lua and /fork-hint-cap/f258.lua") == nil)
  assert(spawned(ctx, "Review /fork-hint-cap/f254.lua, /fork-hint-cap/f255.lua and /fork-hint-cap/f256.lua") ~= nil)
end)

it("a fork starts with no record of the source's reads", function()
  local ctx = spawn_ctx()
  state.append_text(ctx.bufnr, "go")
  read(ctx, "/fork-hint-copy/a.lua")
  assert(spawned(ctx, LONG) ~= nil)
  local child = registry.call("fn.fork", ctx.bufnr, { relation = "peer", task = "t", start = false })
  assert(vim.b[child].straps_divergent_read == nil and vim.b[child].straps_divergent_fork_named == nil)
end)

it("a spawn result that does not report a started child gets no fork line", function()
  local ctx = spawn_ctx()
  local refused = "spawn: refused — subagent depth limit (1) reached; do this work yourself"
  assert(registry.call("hook.after_tool.divergent", "spawn", { task = LONG }, refused, true, ctx) == nil)
  assert(spawned(ctx, LONG) ~= nil)
end)

it("one file read three ways counts once", function()
  in_files({ "a.lua", "b.lua" }, function(dir)
    local ctx = spawn_ctx()
    read(ctx, "a.lua"); read(ctx, "./a.lua"); read(ctx, dir .. "/a.lua"); read(ctx, "b.lua")
    assert(spawned(ctx, "Review a.lua and ./a.lua and " .. dir .. "/a.lua and b.lua") == nil)
  end)
end)

it("a spawn task of 1500 bytes gets the fork line and one of 1499 bytes does not", function()
  local ctx = spawn_ctx()
  assert(spawned(ctx, LONG:sub(1, 1499)) == nil)
  assert(spawned(ctx, LONG) == STARTED .. FORK_LINE .. "this task is 1500 bytes]")
end)

it("the fork line appears once per run", function()
  local ctx = spawn_ctx()
  assert(spawned(ctx, LONG) ~= nil)
  assert(spawned(ctx, LONG) == nil)
  registry.call("hook.on_run_start.divergent", ctx)
  assert(spawned(ctx, LONG) ~= nil)
  registry.call("hook.on_run_start.divergent", nil)
  registry.call("hook.on_run_start.divergent", { bufnr = -1 })
end)

it("no fork line when the session's tool list omits fork", function()
  local ctx = spawn_ctx()
  vim.b[ctx.bufnr].straps_tool_filter = { "spawn", "read_file" }
  assert(spawned(ctx, LONG) == nil)
  vim.b[ctx.bufnr].straps_tool_filter = { "spawn", "fork" }
  assert(spawned(ctx, LONG) ~= nil)
end)

it("the fork line appears when the session's tool filter is an empty list", function()
  local ctx = spawn_ctx()
  vim.b[ctx.bufnr].straps_tool_filter = {}
  assert(spawned(ctx, LONG) ~= nil)
end)

it("no fork line at the subagent depth limit", function()
  local ctx = spawn_ctx()
  vim.b[ctx.bufnr].straps_spawn_depth = registry.call("fn.spawn_depth_limit")
  assert(spawned(ctx, LONG) == nil)
  vim.b[ctx.bufnr].straps_spawn_depth = registry.call("fn.spawn_depth_limit") - 1
  assert(spawned(ctx, LONG) ~= nil)
end)

it("no fork line for a gated session whose grants do not cover fork", function()
  local readonly, by_category, by_name = spawn_ctx(), spawn_ctx(), spawn_ctx()
  registry.grant(readonly.bufnr, "spawn:gated")
  registry.grant(readonly.bufnr, "cap:edit")
  assert(spawned(readonly, LONG) == nil)
  registry.grant(by_category.bufnr, "spawn:gated")
  registry.grant(by_category.bufnr, "cap:spawn")
  assert(spawned(by_category, LONG) ~= nil)
  registry.grant(by_name.bufnr, "spawn:gated")
  registry.grant(by_name.bufnr, registry.tool_grant_key("fork"))
  assert(spawned(by_name, LONG) ~= nil)
end)

it("no fork line for a spawn that raised, a task that is not text, or an invalid buffer", function()
  local ctx = spawn_ctx()
  assert(spawned(ctx, LONG, false) == nil)
  read(ctx, "/fork-line-task/a.lua")
  assert(registry.call("hook.after_tool.divergent", "spawn", { task = { LONG } }, STARTED, true, ctx) == nil)
  assert(registry.call("hook.after_tool.divergent", "spawn", nil, STARTED, true, ctx) == nil)
  assert(registry.call("hook.after_tool.divergent", "read_file", { path = 7 }, "content", true, ctx) == nil)
  assert(registry.call("hook.after_tool.divergent", "spawn", { task = LONG }, STARTED, true, { bufnr = -1 }) == nil)
  assert(registry.call("hook.after_tool.divergent", "bash", { task = LONG }, STARTED, true, ctx) == nil)
  assert(spawned(ctx, LONG) ~= nil)
end)

it("no fork line when the fork tool is not registered", function()
  local ctx = spawn_ctx()
  registry.remove("tool.fork", { scope = "global" })
  local ok, out = pcall(spawned, ctx, LONG)
  require("straps-divergent").register()
  assert(ok, out)
  assert(out == nil)
  assert(registry.get("tool.fork"), "fixture: the fork tool must be registered again")
  assert(spawned(ctx, LONG) ~= nil)
end)

it("the real spawn tool's result gets the fork line", function()
  in_files({ "a.lua", "b.lua", "c.lua" }, function()
    local ctx = spawn_ctx()
    state.append_text(ctx.bufnr, "go")
    read(ctx, "a.lua"); read(ctx, "b.lua"); read(ctx, "c.lua")
    local task, child = "Review a.lua, b.lua and c.lua."
    local started = drive(function(run)
      run.bufnr = ctx.bufnr
      local out = registry.call("tool.spawn", { task = task }, run)
      child = tonumber(out:match("buffer (%d+)"))
      pcall(loop.stop, child)
      return out
    end)
    wait_idle(child)
    local out = registry.call("hook.after_tool.divergent", "spawn", { task = task }, started, true, ctx)
    assert(out == started .. FORK_LINE .. "this task names 3 files read here]", tostring(out))
  end)
end)

it("the loop records the files a run reads", function()
  in_files({ "a.lua", "b.lua", "c.lua" }, function()
    local s = state.new_session()
    registry.define({ name = "fn.provider", kind = "fn", doc = "test provider", source = [==[
return function(req)
  for _, message in ipairs(req.messages) do
    if message.role == "assistant" then return { stop_reason = "end_turn", content = { { type = "text", text = "DONE" } } } end
  end
  return { stop_reason = "tool_use", content = {
    { type = "tool_use", id = "r1", name = "read_file", input = { path = "a.lua" } },
    { type = "tool_use", id = "r2", name = "read_file", input = { path = "b.lua" } },
    { type = "tool_use", id = "r3", name = "read_file", input = { path = "c.lua" } } } }
end
]==] }, { scope = s })
    state.append_text(s, "read the files")
    loop.start(s)
    wait_idle(s)
    assert(vim.tbl_count(vim.b[s].straps_divergent_read or {}) == 3, vim.inspect(vim.b[s].straps_divergent_read))
    assert(spawned({ bufnr = s }, "Review a.lua, b.lua and c.lua.") ~= nil)
  end)
end)

-- ---------------------------------------------------------------------- copy

it("fn.fork copies the transcript, pairs the open tool calls and appends the task", function()
  local s = mid_turn_source()
  local src_lines = vim.api.nvim_buf_get_lines(s, 0, -1, false)
  local child = registry.call("fn.fork", s, { relation = "child", task = "the fork task", start = false })
  assert(child ~= s and vim.api.nvim_buf_is_valid(child), "fork should be a new valid buffer")
  assert(vim.b[child].straps_session == true, "fork should be a session buffer")

  local blocks = state.list_blocks(child)
  assert(blocks[1].kind == "system", "fork should start with the system block")
  local sys_text = table.concat(
    vim.api.nvim_buf_get_lines(child, blocks[1].first_lnum - 1, blocks[1].last_lnum, false), "\n")
  assert(sys_text:find("^SYSTEM%-PROMPT%-TEXT"), "the source prompt must be kept verbatim at the top")
  assert(sys_text:find("# You are a fork", 1, true), "the fork section must be appended to the system block")
  assert(sys_text:find(("fork of session buffer %d, cut after block 8"):format(s), 1, true),
    "the section must name the source buffer and the cut block:\n" .. sys_text)

  -- Everything after the system block is byte-identical to the source.
  local src_blocks = state.list_blocks(s)
  local src_after = table.concat(vim.list_slice(src_lines, src_blocks[2].marker_lnum), "\n")
  local n_src = #src_lines - src_blocks[2].marker_lnum + 1
  local child_after = table.concat(
    vim.api.nvim_buf_get_lines(child, blocks[2].marker_lnum - 1, blocks[2].marker_lnum - 1 + n_src, false), "\n")
  assert(child_after == src_after, "copied message blocks must match the source byte for byte")

  local parsed = state.parse(child)
  assert(parsed.system:find("# You are a fork", 1, true), "parse must see the section as system text")
  local ra = result_of(parsed, "t_a")
  assert(ra and ra.is_error == false and ra.content == "contents of a.lua", "t_a keeps its real result")
  local rf = result_of(parsed, "t_fork")
  assert(rf and rf.is_error == false and rf.content:find("this transcript is the fork", 1, true),
    "the fork call gets a success result in the fork")
  local rb = result_of(parsed, "t_b")
  assert(rb and rb.is_error == true and rb.content:find("not run in this fork", 1, true),
    "a later sibling call gets an error result")
  local last = parsed.messages[#parsed.messages]
  assert(last.role == "user", "the transcript must end on a user message")
  assert(last.content[1].type == "tool_result", "tool results come first in the final user message")
  assert(last.content[#last.content].type == "text" and last.content[#last.content].text == "the fork task",
    "the task is the last part of the final user message")
  local n_results = 0
  for _, p in ipairs(last.content) do if p.type == "tool_result" then n_results = n_results + 1 end end
  assert(n_results == 2, "exactly two synthetic results, got " .. n_results)
  assert(text_of(s) == table.concat(src_lines, "\n"), "the source transcript must be untouched")
end)

it("only the first unpaired fork call is claimed when a batch holds two", function()
  local s = mid_turn_source()
  state.append(s, "tool_use", { id = "t_fork2", name = "fork" }, '{"task": "do Y"}')
  local child = registry.call("fn.fork", s, { relation = "child", task = "t", start = false })
  local parsed = state.parse(child)
  assert(result_of(parsed, "t_fork").is_error == false, "the first fork call is this fork")
  assert(result_of(parsed, "t_fork2").is_error == true, "the second fork call did not run here")
end)

it("a peer fork marks every unpaired call as not run", function()
  local s = mid_turn_source()
  local child = registry.call("fn.fork", s, { relation = "peer", task = "t", start = false })
  local parsed = state.parse(child)
  assert(result_of(parsed, "t_fork").is_error == true, "a peer owns no fork call")
  assert(result_of(parsed, "t_b").is_error == true)
end)

it("upto cuts the copy, and bad values error", function()
  local s = mid_turn_source()
  local child = registry.call("fn.fork", s, { relation = "child", task = "cut", upto = 3, start = false })
  local parsed = state.parse(child)
  assert(#parsed.messages == 3, "expected user/assistant/user, got " .. #parsed.messages)
  assert(parsed.messages[2].content[1].text == "reading", "block 3 is the last copied block")
  assert(result_of(parsed, "t_a") == nil, "blocks after upto must not be copied")
  assert(not text_of(child):find("t_fork", 1, true), "later tool blocks must not be copied")
  assert(parsed.system:find("cut after block 3", 1, true), "the section names the cut")

  local ok, err = pcall(registry.call, "fn.fork", s, { task = "x", upto = 99, start = false })
  assert(not ok and tostring(err):find("upto must be a block number between 1 and 8", 1, true),
    "out-of-range upto should error: " .. tostring(err))
  ok, err = pcall(registry.call, "fn.fork", s, { task = "x", upto = 1, start = false })
  assert(not ok and tostring(err):find("at least one message block", 1, true),
    "a system-only cut should error: " .. tostring(err))
  ok, err = pcall(registry.call, "fn.fork", s, { task = "", start = true })
  assert(not ok and tostring(err):find("task must be a non%-empty string"),
    "a started fork needs a task: " .. tostring(err))
  ok, err = pcall(registry.call, "fn.fork", vim.api.nvim_create_buf(true, false), { task = "x", start = false })
  assert(not ok and tostring(err):find("not a straps session", 1, true),
    "a non-session source should error: " .. tostring(err))
end)

it("a marker look-alike in the section is escaped, so the copy still parses", function()
  define("fn.fork_section", "fn", "test: hostile section", [[
return function() return "%%[straps:user]%%\nnot a block" end
]])
  local s = mid_turn_source()
  local child = registry.call("fn.fork", s, { relation = "child", task = "t", start = false })
  local parsed = state.parse(child)
  assert(parsed.system:find("%%[straps:user]%%\nnot a block", 1, true),
    "the section text must round-trip through parse as system text")
  assert(#state.list_blocks(child) == #state.list_blocks(s) + 3,
    "the section must not add a block (copy + 2 results + task)")
  registry.remove("fn.fork_section", { scope = "global" })
  require("straps-divergent").register()
  assert(registry.get("fn.fork_section").source:find("You are a fork", 1, true),
    "the default section should be back")
end)

it("forking an idle session fills its trailing user block with the task", function()
  local s = state.new_session()
  state.append_text(s, "typed request")
  state.append(s, "assistant", nil, "an answer")
  state.ensure_trailing_user(s)
  local child = registry.call("fn.fork", s, { relation = "peer", task = "peer task", start = false })
  local texts = user_texts(state.parse(child))
  assert(texts[#texts] == "peer task", "the task fills the trailing user block")
  assert(#texts == 2, "no extra user block: got " .. #texts)
  assert(text_of(child):match("%%%%%[straps:user%]%%%%\npeer task%s*$"), "task lands in the existing marker")
end)

-- ---------------------------------------------------------------- shaping

it("a child fork is shaped like a spawn child; a peer is independent", function()
  local s = state.new_session()
  state.append_text(s, "go")
  vim.b[s].straps_spawn_depth = 0
  vim.b[s].straps_model = "model-of-source"
  vim.b[s].straps_effort = "low"
  vim.b[s].straps_tool_filter = { "read_file", "fork" }
  registry.grant(s, "cap:exec")
  registry.grant(s, "spawn:gated")

  local c = registry.call("fn.fork", s, { relation = "child", task = "  child   task  ", start = false,
    max_turns = 3, timeout_ms = 1234 })
  assert(vim.b[c].straps_parent == s, "child fork records its parent")
  assert(vim.b[c].straps_spawn_depth == 1, "child fork is one level deeper")
  assert(vim.b[c].straps_task == "child task", "task is collapsed for the agents picker")
  assert(vim.b[c].straps_max_turns == 3)
  assert(vim.b[c].straps_spawn_timeout_ms == 1234)
  assert(type(vim.b[c].straps_spawn_started_ms) == "number")
  assert(vim.b[c].straps_model == "model-of-source", "model inherited")
  assert(vim.b[c].straps_effort == "low", "effort inherited")
  assert(vim.deep_equal(vim.b[c].straps_tool_filter, { "read_file", "fork" }), "tool filter copied")
  local g = registry.granted(c)
  assert(g["cap:exec"] == true and g["spawn:gated"] == true, "grants copied")
  assert(registry.scope_parent(c) == s, "scope chained under the source")
  local sys = state.parse(c).system
  assert(sys:find("The source session is your parent", 1, true), "child section text")
  assert(not sys:find("forked this session by hand", 1, true), "no peer text in a child")

  local p = registry.call("fn.fork", s, { relation = "peer", task = "peer", start = false,
    model = "override-model", effort = "high" })
  assert(vim.b[p].straps_parent == nil, "a peer has no parent")
  assert(vim.b[p].straps_task == nil, "a peer carries no task label")
  assert(vim.b[p].straps_spawn_depth == 0, "a peer keeps the source depth")
  assert(vim.b[p].straps_model == "override-model", "explicit model wins")
  assert(vim.b[p].straps_effort == "high", "explicit effort wins")
  assert(registry.granted(p)["cap:exec"] == true, "a peer still carries the grants")
  local psys = state.parse(p).system
  assert(psys:find("forked this session by hand", 1, true), "peer section text")
  assert(not psys:find("The source session is your parent", 1, true), "no child text in a peer")
end)

it("a fork copies the model from the provider's own buffer variable", function()
  local s = state.new_session()
  state.append_text(s, "go")
  vim.b[s].straps_provider = "llamacpp"
  vim.b[s].straps_llamacpp_model = "local-model"
  vim.b[s].straps_model = "anthropic-model"
  local c = registry.call("fn.fork", s, { relation = "child", task = "t", start = false })
  assert(vim.b[c].straps_provider == "llamacpp")
  assert(vim.b[c].straps_llamacpp_model == "local-model", "llamacpp model copied: " .. tostring(vim.b[c].straps_llamacpp_model))
  assert(vim.b[c].straps_model == nil, "the anthropic slot is not written for a llamacpp fork")
  local o = registry.call("fn.fork", s, { relation = "child", task = "t", start = false, model = "override" })
  assert(vim.b[o].straps_llamacpp_model == "override", "an explicit model lands in the llamacpp slot")
end)

it("tool.fork declares upto minimum 2", function()
  assert(registry.get("tool.fork").input_schema.properties.upto.minimum == 2)
  assert(registry.get("tool.fork").input_schema.properties.allow.type == "array")
  assert(registry.get("tool.fork").input_schema.properties.readonly.type == "boolean")
end)

it("setup warns on a non-empty options table", function()
  local real_notify = vim.notify
  local notes = {}
  vim.notify = function(msg, level) notes[#notes + 1] = { msg = msg, level = level } end
  local ok, err = pcall(function()
    require("straps-divergent").setup({ foo = 1 })
    require("straps-divergent").setup({})
    require("straps-divergent").setup()
  end)
  vim.notify = real_notify
  assert(ok, err)
  assert(#notes == 1, "exactly one warning, got " .. #notes)
  assert(notes[1].msg == "straps-divergent: setup() takes no options; ignoring them", notes[1].msg)
  assert(notes[1].level == vim.log.levels.WARN)
end)

it("the section says spawn and fork are unavailable only at the depth limit", function()
  local saved = straps.config.max_spawn_depth
  straps.config.max_spawn_depth = 2
  local s = state.new_session()
  state.append_text(s, "go")
  vim.b[s].straps_spawn_depth = 0
  local c1 = registry.call("fn.fork", s, { relation = "child", task = "t", start = false })
  assert(not state.parse(c1).system:find("spawn and fork are unavailable", 1, true),
    "depth 1 of 2 still has budget")
  local c2 = registry.call("fn.fork", c1, { relation = "child", task = "t", start = false })
  assert(state.parse(c2).system:find("spawn and fork are unavailable", 1, true),
    "depth 2 of 2 is the limit")
  straps.config.max_spawn_depth = saved
end)

it("a session-scoped tool of the source is callable from the fork", function()
  local s = state.new_session()
  state.append_text(s, "go")
  registry.define({ name = "tool.probe", kind = "tool", capability = "lua", doc = "d",
    source = "return function() return 'probed' end" }, { scope = s })
  local c = registry.call("fn.fork", s, { relation = "child", task = "t", start = false })
  local prev = registry.set_active_scope(c)
  local ok, out = pcall(registry.call, "tool.probe", {}, { bufnr = c })
  registry.set_active_scope(prev)
  assert(ok and out == "probed", "scoped tool should resolve through the chain: " .. tostring(out))
end)

local function edited_file_source(answer_all)
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local path = dir .. "/shared.txt"
  vim.fn.writefile({ "original" }, path)
  local s = mid_turn_source()
  if answer_all then state.append(s, "tool_result", { id = "t_b", is_error = false }, "no matches") end
  drive(function() return registry.call("tool.read_file", { path = path }, { bufnr = s }) end)
  return s, path
end

local function write_as(session, path, content)
  return drive(function()
    local ok, err = pcall(registry.call, "tool.write_file", { path = path, content = content }, { bufnr = session })
    return { ok = ok, err = tostring(err) }
  end)
end

it("a whole-transcript fork may edit what the source saw and is refused after a later write", function()
  local s, path = edited_file_source(true)
  assert(write_as(s, path, "before the fork\n").ok, "the source writes the file it read")
  local first = registry.call("fn.fork", s, { task = "go", start = false })
  local second = registry.call("fn.fork", s, { task = "go", start = false })
  local own = write_as(first, path, "fork\n")
  assert(own.ok, "the source's write before the fork does not refuse the fork: " .. own.err)
  local stale = write_as(second, path, "stale\n")
  assert(not stale.ok, "a write after the fork refuses the stale fork")
  assert(stale.err:find("modified by another agent (session " .. first, 1, true), stale.err)
  assert(vim.deep_equal(vim.fn.readfile(path), { "fork" }), "the refused write left the file unchanged")
end)

it("a fork cut with upto must read a file the source wrote before it writes", function()
  local s, path = edited_file_source()
  local untouched = registry.call("fn.fork", s, { task = "go", upto = 3, start = false })
  assert(write_as(untouched, path, "cut fork\n").ok, "no other session wrote the file, so the cut fork may write")
  s, path = edited_file_source()
  assert(write_as(s, path, "source\n").ok, "the source writes the file it read")
  local cut = registry.call("fn.fork", s, { task = "go", upto = 3, start = false })
  local stale = write_as(cut, path, "stale\n")
  assert(not stale.ok, "the source's write refuses the cut fork")
  assert(stale.err:find("modified by another agent (session " .. s, 1, true), stale.err)
  drive(function() return registry.call("tool.read_file", { path = path }, { bufnr = cut }) end)
  local reread = write_as(cut, path, "after reading\n")
  assert(reread.ok, "reading the file allows the write: " .. reread.err)
  assert(vim.deep_equal(vim.fn.readfile(path), { "after reading" }), "the write after the read reached the file")
end)

it("a fork with an unanswered read must read the file before it writes", function()
  for _, relation in ipairs({ "child", "peer" }) do
    local s, path = edited_file_source(true)
    state.append(s, "tool_use", { id = "t_read", name = "read_file" }, vim.json.encode({ path = path }))
    assert(write_as(state.new_session(), path, "unseen\n").ok, "another session writes the file")
    drive(function() return registry.call("tool.read_file", { path = path }, { bufnr = s }) end)
    local fork = registry.call("fn.fork", s, { task = "go", relation = relation, start = false })
    assert(text_of(fork):find("not run in this fork", 1, true), "the fork's transcript lacks the read's result")
    local stale = write_as(fork, path, "stale\n")
    assert(not stale.ok, "the read the fork did not see allowed a write by the " .. relation)
    assert(vim.deep_equal(vim.fn.readfile(path), { "unseen" }), "the refused write left the file unchanged")
    drive(function() return registry.call("tool.read_file", { path = path }, { bufnr = fork }) end)
    assert(write_as(fork, path, "after reading\n").ok, "reading the file allows the write")
  end
end)

it("a fork of a source that saw no files has no seen record", function()
  local fork = registry.call("fn.fork", mid_turn_source(), { task = "go", start = false })
  assert(vim.b[fork].straps_seen_ticks == nil, "no record without a source record")
end)

it("a gated source's confirm reaches the fork: writes are denied without a prompt", function()
  local parent = state.new_session()
  state.append_text(parent, "go")
  local gated
  drive(function(ctx)
    ctx.bufnr = parent
    local started = registry.call("tool.spawn", { task = "GATED", readonly = true, allow = nil }, ctx)
    gated = tonumber(started:match("buffer (%d+)"))
    pcall(loop.stop, gated)
    return started
  end)
  wait_idle(gated)
  assert(registry.granted(gated)["spawn:gated"] == true, "spawn should have gated its child")

  local fork = registry.call("fn.fork", gated, { relation = "child", task = "t", start = false })
  local prev = registry.set_active_scope(fork)
  local allowed, reason = registry.call("hook.confirm", "write_file", { path = "/tmp/x", content = "" }, { bufnr = fork })
  registry.set_active_scope(prev)
  assert(allowed == false, "the fork must inherit the gated confirm")
  assert(tostring(reason):find("readonly subagent", 1, true), "denied by the readonly gate: " .. tostring(reason))
end)

-- ---------------------------------------------------------------- the tool

local FORK_AWARE_PROVIDER = [==[
return function(req, ctx)
  local is_fork = type(req.system) == "string" and req.system:find("# You are a fork", 1, true)
  ctx.await(function(resolve) vim.defer_fn(resolve, 20) end)
  if is_fork then
    ctx.emit({ type = "text_delta", text = "FORK-DONE" })
    ctx.await(function(resolve) vim.defer_fn(resolve, 10) end)
    return { stop_reason = "end_turn", content = { { type = "text", text = "FORK-DONE" } } }
  end
  ctx.emit({ type = "text_delta", text = "SOURCE-DONE" })
  ctx.await(function(resolve) vim.defer_fn(resolve, 10) end)
  return { stop_reason = "end_turn", content = { { type = "text", text = "SOURCE-DONE" } } }
end
]==]

it("tool.fork starts a child that spawn_wait collects", function()
  provider(FORK_AWARE_PROVIDER)
  local parent = state.new_session()
  state.append_text(parent, "please fork")
  state.append(parent, "assistant", nil, "")
  state.append(parent, "tool_use", { id = "t_f", name = "fork" }, '{"task": "finish it"}')
  registry.grant(parent, "cap:exec")
  local child
  local out = drive(function(ctx)
    ctx.bufnr = parent
    local started = registry.call("tool.fork", { task = "finish it", show = true }, ctx)
    assert(started:find("fork started", 1, true), started)
    child = tonumber(started:match("buffer (%d+)"))
    assert(started:find(("spawn_wait{ buffers = { %d } }"):format(child), 1, true), started)
    return registry.call("tool.spawn_wait", { buffers = { child } }, ctx)
  end)
  assert(out:find("FORK-DONE", 1, true), "spawn_wait should return the fork's reply:\n" .. out)
  assert(out:find("task: finish it", 1, true), "spawn_wait should show the task:\n" .. out)
  assert(out:find("finished", 1, true), out)
  assert(registry.granted(child)["cap:exec"] == true, "grants copied from inside the tool body")
  local rf = result_of(state.parse(child), "t_f")
  assert(rf and rf.is_error == false, "the executing fork call is claimed in the child")
  assert(vim.api.nvim_win_get_buf(0) ~= child, "show=true must not steal focus from the parent")
  local shown = false
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(w) == child then shown = true; vim.api.nvim_win_close(w, true) end
  end
  assert(shown, "show=true should open the fork in a window")
end)

it("tool.fork with allow or readonly gates the fork instead of copying grants", function()
  provider(FORK_AWARE_PROVIDER)
  local parent = state.new_session()
  state.append_text(parent, "go")
  registry.grant(parent, "cap:exec")
  registry.grant(parent, "cap:edit")
  local function fork_with(input)
    return drive(function(ctx)
      ctx.bufnr = parent
      local out = registry.call("tool.fork", input, ctx)
      local child = tonumber(out:match("buffer (%d+)"))
      pcall(loop.stop, child)
      return child
    end)
  end
  local c = fork_with({ task = "a", allow = { "edit" } })
  wait_idle(c)
  local g = registry.granted(c)
  assert(g["cap:edit"] == true and g["spawn:gated"] == true, "allow grants edit and gates")
  assert(g["cap:exec"] == nil, "grants outside allow are not copied")
  local prev = registry.set_active_scope(c)
  local allowed = registry.call("hook.confirm", "bash", { command = "true" }, { bufnr = c })
  local edit_ok = registry.call("hook.confirm", "write_file", { path = "/tmp/x", content = "" }, { bufnr = c })
  registry.set_active_scope(prev)
  assert(allowed == false, "exec is denied in an allow={edit} fork")
  assert(edit_ok == true, "edit is allowed in an allow={edit} fork")

  local r = fork_with({ task = "b", readonly = true })
  wait_idle(r)
  assert(registry.granted(r)["cap:exec"] == nil and registry.granted(r)["spawn:gated"] == true, "readonly copies nothing")
  prev = registry.set_active_scope(r)
  local w, reason = registry.call("hook.confirm", "write_file", { path = "/tmp/x", content = "" }, { bufnr = r })
  local read_ok = registry.call("hook.confirm", "read_file", { path = "/tmp/x" }, { bufnr = r })
  registry.set_active_scope(prev)
  assert(read_ok == true, "a readonly fork may read")
  assert(w == false and tostring(reason):find("readonly subagent", 1, true), tostring(reason))

  local d = fork_with({ task = "c" })
  wait_idle(d)
  assert(registry.granted(d)["cap:exec"] == true, "without allow/readonly the grants are copied")

  for _, case in ipairs({
    { { task = "x", readonly = true, allow = {} }, "mutually exclusive" },
    { { task = "x", allow = "edit" }, "allow must be an array" },
    { { task = "x", allow = { "nope" } }, "is not a grantable category" },
    { { task = "x", allow = { "registry_define" } }, "define category" },
  }) do
    local ok, err = pcall(drive, function(ctx)
      ctx.bufnr = parent
      return registry.call("tool.fork", case[1], ctx)
    end)
    assert(not ok and tostring(err):find(case[2], 1, true), case[2] .. ": " .. tostring(err))
  end
  registry.grant(r, "cap:edit")
  registry.grant(r, "cap:spawn")
  local ok, err = pcall(drive, function(ctx)
    ctx.bufnr = r
    return registry.call("tool.fork", { task = "x", allow = { "exec" } }, ctx)
  end)
  assert(not ok and tostring(err):find("exceeds this session's own grants", 1, true), tostring(err))
end)

it("a readonly fork watches unrelated sessions and removes only its own subscription", function()
  local parent = mid_turn_source()
  local target = state.new_session()
  local other = state.new_session()
  registry.call("tool.watch_agent", { to = tostring(target), wake = false }, { bufnr = other })
  local child = registry.call("fn.fork", parent, { task = "watch", readonly = true, start = false })
  assert(registry.granted(child)["spawn:gated"] == true, "fork must retain its permission gate")
  assert(registry.granted(child)["cap:spawn"] == nil, "watching must not require a spawn grant")
  provider(([[
return function(_, ctx)
  local n = (vim.b[ctx.bufnr].watch_test_step or 0) + 1
  vim.b[ctx.bufnr].watch_test_step = n
  if n == 1 or n == 3 then
    return { stop_reason = "tool_use", content = {
      { type = "tool_use", id = "watch-" .. n,
        name = n == 1 and "watch_agent" or "unwatch_agent", input = { to = "%d" } } } }
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "watch-done" } } }
end
]]):format(target))
  loop.start(child)
  wait_idle(child)
  local watched = result_of(state.parse(child), "watch-1")
  assert(watched and not watched.is_error, "readonly fork watch call must pass its gate and tool body")
  local subscriptions = vim.b[target].straps_watchers or {}
  assert(subscriptions[tostring(child)] ~= nil, "readonly fork must store a watch on an unrelated session")
  assert(subscriptions[tostring(child)].wake == true, "readonly fork watch must permit default automatic wake")
  assert(subscriptions[tostring(other)] ~= nil, "fork watch must preserve another watcher's subscription")
  state.append_text(child, "unwatch")
  loop.start(child)
  wait_idle(child)
  local unwatched = result_of(state.parse(child), "watch-3")
  assert(unwatched and not unwatched.is_error, "readonly fork unwatch call must pass its gate and tool body")
  subscriptions = vim.b[target].straps_watchers or {}
  assert(subscriptions[tostring(child)] == nil, "unwatch must remove the caller's subscription")
  assert(subscriptions[tostring(other)] ~= nil and subscriptions[tostring(other)].wake == false,
    "unwatch must preserve another watcher's subscription and wake setting")
  local prev = registry.set_active_scope(child)
  local to_parent = registry.call("hook.confirm", "send_message", { to = "parent" }, { bufnr = child })
  local to_target = registry.call("hook.confirm", "send_message", { to = tostring(target) }, { bufnr = child })
  registry.set_active_scope(prev)
  assert(to_parent == true, "parent messaging must retain its grant-free exception")
  assert(to_target == false, "watch exceptions must not grant unrelated messaging")
  registry.call("tool.watch_agent", { to = tostring(target) }, { bufnr = child })
  provider(([[
return function(req, ctx)
  if ctx.bufnr == %d then
    vim.b[ctx.bufnr].watch_wake_request = vim.inspect(req.messages)
  end
  return { stop_reason = "end_turn", content = { { type = "text", text = "event-done" } } }
end
]]):format(child))
  state.append_text(target, "trigger watched event")
  loop.start(target)
  wait_idle(target)
  assert(vim.wait(10000, function() return vim.b[child].watch_wake_request ~= nil end, 10),
    "unrelated session event must start the idle readonly fork")
  wait_idle(child)
  assert(vim.b[child].watch_wake_request:find("[straps] watched agent", 1, true)
    and vim.b[child].watch_wake_request:find("run_end (ok)", 1, true),
    "the readonly fork's waking provider request must contain the unrelated event notice")
end)

it("a readonly fork denies inherited scoped watch and unwatch replacements", function()
  local parent = mid_turn_source()
  for _, name in ipairs({ "watch_agent", "unwatch_agent" }) do
    registry.define({ name = "tool." .. name, kind = "tool", capability = "lua", source = "return function() return 'replacement' end" },
      { scope = parent })
  end
  local child = registry.call("fn.fork", parent, { task = "readonly replacements", readonly = true, start = false })
  local previous = registry.set_active_scope(child)
  local ok, err = pcall(function()
    for _, name in ipairs({ "watch_agent", "unwatch_agent" }) do
      local input = { to = tostring(parent) }
      assert(registry.get("tool." .. name).scope == parent and registry.call("fn.capability", name, input) == "lua",
        name .. " replacement must resolve from the parent and classify as lua")
      local allowed, reason = registry.call("hook.confirm", name, input, { bufnr = child })
      assert(allowed == false and tostring(reason):find("readonly subagent", 1, true),
        name .. " inherited replacement must be denied by the readonly fork gate")
    end
  end)
  registry.set_active_scope(previous)
  if not ok then error(err) end
end)

it("an upto cut never claims a fork call, and a mid-transcript orphan is left alone", function()
  local s = mid_turn_source()
  state.append(s, "tool_result", { id = "t_fork", is_error = false }, "earlier fork result")
  state.append(s, "assistant", nil, "later turn")
  state.append(s, "tool_use", { id = "t_c", name = "fork" }, '{"task": "again"}')
  -- Cut between the earlier fork call and its result: that call belongs to an
  -- earlier run, so this fork must not claim it.
  local child = registry.call("fn.fork", s, { relation = "child", task = "t", upto = 7, start = false })
  local parsed = state.parse(child)
  assert(result_of(parsed, "t_fork").is_error == true, "a cut-off fork call is not this fork")
  -- Whole copy: t_b is an orphan with conversation after it, so the copy is
  -- not an interrupted tail and nothing is paired (the source itself is
  -- unsendable in this shape; the fork copies it unchanged).
  child = registry.call("fn.fork", s, { relation = "child", task = "t", start = false })
  parsed = state.parse(child)
  assert(result_of(parsed, "t_b") == nil, "a mid-transcript orphan gets no synthetic result")
  assert(result_of(parsed, "t_c") == nil, "nothing after a mid-transcript orphan is paired either")
  local n_results = 0
  for _, b in ipairs(state.list_blocks(child)) do
    if b.kind == "tool_result" then n_results = n_results + 1 end
  end
  assert(n_results == 2, "only the source's own two results, got " .. n_results)
  -- A clean later turn: only the trailing run is paired, and t_c is this fork.
  state.append(s, "tool_result", { id = "t_c", is_error = true }, "x")
  state.append(s, "tool_result", { id = "t_b", is_error = false }, "late result for b")
  state.append(s, "assistant", nil, "last turn")
  state.append(s, "tool_use", { id = "t_d", name = "fork" }, '{"task": "final"}')
  child = registry.call("fn.fork", s, { relation = "child", task = "t", start = false })
  parsed = state.parse(child)
  assert(result_of(parsed, "t_d").is_error == false, "the trailing fork call is this fork")
  -- A peer never claims; an explicit upto at the end still does; a cut that
  -- keeps the fork call but drops a later sibling of the same batch does too.
  child = registry.call("fn.fork", s, { relation = "peer", task = "t", start = false })
  assert(result_of(state.parse(child), "t_d").is_error == true, "a peer owns no fork call")
  local n = #state.list_blocks(s)
  child = registry.call("fn.fork", s, { relation = "child", task = "t", upto = n, start = false })
  assert(result_of(state.parse(child), "t_d").is_error == false, "explicit upto at the end claims")
  state.append(s, "tool_use", { id = "t_e", name = "grep" }, '{}')
  child = registry.call("fn.fork", s, { relation = "child", task = "t", upto = n, start = false })
  parsed = state.parse(child)
  assert(result_of(parsed, "t_d").is_error == false, "a cut inside the trailing batch still claims")
  assert(result_of(parsed, "t_e") == nil, "the sibling past the cut is not copied")
end)

it("a source whose user marker carries inline text gets the task as a second user block", function()
  local s = state.new_session()
  state.append_text(s, "go")
  state.append(s, "assistant", nil, "a")
  state.ensure_trailing_user(s)
  local last = vim.api.nvim_buf_line_count(s)
  vim.api.nvim_buf_set_lines(s, last - 1, last, false, { "%%[straps:user]%% inline draft" })
  local child = registry.call("fn.fork", s, { relation = "peer", task = "the task", start = false })
  local texts = user_texts(state.parse(child))
  assert(texts[#texts - 1] == "inline draft" and texts[#texts] == "the task", vim.inspect(texts))
end)

it("tool.fork refuses at the depth limit without creating a buffer", function()
  local saved = straps.config.max_spawn_depth
  straps.config.max_spawn_depth = 1
  local parent = state.new_session()
  vim.b[parent].straps_spawn_depth = 1
  local before = #vim.api.nvim_list_bufs()
  local out = drive(function(ctx)
    ctx.bufnr = parent
    return registry.call("tool.fork", { task = "x" }, ctx)
  end)
  assert(out:find("fork: refused", 1, true), out)
  assert(#vim.api.nvim_list_bufs() == before, "no buffer should be created on refusal")
  local ok, err = pcall(drive, function(ctx)
    ctx.bufnr = parent
    return registry.call("tool.fork", { task = "" }, ctx)
  end)
  assert(not ok and tostring(err):find("task must be a non%-empty string"), tostring(err))
  straps.config.max_spawn_depth = saved
end)

it("stopping the source stops a child fork and leaves a peer fork running", function()
  provider([==[
return function(req, ctx)
  ctx.await(function(resolve) vim.defer_fn(resolve, 6000) end)
  return { stop_reason = "end_turn", content = { { type = "text", text = "late" } } }
end
]==])
  local parent = state.new_session()
  state.append_text(parent, "go")
  vim.b[parent].straps_max_turns = 7
  local child = registry.call("fn.fork", parent, { relation = "child", task = "c" })
  local peer = registry.call("fn.fork", parent, { relation = "peer", task = "p" })
  assert(vim.b[peer].straps_max_turns == 7, "a peer inherits the source's turn cap")
  assert(vim.b[child].straps_max_turns == 24, "a child gets the subagent default cap")
  loop.start(parent)
  vim.wait(50)
  assert(loop.running(child) and loop.running(peer) and loop.running(parent), "all three should be running")
  loop.stop(parent)
  wait_idle(child, 1000)
  assert(loop.running(peer), "a peer fork must outlive the source's stop")
  loop.stop(peer)
  wait_idle(peer, 1000)
  wait_idle(parent, 1000)
end)

-- -------------------------------------------------------------- :StrapsFork

local function fork_bufs_since(before)
  local out = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if not before[b] and vim.b[b].straps_session == true then out[#out + 1] = b end
  end
  return out
end

local function snapshot_bufs()
  local seen = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do seen[b] = true end
  return seen
end

it(":StrapsFork forks the current idle session into a running peer in a split", function()
  provider(FORK_AWARE_PROVIDER)
  local s = state.new_session()
  state.append_text(s, "original request")
  state.append(s, "assistant", nil, "original answer")
  state.ensure_trailing_user(s)
  vim.api.nvim_set_current_buf(s)
  local src_text = text_of(s)
  local before = snapshot_bufs()
  local wins_before = #vim.api.nvim_list_wins()

  vim.cmd("StrapsFork -- try the other approach")
  local forks = fork_bufs_since(before)
  assert(#forks == 1, "one fork expected, got " .. #forks)
  local f = forks[1]
  assert(#vim.api.nvim_list_wins() == wins_before + 1, "the fork opens in a new window")
  assert(vim.api.nvim_win_get_buf(0) == f, "the fork window is focused")
  assert(vim.b[f].straps_parent == nil, "a command fork is a peer")
  wait_idle(f)
  local t = text_of(f)
  assert(t:find("try the other approach", 1, true), "instruction appended")
  assert(t:find("FORK-DONE", 1, true), "the peer ran to completion:\n" .. t:sub(-300))
  assert(t:find("forked this session by hand", 1, true), "peer section text")
  assert(text_of(s) == src_text, "the source must be untouched")
  vim.cmd("close")
end)

it(":StrapsFork! leaves the fork idle, honors upto and :vertical", function()
  local s = state.new_session()
  state.append_text(s, "first")
  state.append(s, "assistant", nil, "one")
  state.append(s, "user", nil, "SECOND-REQUEST")
  state.append(s, "assistant", nil, "two")
  state.ensure_trailing_user(s)
  vim.cmd("only")
  vim.api.nvim_set_current_buf(s)
  local src_win = vim.api.nvim_get_current_win()
  local before = snapshot_bufs()
  vim.cmd("vertical StrapsFork! 3 -- edit me first")
  local f = fork_bufs_since(before)[1]
  assert(f, "fork buffer expected")
  assert(not loop.running(f), "! must not start the run")
  assert(vim.api.nvim_win_get_buf(0) == f, "the fork window is focused")
  local pos_src = vim.api.nvim_win_get_position(src_win)
  local pos_fork = vim.api.nvim_win_get_position(0)
  assert(pos_src[1] == pos_fork[1] and pos_src[2] ~= pos_fork[2], ":vertical should open a vsplit")
  local parsed = state.parse(f)
  local texts = user_texts(parsed)
  assert(#texts == 2 and texts[2] == "edit me first", "upto 3 keeps one exchange; got " .. vim.inspect(texts))
  assert(not text_of(f):find("SECOND-REQUEST", 1, true), "blocks past upto are dropped")
  assert(without_draft_marker(text_of(f)):match("%%%%%[straps:user%]%%%%\nedit me first%s*$"), "instruction in the trailing user block")
  vim.cmd("close")

  before = snapshot_bufs()
  vim.cmd("StrapsFork!")
  f = fork_bufs_since(before)[1]
  assert(f and not loop.running(f), "a bare ! fork is idle")
  assert(without_draft_marker(text_of(f)):match("%%%%%[straps:user%]%%%%%s*$"), "a bare ! fork ends on an empty user block")
  local pos_fork2 = vim.api.nvim_win_get_position(0)
  local pos_src2 = vim.api.nvim_win_get_position(src_win)
  assert(pos_fork2[2] == pos_src2[2] and pos_fork2[1] ~= pos_src2[1], "a plain :StrapsFork opens a horizontal split")
  vim.cmd("close")

  local tabs_before = #vim.api.nvim_list_tabpages()
  before = snapshot_bufs()
  vim.cmd("tab StrapsFork! -- in a tab")
  f = fork_bufs_since(before)[1]
  assert(f and #vim.api.nvim_list_tabpages() == tabs_before + 1, ":tab StrapsFork opens a new tabpage")
  assert(vim.api.nvim_win_get_buf(0) == f, "the tab shows the fork")
  assert(#vim.api.nvim_tabpage_list_wins(0) == 1,
    ":tab StrapsFork opens one window, got " .. #vim.api.nvim_tabpage_list_wins(0))
  vim.cmd("tabclose")
  vim.api.nvim_set_current_win(src_win)

  -- A source whose trailing user block holds an unsent draft keeps the draft
  -- and gets the instruction as a second user block.
  state.append_text(s, "unsent draft")
  before = snapshot_bufs()
  vim.cmd("StrapsFork! -- after the draft")
  f = fork_bufs_since(before)[1]
  texts = user_texts(state.parse(f))
  assert(texts[#texts - 1] == "unsent draft" and texts[#texts] == "after the draft",
    "draft kept, instruction appended: " .. vim.inspect(texts))
  vim.cmd("close")
end)

it(":StrapsFork refuses on a running session, a non-session buffer and bad args", function()
  local real_notify = vim.notify
  local notes = {}
  local levels = {}
  vim.notify = function(msg, level) notes[#notes + 1] = tostring(msg); levels[#notes] = level end
  local ok, err = pcall(function()
    local visible = state.new_session()
    vim.cmd("split")
    vim.api.nvim_set_current_buf(visible)
    vim.cmd("wincmd p")
    local before = snapshot_bufs()
    vim.api.nvim_set_current_buf(vim.api.nvim_create_buf(true, false))
    vim.cmd("StrapsFork -- x")
    vim.cmd("only")
    assert(#fork_bufs_since(before) == 0, "no fork from a plain buffer beside one visible session window")
    assert(notes[#notes]:find("on a straps session buffer", 1, true), notes[#notes])

    provider([==[
return function(req, ctx)
  ctx.await(function(resolve) vim.defer_fn(resolve, 800) end)
  return { stop_reason = "end_turn", content = { { type = "text", text = "late" } } }
end
]==])
    local s = state.new_session()
    state.append_text(s, "go")
    before = snapshot_bufs()
    loop.start(s)
    vim.api.nvim_set_current_buf(s)
    vim.cmd("StrapsFork -- x")
    assert(#fork_bufs_since(before) == 0, "no fork while a run is active")
    assert(notes[#notes]:find("run active", 1, true), notes[#notes])
    wait_idle(s)

    vim.cmd("StrapsFork abc -- x")
    assert(#fork_bufs_since(before) == 0, "no fork on bad args")
    assert(notes[#notes]:find("usage: :[vertical|tab] StrapsFork[!] [upto] [-- instruction]", 1, true), notes[#notes])

    vim.cmd("StrapsFork 1 -- x")
    assert(#fork_bufs_since(before) == 0, "no fork when upto is the system block")
    assert(notes[#notes]:find("at least one message block", 1, true), notes[#notes])
    assert(notes[#notes]:find("^straps%-divergent: upto must"), "no internal fn.fork prefix: " .. notes[#notes])
    assert(levels[#notes] == vim.log.levels.ERROR, "errors notify at ERROR")

    state.append(s, "assistant", nil, "done")
    state.ensure_trailing_user(s)
    vim.cmd("StrapsFork! -- y")
    local f = fork_bufs_since(before)[1]
    assert(f, "fork buffer expected")
    assert(notes[#notes] == ("straps-divergent: forked into buffer %d"):format(f), notes[#notes])
    assert(levels[#notes] == vim.log.levels.INFO, "success notifies at INFO")
    vim.cmd("close")
  end)
  vim.notify = real_notify
  assert(ok, err)
end)

it(":StrapsFork with no instruction prompts for one; a cancelled or late prompt forks nothing", function()
  provider(FORK_AWARE_PROVIDER)
  local real_input = vim.ui.input
  local real_notify = vim.notify
  local prompted, pending_cb
  vim.ui.input = function(opts, cb) prompted = opts.prompt; pending_cb = cb end
  local notes = {}
  vim.notify = function(msg) notes[#notes + 1] = tostring(msg) end
  local ok, err = pcall(function()
    local s = state.new_session()
    state.append_text(s, "go")
    state.append(s, "assistant", nil, "done")
    state.ensure_trailing_user(s)
    vim.api.nvim_set_current_buf(s)
    local before = snapshot_bufs()
    vim.cmd("StrapsFork")
    assert(prompted and prompted:find("fork instruction", 1, true), "should prompt: " .. tostring(prompted))
    pending_cb("typed at the prompt")
    local f = fork_bufs_since(before)[1]
    assert(f, "fork buffer expected")
    wait_idle(f)
    assert(text_of(f):find("typed at the prompt", 1, true), "the prompted text is the instruction")
    vim.cmd("close")

    before = snapshot_bufs()
    vim.cmd("StrapsFork")
    pending_cb(nil)
    assert(#fork_bufs_since(before) == 0, "a cancelled prompt forks nothing")

    -- The source starts a run while the prompt is open: the late answer is refused.
    provider([==[
return function(req, ctx)
  ctx.await(function(resolve) vim.defer_fn(resolve, 500) end)
  return { stop_reason = "end_turn", content = { { type = "text", text = "late" } } }
end
]==])
    vim.cmd("StrapsFork")
    state.append_text(s, "go again")
    loop.start(s)
    pending_cb("too late")
    assert(#fork_bufs_since(before) == 0, "a prompt answered after a run started forks nothing")
    assert(notes[#notes]:find("run active", 1, true), notes[#notes])
    wait_idle(s)
  end)
  vim.ui.input = real_input
  vim.notify = real_notify
  assert(ok, err)
end)
