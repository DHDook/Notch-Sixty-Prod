# Notch Sixty local API (v1)

E16 S4. Behind the `e16.local-api` flag (and `e16.automation`, which gates every command). Off by default.
S5 adds the opt-in LAN mode (TLS, pairing, Bonjour) to this spec.

## Turning it on

Settings > Shortcuts > Local API. The switch is off until you turn it on. While on, the app listens on
`127.0.0.1` and `::1`, port `47600`, and nowhere else. It stops when you turn the switch off, when the flag is
off, and when the app quits. If the port is taken, the settings page says so.

Make a token on the same page. The token text is shown once; only its SHA-256 hash is kept (Keychain). A token can be
revoked at any time; a revoked token stops working at once and its event stream is closed.

## Rules for every request

- HTTP/1.1, `GET` and `POST` only. No chunked bodies (501). Requests are at most 16 KB, headers at most 40 lines of
  4 KB each (431 / 413).
- `Authorization: Bearer <token>` on every request, including the websocket upgrade (401 otherwise).
- Requests with an `Origin` header (web pages) are refused with 403.
- At most 20 requests per second per token (429 with `Retry-After`).
- At most 4 event streams (503 `too_many_clients`). A socket that sends nothing for 5 minutes is closed; event clients
  should send a websocket ping now and then.
- Paths are under `/v1/`. Another version (`/v2/...`) is 404 `unknown_version`. Additive changes keep `v1`.
- Every response is JSON with `"api": "v1"` and the header `X-NotchSixty-API: v1`.

Errors: `{"api":"v1","error":{"code":"...","message":"..."}}`.

| Status | code | Meaning |
| --- | --- | --- |
| 400 | `bad_request`, `bad_body`, `websocket_required` | Malformed request or body |
| 401 | `unauthorized` | Missing, wrong or revoked token |
| 403 | `browser_origin` | `Origin` header present |
| 404 | `not_found`, `unknown_version` | No such path or version |
| 405 | `method_not_allowed` | Wrong method (`Allow` header says which) |
| 409 | `refused` | The control service refused; `message` is its plain reason |
| 429 | `rate_limited` | Over 20 requests a second |
| 503 | `not_available` | `e16.automation` is off |

## Endpoints

Read (`GET`):

- `/v1/status` returns `{"state": <state>}`.
- `/v1/systems` returns `{"systems":[{"id","name","outputUID"?}],"selected": id|null}`.
- `/v1/presets` returns `{"presets":[{"id","name"}],"selected": id|null}`.

Commands (`POST`, JSON object body). Each runs the same path as the app and Shortcuts, and answers
`{"ok":true,"state":<state>}` or a 409 with the refusal:

| Path | Body |
| --- | --- |
| `/v1/processing` | `{"on": true}` |
| `/v1/bypass` | `{"on": true}` |
| `/v1/room-correction` | `{"on": true}` |
| `/v1/mute` | `{"muted": true}` or `{"toggle": true}` |
| `/v1/volume` | `{"level": 0.0...1.0}` or `{"step": -0.05}` |
| `/v1/system` | `{"id": "<uuid>"}` |
| `/v1/preset` | `{"id": "<uuid>"}` |

There is no endpoint to arm or start Quiet Zone or Room Treatment, and none to choose an output. A system bound to
another output is refused ("This system is for X; choose it in Notch Sixty").

### State

`processing`, `bypassed`, `roomCorrection`, `volumeLevel`, `muted`, `controlMode`, `outputName`, `outputUID`,
`system {id,name}`, `preset {id,name}`, `quietZoneStatus` and `roomTreatmentStatus` (read-only text), and `version`.

## Events

`GET /v1/events` with `Upgrade: websocket`, `Sec-WebSocket-Version: 13` and a `Sec-WebSocket-Key`. After the 101,
the server sends one text frame at once with the current state, then one frame per change, at most 10 a second (a
change inside the window is held and sent when it ends, so the last state always arrives):

```json
{"api":"v1","event":"state","state":{"processing":true,"volumeLevel":0.5,"...":"..."}}
```

Client frames must be masked, unfragmented, 16 KB at most. Pings are answered; other client messages are ignored.

## Examples

```sh
TOKEN=n60_...
curl -H "Authorization: Bearer $TOKEN" http://127.0.0.1:47600/v1/status
curl -H "Authorization: Bearer $TOKEN" -d '{"muted":true}' http://127.0.0.1:47600/v1/mute
```
