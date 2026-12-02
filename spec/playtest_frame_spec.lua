-- Game frames of the playtest pause hook (contract section 11) against the
-- `frame` section of spec/pause-hook-vectors.json: the limits, the hello
-- rows, every request row with its delivery rule, and base64. The `runner`
-- rows are the runner's and are not run here. The same file runs in the
-- LÖVE and Defold SDKs, whose ravensight/playtest_control.lua is one file.

local P = require('ravensight.playtest_control')
local Hmac = require('ravensight.hmac')

local function readVectors()
  -- Inside the Defold engine the specs run from the configured repository root.
  local sys = rawget(_G, 'sys')
  local root = '.'
  if sys and sys.get_config_string then
    local ok, value = pcall(sys.get_config_string, 'ravensight_test.root', '.')
    if ok and value ~= '' then root = value end
  end
  local f = assert(io.open(root .. '/spec/pause-hook-vectors.json', 'rb'))
  local text = f:read('*a')
  f:close()
  return assert(P.decode(text), 'vectors decode')
end
local V = readVectors()
local F = V.frame

local function eq(a, b, msg)
  assert(a == b, (msg or '') .. ': expected ' .. tostring(b) .. ', got ' .. tostring(a))
end

local function subset(got, want, msg)
  assert(type(got) == 'table', (msg or '') .. ': not a table')
  for k, v in pairs(want) do
    if type(v) == 'number' then
      assert(type(got[k]) == 'number' and math.abs(got[k] - v) < 1e-6, msg .. ' ' .. k .. ': ' .. tostring(got[k]))
    else
      eq(got[k], v, msg .. ' ' .. k)
    end
  end
end

local B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
local function unbase64(s)
  assert(#s % 4 == 0, 'base64 length')
  local out = {}
  for i = 1, #s, 4 do
    local v, pad = 0, 0
    for k = 0, 3 do
      local c = s:sub(i + k, i + k)
      local n = B64:find(c, 1, true)
      if c == '=' then pad = pad + 1 n = 1 else assert(n, 'base64 character ' .. c) end
      v = v * 64 + (n - 1)
    end
    local bytes = string.char(math.floor(v / 65536) % 256, math.floor(v / 256) % 256, v % 256)
    out[#out + 1] = bytes:sub(1, 3 - pad)
  end
  return table.concat(out)
end

local function hex(b) return (b:gsub('.', function(c) return string.format('%02x', c:byte()) end)) end
local function sha256hex(b) return hex(Hmac.sha256(b)) end

--- The vectors' image: byte i is (i * 7 + 3) mod 256.
local function imageBytes(length)
  local t = {}
  for i = 0, length - 1 do t[#t + 1] = string.char((i * 7 + 3) % 256) end
  return table.concat(t)
end

--- A fresh core for one request row, with the row's provider and delivery.
--- Returns the core and a function that runs one engine frame of 16 ms and
--- then hands back any image the provider is holding for after the frame.
local function rowCore(row)
  local core = P.newCore(1)
  if row.start == 'paused' then
    assert(core.handle(P.decode('{"jsonrpc":"2.0","id":1000,"method":"pause"}')).result.paused)
  end
  local held = {}
  local image = row.image
  if row.provider == 'image' then
    local png = imageBytes(image.length)
    core.frameProvider = function(callback)
      if row.delivery == 'immediate' then callback(png, image.width, image.height)
      else held[#held + 1] = function() callback(png, image.width, image.height) end end
    end
  elseif row.provider == 'nothing' then
    core.frameProvider = function(callback)
      if row.delivery == 'immediate' then callback(nil) else held[#held + 1] = function() callback(nil) end end
    end
  elseif row.provider == 'throws' then
    core.frameProvider = function() error('no screen') end
  elseif row.provider == 'never' then
    core.frameProvider = function() end
  else
    assert(row.provider == 'none', 'unknown provider ' .. tostring(row.provider))
  end
  local function engineFrame()
    core.frame(16)
    local due = held
    held = {}
    for _, give in ipairs(due) do give() end
  end
  return core, engineFrame
end

--- Sends one request through the wire's JSON and waits for its answer the
--- way the vectors say: frames of 16 ms, at most 2,100 ms.
local function ask(core, engineFrame, request, id)
  local message = { jsonrpc = '2.0', id = id, method = request.method }
  if request.params ~= nil then message.params = request.params end
  local answer = core.handle(P.decode(P.encode(message)))
  local waited = 0
  while not answer do
    assert(core.busy(), 'a deferred request keeps the core busy')
    assert(waited < 2100, 'no answer within 2,100 ms')
    engineFrame()
    waited = waited + 16
    for _, m in ipairs(core.take()) do
      if m.id == id then answer = m end
    end
  end
  assert(not core.busy(), 'answered, so no longer busy')
  return P.decode(P.encode(answer)), waited
end

local function checkFrame(got, want, msg, isChunk)
  if want == P.NULL then
    eq(got, P.NULL, msg .. ' frame null')
    return
  end
  assert(P.isObject(got), msg .. ': frame is an object')
  for k, v in pairs(want) do
    if k ~= 'chunk_length' and k ~= 'chunk_sha256' then eq(got[k], v, msg .. ' frame.' .. k) end
  end
  for _, k in ipairs({ 'width', 'height', 'bytes' }) do
    if isChunk then assert(got[k] == nil, msg .. ': a chunk carries no ' .. k)
    else assert(type(got[k]) == 'number', msg .. ': a capture carries ' .. k) end
  end
  local data = unbase64(got.data)
  eq(P.base64(data), got.data, msg .. ' canonical base64')
  eq(#data, want.chunk_length, msg .. ' chunk length')
  eq(sha256hex(data), want.chunk_sha256, msg .. ' chunk sha256')
end

local tests = {}
local function test(name, fn) tests[#tests + 1] = { name, fn } end

test('frame: the limits match the module', function()
  eq(P.FRAME.CHUNK_BYTES, F.limits.chunk_bytes, 'chunk_bytes')
  eq(P.FRAME.MAX_BYTES, F.limits.max_bytes, 'max_bytes')
  eq(P.FRAME.MAX_SIDE, F.limits.max_side, 'max_side')
  eq(P.FRAME.CAPTURE_GUARD_MS, F.limits.capture_guard_ms, 'capture_guard_ms')
end)

test('frame: every hello row lists what the vectors say', function()
  for _, c in ipairs(F.hello) do
    local mode, _, capabilities = P.helloMode(c.engine_clock, c.handler, false)
    capabilities = P.helloCapabilities(mode, capabilities, c.view3d, c.frame)
    eq(P.encode(capabilities), P.encode(c.expect.capabilities), c.name)
  end
  assert(#F.hello >= 5, 'hello rows')
end)

test('frame: base64 matches every vector', function()
  for _, row in ipairs(F.base64) do
    eq(P.base64(P.hexToBytes(row.bytes_hex)), row.base64, row.bytes_hex)
  end
  -- and every length mod 3 round trips through the decoder
  for n = 0, 70 do
    local s = imageBytes(n)
    eq(unbase64(P.base64(s)), s, 'length ' .. n)
  end
end)

test('frame: every request row answers as the vectors say', function()
  for _, row in ipairs(F.requests) do
    local core, engineFrame = rowCore(row)
    for n, step in ipairs(row.steps) do
      local msg = row.name .. ' step ' .. n
      local before = core.state()
      local answer = ask(core, engineFrame, step.request, n)
      eq(answer.id, n, msg .. ' id')
      if step.expect.error then
        assert(answer.error, msg .. ': expected an error')
        eq(answer.error.code, step.expect.error, msg .. ' code')
        local after = core.state()
        eq(after.paused, before.paused, msg .. ' paused unchanged')
        eq(after.scale, before.scale, msg .. ' scale unchanged')
      else
        assert(answer.result, msg .. ': expected a result')
        if step.expect.result then subset(answer.result, step.expect.result, msg) end
        checkFrame(answer.result.frame, step.expect.frame, msg, step.request.params ~= nil)
        eq(answer.result.paused, before.paused, msg .. ' paused unchanged')
        eq(answer.result.scale, before.scale, msg .. ' scale unchanged')
      end
    end
  end
  assert(#F.requests >= 13, 'request rows')
end)

test('frame: a capture while paused runs no game time', function()
  local core = P.newCore(1)
  core.handle(P.decode('{"jsonrpc":"2.0","id":1,"method":"pause"}'))
  local give
  core.frameProvider = function(cb) give = cb end
  assert(core.handle(P.decode('{"jsonrpc":"2.0","id":2,"method":"frame"}')) == nil, 'deferred')
  for _ = 1, 5 do core.frame(16) end
  give(imageBytes(10), 2, 2)
  local answers = core.take()
  eq(#answers, 1, 'one answer')
  eq(answers[1].result.clock_ms, 0, 'clock stood still')
  eq(answers[1].result.frame.id, 1, 'id')
end)

test('frame: a late callback after the guard is ignored, and the next capture is id 1', function()
  local core = P.newCore(1)
  local give
  core.frameProvider = function(cb) give = cb end
  assert(core.handle(P.decode('{"jsonrpc":"2.0","id":1,"method":"frame"}')) == nil, 'deferred')
  core.frame(1999)
  eq(#core.take(), 0, 'not yet')
  assert(core.busy(), 'still waiting')
  core.frame(1)
  local answers = core.take()
  eq(#answers, 1, 'the guard answers')
  eq(answers[1].result.frame, P.NULL, 'null')
  assert(not core.busy(), 'free again')
  give(imageBytes(10), 2, 2)  -- too late: nothing happens
  give(imageBytes(10), 2, 2)
  eq(#core.take(), 0, 'nothing sent for the late image')
  assert(not core.busy(), 'still free')
  local chunk = core.handle(P.decode('{"jsonrpc":"2.0","id":2,"method":"frame","params":{"id":1,"offset":0}}'))
  eq(chunk.error.code, -32602, 'the late image never became the current frame')
  -- the next capture works and counts from 1
  core.frameProvider = function(cb) cb(imageBytes(10), 2, 2) end
  local answer = core.handle(P.decode('{"jsonrpc":"2.0","id":3,"method":"frame"}'))
  eq(answer.result.frame.id, 1, 'first frame')
end)

test('frame: a callback from an older capture never answers a newer one', function()
  local core = P.newCore(1)
  local gives = {}
  core.frameProvider = function(cb) gives[#gives + 1] = cb end
  core.handle(P.decode('{"jsonrpc":"2.0","id":1,"method":"frame"}'))
  core.frame(2000)
  core.take()
  core.handle(P.decode('{"jsonrpc":"2.0","id":2,"method":"frame"}'))
  gives[1](imageBytes(5), 1, 1)
  eq(#core.take(), 0, 'the old callback is ignored')
  gives[2](imageBytes(7), 1, 1)
  local answers = core.take()
  eq(#answers, 1, 'one answer')
  eq(answers[1].id, 2, 'for the newer request')
  eq(answers[1].result.frame.bytes, 7, 'its image')
  gives[2](imageBytes(9), 1, 1)
  eq(#core.take(), 0, 'a second call of the same callback is ignored')
end)

test('frame: a late callback after a disconnect is ignored', function()
  local core = P.newCore(1)
  local give
  core.frameProvider = function(cb) give = cb end
  core.handle(P.decode('{"jsonrpc":"2.0","id":1,"method":"pause"}'))
  core.handle(P.decode('{"jsonrpc":"2.0","id":2,"method":"frame"}'))
  core.disconnect()
  assert(not core.busy(), 'nothing held after a disconnect')
  eq(core.state().paused, false, 'resumed')
  local fine = pcall(give, imageBytes(10), 2, 2)
  assert(fine, 'no error')
  eq(#core.take(), 0, 'nothing queued')
end)

test('frame: a provider that throws after keeping the callback answers null once', function()
  local core = P.newCore(1)
  local give
  core.frameProvider = function(cb) give = cb error('later') end
  local answer = core.handle(P.decode('{"jsonrpc":"2.0","id":1,"method":"frame"}'))
  eq(answer.result.frame, P.NULL, 'null')
  give(imageBytes(10), 2, 2)
  eq(#core.take(), 0, 'ignored')
end)

test('frame: odd images from the provider answer null and keep the current frame', function()
  local core = P.newCore(1)
  core.frameProvider = function(cb) cb(imageBytes(10), 2, 2) end
  eq(core.handle(P.decode('{"jsonrpc":"2.0","id":1,"method":"frame"}')).result.frame.id, 1, 'first')
  local odd = {
    { 42, 2, 2 }, { imageBytes(10), 2.5, 2 }, { imageBytes(10), 2, '2' }, { imageBytes(10), nil, 2 },
    { imageBytes(10), 2, 16385 }, { imageBytes(10), -1, 2 }, { '', 2, 2 },
  }
  for n, o in ipairs(odd) do
    core.frameProvider = function(cb) cb(o[1], o[2], o[3]) end
    local answer = core.handle(P.decode('{"jsonrpc":"2.0","id":' .. (n + 1) .. ',"method":"frame"}'))
    eq(answer.result.frame, P.NULL, 'odd ' .. n)
  end
  local chunk = core.handle(P.decode('{"jsonrpc":"2.0","id":99,"method":"frame","params":{"id":1,"offset":0}}'))
  eq(chunk.result.frame.id, 1, 'the first frame is still current')
  core.frameProvider = function(cb) cb(imageBytes(10), 2, 2) end
  eq(core.handle(P.decode('{"jsonrpc":"2.0","id":100,"method":"frame"}')).result.frame.id, 2, 'ids count good captures')
end)

test('frame: capture and chunks re-arm the watchdog while paused', function()
  local core = P.newCore(1)
  core.frameProvider = function(cb) cb(imageBytes(100), 4, 3) end
  core.handle(P.decode('{"jsonrpc":"2.0","id":1,"method":"pause","params":{"timeout_ms":1000}}'))
  core.frame(900)
  core.handle(P.decode('{"jsonrpc":"2.0","id":2,"method":"frame"}'))
  core.frame(900)
  eq(core.state().paused, true, 'capture re-armed it')
  core.handle(P.decode('{"jsonrpc":"2.0","id":3,"method":"frame","params":{"id":1,"offset":50}}'))
  core.frame(900)
  eq(core.state().paused, true, 'a chunk re-armed it')
  eq(#core.take(), 0, 'no auto_resumed yet')
  core.frame(200)
  eq(core.state().paused, false, 'the watchdog still ends it')
  -- and a frame request while running arms nothing
  core.handle(P.decode('{"jsonrpc":"2.0","id":4,"method":"frame"}'))
  core.frame(5000)
  eq(core.state().paused, false, 'still running')
end)

test('frame: an injected base64 encoder is used, and a failing one falls back', function()
  local core = P.newCore(1)
  core.frameProvider = function(cb) cb('foo', 1, 1) end
  core.base64 = function() return 'injected' end
  eq(core.handle(P.decode('{"jsonrpc":"2.0","id":1,"method":"frame"}')).result.frame.data, 'injected', 'used')
  core.base64 = function() error('broken') end
  eq(core.handle(P.decode('{"jsonrpc":"2.0","id":2,"method":"frame"}')).result.frame.data, 'Zm9v', 'fallback')
end)

return tests
