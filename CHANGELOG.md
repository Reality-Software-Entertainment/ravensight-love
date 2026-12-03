# Changelog

## 0.10.0 - 2026-12-03

### Added

- Game frames for the playtest. A runner can ask the game for a picture of what it just drew instead of capturing the screen itself. By default the SDK answers with `love.graphics.captureScreenshot`, encoded as PNG once the frame is drawn and sent in base64 chunks on the next `ravensight.update`; it works while the runner holds the game paused and runs no game time. With a time handler registered the hello lists `frame` last. `playtestFrames = false` in `init` turns it off, and `ravensight.setPlaytestFrameProvider(fn)` replaces the screenshot with the game's own PNG (`fn(callback)`, `callback(pngBytes, width, height)` at once or later, or `callback(nil)`). A picture that is empty, over 16,384 pixels on a side or 16 MB, late by more than 2 seconds, or a provider that raises an error is sent as no frame. Only the local runner that launched the game reads it; nothing is sent to Ravensight. Conformance with the `frame` section of `spec/pause-hook-vectors.json`.
- A 3D view for the playtest, off until the game asks for it. `ravensight.setPlaytestViewProvider(fn)` registers a function that returns the camera (position, forward, up, obstructed), the player body (optional), the level's bounds (optional) and the game's own pause, in metres with Y up, or `nil` for no 3D view right now. With a time handler registered, the hello then lists `view3d`, and a runner's `state` request with `{"view3d": true}` gets the view, checked and capped first (numbers rounded to 3 decimals, names cleaned and cut to 64 characters, a view with a number that is not finite or above 1,000,000 sent as `null`). A provider that raises an error answers `null` and never fails the request. Only the local runner that launched the game reads it; nothing is sent to Ravensight. JSON numbers from the pause hook are now written in their shortest exact form. Conformance with the `view3d` section of `spec/pause-hook-vectors.json`.
- Playtest time control (the pause hook). When a playtest runner launches a desktop build with `RAVENSIGHT_PLAYTEST_CONTROL`, `RAVENSIGHT_PLAYTEST_TOKEN` and `RAVENSIGHT_PLAYTEST_RUN_ID`, the SDK connects to the runner on `127.0.0.1` from `ravensight.update`, and the two prove to each other that they hold the launch's secret (a mutual HMAC-SHA256 challenge; the secret never crosses the socket) before the game obeys anything. The runner can then pause, slow down or advance the game's clock. LÖVE has no global clock, so the game multiplies its `dt` by `ravensight.playtestTimeScale()` and registers `ravensight.setPlaytestTimeHandler(fn, unscaledTimeStops)`; without a handler the hello advertises no capabilities and the game is played in real time as before. A pause always ends on its own (the watchdog, 30 seconds by default) and a lost runner resumes the game at once. Needs no key, sends no analytics, and is off on the web, on mobile, without the variables, or with `playtestControl = false`. New module `ravensight/playtest_control.lua`; conformance with the shared `spec/pause-hook-vectors.json`, plus `love spec/loopback` over a real socket.
- The pause hook's hello says `pause_mode: "none"` (with `unscaled_time: "unknown"` and no capabilities) when the game registered no handler, and a pause that times out or loses the runner always ends: the game runs again even if its handler refuses, and the `auto_resumed` notification says `handler_refused`.

## 0.9.0 - 2026-11-29

Needs a Ravensight server that answers `positionSampling` on the settings
and session answers; until then nothing is sampled.

### Added

- `ravensight.samplePositions(getter)`, `stopSamplingPositions()` and `isSamplingPositions()` for Level heatmaps. The SDK reads `positionSampling.intervalSeconds` from the settings and session answers (2, 5, 10, 30 or 60; absent, 0, 1 or anything else is off) and, once per interval from `ravensight.update`, calls the getter and queues one `rs_position` event with `rs_kind` `position`, `rs_x`, `rs_y` and `level` through `track`. The getter returns `x, y, level` or `{ x = , y = , level = }`, or `nil` for no sample. At most 3,600 samples a session, reset when a new session opens. Nothing without a key or consent, while tracking is off, or while the window is minimised. A getter that raises an error or returns a bad shape sends nothing and warns once. A changed interval restarts the timer, 0 stops it, and the quit stops sampling. Desktop only: a love.js build returns `false, "not_on_web"`.

Scrub contract version 8, on the crash message, stack and trail before they
are queued. No API change for games.

### Fixed

- An email address glued to the end of one already scrubbed (`a@b.com_c@d.com`) becomes `[email]` too.
- A web address loses its query and fragment even when it is joined to the word before it (`1.https://`, `-https://`, `9https://`, `x_https://`, a letter outside ASCII before it), and a web address inside another web address's path loses its `user:password@` too. These run as two last passes, after every other rule, so they only ever remove more.
- A query or fragment runs through `(` and `)`, and white space everywhere is the server's set, including the no-break space and the ideographic space.
- IPv6 short forms (`::1`, `[::1]:3000`, `fe80::1`) become `[ip]`, and so does an IPv4 address written as IPv6 (`::ffff:1.2.3.4`, `::1.2.3.4`), as one `[ip]`.
- `Bearer`, token-shaped strings, `gt_` keys and IP addresses right after a letter outside ASCII are still scrubbed.
- Every rule is a single scan of the text: the server's timing cases (100,000 characters each) scrub in well under 3 seconds. Some inputs took minutes before.

- Screenshot uploads only go to Ravensight's own file host (or today's storage host until the switch), and are refused before sending otherwise, with `invalid_upload`. Uploads never follow a redirect: a redirect answer is `upload_failed`. This replaces the 0.7.2 check, which took any https host. No API change for games.

## 0.8.1 - 2026-11-28

Scrub contract version 7, on the crash message, stack and trail before they
are queued. No API change for games.

### Fixed

- A run of 32 or more letters, digits and `+ / = _ -` is now `[token]` unless it is a name or a path. A word part is lowercase, CamelCase or an acronym of up to 6 capitals or digits, always under 32 characters; its digits are one run of at most 4 at its end (`slot2`, `Level2`, `2026`), and an all-caps part with a digit is at most 3 characters (`UE5`, `X86`), so `abc123def456` and `AB12` are not words. A name has no digit and no `/`, is made of words, and reads as code: it is followed by `(` or ` (`, or comes right after `.` or `::`, so a digit-free secret (mixed case, base64 with `+` or `=`, or words joined by `_` or `-`) is caught, quoted or not. A path has every piece under 32 characters and made of words, and starts with `/` or is followed by a real file extension (a dot and 1 to 6 letters or digits that end there), so `ab12cd/ef34gh/...`, a path with an opaque id in it and a path after a host name are caught. The cost: a long name with no call or member context, any word part of 32 or more characters, a request message's path and a relative folder with no extension become `[token]`. Scrubbing wins on doubt. A call is a `(` right after the name or after one space, with no combining mark right after the `(`; a path piece has no empty part (no doubled, leading or trailing `_` or `-`), while a name may.
- A URL loses its userinfo up to the last `@` before the path (`user:pa@ss@host`), and a home folder name may be empty (`C:\Users\/...` becomes `~/...`), as on the server.
- A Windows home folder is found after any character, so `1C:\Users\ann` becomes `1~`, as on the server.
- Error severity already matches the Godot SDK: a crash is `critical`, and `print` lines go to the trail only, never as captures. Nothing changes there.

## 0.8.0 - 2026-11-21

Needs a Ravensight server with `POST /identify` and `identify.salt` on the
session answer; until then identify sends nothing.

### Added

- `ravensight.identify(accountId)`, `ravensight.resetIdentity()` and `ravensight.isIdentified()` for games with their own login. Only a salted hash of the id (`accountHash`, HMAC-SHA256 keyed with the game's salt from the session answer, using `love.data.hash` when present) is sent, with the session token, once per session; the raw id is never sent or saved and is held in memory only until the salt is known. The hash is saved as `ravensight_identity`. A value that is not a string or whole number, is empty, is over 256 bytes of UTF-8 or contains `@` is refused (`false` and the reason, one warning). A different account first resets the identity, which also switches to a fresh device id; `resetDeviceId()` alone keeps it. A failed or refused request is tried again at the next session, never in a loop; a 404 or a malformed-hash answer stops identify for the launch, and a second `no_session` answer in a row stops it until `resetIdentity()`. Pass a random, high-entropy id (a random UUID, or a random analytics id stored with the account), never a sequential database key: the salt reaches every copy of the game, so a guessable id can be matched, and the hash is a pseudonymous identifier to declare in your privacy notice. Without a key, before an opt-in yes or in a playtest run nothing is saved or sent, and opting out deletes the saved hash. In a web build the page's JavaScript SDK handles identify (`rs.identify()`, `ravensight` 0.12.0 or newer): `identify()` returns `false, "use_javascript"`.
- `ravensight.setCampaignLink(linkId)` passes a Ravensight campaign link on from the address a desktop game was opened with. A link id (24 hex characters, sent lowercased) goes as `campaignLink` on the next session the SDK opens for its own player, never in a playtest run, and is cleared only when that session answers with a token; a call before `init` goes with the first session. Returns `true`, or `false` and `"invalid_link"`. Memory only, with the same consent and key rules as everything else. In a web build the page's JavaScript SDK reads `rs_link` from the page address itself (`ravensight` 0.8.0 or newer), and `setCampaignLink()` returns `false, "use_javascript"`.

## 0.7.2 - 2026-11-20

An upload address check no longer hardcodes a host. A screenshot upload goes only to an https address with a plain host name, no user info and no port, and a retry for the same report goes only to the host the API named for it the first time. No API change for games.

## 0.7.1 - 2026-11-15

Public text no longer names the infrastructure behind the service. The upload host check is unchanged in what it accepts, and now also refuses an address with an explicit port. No API or behaviour change for games.

## 0.7.0 - 2026-11-06

Needs a Ravensight server that accepts origins, signatures, gzip bodies,
`rs_exposure` and the `rs_ad_*` and `rs_attr_*` keys; the hosted service at
ravensight.io runs one.

### Breaking

- Experiment tags follow the exposure contract: `rs_exp_<key>` only after the game's first `getConfig` read in a session, with one `rs_exposure` event; a well-formed tag the game sets is left alone.
- The saved queue moved to `ravensight/queue-<hash>.json`, format version 2, written whenever it changes instead of only at quit. The 0.5 file is read once and removed.
- A refused key or the kill switch keeps the queued events on disk for the next launch.
- Backoff waits are multiplied by a random factor from 0.5 up to 1 (was plus or minus 20 percent). A batch 401 opens a new session once, then waits.
- Only `400 batch_too_large` and 413 halve a batch. Any other 400 without an `index` (such as `event_too_large`) drops that request's events instead of halving.

### Added

- Each session's `origin` is saved with its events and sent on every event a later session delivers.
- gzip for request bodies of 1,024 bytes or more; a 415, or a 413 for one compressed event, is resent uncompressed once (a 413 for one uncompressed event is dropped, as in 0.6.0).
- Request signing when the session answer has `signing`, with HMAC-SHA256 in `ravensight/hmac.lua` (LÖVE's `love.data.hash` where available) and the clock corrected by `serverTime`.
- The shared error queue rules: gameplay events (a game's own `error()` included) go before captured errors, also after the queue is read from disk; a capture evicts only the oldest capture, never a gameplay event; `rs_trail` is never written to the queue file; opting out or resetting the id deletes persisted captures. Saved crashes older than 30 days are still deleted unsent, and held boot errors keep their crash time in milliseconds. Nothing in the batch in flight is ever evicted: with nothing else to make room, the incoming event is dropped.
- The queue file is excluded from Time Machine on macOS, on every write and on a file read at start; a failed call is retried once, then logs one warning with no file contents. The README says how to keep it out of Android and iOS backups.
- Opt-out, a device id reset and an emptied queue also delete a temporary file a write left behind; a failed rename deletes its temporary file.
- The local 8 KB check counts an error event's `rs_message`, `rs_stack` and `rs_trail` (within 200, 2,000 and 1,500 characters) one byte a character, as the server does.
- A 400 with `index` drops only that event; `batch_too_large` and 413 halve; a 503 with Retry-After waits like a 429; `flush()` cuts a backoff wait but never a Retry-After.
- `trackAd`, `trackAdRevenue`, `microsFromDecimalString`, `microsFromRevenue`, `setAttribution` (once per install) and `getDeliveryStats`.
- The GPU name on the session (`device.gpu`).
- The love.js bridge passes the first config read after each answer to the page SDK's `getConfig`.

### Changed

- Event timestamps are unix milliseconds on native builds, so events in one
  second keep their order in funnels and sessions. `os.time` has no fraction,
  so the clock is the wall clock lined up with `love.timer`; it can read up to
  a second early and only moves forward. Needs a Ravensight server that keeps
  milliseconds. Older versions keep working unchanged, and a queue saved by an
  older version is sent as it was recorded. love.js builds take their stamp from
  the JavaScript SDK on the page, so they need ravensight-js with milliseconds.

## 0.6.0 - 2026-11-06

- Automatic error capture, on by default: `love.errorhandler` is wrapped and
  chained, so the game's error screen still shows, and a crash is sent as one
  `error` event (`rs_source = "crash"`, `rs_severity = "critical"`) on the event meter. Opt out with
  `init({ errorCapture = false })` or the game's switch.
- The crash is saved to the save folder before the handler returns and sent
  on the next launch if the process dies first; while the error screen is
  open the SDK keeps sending from its background thread (never with
  `synchronous = true`, which would freeze the error screen).
- Only with a key and consent; the session answer's `errorCapture.enabled`
  decides. A crash before that answer is saved (at most 5, no trail) and
  sent once an answer, this launch or the next, says capture is on, or
  discarded if it says off.
- Device limits per launch: 30 captures, 3 per error, 10 trails, 6 a minute.
  Message, stack and trail are scrubbed on the device by the platform's rules.
- A home folder scrubs as the whole name, spaces included, and
  `C:\Documents and Settings\<name>` is a home folder (scrub contract 5).
- An optional trail of the last 20 printed lines, only when the game's trail
  switch is on; the SDK's own lines are never in it.
- Gameplay events stay ahead of captured errors in the queue, and errors are
  dropped first when it is full. A 413 is handled like a 400.
- Web builds capture through the same hook and hand the crash to the page's
  JavaScript SDK as a track line, with no trail.
- `ravensight.error` is unchanged.

## 0.5.2 - 2026-10-25

- Fix natural browser `pagehide` ordering so LÖVE exit-mailbox and health
  events are queued and flushed before the JavaScript SDK's `game_exited`.
- Preserve the SDK's existing handler identity and teardown, once-only mailbox
  delivery, and player opt-out; leave unrelated page listeners untouched.
- Verify the fix with 16 affected bridge checks and three real love.js/WASM
  exit cases using an FS-enabled runtime. The documented `Module.FS` exposure
  remains required for config and exit mailboxes; stock love.js without that
  export is not covered by this acceptance. No WASM or native transport change.

## 0.5.1 - 2026-10-19

- Reject partial WinHTTP responses on native read failure or early EOF against
  Content-Length; preserve bodyless and transfer-coded response semantics.
- Reject malformed/overflow lengths and enforce response size caps.
- Configure and check both response-header and data-phase timeouts. Native
  timeout behavior is best effort, not a strict overall deadline; measured
  Windows2022 subsecond settings did not produce subsecond cancellation.
- Add actual x64/x86 Windows native loopback acceptance built from pinned official
  LuaJIT source, covering binary requests, redirects, response limits, truncation
  and measured timeout behavior. TLS/production capture remains separate.

## 0.5.0 - 2026-10-19

- Add explicit, consented Player Reports from caller-provided PNG bytes, with stable report/session binding and explicit retries. No automatic capture or extra analytics events.
- Separate signed upload credentials from API credentials; bound response sizes and reject redirects.
- Preserve existing Player Report pricing and document pending, complete and canceled outcomes.
- Offline protocol coverage passes; live uploads and native game capture remain unverified.

## 0.4.1 (held)

- Add desktop session-start config, bounded scoped cache, ETags, strict fallback getters and config_ready callbacks.
- Automatically attach active experiment labels to newly tracked events.
- Add request-bound public config replies through the love.js virtual filesystem bridge.


## 0.4.0

Typed events and opt-in performance sampling. A game that calls none of
the new functions and does not pass `performance` behaves as on 0.3.0,
except that the session request now also carries an `sdk` field.

### Added

- **Typed events.** `ravensight.purchase`, `ravensight.resource`,
  `ravensight.progression` and `ravensight.error` build the reserved
  `rs_*` properties and call `track`, so nothing about queueing, batching,
  retries, opt-out or playtest runs changes. Each takes an optional `opts`
  table with `name` (event name) and `props` (extra properties, merged
  first so the reserved keys win). The currency is upper-cased, an error
  message is cut to 200 characters and its stack to 2000 (never inside a
  UTF-8 character). Bad input is passed through and flagged by the server,
  never raised.
- **Health sampling, off by default.** `init({ performance = true })`
  samples the frame time once a second from `update(dt)`, keeps at most 600
  samples, and sends one `health` event per session with the median and
  10th percentile of frames per second, plus the Lua heap in MB and the
  boot time on the desktop. It is sent from `quit()`, before `game_exited`,
  and nothing is sent when no second was sampled.
- **Web health.** In a love.js build the game prints its latest summary as
  a new `health` line, and `ravensight-love-bridge.js` sends it once on
  `pagehide`, before the flush.
- `update(dt)` takes the frame time. The no-argument form still works and
  reads `love.timer.getDelta()` when `performance` is on.
- The session request carries `"sdk": "love/<version>"`.
- `ravensight/typed.lua`, the pure builders and sampler, with its own
  specs.

## 0.3.0

For games whose builds or source anyone can download. A game that passes a
key and none of the new options behaves as on 0.2.0, except for the two
changes listed first.

### Changes for 0.2.0 games

- A `track()` during the startup settings check no longer opens a session
  in parallel. The event is queued, and the settings answer, or its
  timeout, opens the session. A timeout or a 5xx still counts as tracking
  on, as before.

- A 401 or 403 answer to the settings check or to opening a session (other
  than the tracking switch and a refused playtest token) now stops the SDK
  for the rest of the run, with `tracking_disabled("key")`, instead of
  retrying forever. The queue is cleared and nothing is saved on quit.
- In a web build with the default consent, the start line is unchanged: a
  saved opt-out is passed as `enabled` false, and with no saved choice
  nothing is printed. With `consent = "opt_in"` the start always prints
  one `enabled` line: true only when `ravensight_optin` exists, false
  otherwise. A start line never switches an opted-out page back on.
- Every event's data gains an `rs_event_id` key.
- Retry waits carry plus or minus 20 percent jitter. `Retry-After` is still
  obeyed exactly.
- An event whose data is over 8,192 bytes as JSON (what the server
  measures) is dropped before it is queued, with one warning line for the
  run and `flush_failed("event_too_large")` for each, instead of being sent
  and split out by the server's 400.
- `event_tracked` listeners receive a copy of the data carrying
  `rs_event_id`, never the caller's own table.
- A refused key ends the run; a later `setTrackingEnabled(true)` saves the
  choice but restarts nothing in that process.

### What is new

- **Inert without a key.** `init` with no `ingestKey` or an empty one no
  longer raises an error off the web: it writes no files, makes no
  request, prints one warning (`optional = true` silences it) and returns
  `{ sessionReady = false, reason = "no_key" }`. A web build needs no key
  in Lua at all, since the page holds it.
- **`ravensight.enabled()`**, true only while the SDK is collecting.
- **`consent = "opt_in"`**: no device id, saved queue or settings check
  before `setTrackingEnabled(true)`; the yes is saved as
  `ravensight_optin`. `"opt_out"` stays the default. Events tracked before
  the yes are discarded; events right after it are queued while the
  settings check runs. `getDeviceId()` is `nil` before the first yes.
  Saying no again keeps the device id; `resetDeviceId()` forgets it.
- **`distribution`** option, sent on the session body when set.
- **`rs_event_id`** on every event: the first 16 characters of the device id
  (a per-launch random value on the web), the start time in hex, an 8 hex
  character per-launch nonce and a counter. It is kept inside the event's data, so a
  saved queue resends the same id.
- `setTrackingEnabled` and `isTrackingEnabled` save and report the choice
  in the file the consent mode reads, also while inert or with
  `enabled = false`.
- **Bridge.** `installRavensightBridge(null, Module)` is a sink for a
  keyless page. `ravensightLoveEnabled(storage, { consent: 'opt_in' })`
  and the bridge's `consent` option for opt-in pages; false when storage
  is missing or blocked. Tagged lines over 32 KB print as ordinary lines.
  The exit mailbox: a game's adapter keeps `/tmp/ravensight-exit.json`, and
  the bridge tracks it on `pagehide` (at most 64 KB and 200 entries, sent
  once) and flushes, skipping the batch already in flight, before the
  page's SDK sends its own `game_exited`.
- Tests pin the exact keys of every request body and header, and check
  that no file path, host name or command line argument is sent.
- README: "Public builds", and the compatibility row for 0.3.0 (the
  JavaScript SDK floor stays 0.4.0).
- The example game reads its key only from `RAVENSIGHT_INGEST_KEY`, and is
  inert without it.

## 0.2.0

### Changes for 0.1.0 games

- Events now wait up to 2 seconds to be batched. Return `ravensight.quit()`
  from `love.quit`, or the last 2 seconds of events are lost on exit.
- `maxQueueSize` defaults to 500 instead of 100.
- An unknown feedback category, or a rating that is not a whole number from 1
  to 5, is refused locally instead of being sent.
- `submitFeedback` returns values: `true`, or `false` and a reason.

### What is new

- **Batching.** `track()` no longer sends one request per event. A request
  goes out `flushInterval` seconds (new option, default 2) after the first
  waiting event, at once when 50 are waiting, on `flush()`, on quit, and when
  a session opens with events waiting. The retry wait, the one request in
  flight and the 1.5 second quit hold are unchanged.
- **Web builds (love.js, itch.io).** New `web` transport, chosen when
  `love.system.getOS()` is `"Web"` or with `transport = "web"`. The SDK
  prints each call as one `__RAVENSIGHT__ ` line and the new
  `web/ravensight-love-bridge.js` passes it to the JavaScript SDK on the
  page, which owns the session, the device id, `game_started` and
  `game_exited`. `init()` returns `{ sessionReady = false, reason =
  "web_bridge" }` there.
  The bridge remembers a player's opt-out in `localStorage`, and
  `ravensightLoveEnabled()` lets the page start its SDK switched off on the
  next visit, before any session or `game_started`.
- **`apiUrl`** works with or without a trailing `/api/v1` and trailing
  slashes.
- **`maxQueueSize`** defaults to 500, as in the JavaScript SDK.
- **`enabled` option.** `false` starts nothing and queues nothing for the
  run. The player's opt-out is still saved, and `setTrackingEnabled(true)`
  does not override it.
- **Feedback categories** are checked before sending: `bug`, `suggestion`,
  `complaint`, `praise`, `playtest` or `other`. Anything else prints
  `feedback_rejected invalid_category <value>` and `submitFeedback` returns
  `false, "invalid_category"`. A rating must be a whole number from 1 to 5
  (`"invalid_rating"`). `submitFeedback` now returns `true` when the
  request went out, or `false` and a reason.
- The example sends feedback with category `"other"`.
- README: the web build, the `synchronous` option, a paragraph for telling
  players, and a comparison with the JavaScript SDK.

## 0.1.0

- First release.
