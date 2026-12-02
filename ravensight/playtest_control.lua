-- ravensight/playtest_control.lua: the playtest pause hook, game side.
--
-- A playtest runner (the local CLI today) can freeze the game's clock
-- between its decisions, slow it down, or run it for an exact stretch of
-- game time. The contract is the platform's
-- docs/playtest/PAUSE_HOOK_CONTRACT.md (v1); spec/pause-hook-vectors.json is
-- the shared conformance file, kept byte identical to the platform's copy.
--
-- Off unless the runner's three variables are set (RAVENSIGHT_PLAYTEST_CONTROL,
-- _TOKEN and _RUN_ID), on a desktop build, and the game has not switched it
-- off. A player's build never has them, so it never opens a socket.
--
-- This engine has no global game clock the SDK could stop, so the hook is a
-- value: the game multiplies its own dt by the scale the SDK reports (0 while
-- paused) and registers a handler to say it does. Without a handler the hello
-- says pause_mode "none" with no capabilities and the runner plays the game
-- in real time.
--
-- The nonce in the control string is the HMAC key of a mutual handshake. It
-- never crosses the socket and is never logged or written anywhere.
--
-- This file needs nothing from the engine: the caller passes the socket
-- library, the clock, the random source and HMAC. The same file ships in the
-- LÖVE and Defold SDKs. MIT licensed.

local M = {}

M.PROTOCOL = 1
M.MAX_LINE_BYTES = 65536
M.CONNECT_ATTEMPTS = 40
M.CONNECT_INTERVAL_MS = 250
M.TIMEOUT_DEFAULT = 30000
M.TIMEOUT_MIN = 1000
M.TIMEOUT_MAX = 300000
M.ADVANCE_MIN = 1
M.ADVANCE_MAX = 10000
M.GUARD_EXTRA_MS = 5000
M.CAPABILITIES = { 'pause', 'resume', 'time_scale', 'advance', 'state' }

-- ------------------------------------------------------------------- JSON
-- A small strict JSON reader and writer of its own, so an object and an
-- array stay distinct (an empty one too) and nothing lenient slips through.

local OBJECT = { __name = 'object' }
local ARRAY = { __name = 'array' }
M.NULL = setmetatable({}, { __tostring = function() return 'null' end })
M.EMPTY_ARRAY = setmetatable({}, ARRAY)

function M.isObject(v) return type(v) == 'table' and getmetatable(v) == OBJECT end
function M.isArray(v) return type(v) == 'table' and getmetatable(v) == ARRAY end
local isObject = M.isObject

--- True when `s` is well formed UTF-8 (no overlongs, no surrogates).
function M.validUtf8(s)
  local i, n = 1, #s
  while i <= n do
    local c = s:byte(i)
    if c < 0x80 then
      i = i + 1
    else
      local need, min
      if c >= 0xC2 and c <= 0xDF then need, min = 1, 0x80
      elseif c >= 0xE0 and c <= 0xEF then need, min = 2, 0x800
      elseif c >= 0xF0 and c <= 0xF4 then need, min = 3, 0x10000
      else return false end
      if i + need > n then return false end
      local cp = c % (2 ^ (6 - need))
      for k = 1, need do
        local b = s:byte(i + k)
        if b < 0x80 or b > 0xBF then return false end
        cp = cp * 64 + (b - 0x80)
      end
      if cp < min or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then return false end
      i = i + need + 1
    end
  end
  return true
end

local function utf8char(cp)
  if cp < 0x80 then return string.char(cp) end
  if cp < 0x800 then return string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64) end
  if cp < 0x10000 then
    return string.char(0xE0 + math.floor(cp / 4096), 0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
  end
  return string.char(0xF0 + math.floor(cp / 262144), 0x80 + math.floor(cp / 4096) % 64,
    0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
end

local MAX_DEPTH = 32
local ESC = { ['"'] = '"', ['\\'] = '\\', ['/'] = '/', b = '\b', f = '\f', n = '\n', r = '\r', t = '\t' }

local function skip(s, i)
  local _, e = s:find('^[ \t\r\n]*', i)
  return e + 1
end

local readValue

local function readString(s, i)
  -- s:sub(i, i) is the opening quote
  local out = {}
  i = i + 1
  while true do
    local c = s:sub(i, i)
    if c == '' then return nil end
    if c == '"' then return table.concat(out), i + 1 end
    if c == '\\' then
      local e = s:sub(i + 1, i + 1)
      if ESC[e] then
        out[#out + 1] = ESC[e]
        i = i + 2
      elseif e == 'u' then
        local hex = s:sub(i + 2, i + 5)
        if not hex:match('^%x%x%x%x$') then return nil end
        local cp = tonumber(hex, 16)
        i = i + 6
        if cp >= 0xD800 and cp <= 0xDBFF then
          local low = s:sub(i, i + 5)
          if not low:match('^\\u[dD][c-fC-F]%x%x$') then return nil end
          cp = 0x10000 + (cp - 0xD800) * 1024 + (tonumber(low:sub(3), 16) - 0xDC00)
          i = i + 6
        elseif cp >= 0xDC00 and cp <= 0xDFFF then
          return nil
        end
        out[#out + 1] = utf8char(cp)
      else
        return nil
      end
    elseif c:byte() < 0x20 then
      return nil
    else
      local j = s:find('["\\%c]', i)
      if not j then return nil end
      out[#out + 1] = s:sub(i, j - 1)
      i = j
    end
  end
end

readValue = function(s, i, depth)
  if depth > MAX_DEPTH then return nil end
  i = skip(s, i)
  local c = s:sub(i, i)
  if c == '{' then
    local obj = setmetatable({}, OBJECT)
    i = skip(s, i + 1)
    if s:sub(i, i) == '}' then return obj, i + 1 end
    while true do
      if s:sub(i, i) ~= '"' then return nil end
      local key
      key, i = readString(s, i)
      if not key then return nil end
      i = skip(s, i)
      if s:sub(i, i) ~= ':' then return nil end
      local value
      value, i = readValue(s, i + 1, depth + 1)
      if value == nil then return nil end
      obj[key] = value
      i = skip(s, i)
      local sep = s:sub(i, i)
      if sep == '}' then return obj, i + 1 end
      if sep ~= ',' then return nil end
      i = skip(s, i + 1)
    end
  elseif c == '[' then
    local arr = setmetatable({}, ARRAY)
    i = skip(s, i + 1)
    if s:sub(i, i) == ']' then return arr, i + 1 end
    while true do
      local value
      value, i = readValue(s, i, depth + 1)
      if value == nil then return nil end
      arr[#arr + 1] = value
      i = skip(s, i)
      local sep = s:sub(i, i)
      if sep == ']' then return arr, i + 1 end
      if sep ~= ',' then return nil end
      i = i + 1
    end
  elseif c == '"' then
    return readString(s, i)
  elseif s:sub(i, i + 3) == 'true' then return true, i + 4
  elseif s:sub(i, i + 4) == 'false' then return false, i + 5
  elseif s:sub(i, i + 3) == 'null' then return M.NULL, i + 4
  else
    -- JSON's number grammar exactly: no leading zero, no bare dot, no hex.
    local num = s:match('^-?%d[%d%.eE+-]*', i)
    if not num then return nil end
    local int, rest = num:match('^(-?%d+)(.*)$')
    if int:match('^-?0%d') then return nil end
    if rest ~= '' and not (rest:match('^%.%d+$') or rest:match('^[eE][-+]?%d+$')
      or rest:match('^%.%d+[eE][-+]?%d+$')) then return nil end
    local n = tonumber(num)
    if not n then return nil end
    return n, i + #num
  end
end

--- Decodes one JSON text. Returns the value (objects and arrays tagged,
--- null as M.NULL), or nil when it is not exactly one well formed value.
function M.decode(s)
  if type(s) ~= 'string' then return nil end
  local ok, value, i = pcall(readValue, s, 1, 0)
  if not ok or value == nil then return nil end
  if skip(s, i) <= #s then return nil end
  return value
end

local function encodeString(s)
  return '"' .. s:gsub('[%c"\\]', function(c)
    if c == '"' then return '\\"' elseif c == '\\' then return '\\\\' elseif c == '\n' then return '\\n' end
    return string.format('\\u%04x', c:byte())
  end) .. '"'
end

local encode

-- A number never goes out as NaN or infinity (null instead), and a fraction
-- is written in the fewest digits that read back as the same number, so
-- 0.577 is "0.577" and not "0.57699999999999996".
local function encodeNumber(v)
  if v ~= v or v == math.huge or v == -math.huge then return 'null' end
  if v % 1 == 0 and v >= -2 ^ 53 and v <= 2 ^ 53 then return string.format('%d', v) end
  for digits = 15, 16 do
    local s = string.format('%.' .. digits .. 'g', v)
    if tonumber(s) == v then return s end
  end
  return string.format('%.17g', v)
end

encode = function(v)
  local kind = type(v)
  if v == nil or v == M.NULL then return 'null' end
  if kind == 'boolean' then return tostring(v) end
  if kind == 'number' then return encodeNumber(v) end
  if kind == 'string' then return encodeString(v) end
  if kind == 'table' then
    if getmetatable(v) == ARRAY or (getmetatable(v) ~= OBJECT and v[1] ~= nil) then
      local out = {}
      for k = 1, #v do out[k] = encode(v[k]) end
      return '[' .. table.concat(out, ',') .. ']'
    end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = tostring(k) end
    table.sort(keys)
    local out = {}
    for k, key in ipairs(keys) do out[k] = encodeString(key) .. ':' .. encode(v[key]) end
    return '{' .. table.concat(out, ',') .. '}'
  end
  return 'null'
end
M.encode = encode

-- ------------------------------------------------------- control string

local function hex64(v) return type(v) == 'string' and #v == 64 and v:match('^[0-9a-f]+$') ~= nil end
M.isHex64 = hex64

--- Parses RAVENSIGHT_PLAYTEST_CONTROL with the contract's exact rule:
--- ^tcp://127\.0\.0\.1:([1-9][0-9]{0,4})/([0-9a-f]{64})$ on the whole value,
--- the port at most 65535. Returns port, nonce or nil.
function M.parseControl(value)
  if type(value) ~= 'string' then return nil end
  local port, nonce = value:match('^tcp://127%.0%.0%.1:([1-9]%d?%d?%d?%d?)/([0-9a-f]+)$')
  if not port or #nonce ~= 64 then return nil end
  -- Lua's $ anchors at the true end, so a trailing newline already fails;
  -- the length check below keeps any other byte out.
  if #value ~= #'tcp://127.0.0.1:' + #port + 1 + 64 then return nil end
  local n = tonumber(port)
  if not n or n < 1 or n > 65535 then return nil end
  return n, nonce
end

--- The contract's activation rule, checked once at startup. `getenv` reads
--- one variable; `desktop` is true on Windows, macOS and Linux only.
function M.shouldActivate(getenv, desktop, switchedOff)
  if switchedOff or not desktop then return false end
  local token, runId = getenv('RAVENSIGHT_PLAYTEST_TOKEN'), getenv('RAVENSIGHT_PLAYTEST_RUN_ID')
  if type(token) ~= 'string' or token == '' or type(runId) ~= 'string' or runId == '' then return false end
  return M.parseControl(getenv('RAVENSIGHT_PLAYTEST_CONTROL')) ~= nil
end

--- What the hello says about time (contract section 3, `hello_modes` in the
--- vectors). `engineClock` is true when the SDK can stop the engine's own
--- clock (never in the code first SDKs that ship this file), `hooked` when
--- the game registered a handler, `stops` what it declared about unscaled
--- time. Returns pause_mode, unscaled_time, capabilities. Without a clock or
--- a handler nothing would stop, so the hello says "none", "unknown" and no
--- capabilities, whatever the game declared.
function M.helloMode(engineClock, hooked, stops)
  if hooked then return 'callback', stops and 'stops' or 'keeps_running', M.CAPABILITIES end
  if engineClock then return 'engine', 'keeps_running', M.CAPABILITIES end
  return 'none', 'unknown', M.EMPTY_ARRAY
end

-- ------------------------------------------------------------ the 3D view

-- The 3D view (contract section 9): a game that registers a view provider
-- can answer a state request's {"view3d": true} with its camera, player
-- body and level bounds, in metres with Y up. The runner that launched the
-- game reads it on the same machine; it is never sent anywhere else.
M.VIEW3D = { MAX_BYTES = 4096, MAX_NAME_CHARS = 64, MAX_ABS = 1000000, MIN_DIRECTION = 0.000001, DECIMALS = 3 }

--- The hello's capabilities with the 3D view and game frames offered
--- (vectors view3d.hello and frame.hello): "view3d" after the others when the
--- game can answer it, then "frame" last when it can send frames, never for
--- a pause_mode "none" hello, which lists nothing.
function M.helloCapabilities(pauseMode, capabilities, view3d, frame)
  if pauseMode == 'none' or not (view3d or frame) then return capabilities end
  local out = setmetatable({}, ARRAY)
  for k = 1, #capabilities do out[k] = capabilities[k] end
  if view3d then out[#out + 1] = 'view3d' end
  if frame then out[#out + 1] = 'frame' end
  return out
end

-- Rounded to 3 decimals, half away from zero, never -0.
local function round3(v)
  local r = math.floor(math.abs(v) * 1000 + 0.5) / 1000
  if v < 0 then r = -r end
  if r == 0 then r = 0 end
  return r
end

-- A name without control characters (below U+0020, and U+007F), cut to 64
-- characters (code points, not bytes). Text that is not UTF-8 keeps only its
-- ASCII, so the answer stays valid JSON.
local function cleanName(value)
  if type(value) == 'number' then value = tostring(value) end
  if type(value) ~= 'string' then return '' end
  local s = value:gsub('[%z\1-\31\127]', '')
  if not M.validUtf8(s) then s = s:gsub('[\128-\255]', '') end
  local count, i, n = 0, 1, #s
  while i <= n do
    local c = s:byte(i)
    if c < 0x80 or c >= 0xC0 then
      count = count + 1
      if count > M.VIEW3D.MAX_NAME_CHARS then return s:sub(1, i - 1) end
    end
    i = i + 1
  end
  return s
end

--- What an SDK sends for the view its game gave (contract section 9, "What
--- an SDK sends"; vectors view3d.encode). `raw` is a table with the wire's
--- keys (vectors as {x, y, z}). Returns the view to send, or nil when there
--- is none to send: no camera, a number that is not finite or above a
--- million in size, a vector that is not three numbers, a direction too
--- short to scale, or more than 4,096 bytes of JSON.
function M.encodeView3d(raw)
  if type(raw) ~= 'table' or type(raw.camera) ~= 'table' then return nil end
  local L = M.VIEW3D
  local bad = false
  local function vec(v)
    if type(v) ~= 'table' or v[4] ~= nil then bad = true return { 0, 0, 0 } end
    local out = {}
    for k = 1, 3 do
      local n = v[k]
      if type(n) ~= 'number' or n ~= n or math.abs(n) > L.MAX_ABS then bad = true return { 0, 0, 0 } end
      out[k] = n
    end
    return out
  end
  local function rounded(v)
    local x = vec(v)
    return setmetatable({ round3(x[1]), round3(x[2]), round3(x[3]) }, ARRAY)
  end
  local function unit(v)
    local x = vec(v)
    local length = math.sqrt(x[1] * x[1] + x[2] * x[2] + x[3] * x[3])
    if bad or not (length >= L.MIN_DIRECTION) then bad = true return M.EMPTY_ARRAY end
    return setmetatable({ round3(x[1] / length), round3(x[2] / length), round3(x[3] / length) }, ARRAY)
  end
  local c = raw.camera
  local camera = setmetatable({ position = rounded(c.position), forward = unit(c.forward), up = unit(c.up),
    obstructed = c.obstructed == true }, OBJECT)
  if camera.obstructed then
    local by = cleanName(c.obstructed_by)
    if by ~= '' then camera.obstructed_by = by end
  end
  local out = setmetatable({ camera = camera }, OBJECT)
  if type(raw.player) == 'table' then
    local p = raw.player
    local name = cleanName(p.name)
    if name == '' then name = 'player' end
    out.player = setmetatable({ name = name, position = rounded(p.position), velocity = rounded(p.velocity),
      grounded = p.grounded == true, against_wall = p.against_wall == true }, OBJECT)
  end
  if type(raw.world) == 'table' then
    local min, max = rounded(raw.world.min), rounded(raw.world.max)
    if min[1] <= max[1] and min[2] <= max[2] and min[3] <= max[3] then
      out.world = setmetatable({ min = min, max = max }, OBJECT)
    end
  end
  out.game_paused = raw.game_paused == true
  if bad then return nil end
  if #encode(out) > L.MAX_BYTES then return nil end
  return out
end

--- The view3d of a state answer: the provider's view encoded, or M.NULL
--- when it has none, raises an error or gives a view that cannot be sent.
function M.readView3d(provider)
  local fine, raw = pcall(provider)
  if not fine or raw == nil then return M.NULL end
  local encoded, view = pcall(M.encodeView3d, raw)
  if not encoded or view == nil then return M.NULL end
  return view
end

-- ----------------------------------------------------------- game frames

-- Game frames (contract section 11): a game with a frame provider sends the
-- runner that launched it a PNG of what it draws, in base64 chunks, so the
-- runner needs no screen capture of its own. Only that runner reads it, on
-- this machine; nothing is sent anywhere else.
M.FRAME = { CHUNK_BYTES = 36864, MAX_BYTES = 16777216, MAX_SIDE = 16384, CAPTURE_GUARD_MS = 2000 }

local B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
local B64CHAR = {}
for k = 0, 63 do B64CHAR[k] = B64:sub(k + 1, k + 1) end

--- Standard base64 (RFC 4648: "+" and "/", padded with "="), in plain Lua.
--- An SDK may use a faster one from its engine instead (core.base64).
function M.base64(s)
  local out, n = {}, #s
  local full = n - n % 3
  for i = 1, full, 3 do
    local a, b, c = s:byte(i, i + 2)
    local v = a * 65536 + b * 256 + c
    out[#out + 1] = B64CHAR[math.floor(v / 262144)] .. B64CHAR[math.floor(v / 4096) % 64]
      .. B64CHAR[math.floor(v / 64) % 64] .. B64CHAR[v % 64]
  end
  local rest = n - full
  if rest == 1 then
    local v = s:byte(n) * 65536
    out[#out + 1] = B64CHAR[math.floor(v / 262144)] .. B64CHAR[math.floor(v / 4096) % 64] .. '=='
  elseif rest == 2 then
    local a, b = s:byte(n - 1, n)
    local v = a * 65536 + b * 256
    out[#out + 1] = B64CHAR[math.floor(v / 262144)] .. B64CHAR[math.floor(v / 4096) % 64]
      .. B64CHAR[math.floor(v / 64) % 64] .. '='
  end
  return table.concat(out)
end

-- ------------------------------------------------------------ handshake

local function hexToBytes(h)
  return (h:gsub('..', function(pair) return string.char(tonumber(pair, 16)) end))
end
local function bytesToHex(b)
  return (b:gsub('.', function(c) return string.format('%02x', c:byte()) end))
end
M.hexToBytes, M.bytesToHex = hexToBytes, bytesToHex

--- proof(label, challenge): HMAC-SHA256 keyed with the nonce's 32 bytes over
--- label .. "|" .. challenge, as 64 lower case hex characters. `hmacHex` is
--- the SDK's HMAC (key bytes, message) -> lower case hex.
function M.proof(hmacHex, nonce, label, challenge)
  return hmacHex(hexToBytes(nonce), label .. '|' .. challenge)
end

--- Constant time over two strings of equal length, after the shape check.
function M.sameHex(a, b)
  if not hex64(a) or not hex64(b) then return false end
  local diff = 0
  for k = 1, 64 do
    if a:byte(k) ~= b:byte(k) then diff = diff + 1 end
  end
  return diff == 0
end

--- The game's step 3 check of the runner's answer. Returns the game_proof
--- to send, or nil to close and resume.
function M.verifyRunnerAnswer(hmacHex, message, nonce, gameChallenge)
  if not isObject(message) or message.jsonrpc ~= '2.0' or message.id ~= 0 then return nil end
  local r = message.result
  if not isObject(r) or r.protocol ~= M.PROTOCOL then return nil end
  if not M.sameHex(r.runner_proof, M.proof(hmacHex, nonce, 'runner', gameChallenge)) then return nil end
  if not hex64(r.runner_challenge) or r.runner_challenge == gameChallenge then return nil end
  return M.proof(hmacHex, nonce, 'game', r.runner_challenge)
end

-- ------------------------------------------------------------- the core

--- An integral finite number, else nil. JSON numbers arrive as Lua numbers;
--- an integral float counts as an integer.
local function intOrNil(v)
  if type(v) ~= 'number' or v ~= v or v == math.huge or v == -math.huge then return nil end
  if math.floor(v) ~= v or math.abs(v) >= 9e15 then return nil end
  return v
end

--- The engine neutral state machine every SDK shares. `apply(scale)` is the
--- game's handler, called with the scale the game should run at (0 paused)
--- whenever it changes; false or an error refuses a runner's request. The
--- watchdog and a lost runner end a pause even when it refuses.
--- `core.viewProvider`, when set, is the game's 3D view provider: a function
--- returning the view (see M.encodeView3d) or nil for no view right now.
--- `core.frameProvider`, when set, is the game's frame provider (section 11):
--- fn(callback) takes the next frame the game draws and calls
--- callback(pngBytes, width, height), at once or later, or callback(nil)
--- for none. `core.base64`, when set, replaces the plain Lua encoder.
function M.newCore(initialScale, apply)
  initialScale = initialScale or 1
  local self = {
    paused = false, scale = initialScale, initialScale = initialScale,
    clockMs = 0, frames = 0, apply = apply,
  }
  local realNow, watchdogAt, timeoutMs, advance = 0, nil, M.TIMEOUT_DEFAULT, nil
  local capture, current, frameIds = nil, nil, 0  -- section 11
  local out = {}

  local function state()
    return setmetatable({ paused = self.paused, scale = self.scale, clock_ms = self.clockMs, frame = self.frames }, OBJECT)
  end
  local function err(id, code, message)
    if id == nil then id = M.NULL end
    return { jsonrpc = '2.0', id = id, error = { code = code, message = message } }
  end
  local function ok(id) return { jsonrpc = '2.0', id = id, result = state() } end
  local function arm(t) timeoutMs = t; watchdogAt = realNow + t end
  local function engineScale() return self.paused and 0 or self.scale end

  local function move(paused, scale)
    local target = paused and 0 or scale
    if self.apply and math.abs(target - engineScale()) > 1e-9 then
      local fine, accepted = pcall(self.apply, target)
      if not fine or accepted ~= true then return false end
    end
    self.paused, self.scale = paused, scale
    return true
  end

  local function timeoutParam(p, id)
    if p.timeout_ms == nil then return M.TIMEOUT_DEFAULT end
    local t = intOrNil(p.timeout_ms)
    if not t or t < M.TIMEOUT_MIN or t > M.TIMEOUT_MAX then return nil, err(id, -32602, 'timeout_ms out of range') end
    return t
  end

  function self.state() return state() end
  function self.engineScale() return engineScale() end
  function self.busy() return advance ~= nil or capture ~= nil end
  function self.take() local t = out; out = {}; return t end

  -- ------------------------------------------------ game frames (section 11)

  local function encode64(bytes)
    if type(self.base64) == 'function' then
      local fine, text = pcall(self.base64, bytes)
      if fine and type(text) == 'string' then return text end
    end
    return M.base64(bytes)
  end

  local function chunkOf(frame, offset)
    local last = math.min(offset + M.FRAME.CHUNK_BYTES, frame.bytes)
    return encode64(frame.png:sub(offset + 1, last))
  end

  -- A pause's watchdog counts again from now, as for state.
  local function rearm()
    if self.paused and watchdogAt ~= nil then arm(timeoutMs) end
  end

  -- The PNG the provider gave, checked against the limits, or nil.
  local function acceptFrame(png, width, height)
    local F = M.FRAME
    if type(png) ~= 'string' or #png < 1 or #png > F.MAX_BYTES then return nil end
    width, height = intOrNil(width), intOrNil(height)
    if not width or not height or width < 1 or height < 1 or width > F.MAX_SIDE or height > F.MAX_SIDE then
      return nil
    end
    return { png = png, width = width, height = height, bytes = #png }
  end

  -- Ends the capture in flight with the frame the provider gave (or none).
  -- A good one becomes the current frame; none changes nothing.
  local function finishCapture(png, width, height)
    local done = capture
    capture = nil
    rearm()
    local result = state()
    local fine, frame = pcall(acceptFrame, png, width, height)
    if fine and frame then
      frameIds = frameIds + 1
      frame.id = frameIds
      current = frame
      result.frame = setmetatable({ id = frame.id, width = frame.width, height = frame.height,
        bytes = frame.bytes, offset = 0, data = chunkOf(frame, 0) }, OBJECT)
    else
      result.frame = M.NULL
    end
    return { jsonrpc = '2.0', id = done.id, result = result }
  end

  local function frameRequest(id, p)
    if p.id == nil and p.offset == nil then
      -- Capture: deferred like advance until the provider hands its PNG back.
      rearm()
      local token = {}
      capture = { id = id, startReal = realNow, token = token }
      local inside, answer = true, nil
      local function deliver(png, width, height)
        -- A late or repeated callback (after the guard, a disconnect or a
        -- newer capture) finds another token, or none, and is ignored.
        if capture == nil or capture.token ~= token then return end
        local message = finishCapture(png, width, height)
        if inside then answer = message else out[#out + 1] = message end
      end
      local fine = pcall(self.frameProvider, deliver)
      inside = false
      if answer then return answer end
      if not fine and capture ~= nil and capture.token == token then return finishCapture(nil) end
      return nil
    end
    -- A chunk of the current frame.
    local n, offset = intOrNil(p.id), intOrNil(p.offset)
    if not n or not offset or not current or n ~= current.id or offset < 0 or offset >= current.bytes then
      return err(id, -32602, 'id and offset must name a chunk of the current frame')
    end
    rearm()
    local answer = ok(id)
    answer.result.frame = setmetatable({ id = current.id, offset = offset, data = chunkOf(current, offset) }, OBJECT)
    return answer
  end

  --- One request; returns the answer, or nil when it is deferred (advance
  --- answers from frame() once the game time has run, a frame capture once
  --- the provider hands its image back or the capture guard runs out).
  function self.handle(r)
    if not isObject(r) then return err(nil, -32600, 'invalid request') end
    local id = intOrNil(r.id)
    if id == nil or type(r.method) ~= 'string' then
      local raw = r.id
      if raw == nil then raw = M.NULL end
      return err(raw, -32600, 'invalid request')
    end
    local p = setmetatable({}, OBJECT)
    if r.params ~= nil then
      if not isObject(r.params) then return err(id, -32602, 'params must be an object') end
      p = r.params
    end
    local method = r.method
    if method == 'pause' then
      local t, bad = timeoutParam(p, id)
      if bad then return bad end
      if not move(true, self.scale) then return err(id, -32000, 'the game refused to pause') end
      arm(t)
      return ok(id)
    elseif method == 'resume' then
      if not move(false, self.scale) then return err(id, -32000, 'the game refused to resume') end
      watchdogAt = nil
      return ok(id)
    elseif method == 'time_scale' then
      local s = p.scale
      if type(s) ~= 'number' or s ~= s or s <= 0 or s > 1 then
        return err(id, -32602, 'scale must be above 0 and at most 1')
      end
      if not move(self.paused, s) then return err(id, -32000, 'the game refused the scale') end
      return ok(id)
    elseif method == 'advance' then
      local ms = intOrNil(p.ms)
      if not ms or ms < M.ADVANCE_MIN or ms > M.ADVANCE_MAX then return err(id, -32602, 'ms out of range') end
      local t, bad = timeoutParam(p, id)
      if bad then return bad end
      if not move(false, self.scale) then return err(id, -32000, 'the game refused to run') end
      watchdogAt = nil
      advance = { id = id, ms = ms, timeout = t, startClock = self.clockMs, startReal = realNow,
        guard = ms / self.scale + M.GUARD_EXTRA_MS }
      return nil
    elseif method == 'state' then
      if p.view3d ~= nil and type(p.view3d) ~= 'boolean' then
        return err(id, -32602, 'view3d must be true or false')
      end
      if self.paused and watchdogAt ~= nil then arm(timeoutMs) end
      local answer = ok(id)
      -- The 3D view (section 9): only from a game with a view provider. A
      -- provider that fails answers null; the request still answers.
      if p.view3d == true and type(self.viewProvider) == 'function' then
        answer.result.view3d = M.readView3d(self.viewProvider)
      end
      return answer
    elseif method == 'frame' and type(self.frameProvider) == 'function' then
      return frameRequest(id, p)
    end
    return err(id, -32601, 'unknown method')
  end

  local function finishAdvance(cutShort)
    local done = advance
    advance = nil
    move(true, self.scale)
    arm(done.timeout)
    local result = state()
    result.advanced_ms = self.clockMs - done.startClock
    if cutShort then result.cut_short = true end
    out[#out + 1] = { jsonrpc = '2.0', id = done.id, result = result }
  end

  --- One engine frame: real milliseconds, and the game milliseconds run
  --- (worked out from the scale when nil).
  function self.frame(realMs, scaledMs)
    realNow = realNow + realMs
    self.frames = self.frames + 1
    if scaledMs ~= nil then self.clockMs = self.clockMs + scaledMs
    elseif not self.paused then self.clockMs = self.clockMs + realMs * self.scale end
    if capture and realNow - capture.startReal >= M.FRAME.CAPTURE_GUARD_MS then
      -- No image within the capture guard: the request answers null.
      out[#out + 1] = finishCapture(nil)
    end
    if advance then
      if self.clockMs - advance.startClock >= advance.ms then finishAdvance(false)
      elseif realNow - advance.startReal >= advance.guard then finishAdvance(true) end
    elseif self.paused and watchdogAt ~= nil and realNow >= watchdogAt then
      -- A pause always ends (section 4, rule 1): the handler is asked once
      -- for the running scale, and whatever it answers the clock runs again.
      -- The runner learns whether the game's own code refused.
      local refused = not move(false, self.scale)
      if refused then self.paused = false end
      watchdogAt = nil
      out[#out + 1] = { jsonrpc = '2.0', method = 'auto_resumed',
        params = { reason = 'timeout', clock_ms = self.clockMs, handler_refused = refused } }
    end
  end

  --- The runner is gone: the game's own clock comes back at the scale it
  --- started with, whatever the handler answers (section 4, rule 2).
  function self.disconnect()
    advance = nil
    capture, current = nil, nil
    watchdogAt = nil
    if not move(false, self.initialScale) then
      self.paused, self.scale = false, self.initialScale
    end
  end

  return self
end

-- ---------------------------------------------------------- the channel

--- The game's end of the channel. Options:
---   port, nonce      from the control string
---   core             a core from M.newCore
---   hello            function() -> the hello params besides protocol,
---                    game_challenge and the clock (run_id, sdk, ...)
---   hmacHex          function(keyBytes, message) -> lower case hex
---   randomBytes      function(n) -> n cryptographically random bytes
---   connect          function() -> a non-blocking TCP client already asked
---                    to connect to 127.0.0.1:port, or nil, err
---   connected        function(sock) -> true (connected), false (failed) or
---                    nil (still in progress)
--- Call tick(realMs) once a frame; it never blocks.
function M.newChannel(o)
  local self = { closed = false, authed = false, attempts = 0 }
  local core = o.core
  local sock, pending, pendingSince = nil, false, 0
  local realNow, nextAttempt = 0, 0
  local inbuf, outbuf = '', ''
  local gameChallenge, helloSent = nil, false
  local queue = {}

  local function close()
    if self.closed then return end
    self.closed = true
    if sock then pcall(sock.close, sock) end
    sock = nil
    queue = {}
    inbuf, outbuf = '', ''
    core.disconnect()
  end
  self.close = close

  local function send(message)
    outbuf = outbuf .. (type(message) == 'string' and message or encode(message)) .. '\n'
  end

  local function flush()
    while sock and #outbuf > 0 do
      local last, e, partial = sock:send(outbuf)
      local sent = last or partial or 0
      if sent > 0 then outbuf = outbuf:sub(sent + 1) end
      if not last then
        if e ~= 'timeout' then close() end
        return
      end
    end
  end

  local function sayHello()
    gameChallenge = bytesToHex(o.randomBytes(32))
    local params = o.hello()
    params.protocol = M.PROTOCOL
    params.game_challenge = gameChallenge
    params.clock_ms = core.clockMs
    params.frame = core.frames
    send({ jsonrpc = '2.0', id = 0, method = 'hello', params = params })
    helloSent = true
  end

  local function onLine(line)
    if #line > M.MAX_LINE_BYTES or not M.validUtf8(line) then close() return end
    local message = M.decode(line)
    if not isObject(message) then close() return end
    if not self.authed then
      local proof = M.verifyRunnerAnswer(o.hmacHex, message, o.nonce, gameChallenge)
      if not proof then close() return end
      send({ jsonrpc = '2.0', method = 'hello_proof', params = { game_proof = proof } })
      self.authed = true
      return
    end
    queue[#queue + 1] = message
  end

  local function read()
    while sock do
      local data, e, partial = sock:receive(8192)
      local chunk = data or partial
      if chunk and #chunk > 0 then inbuf = inbuf .. chunk end
      while not self.closed do
        local nl = inbuf:find('\n', 1, true)
        if not nl then break end
        local line = inbuf:sub(1, nl - 1)
        inbuf = inbuf:sub(nl + 1)
        onLine(line)
      end
      if self.closed then return end
      if #inbuf > M.MAX_LINE_BYTES then close() return end
      if not data then
        if e ~= 'timeout' then close() end
        return
      end
    end
  end

  --- Feeds one received line as if it came off the socket (tests).
  self.receiveLine = function(line) onLine(line) end
  self.takeSent = function() local t = outbuf; outbuf = ''; return t end
  self.gameChallenge = function() return gameChallenge end
  self.startForTest = function() sayHello() end

  function self.tick(realMs)
    if self.closed then return end
    realNow = realNow + realMs
    if not sock then
      if self.attempts >= M.CONNECT_ATTEMPTS then close() return end
      if realNow < nextAttempt then return end
      self.attempts = self.attempts + 1
      nextAttempt = realNow + M.CONNECT_INTERVAL_MS
      local s = o.connect()
      if not s then return end
      sock, pending, pendingSince = s, true, realNow
    end
    if pending then
      local state = o.connected(sock)
      if state == nil and realNow - pendingSince < M.CONNECT_INTERVAL_MS then return end
      if state ~= true then
        pcall(sock.close, sock)
        sock, pending = nil, false
        if self.attempts >= M.CONNECT_ATTEMPTS then close() end
        return
      end
      pending = false
      sayHello()
    end
    read()
    if self.closed then return end
    core.frame(realMs)
    if self.authed then
      for _, message in ipairs(core.take()) do send(message) end
      while #queue > 0 and not core.busy() do
        local answer = core.handle(table.remove(queue, 1))
        if answer then send(answer) end
      end
    end
    flush()
  end

  return self
end

-- ----------------------------------------------------------- LuaSocket

--- connect/connected for LuaSocket (`socket` is the library table).
function M.luaSocketTransport(socket, port)
  return {
    connect = function()
      local s = socket.tcp()
      if not s then return nil end
      s:settimeout(0)
      local fine, e = s:connect('127.0.0.1', port)
      if not fine and e ~= 'timeout' and e ~= 'Operation already in progress' then
        s:close()
        return nil
      end
      return s
    end,
    connected = function(s)
      local _, writable = socket.select(nil, { s }, 0)
      if not writable or not writable[1] then return nil end
      return s:getpeername() ~= nil
    end,
  }
end

return M
