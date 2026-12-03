# Ravensight for LÖVE

Player analytics for games made with [LÖVE](https://love2d.org). Drop the
`ravensight` folder into your game, call `init` once, and track events.
Ravensight turns them into sessions, retention, funnels and level progress,
and Huginn, the AI analyst, can answer questions about them.

- Pure Lua. Works on LÖVE 11.x and 12.x.
- Desktop: Windows, macOS and Linux. The web build goes through ravensight-js
  (see below). Android and iOS are not supported yet.
- Requests run on a background thread, so a slow network never costs a frame.
- No native files to bundle, sign or notarize.

## Shipping to the web (love.js, itch.io)

A love.js build runs inside a web page, where Lua cannot make a request. So
the page does the sending: it loads the Ravensight JavaScript SDK
([ravensight-js](https://www.npmjs.com/package/ravensight), 0.4.0 or newer),
and the Lua SDK hands it every call. Your `track`, `submitFeedback`,
`setTrackingEnabled` and `flush` calls stay as they are; what differs is
which SDK events fire (see below).

1. Put two files in the folder love.js made, next to its `index.html`:
   `web/ravensight-love-bridge.js` from this repo, and the JavaScript SDK,
   `src/index.js` of the `ravensight` npm package, saved as
   `ravensight/index.js`.
2. In that `index.html`, leave everything as love.js wrote it (the global
   `var Module`, `game.js` and the async `love.js` script) and replace only
   `applicationLoad`, which love.js calls once it has loaded:

```js
var applicationLoad = async function () {
  const { default: Ravensight } = await import('./ravensight/index.js');
  const { installRavensightBridge, ravensightLoveEnabled } = await import('./ravensight-love-bridge.js');
  const enabled = ravensightLoveEnabled();   // false after the player opted out
  const rs = new Ravensight({
    ingestKey: 'gt_live_...',                // the key lives here; Lua needs none on the web
    gameVersion: '1.0.0',
    enabled,
  });
  if (enabled) rs.init();                    // this SDK sends game_started and game_exited
  installRavensightBridge(rs, Module);       // before Love(Module)
  Love(Module);
};
```

The bridge has to be on `Module` before `Love(Module)` runs, because love.js
reads `Module.print` once, at that moment.

The SDK notices the web build by itself (`love.system.getOS()` is `"Web"`),
or you can force it with `transport = "web"`. It then prints each `track`,
`submitFeedback`, `setTrackingEnabled` and `flush` as one line starting with
`__RAVENSIGHT__ `, and the bridge takes those lines out of the console and
calls `rs.track`, `rs.submitFeedback`, `rs.setEnabled` and `rs.flush`. Every
other line still prints.

On the web the JavaScript SDK owns the session, the device id and the two
lifecycle events, `game_started` and `game_exited`, so the Lua SDK sends
neither of them there. The key lives on the page, so the Lua `init` needs
none there. `init()` returns
`{ sessionReady = false, reason = "web_bridge" }`, `getTransport()` is
`"web"`, `getDeviceId()` is `nil`, and `resetDeviceId()`, `identify()` and
`resetIdentity()` are calls to make on the page's SDK instead (`identify()`
returns `false, "use_javascript"` there). A campaign link needs no call: the
page's SDK reads `rs_link` from the page address itself (see "Campaign
links"). Of the SDK events, only `event_tracked`,
`tracking_disabled`, `feedback_failed` (for a refusal before sending, such
as `"invalid_category"`) and `flush_failed` with `"event_too_large"` (an
event whose data is over 8,192 bytes, never printed) fire in a web build;
`session_ready`, `session_failed`, `events_flushed`, other `flush_failed`
reasons and `feedback_submitted` belong to the page's SDK and never fire in
Lua there.

A player's choice on the web: `setTrackingEnabled` prints an `enabled` line
whenever the choice changes, which switches the page's SDK on or off at
once. At start, a line is printed only when it cannot switch an opted-out
page back on: with the default consent, only a saved opt-out is passed
(`enabled` false), and with no saved choice nothing is printed and the
page's own storage decides; with `consent = "opt_in"`, `enabled` true is
passed only when the game saved a yes (`ravensight_optin`), and `enabled`
false otherwise, even if the page remembered a yes. The bridge remembers the choice in the page's
`localStorage` (`ravensight.love.enabled`). On the next visit,
`ravensightLoveEnabled()` reads it before the page's SDK is constructed, so an
opted-out player opens no session and sends no `game_started`. Where
`localStorage` is blocked, the choice still holds for that visit, and the
game's own saved opt-out switches the page off again once the game has loaded.
A player who opts back in through the game is counted again from that moment,
and the bridge starts the page's SDK if it never started, but there is no
`game_started` for that visit: the page's SDK sends it only when it is
constructed.

To switch analytics off for a whole web build, pass `enabled: false` to the
page's SDK as well as `enabled = false` to `init`. With `enabled = false`,
`init` returns `nil` in a web build too: the SDK starts nothing and prints
nothing.

A page with no key (a fork, or a development build) passes `null` as the
client: `installRavensightBridge(null, Module)`. The bridge then swallows
the tagged lines and lets every other line print, and the game behaves
exactly as it does with a key. See "Public builds" below for opt-in pages,
the 32 KB line limit and the exit mailbox.

## Compatibility

Which `ravensight` (npm JavaScript SDK) version each ravensight-love version
needs in a web build:

| ravensight-love | Browser transport | Minimum `ravensight` JS SDK | Why |
|---|---|---|---|
| 0.1.0 | None. A love.js build cannot send requests from Lua. | Not applicable | Games wrote their own print bridge to the JavaScript SDK. |
| 0.2.0 | `web/ravensight-love-bridge.js` | 0.4.0 | The bridge calls `rs.track`, `rs.submitFeedback`, `rs.setEnabled`, `rs.flush` and `rs.init`, all present in 0.4.0. 0.4.0 is the floor because the Lua SDK sends no `game_started` or `game_exited` on the web, and the JavaScript SDK sends them itself only from 0.4.0 (`autoEvents`). 0.4.0 also makes `init()` on an opted-out client open no session, which the remembered opt-out relies on. |
| 0.3.0 | `web/ravensight-love-bridge.js` | 0.4.0 | No new call on the page's SDK is required. After the exit mailbox, the bridge calls `rs.flushOnHidden()` if it exists, else `rs._flushOnHidden()`, else `rs.flush()`. ravensight-js 0.4.x has the internal `_flushOnHidden` and no public `flushOnHidden` yet, so on 0.4.x the bridge calls `_flushOnHidden`. An opt-in page constructs its SDK with `enabled: false` and the bridge calls `rs.init()` on the player's yes, which 0.4.0 already supports. |
| 0.4.0 | `web/ravensight-love-bridge.js` | 0.4.0 | The bridge also keeps the latest `health` line and tracks it once on `pagehide`, using `rs.track` only. Nothing new is required of the page's SDK. |
| 0.7.0 | `web/ravensight-love-bridge.js` | 0.5.1 | The bridge passes the game's first config read after each config answer to `rs.getConfig`, so the page SDK counts the experiment exposure. A page SDK with no `getConfig` is skipped. Delivery (saved queue, origins, compression, signing) on the web is the page SDK's. |
| 0.8.0 | `web/ravensight-love-bridge.js` | 0.5.1 | No change to the bridge. To identify players in a web build, call `rs.identify()` and `rs.resetIdentity()` on the page's SDK, which needs `ravensight` 0.12.0. Campaign links in a web build are read from the page address by the page's SDK, from `ravensight` 0.8.0. |
| 0.9.0 | `web/ravensight-love-bridge.js` | 0.5.1 | No change to the bridge. `samplePositions()` is desktop only for now and returns `false, "not_on_web"` in a web build. |

Nothing in ravensight-love 0.2.0, 0.3.0 or 0.4.0 needs the 0.4.1 additions (`rs.session()`
and `rs.sessionTokenFor()`), so 0.4.0 or newer is enough. The bridge does not
call `setPlaytestContext`.

If you shipped on 0.1.0 with your own print bridge, it keeps working. To move
to the official bridge, follow the steps in "Shipping to the web" above, and
delete your own `game_started` tracking (or pass `autoEvents: false`) so
sessions are not counted twice.

## Install

Copy the `ravensight` folder into your game, next to `main.lua`:

```
my-game/
  main.lua
  conf.lua
  ravensight/
    init.lua
    core.lua
    json.lua
    transport.lua
    web.lua
    worker.lua
```

It can live in a subfolder too (`lib/ravensight`); require it by that path.

Make sure your `conf.lua` sets an identity, so the SDK has a save folder for
its device id:

```lua
function love.conf(t)
  t.identity = "my-game"
end
```

## Use

```lua
local ravensight = require("ravensight")

function love.load()
  ravensight.init({
    apiUrl = "https://api.ravensight.io",
    ingestKey = "gt_live_...",   -- from your game's page in the dashboard
    gameVersion = "1.0.0",
  })
end

function love.update(dt)
  ravensight.update(dt)
end

function love.quit()
  return ravensight.quit()
end

-- anywhere in your game
ravensight.track("level_start", { level = "forest_1" })
ravensight.track("level_complete", { level = "forest_1", seconds = 74, deaths = 2 })
```

`game_started` is sent for you on launch and `game_exited` on quit.

The ingest key is publishable: it can open sessions and read the tracking
switch, nothing else. It is safe to ship inside your game. Anything shipped
is public, though, so for a game whose builds or source anyone can download,
read "Public builds" below.

### If your game already has a `love.quit`

`ravensight.quit()` returns `true` the first time, which tells LÖVE to wait
while the last events are sent. The SDK quits again by itself once they are
answered, or after 1.5 seconds. Return its answer from your own handler:

```lua
function love.quit()
  if not saveGame() then return true end
  return ravensight.quit()
end
```

If you would rather the SDK never delays a quit, pass `handleQuit = false`.
It still records `game_exited` and tries to send it.

## Public builds

For a game anyone can download, fork or play in a browser: a demo, a game
jam entry, an open source project. Nothing here changes a game that does
not use these options.

- **No key, no analytics.** `init` with no `ingestKey`, or an empty one, is
  inert on the desktop: it writes no files, makes no request, starts no
  thread, and every call is a quiet no-op. It prints one warning line;
  `optional = true` silences it. `init` returns
  `{ sessionReady = false, reason = "no_key" }`. So a public repository can
  ship with no key in it, and a clone or a development build sends nothing.
  Inject the key into release builds only. In a web build the Lua side
  needs no key at all, because the page holds it (see "Shipping to the web").
- **`ravensight.enabled()`** is true only while the SDK is collecting: it
  has a key (or the web bridge), and nobody switched it off (`enabled =
  false`, the player, the server, or a refused key). Use it to skip work
  that only feeds analytics.
- **`consent = "opt_in"`** sends nothing until the player says yes:
  no device id is made, no saved events are loaded and not even the
  settings check is sent before `setTrackingEnabled(true)`. The yes is
  saved as `ravensight_optin` in the save folder, and
  `setTrackingEnabled(false)` removes it. The default, `"opt_out"`, keeps the
  0.2.0 behaviour. `setTrackingEnabled` and `isTrackingEnabled` save and
  report the choice even while inert or with `enabled = false`, so the
  settings toggle always shows the right state. Events tracked before the
  yes are discarded, not held for later; events tracked right after it are
  queued while the settings check runs. `getDeviceId()` is `nil` before
  the first yes. Saying no again stops everything but keeps the device id
  in the save folder; to forget it too, call `resetDeviceId()`.
- **`distribution`** is a short label of your own, such as
  `"native-release"`, `"web-pages"` or `"web-itch"`, sent on the session so
  you can tell builds apart. It is not sent when unset. In a web build the
  page's SDK opens the session, so this option has no effect there.
- **`rs_event_id`** is added to every event's data: the first 16 characters
  of the device id (on the web, a random value made once per launch), the
  start time in hex, a random 8 hex character value made once per launch
  and a counter. It is saved with a queued event, so an event sent again
  after a restart carries the same id and can be recognised as the same
  event.
- **A refused key ends the run.** A 401 or 403 answer to the settings check
  or to opening a session (other than the tracking switch and a refused
  playtest token) means the key was revoked, rotated or is wrong, and a
  retry cannot help. The SDK then stops for the rest of the run: tracking
  off, queue cleared, nothing saved on quit, one error line, and
  `tracking_disabled` fires with `"key"`. A later `setTrackingEnabled(true)`
  still saves the player's choice, but restarts nothing in that process;
  the next launch tries the key again.
- **Jitter.** A failed request is retried after the backoff plus or minus
  20 percent, so many copies of a game that lost the network together do
  not come back together. Never sooner than half a second, never later than
  5 minutes. A server's `Retry-After` is obeyed exactly.
- **Events whose data is over 8,192 bytes** as JSON (the size the server
  checks; the event name and timestamp are not counted) are dropped before
  they are queued,
  with one warning line for the run and `flush_failed` with
  `"event_too_large"` for each one.
- **The quit hold** is unchanged: `ravensight.quit()` holds the quit for up
  to 1.5 seconds to send the last events.

What a request carries, exactly: the settings check sends only the
`X-API-Key` header; the session sends `deviceId`, `gameVersion`, `platform`
and, when set, `distribution`; a batch sends `events`, each with `event`,
`data` and `timestamp`; feedback sends `message` and the optional
`category` and `rating`. No file path, host name or command line argument
is ever sent; the test suite checks every request for them.

### On the web

- **Opt-in pages.** Use the same consent mode on both sides:

```js
const enabled = ravensightLoveEnabled(undefined, { consent: 'opt_in' });
const rs = new Ravensight({ ingestKey: 'gt_live_...', gameVersion: '1.0.0', enabled });
if (enabled) rs.init();
installRavensightBridge(rs, Module, { consent: 'opt_in' });
Love(Module);
```

  With `consent: 'opt_in'`, `ravensightLoveEnabled` is true only when the
  player said yes on an earlier visit, and false when `localStorage` is
  missing or blocked (an iframe on a store page, for example). The player's
  yes in the game prints an `enabled` line and the bridge starts the page's
  SDK.
- **No key.** `installRavensightBridge(null, Module)`, as above.
- **Long lines.** A tagged line over 32 KB is not parsed; it goes to the
  original print like any other line.
- **The exit mailbox.** A browser tab can close before `love.quit` runs. To
  send last events anyway, your game's own code (not the SDK) can keep a
  JSON array of `{ "event": ..., "data": ... }` at
  `/tmp/ravensight-exit.json`, the in-memory file system love.js provides,
  replacing it whenever the state worth reporting changes:

```lua
local json = require("ravensight.json")

local function setExitEvents(list)   -- e.g. { { event = "run_abandoned", data = { sector = 3 } } }
  local f = io.open("/tmp/ravensight-exit.json", "w")
  if f then f:write(json.encode(list)); f:close() end
end
```

  On `pagehide` the bridge reads it through `Module.FS` (when present),
  empties it (removes the file, or writes `[]` back), so it is sent at most
  once, tracks each entry and asks the page's SDK to flush, passing the
  size of the batch already in flight so those events are not sent twice.
  A mailbox over 64 KB is discarded unread, and at most 200 entries are
  sent. Its listener uses the capture phase so it runs before the SDK's own
  `pagehide` handling, which still sends `game_exited` as before. Nothing is
  sent from the mailbox while the player has tracking off. It is best effort
  and never throws into the page.

## Reference

### `ravensight.init(options)`

| Option | Default | Notes |
| --- | --- | --- |
| `ingestKey` | none | Your game's publishable key. Missing or empty, the SDK is inert on the desktop (see "Public builds"). Not needed in a web build. |
| `optional` | `false` | `true` silences the one warning an inert start prints. |
| `consent` | `"opt_out"` | `"opt_in"` sends nothing and makes no device id until `setTrackingEnabled(true)`. |
| `distribution` | none | A short label sent on the session, such as `"native-release"`. |
| `apiUrl` | `https://api.ravensight.io` | With or without `/api/v1`. |
| `gameVersion` | `1.0.0` | Sent with every session. |
| `enabled` | `true` | `false` sends and queues nothing for this run, and is not saved. `setTrackingEnabled` still saves the player's choice, and `isTrackingEnabled()` reports it, but neither turns the SDK on. |
| `maxQueueSize` | `500` | Unsent events kept. The oldest are dropped first. |
| `flushInterval` | `2` | Seconds an event waits so it can go out with others. 50 waiting events go at once. |
| `handleQuit` | `true` | Hold the quit up to 1.5 seconds to send the last events. |
| `transport` | automatic | `"https"`, `"winhttp"`, `"libcurl"` or `"curl"` to try first, or `"web"` for the love.js bridge (chosen for you in a web build). |
| `synchronous` | `false` | Send on the game's own thread instead of a background one. Each request then blocks the frame it is sent from. For games or platforms without `love.thread`. |
| `timeout` | `15` | Seconds per request. |
| `debug` | `false` | Print informational messages too. Warnings always print. |
| `performance` | `false` | Sample the frame rate once a second and send one `health` event per session. See "Typed events". |
| `errorCapture` | `true` | `false` turns automatic error capture off for this game build. See "Error capture". The manual `ravensight.error` still works. |
| `playtestControl` | `true` | `false` keeps the playtest pause hook off for this build, even in a playtest run. See "Playtest time control". |
| `playtestFrames` | `true` | `false` stops the SDK sending the playtest runner pictures of your game's screen. See "Game frames for the playtest". |

### Functions

| Function | What it does |
| --- | --- |
| `track(name, data)` | Queue an event. `data` is a flat table of strings, numbers and booleans. Safe before the session is ready. |
| `purchase(amount, currency, itemType, itemId, opts)` | A real-money purchase. See "Typed events". |
| `resource(flow, resource, amount, opts)` | A resource entering (`"source"`) or leaving (`"sink"`) the economy. |
| `progression(status, p1, opts)` | A progression step: `"start"`, `"complete"` or `"fail"`. |
| `error(severity, message, opts)` | An error or warning, with an optional stack. |
| `trackAd(network, format, result, opts)` | An ad lifecycle step. Returns `true`, or `false` and the reason when a field is malformed (nothing is sent). See "Ads and attribution". |
| `trackAdRevenue(network, format, placement, revenueMicros, currency, opts)` | A paid impression (`result` `shown`). |
| `microsFromDecimalString(text)`, `microsFromRevenue(number)` | Revenue in micros as a digit string, without multiplying a float. |
| `setAttribution(attribution)` | Where this install was acquired, sent once per install. |
| `setCampaignLink(linkId)` | Send a Ravensight campaign link id with the next session. Returns `true`, or `false` and `"invalid_link"` (or `"use_javascript"` in a web build, where the page reads it). See "Campaign links". |
| `getDeliveryStats()` | Desktop: events let go of since launch, `dropped_overflow`, `dropped_too_old`, `dropped_refused`. |
| `samplePositions(getter)` | Sample where the player is, once per interval, when the game's settings turn it on. Returns `true`, or `false` and `"not_a_function"`, `"not_started"` or `"not_on_web"`. See "Sampled positions". |
| `stopSamplingPositions()` | Stop sampling positions. |
| `isSamplingPositions()` | `true` while samples are being scheduled. |
| `flush()` | Send what is queued now instead of waiting for the timer. |
| `submitFeedback(message, category, rating)` | Send player feedback. `category` is optional and one of `bug`, `suggestion`, `complaint`, `praise`, `playtest` or `other`; `rating` is optional and a whole number from 1 to 5. Needs an open session. Returns `true` when sent, or `false` and a reason (`"invalid_category"`, `"invalid_rating"`, `"no_session"`, `"empty_message"`, `"tracking_disabled"`, or `"not_started"` before `init`, with `enabled = false` or while inert) when refused before sending. |
| `setTrackingEnabled(enabled)` | The player's choice, remembered across launches. `false` drops the queue and sends nothing, not even the startup check. With `consent = "opt_in"`, `true` is the yes that starts everything. |
| `isTrackingEnabled()` | `false` when the player opted out (or has not opted in), or tracking is switched off for your game. While inert or with `enabled = false`, the player's saved choice. |
| `enabled()` | `true` only while the SDK is running and collecting. `false` when inert, with `enabled = false`, opted out, switched off by the server or after a refused key. |
| `resetDeviceId()` | Start a fresh analytics identity for this install. |
| `identify(accountId)` | Link this device to your game's own account after sign-in. Returns `true`, or `false` and a reason. See "Identify players who sign in". |
| `resetIdentity()` | On sign-out: forget the account and switch to a fresh device id. |
| `isIdentified()` | `true` while an account is set by `identify()`. |
| `getDeviceId()` | This install's random id. `nil` while inert, in a web build, and with `consent = "opt_in"` before the first yes. |
| `setPlaytestContext(ctx)` | Puts a running game into playtest mode. `ctx` needs `token` and `run_id` (plus optional `persona`, `job_id` and `tier`), the same values the playtest CLI passes as `RAVENSIGHT_PLAYTEST_*` variables; it uses a throwaway device id, ignores the player's opt-out, and tags every event as synthetic. `init` already does this when those variables are set, so a game never needs to call it by hand. |
| `getTransport()` | How requests are sent here, or `nil` if nothing works. |
| `on(event, fn)` | Listen for an SDK event. Returns a function that stops listening. |
| `update(dt)` | Call every frame. Delivers answers and runs the batching timer and retries. Pass `dt` so `performance` sampling can use it; with no argument it reads `love.timer.getDelta()`. |
| `quit()` | Return it from `love.quit`. |

### Events

| Event | Arguments | When |
| --- | --- | --- |
| `session_ready` | | A session is open. |
| `session_failed` | `reason` | Opening a session failed. It is retried for you. |
| `tracking_disabled` | `source` | `"server"` when tracking is switched off for your game, `"player"` after an opt-out (or at start with `consent = "opt_in"` before a yes), `"key"` when the key was refused and the run stops. |
| `events_flushed` | `count` | A batch was accepted. |
| `flush_failed` | `reason` | A batch failed. It is retried for you. `"event_too_large"`: one event's data was over 8,192 bytes as JSON and the event was dropped, not retried. |
| `feedback_submitted` | | Feedback was accepted. |
| `feedback_failed` | `reason` | Feedback failed, including `"no_session"` when sent too early, `"invalid_category"` and `"invalid_rating"`. |
| `event_tracked` | `name, data` | Every queued event, with the data actually queued: a copy of yours, carrying `rs_event_id` (and the playtest tags in a playtest run). Changing it does not change the queued event's data in your table. |

```lua
ravensight.on("tracking_disabled", function(source)
  print("analytics off:", source)
end)
```

### Typed events

A typed event is an ordinary event that carries reserved `rs_*` properties,
so Ravensight can read a purchase, a resource flow, a progression step, an
error or a health sample without a schema. The four helpers below only build
those properties and call `track`, so queueing, batching, retries, opt-out
and playtest runs work exactly as for any other event, and each helper
returns what `track` returns. They never raise on bad input: a wrong value is
sent as given and the server flags it, which shows on the Implementation
health card.

Each helper takes an optional last `opts` table. `opts.name` replaces the
default event name, and `opts.props` is a table of extra properties that is
merged first, so the reserved keys always win.

```lua
-- 4.99 USD. amount is whole minor units (an integer or a digit string);
-- the currency is upper-cased for you. Event name: "purchase".
ravensight.purchase(499, "usd", "bundle", "starter_pack", {
  cart = "cart_81", transactionId = "txn_1029",
})

-- Gold earned and spent. Event name: "resource_source" or "resource_sink".
ravensight.resource("source", "gold", 120)
ravensight.resource("sink", "gold", 40, { itemType = "weapon", itemId = "iron_axe" })

-- Event name: "progression_start", "progression_complete" or "progression_fail".
ravensight.progression("start", "world1", { p2 = "level3" })
ravensight.progression("complete", "world1", { p2 = "level3", p3 = "boss", score = 1250 })

-- severity: debug, info, warning, error or critical. The message is cut to
-- 200 characters and the stack to 2000. Event name: "error".
ravensight.error("critical", "save file would not load", { stack = debug.traceback() })
```

| Helper | Reserved keys it sets |
| --- | --- |
| `purchase` | `rs_kind="purchase"`, `rs_amount`, `rs_currency`, `rs_item_type`, `rs_item_id`, and when given `rs_cart` and `rs_transaction_id` (`opts.cart`, `opts.transactionId`) |
| `resource` | `rs_kind="resource"`, `rs_flow`, `rs_resource`, `rs_amount`, and when given `rs_item_type` and `rs_item_id` (`opts.itemType`, `opts.itemId`) |
| `progression` | `rs_kind="progression"`, `rs_status`, `rs_p1`, and when given `rs_p2`, `rs_p3` and `rs_score` (`opts.p2`, `opts.p3`, `opts.score`) |
| `error` | `rs_kind="error"`, `rs_severity`, `rs_message`, and when given `rs_stack` (`opts.stack`) |

#### Frame rate and memory, opt in

Pass `performance = true` to `init` and call `ravensight.update(dt)` from
`love.update(dt)`. The SDK samples the frame time once a second, keeps at
most 600 samples, and sends one `health` event per session with the median
and the 10th percentile of frames per second (`rs_fps_median`, `rs_fps_p10`).
On the desktop it also adds the Lua heap in megabytes (`rs_memory_mb`) and
`rs_boot_ms`, the processor time the process had used when the SDK started.
It is sent when the game quits (through `ravensight.quit()`), never once a
second and never from `update`. If no full second was ever sampled, nothing
is sent.

In a love.js web build Lua cannot run when the page is hidden, so it hands
the page its latest summary every ten sampled seconds (printed as a `health`
line that the bridge keeps, not sends), and `ravensight-love-bridge.js` sends
the latest one as the `health` event once, just before the page hides. Use
the bridge from this release for that; an older bridge prints the line and
sends no health event. The web summary has no memory or boot figure.

An Android or iOS build has no quit to hook, so it sends no health event
yet.

## Sampled positions

`samplePositions(getter)` shows where players spend their time on a Level
heatmap. Give it a function that returns where the player is, in your game's
own world units, and the level name, or `nil` when there is nothing to
sample (a menu, a cutscene):

```lua
ravensight.samplePositions(function()
  if not player then return nil end
  return player.x, player.y, currentLevel
end)
```

A table `{ x = , y = , level = }` works too. It is off by default: the studio
turns it on in the game's settings and picks how often, every 2, 5, 10, 30 or
60 seconds. Until then the SDK never calls your function. The samples run
from `ravensight.update`. Each sample is one `rs_position` event with
`rs_kind` `position`, `rs_x`, `rs_y` and `level`, sent like any other event,
so it is one event on the event meter: at every 5 seconds, an hour of play is
720 events. Turning it off in the settings stops the samples, also for builds
already shipped.

- At most 3,600 samples a session; the count starts over with a new session.
- Nothing without a key or the player's consent, while tracking is off, or
  while the window is minimised.
- A function that raises an error or returns something else (no level, a
  `nan`) sends nothing and logs one warning; the game keeps running.
- Calling it again replaces the function. `stopSamplingPositions()` stops it,
  and so does the quit.
- Desktop only for now. In a love.js web build it returns `false` and
  `"not_on_web"`, since the page's JavaScript SDK reads the game's settings.

## Error capture

On by default. When your game crashes, the SDK sends the error as one
ordinary `error` event: one captured error is one event on the shared event
meter, with no separate price. Everything below happens on the player's
device, before anything is queued.

**What it hooks.** `love.errorhandler` (the handler LÖVE runs on an uncaught
Lua error). The SDK keeps the handler that was there before, yours or LÖVE's,
and calls it with the same message, so your error screen still shows. It
also wraps `print`, only to keep the last 20 lines in memory for the trail
(below); `print` still prints exactly what it did. LÖVE has no log levels,
so a printed line is never captured as an error by itself.

**The event.** `rs_kind = "error"`, `rs_source = "crash"`,
`rs_severity = "critical"`, `rs_message` (the error, at most 200 characters)
and `rs_stack` (the Lua traceback, at most 2,000). Before queueing, both are
scrubbed: emails become `[email]`; bearer tokens, JWT-shaped strings, `gt_`
keys become `[token]`; a run of 32 or more letters, digits, `+`, `/`, `=`,
`_` or `-` becomes `[token]` unless it is a code name or a file path. A word
is lowercase, CamelCase or a short acronym, always under 32 characters, with
any digits only as one run of at most 4 at its end (`slot2`, `Level2`), and
an all-caps part with a digit at most 3 characters (`UE5`). A code name has
no digit and no `/`, is made of words, and is followed by `(` or sits right
after `.` or `::`; a long name anywhere else becomes `[token]`. A file path
is made of words, and starts with `/` or has a real file extension (a dot
and 1 to 6 letters or digits that end there) after it. Paths keep their files while secrets, with or without digits or
slashes, do not; IP addresses become `[ip]`, short forms included (`::1`,
`fe80::1`, `::ffff:1.2.3.4`); `/Users/<name>`, `/home/<name>`,
`C:\Users\<name>` and `C:\Documents and Settings\<name>` become `~`, the
whole name, spaces included; a URL loses its query and fragment, even when it
is joined to the word before it. The device checks its scrub against the
server's own test cases, timing cases included.

**It survives the crash.** The crash is written to the save folder (the same
`ravensight_queue.json` used on quit) before your handler runs. While the
error screen is open the SDK keeps sending from its background thread, and
once the crash is delivered the file is emptied. If the process dies first,
the next launch sends it. With `synchronous = true` (no background thread)
nothing is sent from the error screen, since a request would freeze it: the
saved crash goes on the next launch.

**When it is on.** Only with a key, after the player's consent (with
`consent = "opt_in"`, after `setTrackingEnabled(true)`), with `errorCapture`
not `false`, and while your game's error capture switch in the dashboard's
game settings is on. The switch arrives on the session answer. A crash
before that answer (in `love.load`, for example) is still saved, at most 5,
to `ravensight_crash.json` in the save folder, with no trail since the
switch is not known yet. It is sent once a session answer, this launch or
the next, says capture is on, and discarded unsent if it says off. A saved
crash older than 30 days is deleted unsent. A player opt-out or
`resetDeviceId()` stops capture at once and deletes that file.

**The trail.** Off unless your game's trail switch is on. Then a crash
carries `rs_trail`: up to the last 20 lines your game printed, oldest first,
each `+<ms since start> info <text>`, scrubbed and cut to 120 characters,
1,500 in all. The SDK's own `Ravensight:` lines are never in it. The trail
is kept in memory only and is never sent on its own.

**Limits on the device.** Per launch: 30 captures, 3 for the same error
(type, message with numbers and quoted text taken out, and first game frame),
10 trails, and no more than 6 a minute. Past a limit the capture is dropped
silently. Captured errors queue behind your gameplay events, so an error
burst can never hold gameplay back, and they are the first to go when the
queue is full. A batch the server refuses as too large (413) is split like a
400 and the bad event dropped, never retried as is.

**What is never sent.** Nothing about the machine, no file contents, no
query strings, and nothing from the SDK's own requests or log lines.

**Manual errors are unchanged.** `ravensight.error(severity, message, opts)`
works as before, is not limited or scrubbed on the device (the server
scrubs it) and is never blocked by the switch.

**On the web.** A love.js build runs the same `love.errorhandler` hook and
hands the crash to the page as an ordinary `track` line, which the bridge
passes to the JavaScript SDK's `track`. Neither the Lua side nor the bridge
sees the game's error capture switch there. The event carries
`rs_source = "crash"`, so when the switch is off the server drops it before
it is counted, free. A web crash carries no trail. A Lua error never reaches
the page as a JavaScript error, so the JavaScript SDK's own capture does not
send it a second time. The device limits above still apply on the Lua side.

**One visible difference.** A traceback LÖVE prints for a crash has one more
line, the SDK's handler, between your code and LÖVE's.

## What it sends, and what it does not

- **A random device id per install**: 32 hex characters, a dash and the OS
  name, generated from the operating system's random source on first launch
  and saved in your game's save folder. It is not derived from hardware or an
  account, and `resetDeviceId()` replaces it.
- **A salted hash of your own account id**, only when your game calls
  `identify()`, once per session (see "Identify players who sign in").
- **A campaign link id**, once, on the first session after your game calls
  `setCampaignLink()` (see "Campaign links").
- **The events you track**, with a timestamp, your game version and the OS,
  and an `rs_event_id` in each event's data (see "Public builds").
- **Your `distribution` label**, if you set one.
- **Crashes**, scrubbed on the device, unless you pass `errorCapture = false`
  or switch capture off for the game (see "Error capture").
- **The GPU name** on the session (`device.gpu`, the device name from
  `love.graphics.getRendererInfo()`), at most 128 printable characters. LÖVE
  reports no device model or OS version, so none is sent. It is not a
  hardware identifier. Country is never sent by the SDK.
- **No advertising identifier, no names, no emails.** There is no field for
  them, and `identify()` refuses any value containing `@`.

That is why a game using it needs no tracking permission prompt. The
[privacy label section of the docs](https://ravensight.io/docs/#privacy-label)
has the exact answers for the store forms.

Ravensight ships no consent screen. If your game shows one, wire it to
`setTrackingEnabled` and `resetDeviceId` (see "Telling players" below). To
send nothing until the player agrees, pass `consent = "opt_in"`.

## Telling players

You do not need a permission prompt, but saying what the game sends is good
manners. A paragraph your game can show, in a settings screen or on its
store page:

> This game sends anonymous gameplay events (what happens in the game, never
> who you are) to Ravensight so we can improve it. You can turn this off in
> Settings at any time.

And the toggle behind "turn this off":

```lua
-- an "Analytics" switch in your settings screen
function setAnalytics(on)
  ravensight.setTrackingEnabled(on)   -- remembered across launches
end

-- a "Forget me" button: a fresh random identity from now on
function forgetMe()
  ravensight.resetDeviceId()
end
```

## How requests are sent

LÖVE 11 has no built-in HTTPS, and the API only accepts HTTPS, so the SDK
uses the first of these that works:

1. **`require("https")`**: built into LÖVE 12, or the lua-https library if
   you added it to an 11.x game.
2. **WinHTTP** on Windows, the HTTP library every Windows version ships,
   called through LuaJIT's FFI.
3. **libcurl** on macOS and Linux, the system's own copy, through the FFI.
4. **The `curl` command** on macOS and Linux, if libcurl would not load.

Nothing native is bundled. If none of them works, the SDK prints one warning,
keeps events queued, saves them when the game quits and tries again next
launch. `getTransport()` tells you which one is in use.

## Delivery

On the desktop (a love.js build delivers through the page's JavaScript SDK):

- The session opens once the startup settings check is answered. Events
  tracked while it is out are queued, and the answer (or its timeout)
  opens the session. A timeout or a server error still counts as tracking
  on; only an explicit "off" stops it.
- Events are batched: a request goes out 2 seconds (`flushInterval`) after
  the first waiting event, or at once when 50 are waiting, on `flush()`, on
  quit, and when a session opens with events waiting. Up to 50 events per
  request. With `debug = true` each accepted batch prints `events_flushed N`.
- **Saved queue.** Unsent events are written to
  `ravensight/queue-<16 hex>.json` in the save folder (one file per ingest
  key, named by a hash of the key) whenever the queue changes: once per
  frame for events you track, at once for removals and on quit. A temporary
  file is renamed over the old one, so a partial write never replaces a good
  file. A captured error's `rs_trail` is never written to it. At most 500
  events are kept, oldest dropped first (an automatic error is always
  dropped before a gameplay event, and queues behind gameplay), and events older
  than 89 days are dropped when it is read. The 0.5 `ravensight_queue.json`
  is read once and removed.
- **Device backups.** The file holds origin stamps and scrubbed error
  captures, so it stays out of backups. On macOS the SDK marks it excluded
  from Time Machine itself, on every write and on a file it reads at start;
  a failed call is retried once, then logs one warning (never the file's
  contents) and the queue is still written. LÖVE gives Lua no way to do this on mobile, so
  the game does it:
  - **Android:** the save folder is in the app's internal files, which Auto
    Backup copies. Turn backup off (`android:allowBackup="false"`) or add a
    backup rules file that excludes the save folder's `ravensight/`
    subfolder, in both `full-backup-content` and `data-extraction-rules`.
  - **iOS:** set `NSURLIsExcludedFromBackupKey` on the save folder's
    `ravensight/` subfolder from the app's native code.
  - Windows and Linux have no common way to say it; nothing is done there.
- **Removed only when delivered.** An event leaves the file only after a 2xx
  answer, or a 400 that refuses it, and that removal is saved first.
- **Origin.** Each session's events are saved with the session answer's
  `origin`, and a later launch sends them with it, so the server files them
  under the session, build and platform they happened in. The origin's
  `stamp` is a credential for that old session, kept only in the queue file.
- **Compression.** A request body of 1,024 bytes or more is sent gzip
  compressed (`love.data.compress`). A 415 (or a 413 for one event) is sent
  once more uncompressed.
- **Signing.** When the session answer has `signing` (public keys), every
  batch carries `X-Ravensight-Timestamp` and an HMAC-SHA256
  `X-Ravensight-Signature` over the uncompressed body, with the clock
  corrected by the server's time. The secret stays in memory.
- **Retries.** A failed request is retried after 10 seconds, doubling up to
  5 minutes, each wait multiplied by a random factor from 0.5 up to 1;
  `flush()` cuts that wait short. A 429, or a 503 with Retry-After, waits
  exactly the server's time, which `flush()` never cuts. A batch 401 opens a
  new session once, then waits for the backoff.
- **Refusals.** A 400 naming one event by `index` drops that event and resends
  the rest. Only `batch_too_large` and 413 halve the batch. Any other 400
  drops the request's events. A refused key (401
  or 403 on the settings check or the session, or a 403 on a batch) stops the
  SDK for the rest of the run; the queued events stay on disk for the next
  launch. So does the kill switch.
- An event whose data is over 8,192 bytes as JSON is dropped before it is
  queued.
- Turning tracking off as the player, or `resetDeviceId()`, deletes the saved
  queue.

## Ads and attribution

```lua
-- A paid impression. Revenue is MICROS as a digit string: 0.0015 USD is "1500".
ravensight.trackAdRevenue('admob', 'rewarded', 'level_end', '1500', 'USD')
ravensight.trackAdRevenue('applovin', 'interstitial', nil, ravensight.microsFromRevenue(revenue), 'USD')
-- Clicks, rewards and failures carry no revenue.
ravensight.trackAd('applovin', 'rewarded', 'rewarded', { placement = 'shop' })
-- Where this install came from, once per install.
ravensight.setAttribution({ source = 'store_referrer', campaign = 'spring' })
```

`format` is one of `banner`, `interstitial`, `rewarded`, `native`,
`app_open`, `other`; `result` one of `shown`, `clicked`, `failed`,
`rewarded`. Revenue goes on `shown` only, always with a three letter
currency, never converted, and never as a fraction:
`microsFromRevenue` formats the number to 6 decimals and
`microsFromDecimalString` rounds half up on the digits. A malformed call
returns `false` and a reason and sends nothing. The events are `rs_ad` and
`rs_attribution` unless you pass `name`.

`setAttribution` takes `source` (`utm`, `store_referrer`, `organic` or a
partner name), `network`, `campaign`, `adset`, `creative` and `touchTime`
(epoch milliseconds). A flag in the save folder (`ravensight_attribution`)
stops later calls; `resetDeviceId()` clears it. Pass `getDeviceId()` to an
attribution partner as its customer user id so its install callback names
this device.

## Campaign links

A Ravensight campaign link adds `rs_link=<link id>` to the address it
redirects to.

- **Web build: nothing to call.** The page's JavaScript SDK reads `rs_link`
  from the page address (`location.search`) once, when it is constructed,
  and sends it as `campaignLink` with the first session it opens
  (`ravensight` 0.8.0 or newer on the page). `setCampaignLink()` returns
  `false, "use_javascript"` there.
- **Desktop: pass it on yourself**, from the address your game was opened
  with, such as a custom URL scheme or deep link that hands it to the game
  on the command line. Call `setCampaignLink()` before `init` if you can; a
  later call goes with the next session the SDK opens.

```lua
-- The rs_link value of an address such as
-- mygame://open?rs_link=64b0000000000000000000a1
local function rsLinkFrom(address)
  local query = address:match('^[^#?]*%?([^#]*)') or ''
  for pair in query:gmatch('[^&]+') do
    local key, value = pair:match('^([^=]*)=?(.*)$')
    if key == 'rs_link' then return value end
  end
end

function love.load(args)
  for _, a in ipairs(args) do
    local id = rsLinkFrom(a)
    if id then ravensight.setCampaignLink(id) break end
  end
  ravensight.init({ ingestKey = 'gt_live_...', gameVersion = '1.0.0' })
end
```

`setCampaignLink(linkId)` returns `true` when the value is a link id (24 hex
characters, in any case), which then replaces a link still waiting. For
anything else it returns `false, "invalid_link"` and nothing changes. The id
goes lowercased, as `campaignLink`, on the session:

- **Sent once.** Only a session answer with a token clears it, so a failed
  attempt keeps it for the next one. Later sessions carry none.
- **Same consent as everything else.** With `consent = "opt_in"` it goes
  with the first session after the player's yes. An opted out player, a run
  with `enabled = false` or without a key sends nothing, and a playtest run
  never sends it.
- **Nothing is stored.** The id is one your studio made, not personal data.
- The server keeps it only when it names a link of the same game. The player
  and the session are then counted on the Campaign links page, by link, and
  those players open in Player insights.

## Playtest

Ravensight Playtest has no LÖVE adapter yet. If you drive a LÖVE build
through the desktop automation server or a custom bridge, the SDK reads the
same `RAVENSIGHT_PLAYTEST_TOKEN` and `RAVENSIGHT_PLAYTEST_RUN_ID` variables as
every other SDK: it then uses a throwaway id and tags every event as
synthetic, so persona sessions never mix with real players.

### Playtest time control

A playtest runner can pause your game while its playtester decides what to
do, slow it down, or run it for an exact stretch of game time, so a slow
decision never costs the player a life. LÖVE has no global game clock the
SDK could stop, so your game does it: multiply your `dt` by
`ravensight.playtestTimeScale()` and register a handler.

```lua
function love.load()
  -- Register before the first ravensight.update.
  ravensight.setPlaytestTimeHandler(function(scale) return true end)
  ravensight.init({ ingestKey = "gt_live_..." })
end

function love.update(dt)
  ravensight.update(dt)
  local gameDt = dt * ravensight.playtestTimeScale() -- 0 while paused
  world:update(gameDt)
end
```

- `ravensight.playtestTimeScale()` is `0` while the runner holds the game
  paused, a number below 1 while it slows the game, and `1` otherwise. It is
  always `1` outside a playtest run.
- `ravensight.setPlaytestTimeHandler(fn, unscaledTimeStops)`: `fn(scale)` is
  called whenever the scale changes and returns `true` once your game applies
  it, or `false` to refuse (the runner is told and nothing changes). When a
  pause times out or the runner goes away, the game runs again whatever `fn`
  answers: `playtestTimeScale()` is no longer `0`, and the runner is told if
  `fn` refused. Pass
  `unscaledTimeStops = true` when nothing in your game moves on real time
  while paused. `nil` removes the handler.
- **A game that does not register the handler is not paused.** Its hello
  says `pause_mode` `none`, so the runner plays it in real time, exactly as
  before.

The hook is off unless the runner launched the game with its three
variables (`RAVENSIGHT_PLAYTEST_CONTROL`, `RAVENSIGHT_PLAYTEST_TOKEN` and
`RAVENSIGHT_PLAYTEST_RUN_ID`) on Windows, macOS or Linux, so a player's build
never opens a socket. It needs no ingest key and sends no analytics. The
game connects only to `127.0.0.1`, and each side proves it holds the
launch's secret before the game obeys anything; the secret itself never
crosses the socket. A pause always ends: after 30 seconds without word from
the runner (or the time it asked for), or the moment the runner goes away,
the game runs again at its own speed. `playtestControl = false` in `init`
keeps the hook off.

#### 3D view for the playtest

A 3D game can also tell the runner where its camera and player are, so the
runner can spot a player stuck on the level, fallen out of the world, a
camera inside a wall or upside down, and moves that go nowhere. It is off
until you register a view provider, and it needs the time handler too: a
game whose hello offers no pause offers no view.

```lua
ravensight.setPlaytestViewProvider(function()
  if not camera then return nil end -- no 3D view right now (a menu, a loading screen)
  return {
    camera = { position = { cx, cy, cz }, forward = { fx, fy, fz }, up = { ux, uy, uz },
               obstructed = false, obstructed_by = nil },
    player = { name = "Player", position = { px, py, pz }, velocity = { vx, vy, vz },
               grounded = true, against_wall = false },        -- optional
    world = { min = { -30, -1, -30 }, max = { 30, 12, 30 } },   -- optional
    game_paused = false,                                        -- your own pause menu
  }
end)
```

- Positions are in metres, with Y up. Each vector is a list of three
  numbers. `forward` and `up` are the camera's directions (any length; the
  SDK scales them). `obstructed` is true when solid level geometry is inside
  the camera's near distance, and `obstructed_by` can name it. `world` is the
  box around the level's solid geometry; without it there is no "fell out of
  the world" check.
- The SDK checks the view before it answers: numbers are rounded to 3
  decimals, names are cleaned and cut to 64 characters, and a view with a
  number that is not finite or is above 1,000,000, a vector that is not three
  numbers, or no camera is sent as no view. A provider that raises an error
  also answers no view; it never stops the game or the runner.
- Register it next to the time handler, before the first `ravensight.update`,
  so the hello offers it. `nil` removes it.
- Only the playtest runner that launched the game reads the view, on the
  same machine, and only when it asks. Nothing is sent to Ravensight, and
  nothing is read when no runner asks.

#### Game frames for the playtest

The playtest runner has to see your game. Instead of capturing the screen
itself (on macOS that needs the Screen Recording permission), it can ask the
game for a picture of what it just drew. The SDK answers with
`love.graphics.captureScreenshot`: the next frame your game draws, the whole
window at its pixel size, as a PNG. This works while the runner holds the
game paused, because your game keeps drawing at scale 0, and it runs no game
time.

It is on by default and needs nothing from you beyond the time handler: a
game whose hello offers no pause offers no frames either. Keep calling
`ravensight.update(dt)` every frame, paused or not; the picture is sent on
the update after the frame is drawn.

- `playtestFrames = false` in `init` turns it off.
- `ravensight.setPlaytestFrameProvider(fn)` replaces the screenshot with your
  own picture, for example a canvas you render the game into. `fn(callback)`
  takes the next frame and calls `callback(pngBytes, width, height)`, with the
  PNG as a string and its size in pixels, either at once or later (after the
  frame is drawn), or `callback(nil)` when there is no frame right now. A
  provider you set is used even with `playtestFrames = false`. `nil` goes
  back to the default.

```lua
ravensight.setPlaytestFrameProvider(function(callback)
  local data = gameCanvas:newImageData()
  callback(data:encode("png"):getString(), data:getDimensions())
end)
```

- A picture that does not arrive within 2 seconds, is empty, is larger than
  16,384 pixels on a side or 16 MB, or a provider that raises an error is
  sent as no frame; it never stops the game or the runner.
- Only the playtest runner that launched the game asks for frames, on the
  same machine. Nothing is sent to Ravensight, and nothing is captured when
  no runner asks.

## Identify players who sign in

If your game has its own login, call `identify()` once the player signs in
and `resetIdentity()` when they sign out. One person on two devices, or
before and after signing in, then counts as one player.

```lua
ravensight.identify(account.analyticsId)  -- after your own sign-in: a random id stored with the account
ravensight.resetIdentity()                -- on sign-out
```

- **What is sent:** a salted hash of the id (`accountHash`, 64 hex
  characters, keyed with your game's own salt from the session answer) and
  the session token, once per session. The raw account id, an email or a
  name is never sent and never saved; until the first session answer the id
  is held in memory only.
- **Pass a random, high-entropy id**, such as a random UUID or a random
  analytics id you make once for each account and store with it, never a
  sequential database key, an email, a name or a handle. Your game's salt
  reaches every copy of the game, so anyone could hash 1, 2, 3 and onward
  and match a guessable id; a random one cannot be guessed. The hash is
  still a pseudonymous identifier for the player: declare it in your game's
  privacy notice. Pass it as a string; a whole number is accepted and used
  as its decimal digits, but a sequential number is exactly the guessable
  kind. A value that is
  empty, over 256 bytes of UTF-8 or contains `@` is refused: `identify()`
  returns `false` and the reason (`"not_text"`, `"empty"`, `"too_long"` or
  `"looks_like_email"`), prints one warning, and nothing changes.
- **One event per identified session** on your usage balance. The same
  account again in the same session sends nothing; a refused or failed
  request is tried once more at the next session, never in a loop. A 404
  (a server without identify) or an `invalid_account_hash` answer stops
  identify for the launch, and a second `no_session` answer in a row stops
  it until `resetIdentity()`.
- **A different account** on the same device first does `resetIdentity()`,
  which deletes the saved hash and switches to a fresh device id (as
  `resetDeviceId()` does), so the next player is not linked to the last
  one. `resetDeviceId()` alone keeps the identity.
- The hash is saved as `ravensight_identity` in the save folder, beside the
  device id. It never enters the event queue and never delays an event.
  Without a key, before an opt-in yes, or in a playtest run it is held in
  memory only; `setTrackingEnabled(false)` deletes it.
- **In a web build** the page's JavaScript SDK owns the identity: call
  `rs.identify()` and `rs.resetIdentity()` there (`ravensight` 0.12.0 or
  newer).

## How this compares with the JavaScript SDK

| | This SDK (LÖVE) | JavaScript SDK |
| --- | --- | --- |
| Automatic events | `game_started`, `game_exited` | `game_started`, `game_exited` |
| `apiUrl` | With or without `/api/v1` | With or without `/api/v1` |
| `maxQueueSize` default | 500 | 500 |
| `enabled` option | Yes | Yes |
| Player opt-out | `setTrackingEnabled(false)`, saved | `setEnabled(false)` |
| Opt-in consent | `consent = "opt_in"`, saved | Construct with `enabled: false`, then `setEnabled(true)` |
| Batching | 2 seconds after the first waiting event, or at 50 events | On a timer, or at 50 events |
| Identify | `identify(accountId)`, `resetIdentity()` | `identify(accountId)`, `resetIdentity()` |
| Campaign links | `setCampaignLink(linkId)` on the desktop; the page's SDK on the web | Read from `rs_link` on the page address; `setCampaignLink(linkId)` from 0.12.0 |
| Sampled positions | `samplePositions(getter)` on the desktop; not in a web build | `samplePositions(getPosition)` from 0.13.0 |
| Web | Through the bridge to the JavaScript SDK | Runs on the page |

## Develop

```
luajit spec/run.lua                 # the Lua test suite, no LÖVE needed
love spec/loopback                  # the playtest pause hook over a real loopback socket
node --test web/bridge.test.mjs     # the love.js bridge, Node 20 or newer
love example                        # a small game that uses the SDK (inert unless RAVENSIGHT_INGEST_KEY is set)
```

## License

MIT

## Remote configuration and experiments

Held release: deploy the platform config endpoint first. Config is public game
data, never secrets. The desktop SDK fetches it at session start, using the
existing ingest key. Register after `init`, before the next `update`:

```lua
ravensight.on('config_ready', function(source)
  movement_speed = ravensight.getConfig('movement_speed', 4.0)
end)
ravensight.fetchConfig() -- Explicit refresh, concurrent calls share a request.
```

Readiness reports `network`, `cache` or `default`. Getters never coerce types and
return copies of table values. Missing values use your fallback. Requests have a
five-second transport timeout. Invalid or offline responses preserve the last
valid document. The single persistent cache is scoped to endpoint, key, player,
platform and build; playtests never persist it. Consent changes and identity
resets discard late responses. Keep safe defaults in the game.

A fetch alone exposes nothing. The first `getConfig` read in a session marks
every running experiment in the config as exposed: from then on every event
queued carries `rs_exp_<key> = <variant>`, and one `rs_exposure` event is
sent at that moment. A new launch starts untagged until its own first read.
An experiment gone from a later fetch is no longer tagged. A well-formed
`rs_exp_<key>` your game sets itself is left alone. Tags are added when an
event is queued, so an event sent later from the saved queue keeps its
variant.
Fresh config responses consume one ordinary event; unchanged ETags are free.

For love.js, use JavaScript SDK 0.5.1 or newer and the matching bridge. Expose
`Module.FS` with `readFile` and `writeFile` on the page. The bridge returns public
config through `/tmp/ravensight-config.json` inside the game's virtual filesystem;
`ravensight.update` reads replies bound to its request ID. The first update asks
for config. The JavaScript SDK owns caching, consent and event exposure labels;
the game's first config read after each answer is passed to its `getConfig`.
A missing/older bridge falls back after six seconds, with no remote values.

### Player Reports with an explicit screenshot

Native LÖVE can now submit an opt-in Player Report using **caller-provided PNG
bytes**. Nothing captures the screen automatically. Show your own preview and
consent UI first. PNG must have a valid PNG/IHDR header, dimensions at most
1600 × 1600, and be at most 1,000,000 bytes; the server fully validates the image.
Trim private overlays before encoding. Images and prepared reports stay in memory.

```lua
-- pngBytes comes from your own explicit game capture/encoding flow.
local report, reason = ravensight.createReport({
  clientId = 'stable-report-001', -- unique for this report; reuse on retries
  message = 'The door did not open.', category = 'bug',
  png = pngBytes, consent = true,
})
if report then
  ravensight.submitReport(report, function(result, errorCode)
    -- complete: available in Player Reports; processing: accepted, still processing.
    -- Call submitReport again with THIS report to poll or retry explicitly.
  end)
end
```

A current opted-in tracking session is required. Prepared reports are bound to
that original session and player identity; a session change refuses retry instead
of creating another report. No automatic retry, session recreation, disk queue or
analytics event is generated. Existing server Player Report pricing applies.
Optional fields are `capturedAt` (Unix seconds within the last day), `source`
(`player` or `tester`), `level`, `expected`, `steps`, and `frequency`.

Pending server submissions expire after 15 minutes. The server grants at most
two upload authorizations per submission, so repeated ambiguous upload retries
can exhaust that allowance. Keep the same prepared report and client ID; do not
create another report to bypass a failed or uncertain submission. `canceled` is
terminal. Releasing the local report only frees local memory; it does not send
a server cancellation or request a refund. Text limits are checked in UTF-8
bytes, which is conservative for non-ASCII text.

Reports use bounded native libcurl or WinHTTP transfers in the existing worker;
API tokens are never attached to the separate signed storage upload. The upload
goes only to Ravensight's own file host (or today's storage host until the switch),
over https with no user info, port or fragment; any other address is refused before
anything is sent, with `invalid_upload`. Redirects are refused (a redirect answer is
`upload_failed` and is never followed), each response is capped at 64 KiB, and signed form fields precede the
binary file. Platforms lacking those transports fail closed. The legacy HTTPS
module and shell-curl fallback remain available for analytics but are not used for
screenshots. In love.js use the JavaScript SDK's report API on the hosting page;
PNG data is never printed through the console bridge.
Actual Windows Server 2022 WinHTTP x64/x86 loopback acceptance now covers binary
requests, redirects, limits and truncation; production uploads and native game
capture remain unverified. Native timeouts are best-effort phase settings,
not a strict overall wall-clock deadline. In the measured Windows Server 2022 fixture,
150/500/1,500 ms settings failed a stalled response after roughly four seconds,
while a one-second response succeeded with a 150 ms setting. This is observed
behavior, not a universal four-second floor or maximum. See
[the native acceptance record](https://github.com/Reality-Software-Entertainment/ravensight-love/blob/main/docs/WINDOWS_TRANSPORT_ACCEPTANCE.md).

## Contributing

Install the local checks once per clone: `git config core.hooksPath .githooks`. The pre-push hook then runs this repository's tests before every push, with a time limit, and refuses the push if they fail. CI runs nightly and on demand, not on pushes or pull requests, so this hook is where a change is checked first.
