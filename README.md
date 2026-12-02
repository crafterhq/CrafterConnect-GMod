# Crafter Connector for Garry's Mod

Delivers Crafter store purchases to a Garry's Mod server. Protocol: backend `docs/architecture/game-connectors.md`
(catalog game `gmod`, platform `gmod`, identity type `steam64`; backend flag `GAME_CONNECTOR_GMOD`). Transport:
**WebSocket protocol 3** (section 9) through the GWSockets binary module when it is installed, with automatic
**HTTP long-poll fallback** (sections 4.3-4.5) through Garry's Mod's built-in `HTTP()`. Without GWSockets the
connector runs HTTP long-poll only; deliveries work the same, they just arrive through the long poll (usually within
a second, as the backend answers the open poll as soon as a command is queued).

Server-side GLua only: nothing is sent to clients, no Workshop download is needed for players.

## Requirements

- A Garry's Mod dedicated server (SteamCMD app `4020`), any gamemode (sandbox, DarkRP, TTT, ...). Main branch
  (32-bit) or `x86-64` branch.
- Outbound HTTPS (and `wss://` on the same host for the WebSocket) to the Crafter API.
- Optional but recommended: **GWSockets** (see below).

## Install

1. Take `crafter-connector-gmod-<version>.zip` from the CI artifact (`connectors/gmod/`).
2. Unzip it into `garrysmod/addons/`, so that you have `garrysmod/addons/crafter_connector/addon.json` and
   `garrysmod/addons/crafter_connector/lua/...`.
3. (Optional) Install GWSockets (next section).
4. Restart the server. The console shows
   `[Crafter] Connector 1.0.0 loaded (data folder garrysmod/data/crafter, WebSocket: GWSockets)` (or
   `GWSockets not installed, HTTP long-poll`) and
   `[Crafter] Not linked yet. Create a link code in the Crafter panel and run crafter_connect <CODE> on the server console.`
5. In the Crafter panel open *Servers → Connect server*, choose Garry's Mod and copy the link code.
6. On the **server console** (or RCON; not in game) run:

   ```
   crafter_connect K7QM-4XPD
   ```

   Expect `[Crafter] Linked to store "<store>" (token cct_xxxx…)` and then
   `[Crafter] Connected over WebSocket (session …)` (or the HTTP long-poll line without GWSockets). The token is saved
   to `garrysmod/data/crafter/state.json`. Keep that file private; never share it.
7. `crafter_status` shows whether the server is linked and delivering.

### GWSockets (WebSocket module)

GWSockets (https://github.com/FredyH/GWSockets, MIT) is a **binary module**: a native library that must match the
server's operating system **and** its 32/64-bit branch. Lua addons cannot ship it for you.

1. Find the branch: run `lua_run print(jit.arch)` on the server console. `x86` = main branch (32-bit), `x64` =
   `x86-64` branch.
2. Download the matching file from https://github.com/FredyH/GWSockets/releases (use **1.4.0-Beta2 or newer**; 1.3.0
   also works, see below):

   | Server | File |
   | --- | --- |
   | Linux, main branch (32-bit) | `gmsv_gwsockets_linux.dll` |
   | Linux, `x86-64` branch | `gmsv_gwsockets_linux64.dll` |
   | Windows, main branch (32-bit) | `gmsv_gwsockets_win32.dll` |
   | Windows, `x86-64` branch | `gmsv_gwsockets_win64.dll` |

   (Linux files also end in `.dll`; that is how Garry's Mod names binary modules.)
3. Put it in `garrysmod/lua/bin/` (create the folder if needed) and restart the server.
4. Windows only: the Visual C++ 2017 (or newer) redistributable for the same architecture (x86 or x64) must be
   installed.
5. Linux only: GWSockets verifies TLS certificates against Ubuntu's certificate path. On other distributions the
   `wss://` handshake can fail; the connector then falls back to HTTP long-poll by itself (after 3 failed handshakes)
   and keeps probing the WebSocket every 5 minutes.

`crafter_status` shows `WebSocket module: GWSockets loaded` when it is picked up. If the file is present but cannot be
loaded (wrong branch, missing redistributable) the console prints
`[Crafter] GWSockets is installed but could not be loaded (...)` and the connector uses HTTP long-poll.

**Close codes.** GWSockets does not hand WebSocket close codes to Lua. 1.4.0 and newer pass the close *reason*, and
the Crafter backend closes with fixed reasons (`server_token_invalid`, `replaced`, `rate_limited`, ...), so the
connector maps them back to the protocol's close codes and applies every rule of section 9.11. With 1.3.0 (no
reason) revocation (`4001`) and store-unavailable (`4003`) are still detected from the `error` message the backend
sends before closing; every other close is treated as a network drop (jittered backoff), and repeated closes before
`welcome` can switch to HTTP long-poll early (the 5-minute probe brings the WebSocket back).

## Commands

Console commands run on the server console or over RCON only (a player gets "Run this command on the server
console").

| Command | What it does |
| --- | --- |
| `crafter_connect <CODE>` | Link this server to a store with a link code from the panel (`XXXX-XXXX`, 15 min, single use). Running it again with a new code relinks; the old token stops working. |
| `crafter_link <CODE>` | Same as `crafter_connect` |
| `crafter_status` | Version, linked yes/no, token prefix, transport (`websocket (session …)`, `http long-poll (…)`, `stopped`), WebSocket module, API URL, unconfirmed acks, commands held for offline players |
| `crafter_reload` | Re-read `data/crafter/config.json` and restart delivery |

Chat commands (`!crafter` or `/crafter`; the line is not shown to other players):

| Chat | Who | What it does |
| --- | --- | --- |
| `!crafter` | everyone | Short help: purchases are delivered to the player's Steam account |
| `!crafter link` | everyone | How to link: sign in with Steam on the store (or link Steam on the store account), with the store address from `storeUrl`. Garry's Mod uses the verified SteamID64 from Steam sign-in, so there is no in-game code for players |
| `!crafter link <CODE>` | superadmin | Links the server like `crafter_connect <CODE>`; the result goes to that player's chat and the console |

Replies of the console commands and the chat texts follow `language` (`en` or `tr`); logs stay English.

## Config (`garrysmod/data/crafter/config.json`)

Created with the defaults on first start. Edit it, then run `crafter_reload`.

| Key | Default | Meaning |
| --- | --- | --- |
| `apiUrl` | `https://api.crafter.net.tr` | Crafter API base URL |
| `serverToken` | empty | Optional: paste a token instead of running `crafter_connect` (wins over the saved one; cleared by the next successful `crafter_connect`) |
| `pollIntervalSeconds` | `10` | HTTP fallback: minimum pause after a failed cycle (min 5); normally the long poll (`wait=25`) loops |
| `onlineOnly` | `true` | Deliver only to players who are on the server |
| `commandDelayMs` | `250` | Pause between commands |
| `debug` | `false` | Verbose logs |
| `transport` | `auto` | `auto`: WebSocket (GWSockets) with HTTP fallback; `http`: HTTP long-poll only |
| `console` | `false` | Declare the `console` capability so the Crafter panel may run console commands (see below) |
| `language` | `en` | Language of command replies and chat texts: `en` or `tr` |
| `storeUrl` | empty | Store address shown by `!crafter link`, e.g. `https://store.example.com` |
| `keepAwake` | `true` | Sets `sv_hibernate_think 1`. An empty Garry's Mod server hibernates and stops timers, HTTP callbacks and GWSockets callbacks; without this the connector goes silent while nobody is online (no pings, no player-less deliveries) |

Files in `garrysmod/data/crafter/`: `config.json`, `state.json` (server id + token), `executed-commands.txt` (journal).

## Player identity

Garry's Mod servers use identity type `steam64`: the buyer signs in with Steam on the store (or links Steam), and the
backend sends the verified SteamID64 as the command's `player` / `identity.value`. The connector checks it
(`7656119` + 10 digits) before running anything (`player_identity_invalid` otherwise) and matches online players by
`ply:SteamID64()`. Bots are ignored.

## Product commands

Commands run on the server console (`game.ConsoleCommand`), exactly as a line typed on the console. Variables filled
by the connector:

| Variable | Value |
| --- | --- |
| `{steamid64}` | Buyer's SteamID64 |
| `{steamid}` | Buyer's legacy SteamID `STEAM_0:Y:Z` (what `ply:SteamID()` returns; ULX / ServerGuard ids), computed from the SteamID64, so it also works offline |
| `{player_id}` | Same as `{steamid64}` |
| `{username}` | Live in-game name if online, otherwise the SteamID64 |
| `{player_name}` | Live in-game name (the command waits until the player is online) |
| `{userid}` | The player's server user id (`ply:UserID()`, the `#userid` many console commands accept); waits until the player is online |

Backend placeholders `%steam_id%` and `%username%` also work. Unknown `{…}` tokens are left untouched.

Examples (use the console commands your admin, rank or economy addon really provides):

- `say Thanks for supporting the server, {player_name}!`
- `<your rank addon's console command> {steamid64} vip`
- `ulx adduserid {steamid} vip` (ULX)

The Source console treats `;` as a command separator, so one product command may run several console commands. A
value filled in by the connector can never contain `"`, `'`, `;`, `\`, line breaks or control characters
(`unsafe_variable` otherwise), so a player name cannot add commands.

Store rules for Garry's Mod (backend `game-product-rules.ts`, Facepunch's community server guidelines,
https://facepunch.com/legal/servers): ranks, perks, cosmetics and your own server currency may be sold; Facepunch DLC
or items (including approved Steam Marketplace items) may never be sold or unlocked; the store must not look official.

## Delivery behaviour

Protocol 3 (backend game-connectors.md section 9, conformance checklist section 10):

- **WebSocket first** (with GWSockets). `wss://<api>/website/plugin/wss?protocol=3` with
  `Authorization: Bearer cct_…` (never in the URL or logs). `hello` (protocol 3, capabilities, `onlineOnly`,
  unconfirmed acks as `resume`) → `welcome`; then the backend replays unacked commands and pushes new ones as soon as
  they are queued. `ping` every 25 s with `{online, maxPlayers}`; no message for 75 s = dead socket, reconnect.
  Timers and limits from `welcome` are honoured (message size, batch size, 20 messages/s burst 60).
- **Capabilities** `players`, `player_online`, `server_status` (+ `console` only when `"console": true`):
  `players.snapshot` after every welcome and when the online list differs at a ping, `player.join` / `player.quit`
  from `PlayerInitialSpawn` / `PlayerDisconnected`, answers to `players.list`, `player.online` and `server.status`
  (players, max players, game version, map, map uptime, tick rate). Other methods get `unknown_method`.
- **Console** (`console.exec`, opt-in): the command runs like a line typed on the server console. The Source console
  gives Lua no output, so the panel receives an empty output list.
- **Acks** go in `ack` batches (acks ready within 250 ms together, at most 100 + 100) and stay in the outbox until the
  backend's `response` says `ok`; after a disconnect they go in the next `hello.resume` (or `POST /plugin/v2/acks`).
- **Exactly once.** Each run is recorded in `executed-commands.txt` (last 2000 ids, written through a temporary file)
  before it is acked, and a command that is queued or held right now is not started a second time (in-flight set
  shared by both transports), so a redelivered or replayed id is only acked again, also after a restart or map change
  (Garry's Mod restarts Lua on every map change; the journal survives it).
- **Reconnect.** Backoff 1 s doubling to 60 s with jitter, reset after 60 s of uptime. Close codes: `4001` stops
  everything (run `crafter_connect` again); `4003` retry after 5 min; `4004` HTTP fallback, WebSocket retried after
  30 min; `4008` ≥ 30 s; `4009` ≥ 60 s plus a warning (two processes with one token); `4013` ≥ 60 s; `4029` ≥ 5 s;
  everything else backoff.
- **HTTP fallback** after 3 failed handshakes in a row (refused, timeout, no `welcome`, TLS, proxy) or `4004`: `hello`
  / `heartbeat` events, `GET /plugin/v2/commands?wait=25` long poll in a loop, `POST /plugin/v2/acks`, player events.
  The WebSocket is probed every 5 min; once a probe reaches `welcome`, the running long poll finishes, its commands
  run, and HTTP stops. `401` on HTTP stops everything like `4001`.
- **Threading.** Garry's Mod runs Lua on the main thread only: timers, `HTTP()` callbacks and GWSockets callbacks all
  arrive there, so commands run on the game thread. Pushed commands are never run inside the socket callback: they go
  through a queue that runs one command per step with `commandDelayMs` between them.
- `requireOnline` commands and commands using `{player_name}` / `{userid}` wait without an ack until the player is
  online; with online-only off they are held in memory and run when the player joins.
- Nacks: `unsafe_variable`, `unknown_variable`, `command_failed` (the console call raised a Lua error),
  `connector_unsupported` (bridge connector actions), `player_identity_invalid`.

**How commands run.** `game.ConsoleCommand(line .. "\n")` queues the line in the server's command buffer; it runs on
the next frame like a line typed on the console. The engine reports nothing back to Lua, so an unknown command or a
usage error printed by an addon cannot be told apart from success and counts as delivered. Check the console when you
set up a product (use the panel's test button).

## Logs

Logs start with `[Crafter]` and show only the first 8 characters of the token. Failed commands are logged by command
id and reason, never with the full command.

## Code layout and tests

- `lua/autorun/server/crafter_connector.lua`: entry point (server realm only).
- `lua/crafter/core/`: game-independent protocol core in plain Lua 5.1 (runs under LuaJIT in Garry's Mod and under
  Lua 5.1 / LuaJIT in CI): JSON, templates, journal, settings and files, envelope, reconnect policy, HTTP client,
  WebSocket session, delivery loop. It reaches the platform only through an `env` table (clock, timers, HTTP,
  WebSocket, data folder) and a game adapter.
- `lua/crafter/gmod/`: the Garry's Mod side: `platform.lua` (`timer.Simple`, `HTTP()`, GWSockets, `file.*`,
  `util.JSONToTable` for decoding) and `connector.lua` (adapter, console commands, hooks).
- `spec/`: busted tests against a fake Crafter backend (HTTP plugin API and protocol 3 over a fake GWSockets layer)
  with a virtual clock: the same scenarios as the C# core tests (`tests/Crafter.Connectors.Core.Tests`) — handshake,
  pushes, ack batches, resume and replay, heartbeat and dead sockets, every close code, fallback and return,
  online-only, requests, console rules, templates, journal, settings.

JSON: decoding uses `util.JSONToTable` in Garry's Mod (key conversions off, so ids stay strings) and the bundled
decoder in tests; encoding always uses the bundled encoder because `util.TableToJSON` writes an empty table as `[]`
and protocol 3 needs objects (`"data": {}`).

CI (`azure-pipelines.yml`) runs `gmod/ci/test.sh` in the official `ubuntu:24.04` image: installs Lua 5.1, LuaJIT,
LuaRocks and busted 2.2.0, runs the suite under LuaJIT and Lua 5.1 (JUnit results), and packages
`crafter-connector-gmod-<version>.zip`.

## Manual smoke test (dev environment)

Server (Linux, SteamCMD):

```
steamcmd +force_install_dir ~/gmod +login anonymous +app_update 4020 validate +quit
# x86-64 branch instead: +app_update 4020 -beta x86-64 validate
cd ~/gmod && ./srcds_run -game garrysmod -console -port 27015 +maxplayers 16 +gamemode sandbox +map gm_construct
# x86-64 branch: ./srcds_run_x64 ...
```

Rough sizing for a test server: 2 vCPU, 2 GB RAM (sandbox needs well under 1 GB; DarkRP with many addons 2-4 GB),
about 10 GB free disk for the install plus Workshop content. Open UDP/TCP 27015 only if you join from outside.

1. Install the addon (and GWSockets for the WebSocket path), set `"apiUrl"` in `data/crafter/config.json` to the dev
   API, `crafter_reload`.
2. Dev backend: `GAME_CONNECTOR_GMOD=on`. Create a link code for Garry's Mod in the dev panel, run
   `crafter_connect <CODE>`; expect the linked line and `Connected over WebSocket`. `crafter_status` shows the session.
3. Create a product with the command `say Crafter test {player_name} {steamid64}`, buy it with a Steam-linked store
   account while online: the chat shows the line, the panel shows the order delivered.
4. Buy again while offline: nothing runs; join the server: it runs within a second (online-only push).
5. `changelevel gm_flatgrass` while a purchase is pending: after the map change the command runs once
   (`executed-commands.txt` keeps the id; no second run).
6. Remove GWSockets (or set `"transport": "http"`), restart: deliveries still work through HTTP long-poll.
7. With GWSockets back and the server running, block `wss://` (e.g. a proxy without WebSocket): after three failed
   handshakes the console shows the HTTP fallback warning; unblock and within 5 minutes `WebSocket is back`.
8. Empty server for 10 minutes: the panel keeps the server online (pings continue thanks to `keepAwake`).
9. Reconnect the server in the panel with a new code: the old process logs the revoked-token line once and stops.
10. Check `console.log` / the console: no full token anywhere, only `cct_xxxx…`.
