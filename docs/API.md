# qr_race HTTP + WebSocket API

Base URL: whatever the operator publishes (`https://…` or `http://…`). All
bodies are JSON, all payload bytes are base64 in JSON.

## Authentication

```
POST /v1/auth
{ "token": "<bearer token>" }
```

- `200` → `{ "session_id": "s-…", "user_id": "…", "expires_at_ms": 123, "admin": false }`
- `401` on an unknown token.

A legacy `code` field is still accepted and verified if explicitly provided, but
the product flow no longer asks for TOTP.

`admin` is retained as a server-governance flag; it no longer controls any
module-upload UI (the module catalog was removed).

Every other route requires `Authorization: Bearer <session_id>`. Sessions expire
after 12 hours by default; an expired session is `401` and the client must
authenticate again.

### WebSocket ticket

A browser cannot set an Authorization header on a WebSocket, so the upgrade
takes a single-use ticket instead:

```
POST /v1/ws-ticket        (bearer session)
→ { "ticket": "…", "expires_at_ms": 123 }
```

The ticket lives 60 seconds, is consumed by the upgrade, and cannot be reused.
Native clients may keep using the bearer header on the upgrade if they prefer.

## Rooms

A room address is the canonical string, e.g. `东京A区1B级103房`. Query parameters
carry it percent-encoded as UTF-8.

| Method | Path | Body | Result |
|---|---|---|---|
| `GET` | `/v1/health` | — | `200` `ok` (no auth) |
| `POST` | `/v1/rooms` | `{ "address": "东京A区1B级103房", "pin"?: "1234" }` | `201` + structured address; `409` if it exists |
| `POST` | `/v1/rooms/open` | `{ "address": "…", "pin"?: "1234" }` | `200` + room view + `ticket`; create/reopen, light, join in one round trip |
| `GET` | `/v1/lobby` | — | `{ "rooms": [ { address, label, host, member_count } ] }` (lit rooms with a live socket only) |
| `GET` | `/v1/room?address=…` | — | room view (below) |
| `POST` | `/v1/room/enter?address=…` | — | `200` + room view + `ticket`; join and return the first snapshot |
| `POST` | `/v1/room/guest?address=…` | — | `200` + `{ user_id, token }`; host only, max 2048 guests per process |
| `POST` | `/v1/room/light?address=…` | — | `204`; host only |
| `POST` | `/v1/room/join?address=…` | — | `204`; room must be lit (host excepted) |
| `POST` | `/v1/room/leave?address=…` | — | `204`; the host cannot leave |
| `POST` | `/v1/room/promote?address=…` | `{ "target": "user-id" }` | `204`; host only |
| `POST` | `/v1/room/demote?address=…` | `{ "target": "user-id" }` | `204`; host only |
| `POST` | `/v1/room/relay?address=…` | `{ "kind": "text", "payload_b64": "…", "compression"?: "none" }` | `200` + relay; host/co-host only; payload ≤ 16 KiB |
| `POST` | `/v1/room/relay/heartbeat?address=…` | `{ "hash": "<24 lowercase hex>" }` | `200` + `{ relay, created_at_ms }`; refresh a relay without re-uploading |
| `GET` | `/v1/room/events?address=…` | — | WebSocket event stream |

`kind` is one of `text`, `url`, `json`, `binary`. `compression` defaults to
`none` (`zstd` is reserved).

### Room view

```json
{
  "address": { "capital": "tokyo", "district": "A", "level": "1B", "room": "103" },
  "label": "东京A区1B级103房",
  "lit": true,
  "host": "host-a",
  "members": [
    { "user": "host-a", "role": "host", "last_relay": "r-1" },
    { "user": "m-1", "role": "co_host", "last_relay": null }
  ],
  "relays": [
    {
      "id": "r-1",
      "room": { "capital": "tokyo", "district": "A", "level": "1B", "room": "103" },
      "publisher": "host-a",
      "kind": "text",
      "compression": "none",
      "hash": "d1e2f3a4b5c6d7e8f9a0b1c2",
      "created_at_ms": 1700000000000,
      "payload_b64": "cmVsYXktYnl0ZXM="
    }
  ]
}
```

`last_relay` is what a client highlights on an avatar: a user with one has
scanned and may be tapped to relay onward. `role` is `host`, `co_host` or
`member`.

A room keeps its newest 64 relays / 256 KiB of payload in memory; older ones
are dropped and relays expire 40 seconds after their last publish or heartbeat.
A client that was disconnected must re-fetch `GET /v1/room` after a gap.

A room exists only while it has a live event socket: the last socket close
deletes the room, its relays and its PIN. A room that was lit/entered but never
received a socket is deleted after a 300-second idle grace period. Dark rooms
created by `POST /v1/rooms` are not swept — they stay available for later
`POST /v1/room/light`. Rooms are process-local: a restart clears them (and the
SQLite `rooms`/`room_pins` tables) even when `database` is configured.

## Events (WebSocket)

Opening `/v1/room/events?address=…&ticket=…` (or with an `Authorization` header)
subscribes the caller to one room. The server sends one JSON object per text
frame:

```json
{ "type": "relay_published", "address": { … }, "relay": { … } }
```

Types: `room_created`, `room_lit`, `member_joined`, `member_left`,
`role_changed`, `relay_published`, `relay_seen`. `relay_seen` carries
`{ "relay": "r-…", "created_at_ms": … }` and is emitted by the heartbeat route.
A client that lags is silently skipped forward by the server; it must re-sync
with `GET /v1/room` when it sees a gap.

## Status codes

| Status | Meaning |
|---|---|
| `400` | malformed address, bad base64, empty/oversized relay |
| `401` | missing/invalid/expired session; unknown token |
| `403` | authenticated but not allowed (member publishing, non-participant view, non-host control) |
| `404` | unknown room |
| `409` | room exists, room not lit, already lit, host trying to leave, duplicate co-host |
| `429` | too many failed TOTP code attempts on the legacy `code` path; the account is locked for 60 seconds |

Token-only login does not count failures. Five wrong TOTP codes in a row return
`429`; a successful code verification clears the counter.

## Config

The server reads a config file:

```json
{
  "listen": "127.0.0.1:8080",
  "database": "qr_race.db",
  "accounts": [
    { "user_id": "host-a", "token": "…", "admin": false }
  ]
}
```

`database` is optional: omit it for a fully in-memory server (tests, demos).
When set, SQLite holds `rooms` (members/roles/join-secret hash) and `room_pins`,
but the server **clears both tables on startup** because rooms are tied to live
sockets. Relays, sessions and WS tickets are always in-memory. Accounts come
from this file; after a restart the client authenticates again with the same
token and recreates the room. The optional `totp_secret` field is legacy only;
the UI never asks for a code.

`tls` is optional. When present the server speaks HTTPS; if `cert` and `key` both
do not exist it generates a self-signed pair (valid for `hosts`, defaulting to
`localhost`, `127.0.0.1`, `::1`) and writes both files. Clients must trust
`cert.pem`: browsers show a warning to accept, `curl` accepts it with
`--cacert cert.pem`, and a team can install it as a root CA. The server prints
the certificate's SHA-256 fingerprint, which native clients can pin instead of
installing a root: the Flutter connection screen has a fingerprint field, and
`qr_scan --cacert <pem>` (or `--insecure` for local testing) does the same for
the CLI. Without `tls` the server speaks plain HTTP — terminate TLS in front of
it if it is exposed beyond localhost. Browser camera scanning (`getUserMedia`)
needs HTTPS or localhost.

```json
"tls": { "cert": "cert.pem", "key": "key.pem", "hosts": ["localhost", "127.0.0.1"] }
```

Mint an account with `qr_race_server provision --user host-a` (add `--admin` for
an admin account if server governance is needed) and paste the JSON line into `accounts`.

CORS is permissive (any origin, any header) so the Flutter web build can call
the API from another origin. Tighten it if the server is exposed beyond a
trusted network.




### Pairing PIN

The PIN path is independent of the address path: a host starts a room with only a
PIN, and a member enters it with only the same PIN.

- `POST /v1/rooms/start-by-pin` body `{ "pin": "1234" }`: returns `{ "address": "...", "created": true|false }`. If the PIN is unused the server creates and lights the synthetic address `南极1234` (`Capital::Antarctica` namespace — no geographic inventory is consumed) and binds the PIN to it. If the PIN already exists it returns that room.
- `POST /v1/rooms/pin` body `{ "address": "...", "pin": "1234" }` changes the PIN of an existing room (host only).
- `GET /v1/room/by-pin?pin=1234` resolves a PIN without creating anything.

PINs are four ASCII digits, unique among rooms, and persisted in SQLite `room_pins`. Address-based create/enter remains a separate path and does not carry a PIN.

