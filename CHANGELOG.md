# Changelog

## 1.0.0

- First release for Garry's Mod servers (#699): server-side GLua addon, link with `crafter_connect <CODE>` on the
  server console, `crafter_status`, `crafter_reload`.
- WebSocket protocol 3 through the GWSockets binary module when it is installed: `hello` / `welcome` with resume of
  unconfirmed acks, pushes, ack batches confirmed by `response`, `ping` every 25 s and dead-socket detection, every
  close code of section 9.11 (mapped from the close reason GWSockets reports), jittered backoff.
- HTTP long-poll (`wait=25`) through the built-in `HTTP()`: the only transport without GWSockets, and the automatic
  fallback after 3 failed handshakes or close 4004, with a WebSocket probe every 5 min.
- SteamID64 identity, `{steamid64}` / `{player_id}` / `{username}` / `{player_name}` / `{userid}` variables with the
  shared unsafe-value rules, online-only delivery, `requireOnline`, persisted executed journal (no double execution
  across transports, restarts and map changes).
- Capabilities `players`, `player_online`, `server_status`; `console` only when enabled in `config.json`.
- `keepAwake` (default on) keeps an empty server's timers running (`sv_hibernate_think 1`).
- #760: `crafter_link <CODE>` (same as `crafter_connect`), chat `!crafter` / `!crafter link` (how to link Steam on the
  store, address from the new `storeUrl` key) and `!crafter link <CODE>` for superadmins, English and Turkish command
  replies and chat texts (`language`: `en` / `tr`), `{steamid}` variable (legacy `STEAM_0:Y:Z`).
