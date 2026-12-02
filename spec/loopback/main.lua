-- The pause hook over a real loopback socket, inside LÖVE (which ships
-- LuaSocket): a small runner in this process listens on 127.0.0.1, the
-- SDK's channel connects to it through ravensight/playtest_control.lua's
-- LuaSocket transport, and the two run the mutual handshake, a pause, an
-- advance, the watchdog and a dropped runner. Prints PASS or FAIL lines
-- and quits with 0 when everything passed. No network beyond loopback.

local root = love.filesystem.getSource():gsub('/spec/loopback/?$', '')
package.path = root .. '/?.lua;' .. root .. '/?/init.lua;' .. package.path

local socket = require('socket')
local P = require('ravensight.playtest_control')
local Hmac = require('ravensight.hmac')
local function hmacHex(k, m) return Hmac.hex(k, m) end

local failures = 0
local function check(ok, what)
  print((ok and 'PASS ' or 'FAIL ') .. what)
  if not ok then failures = failures + 1 end
end

local function randomHex(n)
  local f = assert(io.open('/dev/urandom', 'rb'))
  local b = f:read(n)
  f:close()
  return P.bytesToHex(b)
end

local nonce = randomHex(32)
local server = assert(socket.bind('127.0.0.1', 0))
server:settimeout(0)
local _, port = server:getsockname()
port = tonumber(port)

local handlerScales = {}
local core = P.newCore(1, function(s) handlerScales[#handlerScales + 1] = s return true end)
local transport = P.luaSocketTransport(socket, port)
local channel = P.newChannel({
  port = port, nonce = nonce, core = core, hmacHex = hmacHex,
  randomBytes = function(n) return P.hexToBytes(randomHex(n)) end,
  connect = transport.connect, connected = transport.connected,
  hello = function()
    local mode, unscaled, capabilities = P.helloMode(false, true, false)
    return { run_id = 'run_loop', sdk = 'love', sdk_version = 'test', engine = 'LOVE',
      capabilities = capabilities, pause_mode = mode, unscaled_time = unscaled }
  end,
})

-- The runner, as a coroutine fed by love.update.
local client, inbuf = nil, ''
local function readLine()
  while true do
    local nl = inbuf:find('\n', 1, true)
    if nl then
      local line = inbuf:sub(1, nl - 1)
      inbuf = inbuf:sub(nl + 1)
      return line
    end
    local data, err, partial = client:receive(4096)
    local chunk = data or partial
    if chunk and #chunk > 0 then inbuf = inbuf .. chunk end
    if err == 'closed' then return nil end
    if not data then coroutine.yield() end
  end
end
local function sendLine(t) assert(client:send(P.encode(t) .. '\n')) end
local nextId = 0
local function request(method, params)
  nextId = nextId + 1
  sendLine({ jsonrpc = '2.0', id = nextId, method = method, params = params })
  while true do
    local m = P.decode(readLine())
    if m.id == nextId then return m end
  end
end
local function waitMs(ms)
  local untilT = love.timer.getTime() + ms / 1000
  while love.timer.getTime() < untilT do coroutine.yield() end
end

local runner = coroutine.create(function()
  while not client do
    client = server:accept()
    if not client then coroutine.yield() end
  end
  client:settimeout(0)
  local helloLine = readLine()
  check(not helloLine:find(nonce, 1, true), 'the hello does not carry the nonce')
  local hello = P.decode(helloLine)
  check(hello.method == 'hello' and hello.id == 0 and hello.params.run_id == 'run_loop', 'hello received')
  local gc = hello.params.game_challenge
  check(P.isHex64(gc), 'a well formed game challenge')
  local rc = randomHex(32)
  sendLine({ jsonrpc = '2.0', id = 0, result = { protocol = 1, runner_proof = P.proof(hmacHex, nonce, 'runner', gc), runner_challenge = rc } })
  local proofLine = readLine()
  local proof = P.decode(proofLine)
  check(proof.method == 'hello_proof' and P.sameHex(proof.params.game_proof, P.proof(hmacHex, nonce, 'game', rc)), 'the game proved the nonce')
  check(not proofLine:find(nonce, 1, true), 'the proof does not carry the nonce')

  local a = request('pause')
  check(a.result and a.result.paused == true, 'pause answered')
  local clockAtPause = a.result.clock_ms
  waitMs(300)
  local s = request('state')
  check(s.result.paused and math.abs(s.result.clock_ms - clockAtPause) < 1e-9, 'the clock stood still while paused')
  local adv = request('advance', { ms = 200 })
  check(adv.result.paused and adv.result.advanced_ms >= 200 and not adv.result.cut_short, 'advance ran 200 ms of game time and paused')
  local short = request('pause', { timeout_ms = 1000 })
  check(short.result.paused, 'paused with a 1 s watchdog')
  local note
  repeat note = P.decode(readLine()) until note.method
  check(note.method == 'auto_resumed' and note.params.reason == 'timeout', 'the watchdog resumed the game and said so')
  check(note.params.handler_refused == false, 'the handler accepted the resume')
  check(core.engineScale() == 1, 'running after the watchdog')
  request('pause')
  check(core.engineScale() == 0, 'paused again')
  client:close()
  waitMs(100)
  check(channel.closed and core.engineScale() == 1, 'a dropped runner resumes the game for good')
  check(handlerScales[#handlerScales] == 1, 'the handler heard the resume')
end)

local deadline
function love.load() deadline = love.timer.getTime() + 15 end

function love.update()
  local now = love.timer.getTime()
  local realMs = (now - (love._lastTick or now)) * 1000
  love._lastTick = now
  channel.tick(realMs)
  if coroutine.status(runner) ~= 'dead' then
    local ok, err = coroutine.resume(runner)
    if not ok then check(false, 'runner error: ' .. tostring(err)) end
  end
  if coroutine.status(runner) == 'dead' or now > deadline then
    if coroutine.status(runner) ~= 'dead' then check(false, 'finished within 15 seconds') end
    print(string.format('loopback: %d failed', failures))
    love.event.quit(failures == 0 and 0 or 1)
  end
end
