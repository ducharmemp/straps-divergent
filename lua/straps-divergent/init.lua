local M = {}

local FORK_SRC = [==[
local function fork(source, opts)
  opts = opts or {}
  local registry = require("straps.registry")
  local state = require("straps.state")
  local loop = require("straps.loop")

  if type(source) ~= "number" or not vim.api.nvim_buf_is_valid(source) then
    error("fn.fork: source must be a valid buffer number", 0)
  end
  local is_session
  pcall(function() is_session = vim.b[source].straps_session end)
  if is_session ~= true then
    error(("fn.fork: buffer %d is not a straps session"):format(source), 0)
  end
  local relation = opts.relation or "child"
  if relation ~= "child" and relation ~= "peer" then
    error("fn.fork: relation must be \"child\" or \"peer\"", 0)
  end
  local start = opts.start ~= false
  local task = opts.task
  if task ~= nil and type(task) ~= "string" then
    error("fn.fork: task must be a string", 0)
  end
  if start and (task == nil or task == "") then
    error("fn.fork: task must be a non-empty string when the fork is started", 0)
  end

  local blocks = state.list_blocks(source)
  if #blocks == 0 then
    error(("fn.fork: buffer %d has no transcript blocks"):format(source), 0)
  end
  if not (blocks[1].kind == "system") then
    error("fn.fork: the source transcript does not start with a system block", 0)
  end
  local upto = opts.upto
  if upto == nil then
    upto = #blocks
  else
    upto = math.floor(tonumber(upto) or 0)
    if upto < 1 or upto > #blocks then
      error(("fn.fork: upto must be a block number between 1 and %d (got %s)")
        :format(#blocks, tostring(opts.upto)), 0)
    end
    if blocks[upto].kind == "system" then
      error("fn.fork: upto must leave at least one message block after the system block", 0)
    end
  end
  local lines = vim.api.nvim_buf_get_lines(source, 0, blocks[upto].last_lnum, false)
  local loaded, attachments = pcall(require, "straps.attachments")
  if not loaded or type(attachments) ~= "table" or type(attachments.inherit) ~= "function" then
    attachments = nil
    local function check_line(line)
      local id = line:match("^%[straps image ([0-9a-f]+):")
      if id and #id == 32 then
        error("fn.fork: copied images require straps.attachments.inherit. Update Straps or cut before the first image.", 0)
      end
    end
    for i = 1, upto do
      local b = blocks[i]
      if b.kind == "user" or b.kind == "tool_result" then
        if state.match_marker then
          local _, _, text = state.match_marker(lines[b.marker_lnum])
          if text then check_line(text) end
        end
        for n = b.first_lnum, b.last_lnum do check_line(lines[n]) end
      end
    end
  end
  local archive
  local has_receipt = false
  for i = 1, upto do
    local b = blocks[i]
    local first = vim.api.nvim_buf_get_lines(source, b.first_lnum - 1, b.first_lnum, false)[1] or ""
    if (b.kind == "tool_result" and first:match("^%[straps%-context:[^%]]+%] archived tool evidence; tool=.-; bytes=%d+$"))
      or (b.kind == "assistant" and first:match("^Assistant summary of archived assistant claims and tool evidence %[straps%-context:[^%]]+%]$")) then
      has_receipt = true
      break
    end
  end
  if has_receipt then
    local ok, module = pcall(require, "straps.context_archive")
    if not ok or type(module) ~= "table" or type(module.referenced) ~= "function" or type(module.inherit) ~= "function" then
      error("fn.fork: copied context archive references require compatible straps.context_archive.referenced and inherit APIs", 0)
    end
    local refs, err = module.referenced(source, upto)
    if not refs then error("fn.fork: context archive inheritance failed: " .. tostring(err), 0) end
    if #refs > 0 then archive = module end
  end

  local depth = 0
  pcall(function() depth = tonumber(vim.b[source].straps_spawn_depth) or 0 end)
  local child_depth = relation == "child" and (depth + 1) or depth

  local child = state.new_session()
  registry.ensure_scope(child, source)
  local context_management = vim.b[source].straps_context_management
  if type(context_management) == "table" then
    vim.b[child].straps_context_management = vim.deepcopy(context_management)
  end
  vim.api.nvim_buf_set_lines(child, 0, -1, false, lines)
  local cblocks = state.list_blocks(child)
  local sys = cblocks[1]
  local at = sys.marker_lnum
  for lnum = sys.last_lnum, sys.first_lnum, -1 do
    local l = vim.api.nvim_buf_get_lines(child, lnum - 1, lnum, false)[1] or ""
    if l:match("%S") then
      at = lnum
      break
    end
  end
  local section = registry.call("fn.fork_section", source, child, upto,
    { relation = relation, depth = child_depth })
  local ins = { "" }
  for _, l in ipairs(vim.split(section, "\n", { plain = true })) do
    ins[#ins + 1] = state.escape_line(l)
  end
  vim.api.nvim_buf_set_lines(child, at, at, false, ins)

  cblocks = state.list_blocks(child)
  local paired = {}
  for _, b in ipairs(cblocks) do
    if b.kind == "tool_result" and b.attrs and b.attrs.id then
      paired[b.attrs.id] = true
    end
  end
  local first_orphan
  local incomplete = upto < #blocks
  for i, b in ipairs(cblocks) do
    if b.kind == "tool_use" and b.attrs and b.attrs.id and not paired[b.attrs.id] then
      first_orphan = first_orphan or i
      incomplete = incomplete or b.attrs.name ~= "fork"
    end
  end
  local seen_ticks = vim.b[source].straps_seen_ticks
  if type(seen_ticks) == "table" and next(seen_ticks) ~= nil then
    if incomplete then
      for file in pairs(seen_ticks) do seen_ticks[file] = -1 end
    end
    vim.b[child].straps_seen_ticks = seen_ticks
  end
  local trailing = first_orphan ~= nil
  for i = first_orphan or (#cblocks + 1), #cblocks do
    if cblocks[i].kind ~= "tool_use" and cblocks[i].kind ~= "tool_result" then
      trailing = false
    end
  end
  local claimable = relation == "child"
  for i = upto + 1, #blocks do
    if blocks[i].kind ~= "tool_use" and blocks[i].kind ~= "tool_result" then
      claimable = false
    end
  end
  if trailing then
    for i = first_orphan, #cblocks do
      local b = cblocks[i]
      local id = b.attrs and b.attrs.id
      if b.kind == "tool_use" and id and not paired[id] then
        paired[id] = true
        if claimable and b.attrs.name == "fork" then
          claimable = false
          state.append(child, "tool_result", { id = id, is_error = false },
            ("this transcript is the fork (buffer %d) that this call created;"
              .. " the source session (buffer %d) continues separately"):format(child, source))
        else
          state.append(child, "tool_result", { id = id, is_error = true },
            ("[straps] not run in this fork: check the source session (buffer %d)"
              .. " for this call's outcome"):format(source))
        end
      end
    end
  end

  if task ~= nil and task ~= "" then
    if state.last_user_text(child) == "" then
      state.seed_user(child, task)
    else
      state.append(child, "user", nil, task)
    end
  else
    state.ensure_trailing_user(child)
  end

  vim.b[child].straps_spawn_depth = child_depth
  do
    local inherited
    pcall(function() inherited = vim.b[source].straps_max_turns end)
    local cap = tonumber(opts.max_turns) or (relation == "child" and 24) or tonumber(inherited)
    if cap then vim.b[child].straps_max_turns = math.floor(cap) end
  end
  do
    local filter, pp, pe
    pcall(function()
      filter = vim.b[source].straps_tool_filter
      pp = vim.b[source].straps_provider
      pe = vim.b[source].straps_effort
    end)
    if type(filter) == "table" and #filter > 0 then
      vim.b[child].straps_tool_filter = filter
    end
    local provider = opts.provider or pp
    local model_var = require("straps.provider").provider_slot(provider).buf_model_var
    local model = opts.model
    if model == nil then
      pcall(function() model = vim.b[source][model_var] end)
    end
    local effort = opts.effort or pe
    if type(provider) == "string" and provider ~= "" then vim.b[child].straps_provider = provider end
    if type(model) == "string" and model ~= "" then
      vim.b[child][model_var] = model
    end
    if type(effort) == "string" and effort ~= "" then vim.b[child].straps_effort = effort end
  end
  if relation == "child" then
    vim.b[child].straps_parent = source
    vim.b[child].straps_task = state.utf8_cut(
      ((task or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")), 80)
    vim.b[child].straps_spawn_timeout_ms = tonumber(opts.timeout_ms) or 600000
    vim.b[child].straps_spawn_started_ms = vim.uv.now()
  end
  if opts.readonly or type(opts.allow) == "table" then
    local grantable = registry.try_call("fn.capability") or {}
    local is_grantable = {}
    for _, c in ipairs(grantable) do is_grantable[c] = true end
    for _, entry in ipairs(type(opts.allow) == "table" and opts.allow or {}) do
      if is_grantable[entry] then
        registry.grant(child, "cap:" .. entry)
      else
        registry.grant(child, registry.tool_grant_key(entry))
      end
    end
    registry.grant(child, "spawn:gated")
    registry.define({
      name = "hook.confirm",
      kind = "hook",
      doc = "fork: readonly/allow child — allow reads, watch/unwatch on any session,"
        .. " parent messaging and granted categories/tools; deny every other call without a prompt.",
      source = require("straps-divergent").GATED_CONFIRM_SRC,
    }, { scope = child })
  else
    for key in pairs(registry.granted(source)) do
      registry.grant(child, key)
    end
  end

  local rollback
  local function abort(reason)
    if rollback then
      local ok, err = pcall(rollback)
      if not ok then reason = reason .. "; image rollback failed: " .. tostring(err) end
    end
    local path = vim.api.nvim_buf_get_name(child)
    local file_backed = vim.bo[child].buftype == ""
    local cleaned, cleanup_err = pcall(vim.api.nvim_buf_delete, child, { force = true })
    if file_backed then
      for _, suffix in ipairs({ "", ".meta" }) do
        local target = path .. suffix
        if vim.fn.filereadable(target) == 1 and vim.fn.delete(target) ~= 0 then
          cleaned = false
          cleanup_err = "could not remove " .. target
        end
      end
    end
    error("fn.fork: " .. reason .. (cleaned and "" or ("; fork cleanup failed: " .. tostring(cleanup_err))), 0)
  end
  if attachments then
    local ok, undo = pcall(attachments.inherit, source, child, opts.upto and upto)
    if not ok then abort("image inheritance failed: " .. tostring(undo)) end
    if type(undo) ~= "function" then abort("straps.attachments.inherit must return a rollback function") end
    rollback = undo
  end
  if archive then
    local ok, inherited, err = pcall(archive.inherit, source, child, upto)
    if not ok or inherited ~= true then
      local reason = ok and (err or "archive inheritance did not succeed") or inherited
      abort("context archive inheritance failed: " .. tostring(reason))
    end
  end
  if type(opts.split) == "string" and opts.split ~= "" then
    local prev = vim.api.nvim_get_current_win()
    local ok, err = pcall(require("straps.ui").show_session, child, opts.split)
    if not ok then
      pcall(vim.notify, "straps-divergent: could not open the fork window: " .. tostring(err),
        vim.log.levels.WARN)
    end
    if opts.focus == false then
      pcall(vim.api.nvim_set_current_win, prev)
    end
  end
  if start then
    local ok, err = pcall(loop.start, child, { submitted = task, source = relation == "child" and "agent" or "user" })
    if not ok then abort("could not start the fork: " .. tostring(err)) end
  end
  return child
end
return fork
]==]

M.GATED_CONFIRM_SRC = [==[
return function(name, tin, tctx)
  local reg = require("straps.registry")
  local cap = reg.try_call("fn.capability", name, tin)
  if cap == "read" then return true end
  local allowed
  pcall(function()
    allowed = tctx and tctx.bufnr and reg.granted(tctx.bufnr) or nil
  end)
  if type(allowed) == "table" then
    if cap and allowed["cap:" .. tostring(cap)] then return true end
    if allowed[reg.tool_grant_key(name)] then return true end
  end
  if cap == "spawn" and (name == "watch_agent" or name == "unwatch_agent") then return true end
  if name == "send_message" and type(tin) == "table" and tin.to == "parent" then
    return true
  end
  local names = {}
  if type(allowed) == "table" then
    for k in pairs(allowed) do
      if k ~= "spawn:gated" then names[#names + 1] = k end
    end
  end
  if #names == 0 then
    return false, "readonly subagent: " .. tostring(name) .. " is not allowed"
  end
  table.sort(names)
  return false, "subagent: " .. tostring(name) .. " is not covered by this child's grants ("
    .. table.concat(names, ", ") .. ")"
end
]==]

local FORK_SECTION_SRC = [==[
return function(source, child, upto, opts)
  opts = opts or {}
  local parts = { ("# You are a fork\n\nThis session (buffer %d) is a fork of session buffer %d,"
    .. " cut after block %d of that transcript. The conversation below this prompt is a"
    .. " verbatim copy of the source up to that point. A tool result marked \"not run in"
    .. " this fork\" belongs to a call this fork did not run; the source session holds its"
    .. " outcome, if any. The last user message is the instruction for this fork.")
    :format(child, source, upto) }
  if opts.relation == "peer" then
    parts[#parts + 1] = "The user forked this session by hand with :StrapsFork. No agent is"
      .. " waiting on your reply: the user is your correspondent, as in the source session,"
      .. " and ask_user is available even where the prompt above says otherwise. The source"
      .. " session continues separately; nothing you do here changes its transcript."
  else
    parts[#parts + 1] = "The source session is your parent: it created this fork with the fork"
      .. " tool and sees NONE of this transcript beyond the point it forked, only the single"
      .. " final reply you end with. Make that reply complete and self-contained, follow any"
      .. " answer format the task specifies, and never end on a promise of more work. If the"
      .. " task cannot be completed, say so plainly in the reply. You have no ask_user tool:"
      .. " the parent is your correspondent. When the task is ambiguous, state"
      .. " the assumption you took in your reply, or report a blocker with"
      .. " send_message{to=\"parent\"}. Guidance above that says to use ask_user does not"
      .. " apply to you."
  end
  local limit = require("straps.registry").try_call("fn.spawn_depth_limit") or 1
  if (tonumber(opts.depth) or 0) >= limit then
    parts[#parts + 1] = "spawn and fork are unavailable in this session (the subagent depth"
      .. " limit is reached): do the work yourself."
  end
  return table.concat(parts, "\n\n")
end
]==]

local TOOL_FORK_SRC = [==[
return function(input, ctx)
  local task = input.task
  if type(task) ~= "string" or task == "" then
    error("fork: task must be a non-empty string", 0)
  end
  local registry = require("straps.registry")
  if input.readonly and type(input.allow) == "table" then
    error("fork: readonly and allow are mutually exclusive (readonly is allow={})", 0)
  end
  if input.allow ~= nil and type(input.allow) ~= "table" then
    error("fork: allow must be an array of categories or tool names", 0)
  end
  if type(input.allow) == "table" then
    local parent_grants = registry.granted(ctx.bufnr)
    local gated = parent_grants["spawn:gated"] == true
    local grantable = registry.try_call("fn.capability") or {}
    local is_grantable = {}
    for _, c in ipairs(grantable) do is_grantable[c] = true end
    for _, entry in ipairs(input.allow) do
      if not (is_grantable[entry] or registry.get("tool." .. tostring(entry)) ~= nil) then
        error("fork: allow entry " .. vim.inspect(entry)
          .. " is not a grantable category (" .. table.concat(grantable, ", ")
          .. ") or an existing tool", 0)
      end
      if registry.try_call("fn.capability", entry) == "define" then
        error("fork: allow entry " .. vim.inspect(entry)
          .. " is in the define category, which is never grantable", 0)
      end
      if gated then
        local within
        if is_grantable[entry] then
          within = parent_grants["cap:" .. entry] == true
        else
          local cap = registry.try_call("fn.capability", entry)
          if cap == "read" then cap = registry.try_call("fn.capability", entry, { index = 1 }) end
          within = cap == "read" or parent_grants[registry.tool_grant_key(entry)] == true
            or (type(cap) == "string" and parent_grants["cap:" .. cap] == true)
        end
        if not within then
          local held = {}
          for k in pairs(parent_grants) do
            if k ~= "spawn:gated" then held[#held + 1] = k end
          end
          table.sort(held)
          error("fork: allow entry " .. vim.inspect(entry)
            .. " exceeds this session's own grants (" .. table.concat(held, ", ") .. ")", 0)
        end
      end
    end
  end
  local depth = 0
  pcall(function() depth = tonumber(vim.b[ctx.bufnr].straps_spawn_depth) or 0 end)
  local max_depth = registry.try_call("fn.spawn_depth_limit") or 1
  if depth >= max_depth then
    return "fork: refused — subagent depth limit (" .. max_depth
      .. ") reached; do this work yourself"
  end
  local child = registry.call("fn.fork", ctx.bufnr, {
    relation = "child",
    task = task,
    upto = input.upto,
    max_turns = input.max_turns,
    timeout_ms = input.timeout_ms,
    model = input.model,
    effort = input.effort,
    readonly = input.readonly and true or nil,
    allow = input.allow,
    split = input.show and "botright vsplit" or nil,
    focus = false,
  })
  local name = vim.api.nvim_buf_get_name(child)
  local where = name ~= "" and vim.fn.fnamemodify(name, ":~:.") or ("buffer " .. child)
  return ("fork started — buffer %d, transcript: %s\n"
    .. "it holds a copy of this conversation plus your task; collect its answer with"
    .. " spawn_wait{ buffers = { %d } }"):format(child, where, child)
end
]==]

local PROMPT_LAYER_SRC = [==[
return function()
  return [[# Forking

- fork copies THIS conversation into a new session and runs a task there, in
  parallel; spawn starts a child with an empty context. Fork when the child
  needs what this transcript already holds (the files you read, the design you
  settled); spawn when a clean context serves the task better. Each request
  the fork makes resends the copied transcript as input tokens.
- fork returns a buffer handle at once, like spawn; collect its reply with
  spawn_wait. The fork sees only the transcript up to the fork call (upto cuts
  it earlier); tool calls after that point in this session run only here.
  fork stays listed at the subagent depth limit and refuses there.
- The user can fork a session by hand with :StrapsFork; such a fork is a peer
  and sends you no notice.]]
end
]==]

local FORK_LINE_SRC = [==[
return function(name, input, result, ok, ctx)
  local bufnr = ctx and ctx.bufnr
  if type(bufnr) ~= "number" or not vim.api.nvim_buf_is_valid(bufnr) then return end
  if ok ~= true or type(input) ~= "table" or type(result) ~= "string" then return end
  local read = vim.b[bufnr].straps_divergent_read
  read = type(read) == "table" and read or {}
  if name == "read_file" then
    if type(input.path) ~= "string" or input.path == "" or vim.tbl_count(read) >= 256 then return end
    local key = require("straps.state").path_key(input.path)
    if read[key] then return end
    read[key] = input.path:gsub("^%./", "")
    vim.b[bufnr].straps_divergent_read = read
    return
  end
  if name ~= "spawn" or type(input.task) ~= "string" or vim.b[bufnr].straps_divergent_fork_named then return end
  if result:sub(1, 16) ~= "subagent started" then return end
  local registry = require("straps.registry")
  if not registry.get("tool.fork") then return end
  local offered = vim.b[bufnr].straps_tool_filter
  if type(offered) == "table" and #offered > 0 and not vim.tbl_contains(offered, "fork") then return end
  local depth = tonumber(vim.b[bufnr].straps_spawn_depth) or 0
  if depth >= (registry.try_call("fn.spawn_depth_limit") or 1) then return end
  if not registry.child_can_call(bufnr, "fork") then return end
  local task = input.task
  local function names(path)
    if not path:find("[./]") then return false end
    local from = 1
    while true do
      local first, last = task:find(path, from, true)
      if not first then return false end
      local start = task:sub(first - 2, first - 1) == "./" and first - 2 or first
      local before, after = task:sub(start - 1, start - 1), task:sub(last + 1, last + 2)
      if not before:find("[%w_%.%-/]") and not after:find("^[%w_%-/]") and not after:find("^%.[%w_]") then return true end
      from = first + 1
    end
  end
  local files = 0
  for key, given in pairs(read) do
    if names(key) or names(vim.fn.fnamemodify(key, ":.")) or type(given) == "string" and names(given) then files = files + 1 end
  end
  local reason
  if files >= 3 then
    reason = "this task names " .. files .. " files read here"
  elseif #task >= 1500 then
    reason = "this task is " .. #task .. " bytes"
  end
  if not reason then return end
  vim.b[bufnr].straps_divergent_fork_named = true
  return result .. "\n[fork starts a child that already holds this transcript; " .. reason .. "]"
end
]==]

local FORK_LINE_RESET_SRC = [==[
return function(ctx)
  local bufnr = ctx and ctx.bufnr
  if type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr) then vim.b[bufnr].straps_divergent_fork_named = nil end
end
]==]

local function split_cmd_of(smods)
  if smods and type(smods.tab) == "number" and smods.tab > 0 then
    return "tab split"
  end
  local prefix = smods and smods.split ~= "" and smods.split or ""
  local verb = smods and smods.vertical and "vsplit" or "split"
  return (prefix ~= "" and (prefix .. " ") or "") .. verb
end
local function parse_fork_args(args)
  local padded = " " .. args .. " "
  local s, e = padded:find("%s%-%-%s")
  local head, instruction
  if s then
    head = padded:sub(1, s)
    instruction = vim.trim(padded:sub(e))
    if instruction == "" then instruction = nil end
  else
    head = padded
  end
  local upto
  for tok in head:gmatch("%S+") do
    if upto ~= nil or not tok:match("^%d+$") then
      return nil, nil, "usage: :[vertical|tab] StrapsFork[!] [upto] [-- instruction]"
    end
    upto = tonumber(tok)
  end
  return upto, instruction
end

local function fork_command(opts)
  local loop = require("straps.loop")
  local registry = require("straps.registry")
  local current = vim.api.nvim_get_current_buf()
  local source = vim.b[current].straps_session and current or nil
  if not source then
    vim.notify("straps-divergent: run :StrapsFork on a straps session buffer", vim.log.levels.ERROR)
    return
  end
  local function refuse_running()
    if not loop.running(source) then return false end
    vim.notify("straps-divergent: the source session has a run active; :StrapsStop it first",
      vim.log.levels.ERROR)
    return true
  end
  if refuse_running() then return end
  local upto, instruction, err = parse_fork_args(opts.args)
  if err then
    vim.notify("straps-divergent: " .. err, vim.log.levels.ERROR)
    return
  end
  local function go(task)
    if refuse_running() then return end
    local ok, res = pcall(registry.call, "fn.fork", source, {
      relation = "peer",
      task = task,
      upto = upto,
      start = not opts.bang,
      split = split_cmd_of(opts.smods),
    })
    if not ok then
      vim.notify("straps-divergent: " .. tostring(res):gsub("^fn%.fork: ", ""), vim.log.levels.ERROR)
      return
    end
    vim.notify(("straps-divergent: forked into buffer %d"):format(res), vim.log.levels.INFO)
  end
  if instruction or opts.bang then
    go(instruction)
    return
  end
  vim.ui.input({ prompt = "fork instruction: " }, function(txt)
    if txt and txt ~= "" then
      go(txt)
    end
  end)
end

function M.register()
  local registry = require("straps.registry")
  if registry.get("fn.system_prompt") == nil then
    error("straps-divergent: call require(\"straps\").setup() before require(\"straps-divergent\").setup()", 0)
  end
  local define = registry.define_default

  define({
    name = "fn.fork",
    kind = "fn",
    doc = "fn.fork(source_bufnr, opts) -> child_bufnr. Create a new session whose"
      .. " transcript is a verbatim copy of source up to block opts.upto (default:"
      .. " every block), with a '# You are a fork' section (fn.fork_section) appended"
      .. " to the copied system block, a tool_result for every unpaired tool_use in the"
      .. " copy, and opts.task as the trailing user block. opts.relation 'child'"
      .. " (default) sets straps_parent so the source collects the reply with"
      .. " spawn_wait; 'peer' leaves the fork independent. Copies the source's grants"
      .. " unless opts.readonly or opts.allow (a validated grant list) gates the fork,"
      .. " plus its tool filter and provider/model/effort (opts.provider/model/effort override),"
      .. " inherits images without the source's permission to send them,"
      .. " and chains the fork's registry scope under the source. A copy of the whole"
      .. " transcript also copies the source's straps_seen_ticks; with an earlier upto,"
      .. " or an unanswered call other than fork, each entry gets tick -1, which matches no changedtick, so fn.check_writer"
      .. " refuses to write over another session's write until the fork reads the file."
      .. " opts.start = false"
      .. " leaves the fork idle; opts.split opens it with that split command (focus ="
      .. " false restores the previous window); max_turns, timeout_ms as for spawn.",
    source = FORK_SRC,
  })

  define({
    name = "fn.fork_section",
    kind = "fn",
    doc = "fn.fork_section(source, child, upto, { relation, depth }) -> string. The"
      .. " '# You are a fork' section fn.fork appends to the copied system block:"
      .. " names the source buffer and cut point, explains the synthetic tool results,"
      .. " and for a child relation restates the subagent contract (the parent sees"
      .. " only the final reply; no ask_user; send_message{to=\"parent\"} for blockers;"
      .. " spawn/fork unavailable at the depth limit). A peer relation says the user"
      .. " forked by hand and remains the correspondent. Redefine to change the wording.",
    source = FORK_SECTION_SRC,
  })

  define({
    name = "tool.fork",
    kind = "tool",
    capability = "spawn",
    doc = "Fork THIS conversation: start a subagent whose transcript is a verbatim copy"
      .. " of this session up to now (or up to block `upto`), followed by `task` as its"
      .. " instruction. Unlike spawn, the fork already knows everything this session"
      .. " knows, so the task can refer to files, findings and decisions above without"
      .. " restating them. Returns at once with the fork's buffer handle; collect its"
      .. " final reply with spawn_wait, exactly as for spawn, and a [straps] notice"
      .. " arrives when it finishes. Without allow/readonly the fork holds this session's"
      .. " permission grants and session-scoped tools; it counts against the subagent"
      .. " depth limit and loses ask_user (the parent is its correspondent). The fork needs"
      .. " its own permission to send copied images to the provider. Tool calls"
      .. " issued after the fork call in this turn run only here; the fork sees them as"
      .. " 'not run in this fork'. Parameters: task (required); upto (optional): a block"
      .. " number from transcript_excise's listing, the fork sees blocks 1..upto (2 or"
      .. " more; 1 is the system block); with upto, this fork call is marked as the fork"
      .. " only when every block past the cut is a tool block of this call's batch,"
      .. " otherwise every unpaired call in the copy is marked 'not run in this fork';"
      .. " show (optional): open the fork's transcript in a split; max_turns (default"
      .. " 24); timeout_ms (default 600000, enforced by spawn_wait); model, effort"
      .. " (optional): override the inherited model/effort; readonly (optional boolean):"
      .. " the fork permits read-only tools plus watch_agent/unwatch_agent on any session"
      .. " (including automatic wake; unwatch removes only its own subscription) and"
      .. " send_message{to=\"parent\"}, every other write is denied without a prompt"
      .. " (equivalent to allow={}); allow (optional array): grant only these permission"
      .. " categories or tool names in addition to those exceptions; readonly and allow are"
      .. " mutually exclusive, and a gated session can grant only a subset of its own grants.",
    input_schema = {
      type = "object",
      properties = {
        task = { type = "string", description = "The fork's instruction; it may refer to anything in this conversation." },
        upto = { type = "integer", minimum = 2, description = "Copy blocks 1..upto only (block numbers as transcript_excise lists them; 2 or more); default: the whole transcript." },
        show = { type = "boolean", description = "Open the fork's transcript buffer in a split." },
        max_turns = { type = "integer", description = "Fork turn budget (default 24)." },
        timeout_ms = { type = "integer", description = "Wall-clock cap in milliseconds (default 600000), enforced by spawn_wait." },
        model = { type = "string", description = "Model id for the fork (default: this session's model)." },
        effort = { type = "string", description = "Extended-thinking effort name for the fork (default: this session's effort)." },
        readonly = { type = "boolean", description = "Allow reads, watch/unwatch on any session and parent messaging; deny other writes. Default: copy this session's grants." },
        allow = {
          type = "array",
          items = { type = "string" },
          description = "Grant only these permission categories (edit, delete, exec, lua, net, spawn) or tool names to the fork: granted calls, reads, builtin watch/unwatch on any session and parent messaging run without prompting; other calls are denied. readonly=true is equivalent to allow={}.",
        },
      },
      required = { "task" },
    },
    source = TOOL_FORK_SRC,
  })

  define({
    name = "fn.system_prompt_layer.divergent",
    kind = "fn",
    doc = "Prompt section for straps-divergent: when to fork rather than spawn, how a"
      .. " fork's transcript is cut, and that :StrapsFork makes a peer.",
    source = PROMPT_LAYER_SRC,
  })

  define({
    name = "hook.after_tool.divergent",
    kind = "hook",
    doc = "Subscriber to hook.after_tool: record the files this session reads, and append one line naming fork"
      .. " to the result of a started spawn whose task names three or more of those files (by absolute path,"
      .. " cwd-relative path or the path read_file was given; a name without a dot or slash does not count) or is 1500 bytes or longer. At most one line per run, and none when this session cannot call fork.",
    source = FORK_LINE_SRC,
  })

  define({
    name = "hook.on_run_start.divergent",
    kind = "hook",
    doc = "Subscriber to hook.on_run_start: let hook.after_tool.divergent name fork again in the new run.",
    source = FORK_LINE_RESET_SRC,
  })

  vim.api.nvim_create_user_command("StrapsFork", fork_command, {
    nargs = "*",
    bang = true,
    desc = "straps-divergent: fork this session into a new peer session"
      .. " ([upto] cuts the copy; `-- text` is the instruction; ! leaves it idle;"
      .. " :vertical for a vsplit, :tab for a tabpage)",
  })
end

function M.setup(opts)
  assert(opts == nil or type(opts) == "table", "straps-divergent: setup options must be a table")
  if type(opts) == "table" and next(opts) ~= nil then
    vim.notify("straps-divergent: setup() takes no options; ignoring them", vim.log.levels.WARN)
  end
  M.register()
  return M
end

return M
