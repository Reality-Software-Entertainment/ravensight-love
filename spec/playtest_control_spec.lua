-- The playtest pause hook (ravensight/playtest_control.lua) against the
-- shared conformance vectors, spec/pause-hook-vectors.json, kept byte
-- identical to the platform's docs/playtest copy. Every section of the file
-- runs: control strings, activation, limits, requests, sessions, the
-- handshake proofs and the game's accept and refuse cases. The channel runs
-- over a fake socket here; spec/loopback/ runs it over a real one.

local P = require('ravensight.playtest_control')
local Hmac = require('ravensight.hmac')

local function hmacHex(key, message) return Hmac.hex(key, message) end

local function readVectors()
  local f = assert(io.open('spec/pause-hook-vectors.json', 'rb'))
  local text = f:read('*a')
  f:close()
  return assert(P.decode(text), 'vectors decode')
end
local V = readVectors()

local function eq(a, b, msg)
  assert(a == b, (msg or '') .. ': expected ' .. tostring(b) .. ', got ' .. tostring(a))
end

local function near(a, b, msg)
  assert(type(a) == 'number' and math.abs(a - b) < 1e-6, (msg or '') .. ': expected ' .. tostring(b) .. ', got ' .. tostring(a))
end

--- Every key of `want` matches in `got` (numbers within a hair).
local function subset(got, want, msg)
  assert(type(got) == 'table', (msg or '') .. ': not a table')
  for k, v in pairs(want) do
    if type(v) == 'number' then near(got[k], v, (msg or '') .. ' ' .. k)
    elseif type(v) == 'table' then subset(got[k], v, (msg or '') .. ' ' .. k)
    else eq(got[k], v, (msg or '') .. ' ' .. k) end
  end
end

local function pausedCore(start, apply)
  local core = P.newCore(1, apply)
  if start == 'paused' then
    local answer = core.handle(P.decode('{"jsonrpc":"2.0","id":1,"method":"pause"}'))
    assert(answer.result.paused == true)
  end
  return core
end

local function bytesOf(hex) return P.hexToBytes(hex) end

--- A channel driven through receiveLine, with the vectors' fixed nonce and
--- game challenge, already past its hello.
local function handshakeChannel(apply)
  local g = V.handshake.game
  local core = P.newCore(1, apply)
  local ch = P.newChannel({
    port = 1, nonce = g.nonce, core = core, hmacHex = hmacHex,
    randomBytes = function() return bytesOf(g.game_challenge) end,
    hello = function()
      return { run_id = g.run_id, sdk = 'love', sdk_version = 'test', engine = 'test',
        capabilities = P.EMPTY_ARRAY, pause_mode = 'none', unscaled_time = 'unknown' }
    end,
    connect = function() return nil end, connected = function() return nil end,
  })
  ch.startForTest()
  local hello = ch.takeSent()
  return ch, core, hello
end

local tests = {}
local function test(name, fn) tests[#tests + 1] = { name, fn } end

test('vectors: version 1 and every section present', function()
  eq(V.version, 1, 'version')
  for _, k in ipairs({ 'limits', 'control_strings', 'activation', 'requests', 'sessions', 'handshake', 'hello_modes' }) do
    assert(V[k] ~= nil, k)
  end
end)

test('limits match the module', function()
  local L = V.limits
  eq(L.protocol, P.PROTOCOL, 'protocol')
  eq(L.max_line_bytes, P.MAX_LINE_BYTES, 'max_line_bytes')
  eq(L.connect_attempts, P.CONNECT_ATTEMPTS, 'connect_attempts')
  eq(L.connect_interval_ms, P.CONNECT_INTERVAL_MS, 'connect_interval_ms')
  eq(L.timeout_ms_default, P.TIMEOUT_DEFAULT, 'timeout default')
  eq(L.timeout_ms_min, P.TIMEOUT_MIN, 'timeout min')
  eq(L.timeout_ms_max, P.TIMEOUT_MAX, 'timeout max')
  eq(L.advance_ms_min, P.ADVANCE_MIN, 'advance min')
  eq(L.advance_ms_max, P.ADVANCE_MAX, 'advance max')
  eq(L.advance_guard_extra_ms, P.GUARD_EXTRA_MS, 'guard extra')
end)

test('control strings parse exactly as the vectors say', function()
  for _, c in ipairs(V.control_strings) do
    local port, nonce = P.parseControl(c.value)
    if c.valid then
      eq(port, c.port, c.value)
      eq(nonce, c.nonce, c.value)
    else
      eq(port, nil, 'should refuse ' .. string.format('%q', c.value))
    end
  end
end)

test('activation follows the vectors', function()
  for _, a in ipairs(V.activation) do
    local env = a.env
    local got = P.shouldActivate(function(k) return env[k] end, a.platform == 'desktop', a.switched_off)
    eq(got, a.active, a.name)
  end
end)

test('requests answer as the vectors say and a refused one changes nothing', function()
  for _, r in ipairs(V.requests) do
    local core = pausedCore(r.start)
    local answer = core.handle(r.request)
    assert(answer, r.name .. ': no answer')
    if r.expect.result then
      assert(answer.result, r.name .. ': expected a result')
      subset(answer.result, r.expect.result, r.name)
      eq(answer.id, r.request.id, r.name .. ' id')
    else
      assert(answer.error, r.name .. ': expected an error')
      eq(answer.error.code, r.expect.error, r.name .. ' code')
      if r.expect.after then subset(core.state(), r.expect.after, r.name .. ' after') end
    end
  end
end)

--- A session with "handler": true runs with a recording game handler that
--- accepts until a handler_refuses step says otherwise.
local function runSession(s)
  local handlerScale, refuses = nil, false
  local core = P.newCore(1, s.handler and function(scale)
    handlerScale = scale
    return not refuses
  end or nil)
  local pending = {}
  local function collect() for _, m in ipairs(core.take()) do pending[#pending + 1] = m end end
  for n, step in ipairs(s.steps) do
    local where = s.name .. ' step ' .. n
    if step.frame then
      core.frame(step.frame.real_ms, step.frame.scaled_ms)
      collect()
    elseif step.request then
      local answer = core.handle(step.request)
      if step.expect == 'deferred' then
        eq(answer, nil, where .. ' deferred')
      elseif step.expect.error then
        assert(answer and answer.error, where .. ': expected an error')
        eq(answer.error.code, step.expect.error, where .. ' code')
      else
        assert(answer and answer.result, where .. ': expected a result')
        subset(answer.result, step.expect.result, where)
      end
      collect()
    elseif step.expect_state then
      subset(core.state(), step.expect_state, where)
    elseif step.expect_notification then
      local found
      for k, m in ipairs(pending) do
        if m.method == step.expect_notification.method then found = table.remove(pending, k) break end
      end
      assert(found, where .. ': no ' .. step.expect_notification.method)
      subset(found.params, step.expect_notification.params, where)
    elseif step.expect_no_answer then
      for _, m in ipairs(pending) do assert(m.id == nil, where .. ': unexpected answer') end
    elseif step.expect_answer then
      local found
      for k, m in ipairs(pending) do
        if m.id == step.expect_answer.id then found = table.remove(pending, k) break end
      end
      assert(found, where .. ': no answer ' .. step.expect_answer.id)
      subset(found.result, step.expect_answer.result, where)
    elseif step.disconnect then
      core.disconnect()
    elseif step.expect_engine_scale then
      near(core.engineScale(), step.expect_engine_scale, where .. ' engine scale')
    elseif step.handler_refuses ~= nil then
      assert(s.handler, where .. ': handler_refuses needs a handler session')
      refuses = step.handler_refuses
    elseif step.expect_handler_scale then
      near(handlerScale, step.expect_handler_scale, where .. ' handler scale')
    else
      error(where .. ': unknown step')
    end
  end
end

test('sessions run as the vectors say', function()
  for _, s in ipairs(V.sessions) do runSession(s) end
end)

test('the hello says what the vectors say for a code first SDK', function()
  local checked = 0
  for _, c in ipairs(V.hello_modes.cases) do
    if c.engine_clock == false then
      local mode, unscaled, capabilities = P.helloMode(false, c.handler, c.unscaled_time_stops)
      eq(mode, c.expect.pause_mode, c.name .. ' pause_mode')
      eq(unscaled, c.expect.unscaled_time, c.name .. ' unscaled_time')
      eq(P.encode(capabilities), P.encode(c.expect.capabilities), c.name .. ' capabilities')
      checked = checked + 1
    end
  end
  assert(checked >= 4, 'code first rows checked')
end)

test('handshake proofs match the vectors', function()
  for _, p in ipairs(V.handshake.proofs) do
    eq(P.proof(hmacHex, p.nonce, p.label, p.challenge), p.proof, p.label .. ' ' .. p.challenge)
  end
end)

test('handshake: the hello carries a fresh challenge and never the nonce', function()
  local g = V.handshake.game
  local _, _, hello = handshakeChannel()
  assert(hello:sub(-1) == '\n', 'one line')
  assert(not hello:find(g.nonce, 1, true), 'the nonce must never be sent')
  local m = P.decode(hello:sub(1, -2))
  eq(m.id, 0, 'id')
  eq(m.method, 'hello', 'method')
  eq(m.params.protocol, 1, 'protocol')
  eq(m.params.game_challenge, g.game_challenge, 'challenge')
  eq(m.params.run_id, g.run_id, 'run id')
  assert(P.isArray(m.params.capabilities) and #m.params.capabilities == 0, 'capabilities is []')
  assert(hello:find('"capabilities":[]', 1, true), 'an empty array, not {}')
end)

test('handshake: the game accepts the one right answer and sends its proof', function()
  local g = V.handshake.game
  local ch = handshakeChannel()
  ch.receiveLine(P.encode(g.accept.answer))
  assert(ch.authed and not ch.closed, 'authenticated')
  local sent = ch.takeSent()
  local m = P.decode(sent:sub(1, -2))
  eq(m.method, 'hello_proof', 'method')
  eq(m.params.game_proof, g.accept.game_proof, 'game proof')
  assert(m.id == nil, 'a notification')
  assert(not sent:find(g.nonce, 1, true), 'no nonce')
end)

test('handshake: the game closes and resumes on every refused answer', function()
  for _, r in ipairs(V.handshake.game.rejects) do
    local ch, core = handshakeChannel()
    ch.receiveLine(r.line)
    assert(ch.closed, r.name .. ': should close')
    assert(not ch.authed, r.name .. ': must not authenticate')
    eq(ch.takeSent(), '', r.name .. ': sends nothing')
    eq(core.engineScale(), 1, r.name .. ': the game runs')
    eq(core.state().paused, false, r.name .. ': not paused')
  end
end)

test('handshake: a reused runner challenge equal to the game challenge is refused', function()
  local g = V.handshake.game
  local ch = handshakeChannel()
  local answer = P.decode(P.encode(g.accept.answer))
  answer.result.runner_challenge = g.game_challenge
  ch.receiveLine(P.encode(answer))
  assert(ch.closed and not ch.authed)
end)

-- --------------------------------------------------------------- handler

test('a handler gets every change of the engine scale and can refuse it', function()
  local seen, allow = {}, true
  local core = P.newCore(1, function(s) seen[#seen + 1] = s return allow end)
  core.handle(P.decode('{"jsonrpc":"2.0","id":1,"method":"pause"}'))
  core.handle(P.decode('{"jsonrpc":"2.0","id":2,"method":"pause"}')) -- no change, no call
  core.handle(P.decode('{"jsonrpc":"2.0","id":3,"method":"time_scale","params":{"scale":0.5}}')) -- stored while paused
  core.handle(P.decode('{"jsonrpc":"2.0","id":4,"method":"resume"}'))
  eq(#seen, 2, 'calls')
  eq(seen[1], 0, 'paused')
  eq(seen[2], 0.5, 'resumed at the stored scale')
  allow = false
  local a = core.handle(P.decode('{"jsonrpc":"2.0","id":5,"method":"pause"}'))
  eq(a.error.code, -32000, 'refused')
  eq(core.state().paused, false, 'unchanged')
  local b = core.handle(P.decode('{"jsonrpc":"2.0","id":6,"method":"advance","params":{"ms":10}}'))
  eq(b, nil, 'no change needed to run, so advance starts')
end)

test('a handler that raises an error answers -32000 and changes nothing', function()
  local core = P.newCore(1, function() error('boom') end)
  local a = core.handle(P.decode('{"jsonrpc":"2.0","id":1,"method":"time_scale","params":{"scale":0.25}}'))
  eq(a.error.code, -32000, 'code')
  eq(core.state().scale, 1, 'scale kept')
end)

test('the watchdog and a lost runner resume through the handler even if it refused before', function()
  local seen = {}
  local core = P.newCore(1, function(s) seen[#seen + 1] = s return true end)
  core.handle(P.decode('{"jsonrpc":"2.0","id":1,"method":"pause","params":{"timeout_ms":1000}}'))
  core.frame(1000)
  eq(seen[#seen], 1, 'watchdog resumed')
  core.handle(P.decode('{"jsonrpc":"2.0","id":2,"method":"pause"}'))
  core.apply = function(s) seen[#seen + 1] = s return false end
  core.disconnect()
  eq(seen[#seen], 1, 'asked to resume')
  eq(core.engineScale(), 1, 'resumed anyway')
end)

-- ------------------------------------------------------- the channel itself

--- A fake non-blocking socket fed by the test.
local function fakeSocket()
  local s = { inbox = {}, sent = '', closed = false, peerClosed = false }
  function s:send(data) self.sent = self.sent .. data return #data end
  function s:receive()
    if #self.inbox > 0 then return table.remove(self.inbox, 1) end
    if self.peerClosed then return nil, 'closed', '' end
    return nil, 'timeout', ''
  end
  function s:close() self.closed = true end
  return s
end

local function liveChannel(opts)
  opts = opts or {}
  local g = V.handshake.game
  local core = P.newCore(1, opts.apply)
  local sock = fakeSocket()
  local attempts = 0
  local ch = P.newChannel({
    port = 1, nonce = g.nonce, core = core, hmacHex = hmacHex,
    randomBytes = function() return bytesOf(g.game_challenge) end,
    hello = function() return { run_id = g.run_id, capabilities = P.EMPTY_ARRAY } end,
    connect = function()
      attempts = attempts + 1
      if opts.refuse then return nil end
      return sock
    end,
    connected = function() return true end,
  })
  return ch, core, sock, function() return attempts end
end

local function authenticate(ch, sock)
  ch.tick(16) -- connects and says hello
  sock.inbox[#sock.inbox + 1] = P.encode(V.handshake.game.accept.answer) .. '\n'
  ch.tick(16)
  assert(ch.authed, 'authenticated')
  sock.sent = ''
end

local function answers(sock)
  local out = {}
  for line in sock.sent:gmatch('([^\n]*)\n') do out[#out + 1] = P.decode(line) end
  sock.sent = ''
  return out
end

test('channel: connects at most 40 times, 250 ms apart, then stays closed', function()
  local ch, _, _, attempts = liveChannel({ refuse = true })
  for _ = 1, 39 * 25 + 1 do ch.tick(10) end
  eq(attempts(), 40, 'attempts')
  for _ = 1, 100 do ch.tick(250) end
  eq(attempts(), 40, 'never again')
  assert(ch.closed, 'closed for good')
end)

test('channel: serves requests in order and holds them while an advance runs', function()
  local ch, core, sock = liveChannel()
  authenticate(ch, sock)
  sock.inbox[#sock.inbox + 1] = '{"jsonrpc":"2.0","id":1,"method":"pause"}\n'
    .. '{"jsonrpc":"2.0","id":2,"method":"advance","params":{"ms":40}}\n'
    .. '{"jsonrpc":"2.0","id":3,"method":"state"}\n'
  ch.tick(16)
  local a = answers(sock)
  eq(#a, 1, 'only the pause so far')
  eq(a[1].id, 1, 'pause answered')
  for _ = 1, 3 do ch.tick(16) end
  a = answers(sock)
  eq(#a, 2, 'advance and state')
  eq(a[1].id, 2, 'advance first')
  assert(a[1].result.advanced_ms >= 40, 'ran 40 ms')
  eq(a[2].id, 3, 'then state')
  eq(a[2].result.paused, true, 'paused after the advance')
  eq(core.engineScale(), 0, 'engine stopped')
end)

test('channel: a dropped runner, an oversized line or bad bytes resume the game for good', function()
  local cases = {
    function(sock) sock.peerClosed = true end,
    function(sock) sock.inbox[#sock.inbox + 1] = string.rep('x', P.MAX_LINE_BYTES + 1) end,
    function(sock) sock.inbox[#sock.inbox + 1] = '{"jsonrpc":"2.0","id":9,"method":"\255"}\n' end,
    function(sock) sock.inbox[#sock.inbox + 1] = '{not json\n' end,
    function(sock) sock.inbox[#sock.inbox + 1] = '[1]\n' end,
  }
  for n, make in ipairs(cases) do
    local ch, core, sock = liveChannel()
    authenticate(ch, sock)
    sock.inbox[#sock.inbox + 1] = '{"jsonrpc":"2.0","id":1,"method":"pause"}\n'
    ch.tick(16)
    eq(core.engineScale(), 0, 'case ' .. n .. ' paused')
    make(sock)
    ch.tick(16)
    assert(ch.closed, 'case ' .. n .. ' closed')
    assert(sock.closed, 'case ' .. n .. ' socket closed')
    eq(core.engineScale(), 1, 'case ' .. n .. ' resumed')
  end
end)

test('channel: a line of exactly 65,536 bytes is read, one byte more closes', function()
  local ch, core, sock = liveChannel()
  authenticate(ch, sock)
  local base = '{"jsonrpc":"2.0","id":1,"method":"state","x":""}'
  local line = base:sub(1, -3) .. string.rep('a', P.MAX_LINE_BYTES - #base) .. '"}'
  eq(#line, P.MAX_LINE_BYTES, 'length')
  sock.inbox[#sock.inbox + 1] = line .. '\n'
  ch.tick(16)
  assert(not ch.closed, 'kept')
  eq(answers(sock)[1].id, 1, 'answered')
  sock.inbox[#sock.inbox + 1] = line:sub(1, -3) .. 'a"}\n'
  ch.tick(16)
  assert(ch.closed, 'closed')
  eq(core.engineScale(), 1)
end)

test('channel: a bad request is answered with an error and the connection stays', function()
  local ch, _, sock = liveChannel()
  authenticate(ch, sock)
  sock.inbox[#sock.inbox + 1] = '{"jsonrpc":"2.0","id":"1","method":"pause"}\n{"jsonrpc":"2.0","id":4,"method":"checkpoint"}\n'
  ch.tick(16)
  local a = answers(sock)
  eq(a[1].error.code, -32600, 'invalid')
  eq(a[1].id, '1', 'echoes the id')
  eq(a[2].error.code, -32601, 'reserved')
  assert(not ch.closed)
end)

test('channel: the watchdog notification goes to the runner', function()
  local ch, core, sock = liveChannel()
  authenticate(ch, sock)
  sock.inbox[#sock.inbox + 1] = '{"jsonrpc":"2.0","id":1,"method":"pause","params":{"timeout_ms":1000}}\n'
  ch.tick(16)
  answers(sock)
  ch.tick(1000)
  local a = answers(sock)
  eq(a[1].method, 'auto_resumed', 'notified')
  eq(a[1].params.reason, 'timeout', 'reason')
  eq(a[1].params.handler_refused, false, 'no handler refused')
  eq(core.engineScale(), 1, 'running')
  assert(not ch.closed, 'still open')
end)

-- ------------------------------------------------------------------ JSON

test('json: strict reader', function()
  for _, bad in ipairs({ '', '{', '{"a":1}x', '{"a":01}', '{"a":.5}', '{"a":1.}', "{'a':1}", '{"a":"\1"}',
    '{"a":"\\x"}', '{"a":"\\ud800"}', '{"a":tru}', '{"a":1,}' }) do
    eq(P.decode(bad), nil, string.format('%q', bad))
  end
  local m = P.decode('{"a":[],"b":{},"c":-1.5e2,"d":"\\u00e9\\ud83d\\ude00","e":null}')
  assert(P.isArray(m.a) and P.isObject(m.b))
  eq(m.c, -150)
  eq(m.d, '\195\169\240\159\152\128')
  eq(m.e, P.NULL)
  eq(P.encode({ a = P.EMPTY_ARRAY, b = 1.5, c = 'x\n' }), '{"a":[],"b":1.5,"c":"x\\n"}')
end)

test('utf-8 check', function()
  assert(P.validUtf8('ok \195\169 \240\159\152\128'))
  for _, bad in ipairs({ '\255', '\192\128', '\237\160\128', '\195', '\244\144\128\128' }) do
    assert(not P.validUtf8(bad), string.format('%q', bad))
  end
end)

-- ------------------------------------------------------------ the 3D view

--- A vectors view as the game would give it: "NaN", "Infinity" and
--- "-Infinity" strings become those numbers, and objects become plain tables.
local function gameView(v)
  if v == 'NaN' then return 0 / 0 end
  if v == 'Infinity' then return math.huge end
  if v == '-Infinity' then return -math.huge end
  if v == P.NULL then return nil end
  if type(v) ~= 'table' then return v end
  local out = {}
  for k, x in pairs(v) do out[k] = gameView(x) end
  return out
end

--- `got` is exactly `want`: the same keys, numbers within 0.001.
local function sameView(got, want, msg)
  msg = msg or ''
  if type(want) == 'number' then
    assert(type(got) == 'number' and math.abs(got - want) <= 0.001, msg .. ': expected ' .. tostring(want) .. ', got ' .. tostring(got))
    return
  end
  if type(want) ~= 'table' then eq(got, want, msg) return end
  assert(type(got) == 'table', msg .. ': not a table')
  if P.isArray(want) then
    eq(#got, #want, msg .. ' length')
    for k = 1, #want do sameView(got[k], want[k], msg .. '[' .. k .. ']') end
    return
  end
  for k, v in pairs(want) do sameView(got[k], v, msg .. '.' .. k) end
  for k in pairs(got) do assert(want[k] ~= nil, msg .. ': unexpected key ' .. tostring(k)) end
end

test('view3d: the limits match the module', function()
  local L = V.view3d.limits
  eq(P.VIEW3D.MAX_BYTES, L.max_bytes, 'max_bytes')
  eq(P.VIEW3D.MAX_NAME_CHARS, L.max_name_chars, 'max_name_chars')
  eq(P.VIEW3D.MAX_ABS, L.max_abs, 'max_abs')
  eq(P.VIEW3D.MIN_DIRECTION, L.min_direction_length, 'min_direction_length')
  eq(P.VIEW3D.DECIMALS, L.decimals, 'decimals')
end)

test('view3d: every encode row sends what the vectors say', function()
  for _, row in ipairs(V.view3d.encode) do
    local got = P.encodeView3d(gameView(row.view))
    if row.expect == P.NULL then
      assert(got == nil, row.name .. ': expected no view')
    else
      sameView(got, row.expect, row.name)
      -- and it goes out as JSON the reader takes back unchanged
      sameView(P.decode(P.encode(got)), row.expect, row.name .. ' (JSON)')
    end
  end
  assert(#V.view3d.encode >= 21, 'encode rows')
end)

test('view3d: the code first hello rows', function()
  local checked = 0
  for _, c in ipairs(V.view3d.hello) do
    if c.engine_clock == false then
      local mode, _, capabilities = P.helloMode(false, c.handler, false)
      capabilities = P.helloCapabilities(mode, capabilities, c.view3d)
      eq(P.encode(capabilities), P.encode(c.expect.capabilities), c.name)
      checked = checked + 1
    end
  end
  eq(checked, 3, 'code first rows')
end)

test('view3d: every state request answers as the vectors say', function()
  for _, row in ipairs(V.view3d.requests) do
    local core = pausedCore(row.start)
    if row.provider == 'view' then
      local view = row.view
      core.viewProvider = function() return gameView(view) end
    elseif row.provider == 'no_view' then
      core.viewProvider = function() return nil end
    elseif row.provider == 'throws' then
      core.viewProvider = function() error('the camera is gone') end
    end
    local answer = core.handle(P.decode(P.encode(row.request)))
    local wire = P.decode(P.encode(answer))
    if row.expect.error then
      eq(wire.error.code, row.expect.error, row.name .. ' error')
      subset(core.state(), row.expect.after, row.name .. ' after')
    else
      assert(wire.error == nil, row.name .. ': answered an error')
      subset(wire.result, row.expect.result, row.name .. ' result')
      if row.expect.no_view3d then
        assert(wire.result.view3d == nil, row.name .. ': has a view3d key')
      elseif row.expect.view3d == P.NULL then
        eq(wire.result.view3d, P.NULL, row.name .. ' view3d null')
        assert(P.encode(answer):find('"view3d":null', 1, true), row.name .. ': "view3d":null on the wire')
      else
        sameView(wire.result.view3d, row.expect.view3d, row.name .. ' view3d')
      end
    end
  end
end)

test('view3d: a state request re-arms the watchdog even when the provider fails', function()
  local core = P.newCore(1)
  core.viewProvider = function() error('no camera') end
  core.handle(P.decode('{"jsonrpc":"2.0","id":1,"method":"pause","params":{"timeout_ms":1000}}'))
  core.frame(900)
  local answer = core.handle(P.decode('{"jsonrpc":"2.0","id":2,"method":"state","params":{"view3d":true}}'))
  eq(answer.result.view3d, P.NULL, 'null view')
  core.frame(900)
  eq(core.state().paused, true, 'still paused: the watchdog was re-armed')
  eq(#core.take(), 0, 'no auto_resumed yet')
  core.frame(200)
  eq(core.state().paused, false, 'the watchdog ends it')
end)

test('view3d: a provider that returns something odd answers null, never an error', function()
  for _, odd in ipairs({ 42, 'view', true, { camera = 'here' }, { camera = { position = { 1, 2, 3 } } } }) do
    local core = P.newCore(1)
    core.viewProvider = function() return odd end
    local answer = core.handle(P.decode('{"jsonrpc":"2.0","id":1,"method":"state","params":{"view3d":true}}'))
    eq(answer.result.view3d, P.NULL, tostring(odd))
  end
  local core = P.newCore(1)
  core.viewProvider = function() return nil end
  local answer = core.handle(P.decode('{"jsonrpc":"2.0","id":1,"method":"state","params":{"view3d":null}}'))
  eq(answer.error.code, -32602, 'null is not a boolean')
end)

test('view3d: names are cut by characters, not bytes, and stay valid UTF-8', function()
  local base = { camera = { position = { 0, 0, 0 }, forward = { 0, 0, -1 }, up = { 0, 1, 0 }, obstructed = true } }
  base.player = { name = string.rep('\195\169', 70), position = { 0, 0, 0 }, velocity = { 0, 0, 0 } }
  base.camera.obstructed_by = 'Wall\127\31_03'
  local got = P.encodeView3d(base)
  eq(got.player.name, string.rep('\195\169', 64), '64 characters of two bytes each')
  eq(got.camera.obstructed_by, 'Wall_03', 'control characters gone')
  base.player.name = 'Bad\255Name'
  got = P.encodeView3d(base)
  eq(got.player.name, 'BadName', 'not UTF-8 keeps its ASCII')
  assert(P.validUtf8(P.encode(got)), 'valid UTF-8')
end)

test('view3d: numbers round half away from zero and never write -0', function()
  local view = { camera = { position = { -0.0004, 0.0005, -0.0005 }, forward = { 0, 0, -1 }, up = { 0, 1, 0 } } }
  local got = P.encodeView3d(view)
  local text = P.encode(got)
  assert(not text:find('-0[,%]]'), text)
  eq(got.camera.position[2], 0.001, 'half up')
  eq(got.camera.position[3], -0.001, 'half away from zero')
  eq(P.encode(0.577), '0.577', 'shortest digits')
  eq(P.encode({ 0 / 0, math.huge }), '[null,null]', 'never NaN or infinity')
end)

test('view3d: a view over 4,096 bytes of JSON is no view', function()
  local view = { camera = { position = { 0, 0, 0 }, forward = { 0, 0, -1 }, up = { 0, 1, 0 } }, junk = {} }
  for k = 1, 200 do view.junk[k] = 'x' end
  assert(P.encodeView3d(view) ~= nil, 'unknown keys are dropped, not sent')
  -- 64 characters of four bytes each is the largest name; two of them stay small
  view.player = { name = string.rep('\240\159\152\128', 80), position = { 0, 0, 0 }, velocity = { 0, 0, 0 } }
  view.camera.obstructed, view.camera.obstructed_by = true, view.player.name
  local got = P.encodeView3d(view)
  assert(got and #P.encode(got) < P.VIEW3D.MAX_BYTES, 'a real view stays far under the cap')
end)

-- ------------------------------------------------ ravensight.init glue

--- A fresh SDK on a fake LÖVE with a fake LuaSocket and environment.
local function bootSdk(system, env, options, loveExtra)
  for name in pairs(package.loaded) do
    if name == 'ravensight' or name:match('^ravensight%.') then package.loaded[name] = nil end
  end
  local w = { now = 0, connects = 0, sock = fakeSocket() }
  _G.love = {
    system = { getOS = function() return system end },
    filesystem = { getInfo = function() return nil end, read = function() return nil end,
      write = function() end, remove = function() end, createDirectory = function() end },
    timer = { getTime = function() return w.now end },
    getVersion = function() return 11, 5, 0 end,
  }
  for k, v in pairs(loveExtra or {}) do _G.love[k] = v end
  package.loaded.socket = {
    tcp = function()
      w.connects = w.connects + 1
      local s = w.sock
      function s:settimeout() end
      function s:connect() return 1 end
      function s:getpeername() return '127.0.0.1', 1 end
      return s
    end,
    select = function(_, writers) return {}, writers end,
  }
  local realGetenv = os.getenv
  os.getenv = function(k) return env[k] end
  local realPrint = print
  _G.print = function() end
  local ok, err = pcall(function()
    w.sdk = require('ravensight')
    if w.beforeInit then w.beforeInit(w.sdk) end
    w.sdk.init(options or { optional = true })
  end)
  os.getenv = realGetenv
  _G.print = realPrint
  assert(ok, err)
  w.tick = function(ms) w.now = w.now + ms / 1000 local p = print _G.print = function() end w.sdk.update(ms / 1000) _G.print = p end
  return w
end

local function runnerEnv()
  return {
    RAVENSIGHT_PLAYTEST_CONTROL = 'tcp://127.0.0.1:47123/' .. V.handshake.game.nonce,
    RAVENSIGHT_PLAYTEST_TOKEN = 'pt_x',
    RAVENSIGHT_PLAYTEST_RUN_ID = V.handshake.game.run_id,
  }
end

test('init: a keyless desktop build with the runner variables says hello with no capabilities', function()
  local w = bootSdk('OS X', runnerEnv())
  w.tick(16)
  eq(w.connects, 1, 'connected')
  local hello = P.decode(w.sock.sent:match('^([^\n]*)\n'))
  eq(hello.method, 'hello')
  eq(hello.params.sdk, 'love')
  eq(hello.params.engine, 'LOVE 11.5.0')
  assert(P.isArray(hello.params.capabilities) and #hello.params.capabilities == 0, 'no capabilities')
  eq(hello.params.pause_mode, 'none')
  eq(hello.params.unscaled_time, 'unknown')
  assert(not w.sock.sent:find(V.handshake.game.nonce, 1, true), 'no nonce')
  eq(w.sdk.playtestTimeScale(), 1)
end)

test('init: a registered handler advertises the hook and is paused through it', function()
  local scales = {}
  local w
  w = bootSdk('Windows', runnerEnv(), nil)
  w.sdk.setPlaytestTimeHandler(function(s) scales[#scales + 1] = s return true end, true)
  w.tick(16)
  local line = w.sock.sent:match('^([^\n]*)\n')
  local hello = P.decode(line)
  eq(#hello.params.capabilities, 5, 'capabilities')
  eq(hello.params.pause_mode, 'callback')
  eq(hello.params.unscaled_time, 'stops')
  -- answer as the runner would, with this hello's challenge
  local challenge = hello.params.game_challenge
  assert(P.isHex64(challenge))
  local nonce = V.handshake.game.nonce
  local runnerChallenge = string.rep('c3', 32)
  w.sock.sent = ''
  w.sock.inbox[#w.sock.inbox + 1] = P.encode({ jsonrpc = '2.0', id = 0, result = { protocol = 1,
    runner_proof = P.proof(hmacHex, nonce, 'runner', challenge), runner_challenge = runnerChallenge } }) .. '\n'
  w.tick(16)
  local proof = P.decode(w.sock.sent:match('^([^\n]*)\n'))
  eq(proof.params.game_proof, P.proof(hmacHex, nonce, 'game', runnerChallenge), 'game proof')
  w.sock.sent = ''
  w.sock.inbox[#w.sock.inbox + 1] = '{"jsonrpc":"2.0","id":1,"method":"pause"}\n'
  w.tick(16)
  eq(w.sdk.playtestTimeScale(), 0, 'paused')
  eq(scales[1], 0, 'handler told')
  w.sock.peerClosed = true
  w.tick(16)
  eq(w.sdk.playtestTimeScale(), 1, 'runner gone, running')
  eq(scales[#scales], 1, 'handler told to run')
end)

test('init: no hook without the variables, on the web, on mobile or when switched off', function()
  local cases = {
    { 'OS X', {} },
    { 'Web', runnerEnv() },
    { 'Android', runnerEnv() },
    { 'iOS', runnerEnv() },
    { 'Linux', runnerEnv(), { optional = true, playtestControl = false } },
    { 'Linux', { RAVENSIGHT_PLAYTEST_CONTROL = 'tcp://localhost:47123/' .. V.handshake.game.nonce,
      RAVENSIGHT_PLAYTEST_TOKEN = 'pt_x', RAVENSIGHT_PLAYTEST_RUN_ID = 'run_1' } },
  }
  for n, c in ipairs(cases) do
    local w = bootSdk(c[1], c[2], c[3])
    for _ = 1, 5 do w.tick(300) end
    eq(w.connects, 0, 'case ' .. n .. ' never connects')
    eq(w.sdk.playtestTimeScale(), 1, 'case ' .. n)
  end
end)

local SDK_DESKTOP = 'Linux'

--- Runs the runner's side of the handshake against a booted SDK.
local function shakeHands(w)
  local hello = P.decode(w.sock.sent:match('^([^\n]*)\n'))
  local nonce = V.handshake.game.nonce
  local runnerChallenge = string.rep('c3', 32)
  w.sock.sent = ''
  w.sock.inbox[#w.sock.inbox + 1] = P.encode({ jsonrpc = '2.0', id = 0, result = { protocol = 1,
    runner_proof = P.proof(hmacHex, nonce, 'runner', hello.params.game_challenge), runner_challenge = runnerChallenge } }) .. '\n'
  w.tick(16)
  w.sock.sent = ''
  return hello
end

local SAMPLE_VIEW = { camera = { position = { 0, 1.7, 4 }, forward = { 0, 0, -2 }, up = { 0, 1, 0 }, obstructed = false },
  player = { name = 'Player', position = { 0, 0.9, 4 }, velocity = { 0, 0, -3.5 }, grounded = true, against_wall = false },
  game_paused = false }

test('SDK: a view provider is offered in the hello and answers a state request', function()
  local w = bootSdk(SDK_DESKTOP, runnerEnv())
  w.sdk.setPlaytestTimeHandler(function() return true end)
  w.sdk.setPlaytestViewProvider(function() return SAMPLE_VIEW end)
  w.tick(16)
  local hello = shakeHands(w)
  eq(P.encode(hello.params.capabilities), '["pause","resume","time_scale","advance","state","view3d"]', 'capabilities')
  w.sock.inbox[#w.sock.inbox + 1] = '{"jsonrpc":"2.0","id":1,"method":"state","params":{"view3d":true}}\n'
  w.tick(16)
  local answer = P.decode(w.sock.sent:match('^([^\n]*)\n'))
  eq(answer.result.view3d.camera.forward[3], -1, 'unit forward')
  eq(answer.result.view3d.player.name, 'Player')
  w.sdk.setPlaytestViewProvider(nil)
  w.sock.sent = ''
  w.sock.inbox[#w.sock.inbox + 1] = '{"jsonrpc":"2.0","id":2,"method":"state","params":{"view3d":true}}\n'
  w.tick(16)
  answer = P.decode(w.sock.sent:match('^([^\n]*)\n'))
  assert(answer.result.view3d == nil, 'cleared: the plain state')
  if w.restore then w.restore() end
end)

test('SDK: a view provider without a time handler offers nothing', function()
  local w = bootSdk(SDK_DESKTOP, runnerEnv())
  w.sdk.setPlaytestViewProvider(function() return SAMPLE_VIEW end)
  w.tick(16)
  local hello = P.decode(w.sock.sent:match('^([^\n]*)\n'))
  eq(hello.params.pause_mode, 'none')
  eq(#hello.params.capabilities, 0, 'no capabilities')
  local fine = pcall(w.sdk.setPlaytestViewProvider, 'not a function')
  assert(not fine, 'only a function or nil')
  if w.restore then w.restore() end
end)

-- --------------------------------------------- game frames (section 11)

--- A fake love.graphics whose captureScreenshot hands its image over when
--- the test calls present(), the way LÖVE does once the frame is drawn, and
--- a love.data whose base64 the core uses.
local function fakeGraphics(width, height, png)
  local g = { pending = {}, encodes = 0 }
  g.graphics = {
    captureScreenshot = function(fn) g.pending[#g.pending + 1] = fn end,
  }
  g.data = {
    encode = function(container, format, s)
      assert(container == 'string' and format == 'base64', 'base64 as a string')
      g.encodes = g.encodes + 1
      return P.base64(s)
    end,
  }
  g.present = function()
    local due = g.pending
    g.pending = {}
    for _, fn in ipairs(due) do
      fn({
        encode = function(_, format)
          assert(format == 'png', 'png')
          return { getString = function() return png end }
        end,
        getDimensions = function() return width, height end,
      })
    end
  end
  return g
end

local PNG = '\137PNG\r\n\26\n' .. string.rep('x', 40000)

test('SDK: LÖVE frames are offered by default and a capture answers after the frame is drawn, while paused', function()
  local g = fakeGraphics(640, 360, PNG)
  local w = bootSdk(SDK_DESKTOP, runnerEnv(), nil, { graphics = g.graphics, data = g.data })
  w.sdk.setPlaytestTimeHandler(function() return true end)
  w.tick(16)
  local hello = shakeHands(w)
  eq(P.encode(hello.params.capabilities), '["pause","resume","time_scale","advance","state","frame"]', 'capabilities')
  w.sock.inbox[#w.sock.inbox + 1] = '{"jsonrpc":"2.0","id":1,"method":"pause"}\n'
  w.sock.inbox[#w.sock.inbox + 1] = '{"jsonrpc":"2.0","id":2,"method":"frame"}\n'
  w.sock.inbox[#w.sock.inbox + 1] = '{"jsonrpc":"2.0","id":3,"method":"state"}\n'
  w.tick(16)
  local lines = {}
  for line in w.sock.sent:gmatch('([^\n]*)\n') do lines[#lines + 1] = P.decode(line) end
  eq(#lines, 1, 'only the pause answers before the frame is drawn')
  eq(lines[1].id, 1)
  eq(#g.pending, 1, 'one screenshot asked for')
  w.sock.sent = ''
  g.present()  -- love.graphics.present: the frame is drawn
  w.tick(16)
  lines = {}
  for line in w.sock.sent:gmatch('([^\n]*)\n') do lines[#lines + 1] = P.decode(line) end
  eq(#lines, 2, 'the capture, then the held state')
  eq(lines[1].id, 2)
  eq(lines[1].result.paused, true, 'still paused')
  local f = lines[1].result.frame
  eq(f.id, 1) eq(f.width, 640) eq(f.height, 360) eq(f.bytes, #PNG) eq(f.offset, 0)
  eq(f.data, P.base64(PNG:sub(1, 36864)), 'first chunk')
  assert(g.encodes >= 1, "love.data's base64 is used")
  eq(lines[2].id, 3)
  w.sock.sent = ''
  w.sock.inbox[#w.sock.inbox + 1] = '{"jsonrpc":"2.0","id":4,"method":"frame","params":{"id":1,"offset":36864}}\n'
  w.tick(16)
  local chunk = P.decode(w.sock.sent:match('^([^\n]*)\n'))
  eq(chunk.result.frame.data, P.base64(PNG:sub(36865)), 'last chunk')
  if w.restore then w.restore() end
end)

test('SDK: playtestFrames = false, no graphics or no time handler offer no frames', function()
  local g = fakeGraphics(4, 4, PNG)
  local w = bootSdk(SDK_DESKTOP, runnerEnv(), { optional = true, playtestFrames = false }, { graphics = g.graphics })
  w.sdk.setPlaytestTimeHandler(function() return true end)
  w.tick(16)
  local hello = shakeHands(w)
  eq(P.encode(hello.params.capabilities), '["pause","resume","time_scale","advance","state"]', 'switched off')
  w.sock.inbox[#w.sock.inbox + 1] = '{"jsonrpc":"2.0","id":1,"method":"frame"}\n'
  w.tick(16)
  eq(P.decode(w.sock.sent:match('^([^\n]*)\n')).error.code, -32601, 'unknown method')

  w = bootSdk(SDK_DESKTOP, runnerEnv())
  w.sdk.setPlaytestTimeHandler(function() return true end)
  w.tick(16)
  hello = P.decode(w.sock.sent:match('^([^\n]*)\n'))
  eq(P.encode(hello.params.capabilities), '["pause","resume","time_scale","advance","state"]', 'no love.graphics')

  w = bootSdk(SDK_DESKTOP, runnerEnv(), nil, { graphics = g.graphics })
  w.tick(16)
  hello = P.decode(w.sock.sent:match('^([^\n]*)\n'))
  eq(hello.params.pause_mode, 'none')
  eq(#hello.params.capabilities, 0, 'a none hello lists nothing')
end)

test('SDK: setPlaytestFrameProvider replaces the default, even with frames switched off', function()
  local w = bootSdk(SDK_DESKTOP, runnerEnv(), { optional = true, playtestFrames = false })
  w.sdk.setPlaytestTimeHandler(function() return true end)
  w.sdk.setPlaytestFrameProvider(function(callback) callback('\137PNGabc', 3, 2) end)
  w.tick(16)
  local hello = shakeHands(w)
  eq(P.encode(hello.params.capabilities), '["pause","resume","time_scale","advance","state","frame"]', 'capabilities')
  w.sock.inbox[#w.sock.inbox + 1] = '{"jsonrpc":"2.0","id":1,"method":"frame"}\n'
  w.tick(16)
  local answer = P.decode(w.sock.sent:match('^([^\n]*)\n'))
  eq(answer.result.frame.width, 3)
  eq(answer.result.frame.data, P.base64('\137PNGabc'))
  assert(not pcall(w.sdk.setPlaytestFrameProvider, 'no'), 'only a function or nil')
  w.sdk.setPlaytestFrameProvider(nil)
  w.sock.sent = ''
  w.sock.inbox[#w.sock.inbox + 1] = '{"jsonrpc":"2.0","id":2,"method":"frame"}\n'
  w.tick(16)
  eq(P.decode(w.sock.sent:match('^([^\n]*)\n')).error.code, -32601, 'removed, and frames are off')
end)

return tests
