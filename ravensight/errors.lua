-- ravensight/errors.lua: automatic error capture, with no LÖVE calls in it.
--
-- Builds the error event for a captured error, scrubbed and cut on the device,
-- holds the trail (the last 20 lines the game printed), and enforces the caps
-- that bound spend on the device:
--
--   * 30 captures per launch, 3 per dedupe key (type, message template and
--     first in-app frame), 10 trails, and a token bucket of 6 a minute
--   * over a cap the capture is dropped silently
--
-- The trail is in memory only, never written to disk and never sent on its
-- own; it is attached to a capture only when the game's trail switch is on.
--
-- The scrub follows the platform's rules (contract version 8), step for
-- step, so text scrubbed here comes through the server's own scrub
-- unchanged. Each rule is a small scanner over bytes that starts only where
-- its run starts, so the scrub is linear in the text:
--
--   1. a URL loses its query, its fragment and any user:password@ (up to
--      the last @), with version 7's scheme rule
--   2. Bearer tokens, JWT-shaped strings and gt_ keys become [token]
--   3. an email address becomes [email] (after the long runs, each
--      address glued right after an [email] becomes [email] too)
--   4. /Users/<name>, /home/<name>, C:\Users\<name> and
--      C:\Documents and Settings\<name> become ~ (the whole name)
--   5. IPv4 and IPv6 addresses become [ip], short forms included (::1,
--      fe80::1; ::ffff:1.2.3.4 after the long runs)
--   6. a run of 32 or more characters from [A-Za-z0-9+/=_-] becomes
--      [token] unless it is a name in a call or member place, or a path
--      with evidence (a leading / or a real file extension) whose pieces
--      are words
--   7. last, the userinfo and then the query and fragment after every ://,
--      where the scheme is the whole word before :// (ASCII letters,
--      digits, _ + . - and every character outside ASCII but white space),
--      possibly empty,
--      so these passes only ever remove more
--
-- Every other boundary is ASCII, as on the server. White space is the
-- server's \s set, decoded from UTF-8.
--
-- MIT licensed, part of ravensight-love.

local Errors = {}
Errors.__index = Errors

Errors.MAX_CAPTURES = 30
Errors.MAX_PER_KEY = 3
Errors.MAX_TRAILS = 10
Errors.BUCKET_SIZE = 6
Errors.BUCKET_SECONDS = 60
Errors.TRAIL_LINES = 20
Errors.TRAIL_LINE_CHARS = 120
Errors.TRAIL_CHARS = 1500
Errors.MESSAGE_CHARS = 200
Errors.STACK_CHARS = 2000
Errors.TYPE_CHARS = 100
Errors.PENDING_MAX_AGE = 30 * 86400 -- seconds a saved crash may wait to be sent

--- Keeps at most `max` bytes, never ending inside a UTF-8 character.
local function cut(value, max)
  if type(value) ~= 'string' or #value <= max then return value end
  local stop = max
  while stop > 0 do
    local b = value:byte(stop + 1)
    if b and b >= 0x80 and b < 0xC0 then stop = stop - 1 else break end
  end
  return value:sub(1, stop)
end
Errors.cut = cut

-- ------------------------------------------------------------------- scrub

local byte, sub = string.byte, string.sub

local function isDigit(b) return b ~= nil and b >= 48 and b <= 57 end
local function isUpper(b) return b ~= nil and b >= 65 and b <= 90 end
local function isLower(b) return b ~= nil and b >= 97 and b <= 122 end
local function isAlpha(b) return isUpper(b) or isLower(b) end
local function isAlnum(b) return isAlpha(b) or isDigit(b) end
--- An ASCII regular expression word character: [A-Za-z0-9_].
local function isWord(b) return isAlnum(b) or b == 95 end
local function isHex(b) return isDigit(b) or (b ~= nil and ((b >= 97 and b <= 102) or (b >= 65 and b <= 70))) end
local function lower(b) if isUpper(b) then return b + 32 end return b end

--- The byte length of the white space character at i, as the server's \s
--- reads it (ASCII spaces and the Unicode space separators), or 0.
local function spaceAt(s, i)
  local b = byte(s, i)
  if b == nil then return 0 end
  if b == 32 or (b >= 9 and b <= 13) then return 1 end
  if b < 0xC2 then return 0 end
  local b2, b3 = byte(s, i + 1, i + 2)
  if b == 0xC2 then return b2 == 0xA0 and 2 or 0 end
  if b == 0xE1 then return (b2 == 0x9A and b3 == 0x80) and 3 or 0 end
  if b == 0xE2 then
    if b2 == 0x80 and b3 ~= nil and ((b3 >= 0x80 and b3 <= 0x8A) or b3 == 0xA8 or b3 == 0xA9 or b3 == 0xAF) then return 3 end
    if b2 == 0x81 and b3 == 0x9F then return 3 end
    return 0
  end
  if b == 0xE3 then return (b2 == 0x80 and b3 == 0x80) and 3 or 0 end
  if b == 0xEF then return (b2 == 0xBB and b3 == 0xBF) and 3 or 0 end
  return 0
end

--- A word boundary before position i (i is a word character).
local function boundaryBefore(s, i) return not isWord(byte(s, i - 1)) end

--- Rewrites s with matcher(s, i) tried at every position from left to
--- right: matcher returns the end of a match (exclusive) and its
--- replacement, or nil. Scanning resumes after a match, as a global
--- replace does.
--- A matcher that finds nothing may return nil, nil and a later position
--- where the scan goes on, when no start before it can match.
local function replaceAll(s, matcher)
  local out, i, n, last = {}, 1, #s, 1
  while i <= n do
    local stop, replacement, skip = matcher(s, i)
    if stop then
      out[#out + 1] = sub(s, last, i - 1)
      out[#out + 1] = replacement
      i, last = stop, stop
    elseif skip and skip > i then
      i = skip
    else
      i = i + 1
    end
  end
  out[#out + 1] = sub(s, last)
  return table.concat(out)
end

-- 1. URL, version 7's rule unchanged:
-- (?<![a-z0-9+.-])([a-z][a-z0-9+.-]*://)(?:[^\s/?#'"<>]*@)?([^\s?#'"<>]*)(?:[?#][^\s'"<>]*)?   (case-insensitive)
local function isSchemeChar(b) return isAlnum(b) or b == 43 or b == 46 or b == 45 end
local function isQuoteOrAngle(b) return b == 39 or b == 34 or b == 60 or b == 62 end

--- The end of [^\s?#'"<>]* from i (the kept host and path), and the end of
--- the optional [?#][^\s'"<>]* after it (the dropped query and fragment).
local function hostPathAndQuery(s, h)
  while spaceAt(s, h) == 0 do
    local b = byte(s, h)
    if b == nil or b == 63 or b == 35 or isQuoteOrAngle(b) then break end
    h = h + 1
  end
  local e = h
  local b = byte(s, e)
  if b == 63 or b == 35 then
    e = e + 1
    while spaceAt(s, e) == 0 do
      b = byte(s, e)
      if b == nil or isQuoteOrAngle(b) then break end
      e = e + 1
    end
  end
  return h, e
end

--- The position after the last @ of [^\s/?#'"<>]*@ from u, or nil.
local function userinfoEnd(s, u)
  local lastAt
  while spaceAt(s, u) == 0 do
    local b = byte(s, u)
    if b == nil or b == 47 or b == 63 or b == 35 or isQuoteOrAngle(b) then break end
    if b == 64 then lastAt = u end
    u = u + 1
  end
  return lastAt and lastAt + 1 or nil
end

local function urlMatch(s, i)
  if not isAlpha(byte(s, i)) or isSchemeChar(byte(s, i - 1)) then return nil end
  local j = i
  while isSchemeChar(byte(s, j)) do j = j + 1 end
  if sub(s, j, j + 2) ~= '://' then return nil end
  local scheme = sub(s, i, j + 2)
  local k = userinfoEnd(s, j + 3) or j + 3
  local h, e = hostPathAndQuery(s, k)
  return e, scheme .. sub(s, k, h - 1)
end

-- 7. The last URL passes (contract version 8), after the long runs, so they
-- only ever remove more than version 7 did. The scheme word is the whole run
-- of word characters before ://, from a word boundary, and may be empty;
-- word characters here are ASCII letters and digits, _ + . - and every
-- character outside ASCII that is not white space (the server's \s set).
--   (?<![A-Za-z0-9_+.\-\u0080-\uFFFF])([A-Za-z0-9_+.\-\u0080-\uFFFF]*:\/\/)[^\s/?#'"<>]*@
--   (?<![A-Za-z0-9_+.\-\u0080-\uFFFF])([A-Za-z0-9_+.\-\u0080-\uFFFF]*:\/\/)([^\s?#'"<>]*)(?:[?#][^\s'"<>]*)?
local function isAsciiUrlWord(b) return isWord(b) or b == 43 or b == 46 or b == 45 end
local function isContinuation(b) return b ~= nil and b >= 0x80 and b < 0xC0 end

--- True when the character ending at byte i-1 is a scheme word character.
local function urlWordBefore(s, i)
  local b = byte(s, i - 1)
  if b == nil then return false end
  if b < 0x80 then return isAsciiUrlWord(b) end
  local k = i - 1
  while k > 1 and k > i - 4 and isContinuation(byte(s, k)) do k = k - 1 end
  return spaceAt(s, k) == 0
end

--- The position after `word://` when a scheme word starts at i, or nil.
--- A start is never inside a character.
local function schemeWordEnd(s, i)
  if isContinuation(byte(s, i)) or urlWordBefore(s, i) then return nil end
  local j = i
  while true do
    local b = byte(s, j)
    if b == nil then break end
    if b < 0x80 then
      if not isAsciiUrlWord(b) then break end
    elseif not isContinuation(b) and spaceAt(s, j) > 0 then
      break
    end
    j = j + 1
  end
  if sub(s, j, j + 2) ~= '://' then return nil end
  return j + 3
end

--- Userinfo after every ://; the path is not consumed, so a URL nested in
--- another URL's path loses its userinfo too.
local function lastUserinfoMatch(s, i)
  local k = schemeWordEnd(s, i)
  if not k then return nil end
  local e = userinfoEnd(s, k)
  if not e then return nil end
  return e, sub(s, i, k - 1)
end

--- Query and fragment after every ://.
local function lastQueryMatch(s, i)
  local k = schemeWordEnd(s, i)
  if not k then return nil end
  local h, e = hostPathAndQuery(s, k)
  return e, sub(s, i, h - 1)
end

-- 2. \bBearer\s+[A-Za-z0-9\-._~+/]+=*   (case-insensitive)
local function isBearerChar(b) return isAlnum(b) or b == 45 or b == 46 or b == 95 or b == 126 or b == 43 or b == 47 end
local BEARER = { 98, 101, 97, 114, 101, 114 }
local function bearerMatch(s, i)
  if lower(byte(s, i)) ~= 98 or not boundaryBefore(s, i) then return nil end
  for k = 1, 6 do if lower(byte(s, i + k - 1)) ~= BEARER[k] then return nil end end
  local j = i + 6
  if spaceAt(s, j) == 0 then return nil end
  while spaceAt(s, j) > 0 do j = j + spaceAt(s, j) end
  if not isBearerChar(byte(s, j)) then return nil end
  while isBearerChar(byte(s, j)) do j = j + 1 end
  while byte(s, j) == 61 do j = j + 1 end
  return j, '[token]'
end

-- \beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*
-- A run like -eyJ-eyJ-eyJ... gives this a start every 4 bytes, and every
-- start in one [A-Za-z0-9_-] segment needs the same . segments after it, so
-- when a start fails the rest of its segment is skipped (contract version 8,
-- linear, the same output as version 7).
local function isB64Url(b) return isWord(b) or b == 45 end
local function jwtMatch(s, i)
  if sub(s, i, i + 2) ~= 'eyJ' or not boundaryBefore(s, i) then return nil end
  local j = i + 3
  while isB64Url(byte(s, j)) do j = j + 1 end
  local segmentEnd = j
  j = i + 3
  if not isB64Url(byte(s, j)) then return nil, nil, segmentEnd end
  while isB64Url(byte(s, j)) do j = j + 1 end
  if byte(s, j) ~= 46 or not isB64Url(byte(s, j + 1)) then return nil, nil, segmentEnd end
  j = j + 1
  while isB64Url(byte(s, j)) do j = j + 1 end
  if byte(s, j) ~= 46 then return nil, nil, segmentEnd end
  j = j + 1
  while isB64Url(byte(s, j)) do j = j + 1 end
  return j, '[token]'
end

-- \bgt_[A-Za-z0-9_]+
local function gtKeyMatch(s, i)
  if sub(s, i, i + 2) ~= 'gt_' or not boundaryBefore(s, i) or not isWord(byte(s, i + 3)) then return nil end
  local j = i + 3
  while isWord(byte(s, j)) do j = j + 1 end
  return j, '[token]'
end

-- 3. (?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}
local function isLocalChar(b) return isAlnum(b) or b == 46 or b == 95 or b == 37 or b == 43 or b == 45 end
local function isDomainChar(b) return isAlnum(b) or b == 46 or b == 45 end
--- The end of [A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,} anchored at i,
--- or nil.
local function emailAt(s, i)
  local at = i
  while isLocalChar(byte(s, at)) do at = at + 1 end
  if at == i or byte(s, at) ~= 64 then return nil end
  local d = at + 1
  while isDomainChar(byte(s, d)) do d = d + 1 end
  -- The rightmost dot with at least one domain character before it and
  -- at least two letters after it; the letters run as far as they go.
  for dot = d - 1, at + 2, -1 do
    if byte(s, dot) == 46 and isAlpha(byte(s, dot + 1)) and isAlpha(byte(s, dot + 2)) then
      local e = dot + 1
      while e < d and isAlpha(byte(s, e)) do e = e + 1 end
      return e
    end
  end
  return nil
end

local function emailMatch(s, i)
  if not isLocalChar(byte(s, i)) or isLocalChar(byte(s, i - 1)) then return nil end
  local e = emailAt(s, i)
  if not e then return nil end
  return e, '[email]'
end

-- 4. [A-Za-z]:[\\/](?:Users|Documents and Settings)[\\/][^/\\'"<>:\r\n]*   (case-insensitive)
--    \/(?:Users|home)\/[^/\\'"<>:\r\n]*
-- A home folder name may hold spaces, and may be empty; it stops at a
-- separator, a quote, `<`, `>`, `:` or a line break. No word boundary
-- before the drive letter: 1C:\Users\ann is a home too.
local function isSlash(b) return b == 47 or b == 92 end
local function homeNameEnd(s, j)
  while true do
    local b = byte(s, j)
    if b == nil or isSlash(b) or b == 39 or b == 34 or b == 60 or b == 62 or b == 58 or b == 13 or b == 10 then break end
    j = j + 1
  end
  return j
end
local function hasIgnoreCase(s, i, text)
  for k = 1, #text do
    if lower(byte(s, i + k - 1)) ~= lower(byte(text, k)) then return false end
  end
  return true
end
local function homeWindowsMatch(s, i)
  if not isAlpha(byte(s, i)) then return nil end
  if byte(s, i + 1) ~= 58 or not isSlash(byte(s, i + 2)) then return nil end
  for _, folder in ipairs({ 'users', 'documents and settings' }) do
    local after = i + 3 + #folder
    if hasIgnoreCase(s, i + 3, folder) and isSlash(byte(s, after)) then
      return homeNameEnd(s, after + 1), '~'
    end
  end
  return nil
end

local function homeUnixMatch(s, i)
  if byte(s, i) ~= 47 then return nil end
  local j
  if sub(s, i + 1, i + 6) == 'Users/' then j = i + 7
  elseif sub(s, i + 1, i + 5) == 'home/' then j = i + 6
  else return nil end
  return homeNameEnd(s, j), '~'
end

-- 5. \b(?:\d{1,3}\.){3}\d{1,3}\b
local function ipv4Match(s, i)
  if not isDigit(byte(s, i)) or not boundaryBefore(s, i) then return nil end
  local j = i
  for group = 1, 4 do
    local start = j
    while isDigit(byte(s, j)) do j = j + 1 end
    local length = j - start
    if length < 1 or length > 3 then return nil end
    if group < 4 then
      if byte(s, j) ~= 46 then return nil end
      j = j + 1
    end
  end
  if isWord(byte(s, j)) then return nil end
  return j, '[ip]'
end

-- \b(?:[0-9a-f]{1,4}:){7}[0-9a-f]{1,4}\b   (case-insensitive)
local function ipv6FullMatch(s, i)
  if not isHex(byte(s, i)) or not boundaryBefore(s, i) then return nil end
  local j = i
  for group = 1, 8 do
    local start = j
    while isHex(byte(s, j)) and j - start < 4 do j = j + 1 end
    if j == start then return nil end
    if group < 8 then
      if byte(s, j) ~= 58 then return nil end
      j = j + 1
    end
  end
  if isWord(byte(s, j)) then return nil end
  return j, '[ip]'
end

--- The ends (exclusive) of [0-9a-f]{1,4}(?::[0-9a-f]{1,4}){0,6} from i, in
--- the order a backtracking engine tries them: longest first at each step.
--- At most 7 groups of 4 lengths, so the work per position is bounded.
local function hexChainEnds(s, i, groupsLeft, out)
  for length = 4, 1, -1 do
    local ok = true
    for k = 0, length - 1 do
      if not isHex(byte(s, i + k)) then ok = false break end
    end
    if ok then
      local e = i + length
      if groupsLeft > 0 and byte(s, e) == 58 then
        hexChainEnds(s, e + 1, groupsLeft - 1, out)
      end
      out[#out + 1] = e
    end
  end
  return out
end

-- (?:\b[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){0,6})?::(?:[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){0,6}\b)?
-- Replaced only when the match has a digit.
local function ipv6ShortAfter(s, c)
  -- c is the position of '::'; the optional suffix ends at a boundary.
  for _, e in ipairs(hexChainEnds(s, c + 2, 6, {})) do
    if not isWord(byte(s, e)) then return e end
  end
  return c + 2
end
local function ipv6ShortMatch(s, i)
  local e
  if isHex(byte(s, i)) and boundaryBefore(s, i) then
    for _, p in ipairs(hexChainEnds(s, i, 6, {})) do
      if sub(s, p, p + 1) == '::' then e = ipv6ShortAfter(s, p) break end
    end
  end
  if not e and sub(s, i, i + 1) == '::' then e = ipv6ShortAfter(s, i) end
  if not e then return nil end
  local text = sub(s, i, e - 1)
  if text:find('%d') then return e, '[ip]' end
  return e, text
end

-- 6a. IPv4-mapped IPv6 (contract version 8), after the long runs:
-- (?<![0-9A-Fa-f:])[0-9A-Fa-f:]*:\[ip\], replaced by [ip] when it holds ::.
local function isHexOrColon(b) return isHex(b) or b == 58 end
local function ipv6MappedMatch(s, i)
  if not isHexOrColon(byte(s, i)) or isHexOrColon(byte(s, i - 1)) then return nil end
  local j = i
  while isHexOrColon(byte(s, j)) do j = j + 1 end
  if byte(s, j - 1) ~= 58 or sub(s, j, j + 3) ~= '[ip]' then return nil end
  local text = sub(s, i, j + 3)
  if text:find('::', 1, true) then return j + 4, '[ip]' end
  return j + 4, text
end

-- 6. (?<![A-Za-z0-9+/=_-])[A-Za-z0-9+/=_-]{32,}, kept only when it is a
-- name or a path (contract version 7, unchanged in 8). Scrubbing wins on
-- doubt: these keep rules only ever narrow.
local function isRunChar(b) return isAlnum(b) or b == 43 or b == 47 or b == 61 or b == 95 or b == 45 end

--- CamelCase: a capital then lowercase or digits, and every later capital
--- followed by at least one lowercase letter or digit.
local function camelWord(p)
  local first = p:match('^%u[%l%d]*')
  if not first then return false end
  local i = #first + 1
  while i <= #p do
    local chunk = p:match('^%u[%l%d]+', i)
    if not chunk then return false end
    i = i + #chunk
  end
  return true
end

--- A word part: lowercase, CamelCase or an acronym of 1 to 6 capitals or
--- digits, always under 32 characters. Its digits are one run of at most 4
--- at its end (slot2, Level2, 2026), and an acronym with both a capital and
--- a digit is at most 3 characters (UE5, X86), so abc123def456 and AB12 are
--- not.
local function isWordPart(p)
  if #p == 0 or #p >= 32 then return false end
  local acronym = #p <= 6 and p:match('^[%u%d]+$') ~= nil
  if not (p:match('^[%l%d]+$') or camelWord(p) or acronym) then return false end
  local digits = p:match('^%D*(%d*)$')
  if digits == nil or #digits > 4 then return false end
  if acronym and p:find('%u') and p:find('%d') and #p > 3 then return false end
  return true
end

--- Made of words: split on _ or -, every part is empty or a word part.
local function isWords(p)
  for part in (p .. '_'):gmatch('([^_%-]*)[_%-]') do
    if part ~= '' and not isWordPart(part) then return false end
  end
  return true
end

--- A path piece: every _ or - part is a word part and none is empty (no
--- doubled, leading or trailing separator).
local function isPathWords(p)
  for part in (p .. '_'):gmatch('([^_%-]*)[_%-]') do
    if part == '' or not isWordPart(part) then return false end
  end
  return true
end

--- True when the UTF-8 code point at byte i of s is a combining mark in
--- U+0300-036F, U+1AB0-1AFF, U+1DC0-1DFF, U+20D0-20FF or U+FE20-FE2F.
local function isCombiningMark(s, i)
  local b1, b2, b3 = byte(s, i, i + 2)
  if not b1 then return false end
  local cp
  if b1 >= 0xC0 and b1 < 0xE0 and b2 then
    cp = (b1 - 0xC0) * 64 + (b2 - 0x80)
  elseif b1 >= 0xE0 and b1 < 0xF0 and b2 and b3 then
    cp = (b1 - 0xE0) * 4096 + (b2 - 0x80) * 64 + (b3 - 0x80)
  else
    return false
  end
  return (cp >= 0x0300 and cp <= 0x036F) or (cp >= 0x1AB0 and cp <= 0x1AFF) or
    (cp >= 0x1DC0 and cp <= 0x1DFF) or (cp >= 0x20D0 and cp <= 0x20FF) or (cp >= 0xFE20 and cp <= 0xFE2F)
end

--- A call: a ( at s[i] with no combining mark right after it.
local function callAt(s, i)
  return byte(s, i) == 40 and not isCombiningMark(s, i + 1)
end

--- A real extension at s[i]: a dot, 1 to 6 letters or digits, then the end
--- or a character that cannot continue a run.
local function isExtension(s, i)
  if byte(s, i) ~= 46 then return false end
  local j = i + 1
  while j - i <= 7 and isAlnum(byte(s, j)) do j = j + 1 end
  local n = j - i - 1
  return n >= 1 and n <= 6 and not isRunChar(byte(s, j))
end

--- A name: no digit, no /, made of words, and where code names sit:
--- followed by ( or " (", or right after . or ::. Quotes are not enough.
local function isName(run, s, i, j)
  if run:find('[%d/]') then return false end
  local code = callAt(s, j) or (byte(s, j) == 32 and callAt(s, j + 1)) or
    byte(s, i - 1) == 46 or (i >= 3 and sub(s, i - 2, i - 1) == '::')
  return code and isWords(run)
end

--- A path: a /, every piece empty or under 32 and made of words, and
--- evidence: it starts with / (absolute, res://, user://, C:/) or a real
--- extension follows it.
local function isPath(run, s, j)
  if not run:find('/', 1, true) then return false end
  if byte(run, 1) ~= 47 and not isExtension(s, j) then return false end
  for piece in (run .. '/'):gmatch('([^/]*)/') do
    if piece ~= '' and (#piece >= 32 or not isPathWords(piece)) then return false end
  end
  return true
end

local function longRunMatch(s, i)
  if not isRunChar(byte(s, i)) or isRunChar(byte(s, i - 1)) then return nil end
  local j = i
  while isRunChar(byte(s, j)) do j = j + 1 end
  local run = sub(s, i, j - 1)
  if j - i < 32 or isName(run, s, i, j) or isPath(run, s, j) then return j, run end
  return j, '[token]'
end

-- 6b. Glued emails (contract version 8), after the long runs: an address
-- that starts right where an [email] ends (a@b.com_c@d.com) becomes [email]
-- too, as many times in a row as one is found. It starts only at an
-- [email], so it is linear.
local function gluedEmailMatch(s, i)
  if sub(s, i, i + 6) ~= '[email]' then return nil end
  local e = i + 7
  local out = { '[email]' }
  while true do
    local nextEnd = emailAt(s, e)
    if not nextEnd then break end
    out[#out + 1] = '[email]'
    e = nextEnd
  end
  return e, table.concat(out)
end

local RULES = {
  urlMatch, bearerMatch, jwtMatch, gtKeyMatch, emailMatch, homeWindowsMatch,
  homeUnixMatch, ipv4Match, ipv6FullMatch, ipv6ShortMatch, longRunMatch,
  gluedEmailMatch, ipv6MappedMatch, lastUserinfoMatch, lastQueryMatch,
}

--- The contract's scrub. Pure and idempotent; non-strings pass through.
function Errors.scrub(value)
  if type(value) ~= 'string' or value == '' then return value end
  for _, rule in ipairs(RULES) do value = replaceAll(value, rule) end
  return value
end






-- ---------------------------------------------------------------- dedupe key

--- The message with what varies between occurrences taken out: quoted text,
--- URLs, UUIDs, hex runs of 8 or more, and numbers. Used for the local dedupe
--- key only; the server builds its own fingerprint.
function Errors.template(message)
  local text = tostring(message or '')
  text = text:gsub('"[^"]*"', '"*"'):gsub("'[^']*'", "'*'")
  text = text:gsub('%a[%w%+%.%-]*://[^%s]+', '<url>')
  text = text:gsub('%x+%-%x+%-%x+%-%x+%-%x+', '<id>')
  text = text:gsub('%x+', function(run)
    if #run >= 8 and run:find('%d') then return '<hex>' end
    return run
  end)
  text = text:gsub('%d+', '0')
  return text
end

--- The file of the first in-app frame of a Lua traceback: a .lua file that
--- is not LÖVE's own and not this SDK's. nil when there is none.
function Errors.firstFrame(stack)
  for line in tostring(stack or ''):gmatch('[^\n]+') do
    local file = line:match('^%s*([^%s:%[%]"]+%.lua):%d+:')
    if file and not file:find('ravensight/', 1, true) then return file end
  end
  return nil
end

-- ------------------------------------------------------------------ capture

--- deps:
---   now()   seconds, monotonic; the trail's times count from Errors.new
function Errors.new(deps)
  deps = deps or {}
  local self = setmetatable({}, Errors)
  self.now = deps.now or os.clock
  self.startedAt = self.now()
  self.ring = {}
  self.captures = 0
  self.trails = 0
  self.perKey = {}
  self.tokens = Errors.BUCKET_SIZE
  self.refilledAt = self.startedAt
  return self
end

--- Scrubs a field: cut to 4 times its limit before the scrub (a bounded
--- cost per field) and to the limit after.
function Errors.scrubField(text, limit)
  return cut(Errors.scrub(cut(text, limit * 4)), limit)
end

--- Adds one line to the trail ring, scrubbed and cut, oldest dropped first.
function Errors:record(level, text)
  local ms = math.max(0, math.floor((self.now() - self.startedAt) * 1000))
  local raw = cut(tostring(text or ''), Errors.TRAIL_LINE_CHARS * 4):gsub('[\r\n\t]+', ' ')
  local line = cut('+' .. ms .. ' ' .. tostring(level) .. ' ' .. Errors.scrub(raw), Errors.TRAIL_LINE_CHARS)
  self.ring[#self.ring + 1] = line
  while #self.ring > Errors.TRAIL_LINES do table.remove(self.ring, 1) end
end

--- The trail as one string, oldest first, within the length limit.
function Errors:trail()
  local from = 1
  local function size()
    local total = 0
    for i = from, #self.ring do total = total + #self.ring[i] + (i > from and 1 or 0) end
    return total
  end
  while from <= #self.ring and size() > Errors.TRAIL_CHARS do from = from + 1 end
  if from > #self.ring then return nil end
  return table.concat(self.ring, '\n', from)
end

--- Refills the bucket; true when it holds a token. Takes nothing.
function Errors:hasToken()
  local t = self.now()
  local rate = Errors.BUCKET_SIZE / Errors.BUCKET_SECONDS
  self.tokens = math.min(Errors.BUCKET_SIZE, self.tokens + (t - self.refilledAt) * rate)
  self.refilledAt = t
  return self.tokens >= 1
end

function Errors:takeToken()
  if not self:hasToken() then return false end
  self.tokens = self.tokens - 1
  return true
end

--- Builds the data of one automatic error event, or returns nil when a cap
--- drops it. opts: source, severity, message, stack, errorType, trail (true
--- when the game's trail switch is on, 'held' for a boot error).
function Errors:capture(opts)
  -- The session cap and the bucket first: past them, nothing is scrubbed,
  -- templated or keyed, so an error every frame costs almost nothing.
  if self.captures >= Errors.MAX_CAPTURES or not self:hasToken() then return nil end
  local message = Errors.scrubField(tostring(opts.message or ''), Errors.MESSAGE_CHARS)
  local stack = opts.stack and Errors.scrubField(tostring(opts.stack), Errors.STACK_CHARS) or nil
  local errorType = opts.errorType and cut(tostring(opts.errorType), Errors.TYPE_CHARS) or nil
  local frame = Errors.firstFrame(stack) or Errors.firstFrame(message) or ''
  local key = (errorType or '') .. '|' .. Errors.template(message) .. '|' .. frame

  if (self.perKey[key] or 0) >= Errors.MAX_PER_KEY then return nil end
  self:takeToken()
  self.captures = self.captures + 1
  self.perKey[key] = (self.perKey[key] or 0) + 1

  local data = {
    rs_kind = 'error',
    rs_severity = opts.severity or 'error',
    rs_message = message,
    rs_source = opts.source,
  }
  if stack and stack ~= '' then data.rs_stack = stack end
  if errorType and errorType ~= '' then data.rs_error_type = errorType end
  -- trail = 'held' (a boot error, before the switch is known) attaches the
  -- trail without counting it; claimTrail() counts it when it is sent.
  if opts.trail and self.trails < Errors.MAX_TRAILS then
    local trail = self:trail()
    if trail then
      if opts.trail ~= 'held' then self.trails = self.trails + 1 end
      data.rs_trail = trail
    end
  end
  return data
end

--- Counts one trail against the cap; false when the cap is reached.
function Errors:claimTrail()
  if self.trails >= Errors.MAX_TRAILS then return false end
  self.trails = self.trails + 1
  return true
end

--- True for an event the SDK captured by itself: an error with an automatic
--- rs_source. A manual ravensight.error has none.
function Errors.isAutomatic(data)
  return type(data) == 'table' and data.rs_kind == 'error'
    and type(data.rs_source) == 'string' and data.rs_source ~= 'manual'
end

--- A Lua traceback without its header line, ready for rs_stack.
function Errors.stackOf(traceback)
  return (tostring(traceback or ''):gsub('^%s*stack traceback:\n', ''))
end

return Errors
