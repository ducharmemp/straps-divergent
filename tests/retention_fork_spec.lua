local script = debug.getinfo(1, 'S').source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(script, ':p'), ':h:h')
local straps_dir = vim.env.STRAPS_ROOT or vim.env.STRAPS_DIR or vim.fn.fnamemodify(root, ':h') .. '/straps'
assert(vim.fn.isdirectory(straps_dir .. '/lua/straps') == 1, 'straps checkout not found at ' .. straps_dir .. ' (set STRAPS_ROOT)')
vim.opt.rtp:prepend(straps_dir)
vim.opt.rtp:prepend(root)
package.path = straps_dir .. '/lua/?.lua;' .. straps_dir .. '/lua/?/init.lua;' .. root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path
vim.env.XDG_CONFIG_HOME = vim.fn.tempname()
local straps = require('straps')
local loop = require('straps.loop')
local state = require('straps.state')
local registry = require('straps.registry')
straps.setup({ provider = 'openai', openai_model = 'test', session_dir = vim.fn.tempname(), gzip = false, blank_nudge_limit = 0 })
require('straps-divergent').setup()
local system = vim.system
local buf, bodies, buffers

local function key(token, source, account)
  registry.define({ name = 'fn.openai_api_key', kind = 'fn', source = ('return function() return %q, %q, %q end'):format(token, source, account or '') })
end

local function new_session()
  local b = state.new_session()
  buffers[#buffers + 1] = b
  return b
end

local function items(n)
  return {
    { type = 'reasoning', id = 'rs_' .. n, encrypted_content = 'opaque/' .. n, summary = { { type = 'summary_text', text = 'private-summary/' .. n } } },
    { type = 'message', role = 'assistant', phase = 'final_answer', id = 'msg_' .. n, content = { { type = 'output_text', text = 'answer ' .. n } } },
  }
end

before_each(function()
  key('key', 'env')
  buffers, bodies = {}, {}
  buf = new_session()
  vim.system = function(cmd, opts, finish)
    if vim.fn.fnamemodify(cmd[1], ':t') ~= 'curl' then return system(cmd, opts, finish) end
    bodies[#bodies + 1] = vim.json.decode(opts.stdin)
    local event = { type = 'response.completed', response = { status = 'completed', output = items(#bodies) } }
    vim.schedule(function()
      opts.stdout(nil, 'data: ' .. vim.json.encode(event) .. '\n\n')
      if opts.stderr then opts.stderr(nil, '\nSTRAPS_HTTP_STATUS:200\n') end
      finish({ code = 0, stderr = 'STRAPS_HTTP_STATUS:200\n' })
    end)
    return { kill = function() end }
  end
end)

after_each(function()
  vim.system = system
  for _, b in ipairs(buffers) do if vim.api.nvim_buf_is_valid(b) then vim.api.nvim_buf_delete(b, { force = true }) end end
end)

local function run(question)
  state.append_text(buf, question)
  local n = #bodies
  loop.start(buf)
  assert(vim.wait(3000, function() return not loop.running(buf) end))
  assert.equals(n + 1, #bodies, table.concat(state.transcript_lines(buf), '\n'))
  assert.equals('ok', vim.b[buf].straps_run_reason, table.concat(state.transcript_lines(buf), '\n'):sub(-2000))
  return bodies[#bodies]
end

local function private_ids(body)
  local ids = {}
  for _, item in ipairs(body.input) do if item.type == 'reasoning' then ids[#ids + 1] = item.id end end
  return ids
end

it('does not replay retained reasoning in a fork', function()
  run('first')
  assert.same({ 'rs_1' }, private_ids(run('second')))
  buf = registry.call('fn.fork', buf, { relation = 'peer', start = false, show = false })
  buffers[#buffers + 1] = buf
  local third = run('third')
  assert.same({}, private_ids(third))
  assert.matches('answer 2', vim.json.encode(third.input))
end)
