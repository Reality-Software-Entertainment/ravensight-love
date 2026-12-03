-- Sampled positions for Level heatmaps: ravensight/core.lua with a fake
-- clock and network, and ravensight/init.lua against a fake `love`.

local Core = require('ravensight.core')
local json = require('ravensight.json')

local function eq(a, b, msg) assert(a == b, (msg or '') .. ' expected ' .. tostring(b) .. ', got ' .. tostring(a)) end

-- A fake world: a clock the test moves, a network the test answers, and
-- plain table storage. Config requests are answered 404 at once.
local function harness(opts)
  opts = opts or {}
  local h = { requests = {}, files = opts.files or {}, clock = 0, wall = 1800000000, logs = {}, hidden = false, sessions = 0 }
  h.core = Core.new({
    apiUrl = 'https://api.test',
    ingestKey = 'gt_live_k',
    log = function(level, message) table.insert(h.logs, level .. ' ' .. message) end,
    send = function(req, cb)
      if req.url:find('/ingest/config?', 1, true) then cb(404, '{}', {}) return end
      table.insert(h.requests, { req = req, cb = cb })
    end,
    now = function() return h.clock end,
    time = function() return h.wall end,
    storage = {
      read = function(n) return h.files[n] end,
      write = function(n, t) h.files[n] = t end,
      remove = function(n) h.files[n] = nil end,
    },
    randomHex = function(n) return string.rep('ab', n) end,
    consent = opts.consent,
    random = function() return 1 end,
    isHidden = function() return h.hidden end,
  })
  h.sent = {}
  --- Answers the oldest request after checking where it went.
  function h.answer(path, status, body)
    local r = table.remove(h.requests, 1)
    assert(r, 'expected a request to ' .. path .. ', but none was sent')
    assert(r.req.url:sub(-#path) == path, 'expected ' .. path .. ', got ' .. r.req.url)
    if path == '/api/v1/track/batch' then
      for _, e in ipairs(json.decode(r.req.body).events) do table.insert(h.sent, e) end
    end
    r.cb(status, body and json.encode(body) or '', {})
    return r.req
  end
  --- Answers everything open: batches accepted, a session (with `session`
  --- merged in, a fresh token each time).
  function h.drain(session)
    while #h.requests > 0 do
      local url = h.requests[1].req.url
      if url:find('/track/batch$') then
        h.answer('/api/v1/track/batch', 202)
      elseif url:find('/session$') then
        h.sessions = h.sessions + 1
        local body = { token = 'ses_' .. h.sessions, expiresIn = 86400 }
        for k, v in pairs(session or {}) do body[k] = v end
        h.answer('/api/v1/session', 201, body)
      elseif url:find('/settings$') then
        h.answer('/api/v1/settings', 200, { trackingEnabled = true })
      else
        error('unexpected request ' .. url)
      end
    end
  end
  --- Boots with the settings answer and the session answer giving `seconds`
  --- (no field when nil), then delivers game_started.
  function h.boot(seconds)
    local field = seconds ~= nil and { intervalSeconds = seconds } or nil
    h.core:start()
    h.answer('/api/v1/settings', 200, { trackingEnabled = true, positionSampling = field })
    h.drain({ positionSampling = field })
  end
  --- Moves the clock and runs the timers.
  function h.advance(seconds)
    h.clock = h.clock + seconds
    h.core:update()
  end
  --- Samples queued or sent so far, after answering everything open.
  function h.samples()
    h.core:flush()
    h.drain(h.nextSession)
    local n = 0
    for _, e in ipairs(h.sent) do if e.event == 'rs_position' then n = n + 1 end end
    for _, e in ipairs(h.core.pending) do if e.event == 'rs_position' then n = n + 1 end end
    return n
  end
  function h.warnings(pattern)
    local n = 0
    for _, line in ipairs(h.logs) do if line:find(pattern, 1, true) then n = n + 1 end end
    return n
  end
  return h
end

local function here() return 3.5, -2, 'cave_2' end

return {
  { 'positions are off by default: no interval, no getter call, no sample', function()
    local h = harness()
    h.boot(nil)
    local calls = 0
    assert(h.core:samplePositions(function() calls = calls + 1 return here() end))
    eq(h.core.positionSampling.intervalSeconds, 0)
    eq(h.core:isSamplingPositions(), false)
    for _ = 1, 30 do h.advance(2) end
    eq(calls, 0, 'getter never called')
    eq(h.samples(), 0)
    eq(Core.MAX_POSITION_SAMPLES, 3600)
  end },

  { 'the session answer turns sampling on, one sample per interval', function()
    local h = harness()
    h.core:start()
    h.answer('/api/v1/settings', 200, { trackingEnabled = true })
    h.drain({ positionSampling = { intervalSeconds = 5 } })
    eq(h.core.positionSampling.intervalSeconds, 5, 'from the session answer')
    h.core:samplePositions(here)
    eq(h.core:isSamplingPositions(), true)
    h.advance(4)
    eq(h.samples(), 0, 'nothing before the first interval')
    h.advance(1)
    eq(h.samples(), 1)
    h.advance(5); h.advance(5)
    eq(h.samples(), 3)
    h.advance(60)
    eq(h.samples(), 4, 'a long frame sends one, never a burst')
  end },

  { 'the event name and data are exactly rs_position with rs_kind, rs_x, rs_y and level', function()
    local h = harness()
    h.boot(2)
    h.core:samplePositions(here)
    h.advance(2)
    h.core:samplePositions(function() return { x = 7, y = 8.25, level = 'yard' } end)
    h.advance(2)
    h.samples()
    local got = {}
    for _, e in ipairs(h.sent) do if e.event == 'rs_position' then got[#got + 1] = e.data end end
    eq(#got, 2)
    local keys = 0
    for k in pairs(got[1]) do keys = keys + 1; assert(({ rs_kind = 1, rs_x = 1, rs_y = 1, level = 1, rs_event_id = 1 })[k], 'unexpected key ' .. k) end
    eq(keys, 5, 'four fields and the event id')
    eq(got[1].rs_kind, 'position'); eq(got[1].rs_x, 3.5); eq(got[1].rs_y, -2); eq(got[1].level, 'cave_2')
    assert(type(got[1].rs_event_id) == 'string' and got[1].rs_event_id ~= '')
    eq(got[2].rs_x, 7); eq(got[2].rs_y, 8.25); eq(got[2].level, 'yard', 'the table form')
  end },

  { 'a changed settings answer restarts the timer, an unchanged one keeps it, 0 stops it', function()
    local h = harness()
    h.boot(10)
    h.core:samplePositions(here)
    h.advance(8)
    h.core:readPositionSampling({ positionSampling = { intervalSeconds = 5 } })
    eq(h.core.positionSampling.intervalSeconds, 5)
    h.advance(4)
    eq(h.samples(), 0, 'the old 10 second tick does not fire')
    h.advance(1)
    eq(h.samples(), 1, 'first sample 5 seconds after the change')
    h.advance(3)
    h.core:readPositionSampling({ positionSampling = { intervalSeconds = 5 } })
    h.advance(2)
    eq(h.samples(), 2, 'an unchanged interval keeps the schedule')
    h.core:readPositionSampling({ positionSampling = { intervalSeconds = 0 } })
    eq(h.core:isSamplingPositions(), false, '0 stops')
    for _ = 1, 10 do h.advance(5) end
    eq(h.samples(), 2)
    h.core:readPositionSampling({ positionSampling = { intervalSeconds = 2 } })
    h.advance(2)
    eq(h.samples(), 3, 'on again without a new samplePositions call')
    h.core:readPositionSampling({})
    eq(h.core:isSamplingPositions(), false, 'an answer without the field is off')
  end },

  { 'the settings check answer is read too', function()
    local h = harness()
    h.core:start()
    h.answer('/api/v1/settings', 200, { trackingEnabled = true, positionSampling = { intervalSeconds = 30 } })
    eq(h.core.positionSampling.intervalSeconds, 30)
  end },

  { '1, other numbers and other shapes are off', function()
    local h = harness()
    h.boot(nil)
    h.core:samplePositions(here)
    for _, bad in ipairs({ 1, 0, 3, 5.5, -5, 120, '5', true }) do
      h.core:readPositionSampling({ positionSampling = { intervalSeconds = bad } })
      eq(h.core.positionSampling.intervalSeconds, 0, 'interval ' .. tostring(bad) .. ' is off')
    end
    h.core:readPositionSampling({ positionSampling = 5 })
    eq(h.core.positionSampling.intervalSeconds, 0, 'a bare number is off')
    h.core:readPositionSampling({ positionSampling = { intervalSeconds = 1 } })
    for _ = 1, 10 do h.advance(1) end
    eq(h.samples(), 0, 'one a second is never sampled')
  end },

  { 'at most 3,600 samples a session, and a new session starts over', function()
    local h = harness()
    h.boot(2)
    h.nextSession = { positionSampling = { intervalSeconds = 2 } }
    h.core:samplePositions(here)
    for i = 1, Core.MAX_POSITION_SAMPLES + 25 do
      h.advance(2)
      if i % 50 == 0 then h.drain(h.nextSession) end
    end
    eq(h.samples(), Core.MAX_POSITION_SAMPLES, 'capped')
    -- A new session opens (the old one is dropped, the next send opens one).
    h.core:dropSession()
    h.core:track('next_level')
    h.drain(h.nextSession)
    local before = h.samples()
    h.advance(2); h.advance(2)
    eq(h.samples() - before, 2, 'the count starts over in a new session')
  end },

  { 'nothing without consent, and an opt-out stops the samples', function()
    local h = harness({ consent = 'opt_in' })
    h.core:start()
    h.core:samplePositions(here)
    h.core:readPositionSampling({ positionSampling = { intervalSeconds = 2 } })
    for _ = 1, 10 do h.advance(2) end
    eq(#h.core.pending, 0, 'nothing queued before the yes')
    eq(#h.requests, 0, 'nothing sent before the yes')
    local on = harness()
    on.boot(2)
    on.core:samplePositions(here)
    on.advance(2)
    eq(on.samples(), 1)
    on.core:setTrackingEnabled(false)
    for _ = 1, 5 do on.advance(2) end
    eq(#on.core.pending, 0, 'nothing after the opt-out')
  end },

  { 'nothing while tracking is off: the kill switch and a refused key', function()
    local h = harness()
    h.boot(2)
    h.core:samplePositions(here)
    h.core:onServerTrackingDisabled()
    for _ = 1, 5 do h.advance(2) end
    eq(#h.core.pending, 0, 'kill switch')
    local k = harness()
    k.boot(2)
    k.core:samplePositions(here)
    k.core:onKeyRefused(401, '{}')
    for _ = 1, 5 do k.advance(2) end
    eq(#k.core.pending, 0, 'refused key')
  end },

  { 'nothing while the window is hidden, sampling again once shown', function()
    local h = harness()
    h.boot(2)
    h.core:samplePositions(here)
    h.hidden = true
    for _ = 1, 5 do h.advance(2) end
    eq(h.samples(), 0)
    h.hidden = false
    h.advance(2)
    eq(h.samples(), 1)
  end },

  { 'a nil position sends nothing and warns nothing; a non-function getter is refused', function()
    local h = harness()
    h.boot(2)
    local ok, why = h.core:samplePositions(nil)
    eq(ok, false); eq(why, 'not_a_function')
    eq(select(2, h.core:samplePositions('here')), 'not_a_function')
    eq(h.core:isSamplingPositions(), false)
    h.core:samplePositions(function() return nil end)
    for _ = 1, 5 do h.advance(2) end
    eq(h.samples(), 0)
    eq(h.warnings('samplePositions'), 0)
    -- A callable table is a getter too.
    assert(h.core:samplePositions(setmetatable({}, { __call = function() return 1, 2, 'a' end })))
    h.advance(2)
    eq(h.samples(), 1)
  end },

  { 'a getter that raises an error sends nothing, warns once and never throws', function()
    local h = harness()
    h.boot(2)
    h.core:samplePositions(function() error('player is gone') end)
    for _ = 1, 5 do h.advance(2) end
    eq(h.samples(), 0)
    eq(h.warnings('raised an error'), 1, 'one warning')
    eq(h.core:isSamplingPositions(), true, 'the timer keeps going')
    h.core:samplePositions(here)
    h.advance(2)
    eq(h.samples(), 1, 'a working getter afterwards is sampled')
  end },

  { 'a bad shape sends nothing and warns once', function()
    local h = harness()
    h.boot(2)
    local bads = {
      function() return 1, 2 end,
      function() return 1, 2, '' end,
      function() return 1, 2, 7 end,
      function() return 0 / 0, 2, 'a' end,
      function() return 1, math.huge, 'a' end,
      function() return '1', 2, 'a' end,
      function() return { x = 1, y = 2 } end,
      function() return { x = 1, y = -math.huge, level = 'a' } end,
      function() return setmetatable({}, { __index = function() error('no') end }) end,
      function() return true end,
    }
    for _, fn in ipairs(bads) do
      h.core:samplePositions(fn)
      h.advance(2)
    end
    eq(h.samples(), 0)
    eq(h.warnings('must return'), 1, 'one warning')
  end },

  { 'stop stops, and so does the quit', function()
    local h = harness()
    h.boot(2)
    h.core:samplePositions(here)
    h.advance(2)
    h.core:stopSamplingPositions()
    eq(h.core:isSamplingPositions(), false)
    for _ = 1, 5 do h.advance(2) end
    eq(h.samples(), 1)
    h.core:samplePositions(here)
    eq(h.core:isSamplingPositions(), true)
    h.core:beginQuit()
    h.drain()
    eq(h.core.quitReady, true)
    eq(h.core:isSamplingPositions(), false, 'the quit stops sampling')
    local before = h.samples()
    for _ = 1, 5 do h.advance(2) end
    eq(h.samples(), before, 'nothing after the quit')
  end },

  { 'the public API: not started, no key, web, and a minimised window', function()
    for name in pairs(package.loaded) do
      if name == 'ravensight' or name:match('^ravensight%.') then package.loaded[name] = nil end
    end
    local realPrint = print
    local files, lines, minimized = {}, {}, false
    _G.print = function(line) table.insert(lines, line) end
    _G.love = {
      system = { getOS = function() return 'OS X' end },
      filesystem = {
        getInfo = function(n) return files[n] and {} or nil end,
        read = function(n) return files[n] end,
        write = function(n, t) files[n] = t end,
        remove = function(n) files[n] = nil end,
      },
      timer = { getTime = function() return 0 end },
      window = { isMinimized = function() return minimized end },
    }
    local ok, err = pcall(function()
      local sdk = require('ravensight')
      eq(select(2, sdk.samplePositions(here)), 'not_started', 'before init')
      eq(sdk.isSamplingPositions(), false)
      sdk.stopSamplingPositions()
      sdk.init({ ingestKey = '', optional = true })
      eq(select(2, sdk.samplePositions(here)), 'not_started', 'no key')

      for name in pairs(package.loaded) do
        if name == 'ravensight' or name:match('^ravensight%.') then package.loaded[name] = nil end
      end
      local web = require('ravensight')
      web.init({ transport = 'web' })
      local okWeb, why = web.samplePositions(here)
      eq(okWeb, false); eq(why, 'not_on_web')

      for name in pairs(package.loaded) do
        if name == 'ravensight' or name:match('^ravensight%.') then package.loaded[name] = nil end
      end
      local clock = 0
      love.timer.getTime = function() return clock end
      package.loaded['ravensight.transport'] = { select = function()
        return { name = 'fake', request = function(req)
          if req.url:find('/settings$') then return 200, '{"trackingEnabled":true,"positionSampling":{"intervalSeconds":2}}', {} end
          if req.url:find('/session$') then return 201, '{"token":"ses","expiresIn":3600,"positionSampling":{"intervalSeconds":2}}', {} end
          if req.url:find('/ingest/config', 1, true) then return 404, '{}', {} end
          return 202, '{}', {}
        end }
      end }
      local desk = require('ravensight')
      desk.init({ ingestKey = 'gt_live_k', synchronous = true })
      for _ = 1, 3 do desk.update(0) end
      local tracked = {}
      desk.on('event_tracked', function(name, data) if name == 'rs_position' then tracked[#tracked + 1] = data end end)
      assert(desk.samplePositions(here))
      eq(desk.isSamplingPositions(), true)
      clock = 2; desk.update(0)
      eq(#tracked, 1, 'sampled through the public API')
      eq(tracked[1].rs_kind, 'position'); eq(tracked[1].level, 'cave_2')
      minimized = true
      clock = 4; desk.update(0)
      clock = 6; desk.update(0)
      eq(#tracked, 1, 'nothing while the window is minimised')
      minimized = false
      clock = 8; desk.update(0)
      eq(#tracked, 2, 'sampling again once restored')
      desk.stopSamplingPositions()
      eq(desk.isSamplingPositions(), false)
      eq(sdk.VERSION, '0.10.0')
    end)
    _G.print = realPrint
    _G.love = nil
    package.loaded['ravensight.transport'] = nil
    if not ok then error(err, 0) end
  end },
}
