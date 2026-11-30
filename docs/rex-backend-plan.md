# Rex as a third session backend

Status: investigation and design proposal, 30 November 2026. Nothing here is
implemented. Base: `main` at `409fde2`.

This document covers three things:

1. What Rex's server offers its clients.
2. How a phone client built on libghostty should connect to it efficiently.
3. How Rex fits into Remux beside tmux and Herdr, and how Remux can use Rex's
   design rather than working around it.

## How claims are labelled

| Tag | Meaning |
| --- | --- |
| **[spec]** | Read in Rex's own API page, revision 19. Every Rex server serves this page at `GET /llms.txt`. The copy used here is a third party's capture from November 2026: `kivlor/rex-start` `docs/API-rev19.md`. |
| **[client]** | Read in the source of a community Rex client: `kivlor/rex-start` (Rust, libghostty), `a10y/rexrs` (Rust SDK, revision 7 codegen) or `dmmulroy/rex-sdk` (TypeScript, revision 18). |
| **[remux]** | Read in this repository. |
| **[fork]** | Checked in the pinned GhosttyKit release `ghosttykit-20261128`: its header and its static library's symbols. |
| **[snippet]** | Seen only in a search-result snippet of superlogical.com. The page itself was not reachable from this environment. |
| **[2nd]** | Mitchell Hashimoto's words, quoted by a third party. |
| **[inferred]** | My own conclusion from the items above. Check it before building on it. |

---

## 1. Summary

- **Rex sends raw PTY bytes to every client, after a Ghostty snapshot.** This
  is the opposite of Herdr, which sends rendered cells. [spec] [2nd]
  - A Rex terminal stream is a Ghostty snapshot of the server's terminal (the
    format starts with the `GHOSTSNP` magic), followed by every byte the
    program writes. Rex's own control messages ride inside the stream as
    nonce-tagged APC sequences.
  - The phone runs a libghostty replica of each terminal. That is exactly what
    Remux's GhosttyKit fork is built around: a `ghostty_terminal_producer`
    feeding a renderer-only `ghostty_terminal_surface`.
- **The control API is fully documented and meant for third-party clients.**
  "This page documents the API that every client uses, so that you can write
  your own client." [spec]
  - Control is JSON over a WebSocket (`rex.control.v1`).
  - Input is semantic and goes over control: `block.event` and `client.key`.
  - Each terminal's output has its own data WebSocket
    (`rex.data.terminal.v1`), with a 16-byte ticket handshake and exact-byte
    resume.
- **One small fork API blocks the work.** The pinned GhosttyKit already
  compiles libghostty's snapshot decoder (`terminal.snapshot.snapshot.Decoder`
  is in `libghostty-internal.a`), but no C function exposes it. Nothing can
  restore a Rex snapshot into a producer's terminal today. [fork]
  - Adding `ghostty_terminal_producer_restore*` (see section 4.3) is
    milestone 1.
  - Everything else is Swift work in Remux.
- **Transport: one SSH connection, with WebSockets running over SSH channels
  to Rex's Unix socket.**
  - The cleanest route is `direct-streamlocal@openssh.com` channels. Remux's
    `swift-nio-ssh` fork does not offer that channel type yet; it has only
    `session`, `directTCPIP` and `forwardedTCPIP`. [remux]
  - Until it does, an exec channel running a stdio-to-socket relay works with
    no fork change.
  - Rex's built-in Tailscale HTTPS listener is a second route that needs no
    SSH.
- **Rex fits Remux's shared screen protocols better than Herdr does.**
  - Its session > window > block model maps onto group > top-level (tab) >
    pane.
  - Its layout comes as a tree of fractional rects with stable split IDs.
  - Its view uses `revision` and `seq` reconciliation.
  - Scrollback arrives in the snapshot and lives on the phone, so native
    scrolling, selection and copy work as they do for tmux, without Herdr's
    remote-history route.
- **Two hazards.**
  1. Size ownership. Whoever owns a block sets its size, so a phone that
     takes ownership shrinks the Mac's pane. Remux needs a clear policy for
     this (section 4.5).
  2. Downgrades. An older Remux build cannot decode a workspace whose
     `backend` it doesn't know, and fails to load every saved workspace (see
     section 5.6).

---

## 2. What Rex's server offers its clients

### 2.1 Model [spec]

- **Session:** a group of related work, such as a project. It keeps running
  with no client attached.
- **Window:** a tab in a session. It holds one tiled layer, the layout, plus
  any number of floating layers.
- **Block:** one application. Today a block is always a terminal, made by the
  creator `com.superlogical.terminal` from the flavor
  `com.superlogical.terminal.shell`. A block can be detached, meaning it is
  running but in no window.
- **Client:** any connected program. It has a stable `client:<uuid>` ID, an
  optional label, a kind (`app`, `cli`, `agent`, `other`) and a platform
  (`ios`, ...).
- **IDs** never change and are never reused, for example
  `block:01a10d99-...`. **Labels** are names people choose.
- **Owner:** the client whose size and colours a block follows.

### 2.2 Endpoints [spec]

The server speaks HTTP on the same address clients connect to: a Unix socket,
or a named pipe on Windows. `rex server status` prints the address on its
`endpoint` line. Terminals started by `rex` have it in `$REX_SERVER`.

| Endpoint | Purpose |
| --- | --- |
| `GET /api/control` | The WebSocket for control: methods and events. |
| `GET /api/data` | One WebSocket per stream: a block's output, or file bytes. |
| `GET /api/help` | Every method's JSON Schema. Use it to generate the Swift types and to check compatibility at run time. |
| `GET /llms.txt`, `/llms.html` | The API page, built by that server for its own revision. |

A caller the server refuses, such as a Tailscale user its rules don't allow,
gets HTTP 403 on every request. [spec]

### 2.3 Control connection [spec]

- **Messages:** one JSON object per WebSocket text message. Compression with
  `permessage-deflate` (no context takeover) is optional.
- **Handshake:**
  - Within 5 s, send a `hello`. Keep it under 512 bytes and never compress it,
    because it may carry a secret. It holds `api_revision` and
    `api_min_revision` (integers), a `client` object (kind, platform, name,
    version, label) and, on reconnect, `reconnect_token`.
  - The server answers with a `welcome`:
    - `protocol` and `limits.max_message_bytes` (at least 64 KiB; this server
      allows 1 MiB).
    - `carriers`: other ways to reach the server, for example `quic` with a
      port and ALPN values.
    - `client.id`, `client.reconnect_token` and `client.resumed`.
    - `features`, the agreed `api_revision`, `api_server_revision` and
      `api_min_revision`.
  - The server translates every message to and from older revisions. If the
    two sides share no revision, it closes with 1008 and the reason names
    which side to update.
- **Requests:** `{"type":"request","id":"<unique>","method":...,"payload":{...}}`.
  - The answer is `{"type":"response","id":...,"seq":N,"payload"|"error"}`.
    Branch on `error.code`, and fall back to `status` for a code you don't
    know.
  - Responses can come back in any order. The server runs about 26 methods in
    strict arrival order: `block.event`, `client.key`, focus, layout and
    ownership methods. Everything else, including every block method such as
    `com.superlogical.terminal.write`, runs concurrently.
  - Consequence: don't send two `terminal.write` calls in flight and expect
    them to arrive in order. Wait for the first, or send one call.
- **Events:** `{"type":"event","seq":N,"payload":{"type":...,"payload":...}}`.
  - Session events arrive wrapped in `session_event` with a `session_id`.
  - Block events arrive as `block_event` with a `creator_name`, a `name` and a
    payload.
- **Merging results with events:**
  1. Apply the response.
  2. Drop events whose `seq` is at most the response's `seq`.
  3. Apply the rest idempotently.
  - For the layout, `session_view_changed` carries only the new `revision`.
    Fetch `session.view` only when that revision is higher than the one held.
    A restarted server jumps revisions above everything seen before.
- **Which events a connection receives** depends on how it attached:
  - `session.attach`: that session's events.
  - `session.attach_all` with `event_scope` set to `session` or `all`:
    server-wide events.
  - `session.bootstrap`: does `attach_all`, attaches to sessions and returns
    the server's status, all in one round trip. Use it as the first request.
  - Data streams and ownership require `attach` or `bootstrap`; `attach_all`
    alone is not enough.
- **Keepalive and limits:**
  - The server pings every 120 s and allows 60 s for each answer. Three missed
    pings close the connection with 1001.
  - A client more than 8 MiB of events behind is closed with 1008 (`event
    backlog exceeded`).
  - An event bigger than the message limit is replaced by `event_dropped`
    with the same `seq`.
- **Reconnecting:**
  - After an unclean drop, the server keeps the client for 60 s: its
    attachments, ID and scripts.
  - Send the newest `reconnect_token` to resume (`resumed: true`).
  - Events during the gap are lost and `seq` restarts at 1, so re-read the
    view.
  - Requests that were in flight may have run. Check the state before
    retrying anything that isn't idempotent.

### 2.4 Data connections and the terminal stream [spec]

**Opening a stream:**

1. Over control, call `data.connect` with `session_id`, `block_id`,
   `data_ref_id: "terminal"` and `subprotocol: "rex.data.terminal.v1"`. The
   result is a one-use ticket of 16 bytes (22 base64url characters), valid for
   60 s and only for the same user.
2. Open `GET /api/data` with the same subprotocol. Data connections are never
   compressed.
3. Within 5 s, send HELLO: `0x01` followed by the 16 ticket bytes (17 bytes).

**Handshake answers:**

- WELCOME (32 bytes): `0x81`, a 16-byte reconnect token, three zero bytes, the
  retention time in milliseconds (u32 little-endian), and a 64-bit channel
  nonce that is never zero.
- REJECT: `0x82` followed by a reason:

| Reason | Meaning |
| --- | --- |
| `0x01` | Bad or used ticket or token. |
| `0x02` | This client already has a stream for this block. Each client gets one stream per block's data source. |
| `0x03` | The stream is unavailable, or a RESUME counted too few bytes. |
| `0x04` | A limit was reached. |
| `0x05` | Malformed handshake, or a RESUME counted too many bytes. |
| `0x06` | Server failure. |
| `0x07` | Wrong subprotocol. |

**The stream:**

- After the WELCOME, it is a stream of binary messages of 1–65,536 bytes each.
  Message boundaries mean nothing.
- It begins with a Ghostty snapshot, then the program's bytes.
- Rex messages are spliced in where they are safe:
  `ESC _ rex1;<nonce-in-decimal>;<json> ESC \`. Discard any whose nonce doesn't
  match, because a program printed it.
- Message types:
  - `resize`: `cols`, `rows`, `cell_width_px`, `cell_height_px` and `owner`.
    One follows the snapshot, and another comes on every size change.
  - `theme`: foreground, background, cursor, palette changes and `scheme`.
    Each replaces the one before.
  - `child_exited`: `exit_code`. The stream stays open.
- The server ignores anything the client sends after the WELCOME.

**Resuming a stream:**

- After an unclean drop, the server keeps the stream for 60 s and holds its
  output.
- Send RESUME (25 bytes): `0x02`, the latest 16-byte token, and a u64 count of
  stream bytes consumed so far, across all of the stream's connections.
- The count must be exact. Too low gives REJECT `0x03`; too high gives `0x05`.
- A resume needs no ticket and no control connection. It continues from the
  next unseen byte, with the same nonce.

**How a data connection closes:**

| Code | Meaning |
| --- | --- |
| 1000 | Ended. A client that closes with 1000 ends the stream. |
| 1001 | Keepalive timeout. Resume. |
| 1013 `data reconnect required` | Too much output piled up while away. Start a new stream with a fresh ticket, which means a fresh snapshot. |
| 4000 `block closed` | Don't reconnect. |

### 2.5 Method surface (revision 19) [spec]

| Area | Methods |
| --- | --- |
| Connect and attach | `session.bootstrap`, `session.attach`, `session.attach_all`, `session.detach`, `session.list`, `session.view`, `session.list_blocks`, `session.list_clients` |
| Sessions | `session.create` (optionally with initial windows and layouts), `session.destroy`, `session.set_label`, `session.move` |
| Windows (tabs) | `session.new_window`, `session.close_window`, `session.focus_window`, `session.focus_next_window` / `focus_previous_window`, `session.move_window`, `session.set_window_label` |
| Blocks (panes) | `session.new_split`, `session.new_block`, `session.move_block`, `session.swap_blocks`, `session.zoom_block`, `session.focus_block`, `session.focus_direction`, `session.focus_next_pane` / `focus_previous_pane`, `session.resize_pane`, `session.set_block_label`, `session.detach_block`, `block.close` |
| Floating layers | `session.new_layer`, `session.float_block`, `session.raise_layer` / `lower_layer`, `session.resize_layer`, `session.set_layer_state`, `session.close_layer` |
| Ownership | `session.own_block` (`take` or `request`), `session.disown_block` |
| Input | `block.event` (`key`, `paste`, `mouse`, `wheel`, `focus`), `client.key` (lets Lua bindings see the key first; supports prefix sequences) |
| Terminal block | `com.superlogical.terminal.`: `write`, `resize`, `size`, `set_theme`, `format` (plain, HTML or VT), `title`, `pwd`, `process`, `program_status` (OSC 7501 agent states), `modes`, `input_mode`, `ports`, `list_dir`, `clipboard_read`, `blob_read`, `upload_begin` / `download_begin` (over the `rex.data.bytes.v1` stream), `clear`, `reset` |
| Clients and actions | `client.action`, `client.perform`, `client.reply` (answers prompts the server pushes), `client.keymap`, `client.set_script`, `client.list`, `client.inspect`, `client.set_label` |
| Server | `server.status`, `server.version`, `server.whoami`, `server.tailscale.*`, `hosts.*`, `server.config_reload`, `server.stop` |
| Lookup | `target.resolve`, `target.complete`, `help.all`, `session.help`, `session.describe_block`, `block_creator.list` |

**Key payload** for `client.key`, which mirrors Ghostty's own key event
[spec]:

- `key`: the physical W3C code in snake_case, for example `key_a`.
- `mods`: for example `shift+ctrl`, plus `_side` flags for right-hand keys.
- `consumed_mods`, `text`, `unshifted_codepoint`, `composing`.
- `action`: `press`, `repeat` or `release`.

These are the same fields as Ghostty's `ghostty_input_key_s`, which Remux
already builds in `GhosttySurfaceKeyEvent`. [remux] [inferred]

**Not specified publicly:** the `mouse` and `wheel` payloads for
`block.event`. The public JSON Schema leaves them as `any` (rexrs
`codegen/help.json`), and no community client sends them. [client]

**Session view:** windows hold layers, layers hold a split tree of nodes, and
each node has `rect: [x,y,w,h]` as fractions of the window and either a
`block_id` or a `split` (`split_id`, `direction`, `ratio`, `before`, `after`).
Windows also carry `focused_block_id` and `zoomed_block_id`, and each block
carries its `owner`. [spec]

### 2.6 Server-side architecture [2nd] [snippet]

- The server and CLI are written in Go; the low-level parts are in Zig, built
  on libghostty.
- The server parses every PTY's output into its own authoritative libghostty
  terminal. It uses that terminal for snapshots, for `format` and so on. The
  bytes are copied to clients before the server parses them, "raw like SSH".
- Hashimoto rejected screen diffs because they break native scrollback and
  selection.
- Terminals idle for 60 s are parked: snapshotted to disk, encrypted. Attaching
  to a parked terminal streams that snapshot back. [2nd]
- Remote access: SSH addresses of the form `ssh://[USER@]HOST[:PORT][/SOCKET]`,
  a built-in Tailscale (tsnet) HTTPS listener, Tailscale Serve, and the `quic`
  carrier. [snippet] [spec for carriers and Tailscale methods]
- Authentication is by network identity: Unix peer credentials, Windows SID,
  or Tailscale login. [spec]

---

## 3. Why Rex suits a libghostty phone client

| | tmux (today) | Herdr (today) | Rex (proposed) |
| --- | --- | --- | --- |
| Wire | Control mode `%output` lines on an SSH exec channel with a pty. [remux] | Bincode frames on an exec bridge (`herdr remote-client-bridge`). [remux] | JSON WebSocket for control, plus one binary WebSocket per visible block. [spec] |
| Screen content | Raw pane bytes, parsed by the fork's tmux client into per-pane terminals. | Rendered cells, re-encoded as VT by `HerdrPanePainter` into producers with no scrollback. | Ghostty snapshot plus raw bytes, fed straight into a producer. |
| History | Local terminal with 10,000 lines of scrollback. | On the server; `remoteHistory` scroll route; Find runs server-side. | Comes in the snapshot, then grows locally. Native viewport scrolling. |
| First frame | tmux capture and replay. | Full surface, then deltas. | Exact restore from the snapshot, including modes, cursor, colours and images. |
| Reconnect | Re-attach and replay. | A new hello, then a snapshot. | Control resumes by token within 60 s. Data resumes byte-exactly, with no snapshot re-sent. |
| Input | Bytes encoded by the surface through `write_cb`. | Semantic `HerdrInputEvent`. | Semantic `block.event` or `client.key`. |
| Size | tmux client size (`set_client_size`). | Server-side, with a resize lock for direct attach. | Explicit owner per block (`own_block` take or request). |

Rex fits libghostty because the server and the phone run the same terminal
engine on the same bytes.

- **No translation layer.** Herdr's cell-to-VT painter, its surface decoder and
  its remote-history route all go away.
- **Fidelity.** The phone's terminal state matches the server's:
  - modes, kitty keyboard flags, synchronized output and hyperlinks;
  - kitty graphics: upstream's snapshot decoder reports images, per the
    progress kinds in upstream `snapshot.h`. That the fork's restore keeps
    them is [inferred].
  - Scrollback travelling in Rex's snapshot is [inferred] from Snapshot v1
    covering scrollback and from Hashimoto's remarks about native scrollback.
    See section 7, item 2.
- **Cost.** Bandwidth is just program output, as with SSH. The server never
  re-renders per client, and the phone never re-paints cells.

---

## 4. Designing the phone client on libghostty

### 4.1 Transport, ranked

All Rex traffic is HTTP/1.1 WebSockets to one Unix socket on the server. Each
WebSocket needs its own byte pipe: one for control, plus one per open data
stream.

1. **SSH `direct-streamlocal@openssh.com` channels (recommended).**
   - One SSH connection carries many channels. Each channel is a byte pipe to
     the Unix socket: control on one, each data stream on another.
   - OpenSSH allows this by default (`AllowStreamLocalForwarding yes`).
   - The server identifies the peer as the sshd process's user, which is the
     login user, so Rex's peer-credential check passes. [inferred from spec
     "Unix peer credentials"]
   - **Needs:** a new channel type in `h3nock/swift-nio-ssh`.
     `SSHChannelType` has only `session`, `directTCPIP` and `forwardedTCPIP`
     at the pinned revision `14e451a`. [remux] The message carries a socket
     path string, a reserved string and a reserved u32, and mirrors the
     existing `DirectTCPIP` case.
   - Remux's existing direct-TCPIP plumbing, `RemuxSessionLiveForward`'s data
     unwrapper and child-channel opener (`RemuxSSHRootService.openDirectTCPIPChannel`),
     is the template. [remux]
2. **SSH exec relay (no fork change, ships first if needed).**
   - Each WebSocket gets an exec channel that runs a stdio-to-socket relay to
     the endpoint: `rex`'s own relay if it has one (unknown), else
     `socat - UNIX-CONNECT:<path>`, else `nc -U`, else a
     `python3 -c 'socket…'` fallback.
   - It works the way `HerdrSSHBridge` runs `herdr remote-client-bridge` (no
     pty, a ready marker, reads on demand). [remux]
   - The cost is a process per stream on the server, and dependence on a relay
     binary being installed.
3. **Tailscale HTTPS (`wss://<device>.<tailnet>.ts.net/api/control`).**
   - Rex's built-in Tailscale (`server.tailscale.enable`, with an HTTPS
     listener state in `server.status`) admits callers by tailnet login. [spec]
   - Use `URLSessionWebSocketTask` or NIO with TLS. No SSH credentials are
     needed, but the phone must be on the tailnet.
   - Worth offering as "Connect over Tailscale" for Rex servers with no SSH.
4. **The `quic` carrier.** It is advertised in `welcome.carriers` with ALPN
   values. Its framing over QUIC is not documented. Ignore it until it is.
   [spec]

**WebSocket client.** Use SwiftNIO's `NIOHTTP1` and `NIOWebSocket`. They are
already in the dependency graph (`swift-nio` 2.98.0, through Citadel), but not
yet linked as products. [remux]

- The pipeline on each SSH child channel is:
  1. the SSH data unwrapper;
  2. `HTTPRequestEncoder` and `ByteToMessageHandler(HTTPResponseDecoder)`;
  3. `NIOHTTPClientUpgradeHandler`;
  4. `WebSocketFrameEncoder` and `WebSocketFrameDecoder`, with client masking.
- `WebSocketFrameDecoder` and the client upgrader default to
  `maxFrameSize = 1 << 14` (16 KiB). [swift-nio 2.98.0 source]
  - Raise it to at least 64 KiB for data and to the welcome's
    `max_message_bytes` (1 MiB) for control.
  - Add `NIOWebSocketFrameAggregator` so control messages split into
    continuation frames arrive whole.
  - Data messages carry no meaning at their boundaries, so frames can go to the
    filter as they arrive.
- `URLSessionWebSocketTask` can't run over an SSH channel. Use it only for the
  Tailscale route.

**Endpoint discovery.** Run one exec, like `HerdrSessionDiscovery`. [remux]

- The command: `command -v rex; rex --version; rex server status`. Parse the
  `endpoint` line. If that fails, try `$REX_SERVER` and then the platform's
  default socket path.
- Then open a control connection and call `server.version` and `session.list`
  over the API itself, rather than scraping CLI output.
- Save the socket path on `SavedServer`, as `herdrExecutablePath` is saved.
- If no server is running, offer `rex server start`. Linux supports systemd
  socket activation [snippet], in which case connecting starts it.

### 4.2 The byte pipeline for one block

```text
data WebSocket binary messages (1..64 KiB, boundaries meaningless)
  -> consumed-byte counter (for RESUME; counts only bytes handed onward)
  -> RexStreamFilter: removes rex1 APCs whose nonce matches → resize / theme / child_exited
                      (everything else, including look-alike APCs, passes to the terminal)
  -> restoring:  RexSnapshotRestorer (fork API, §4.3) until the snapshot ends
     live:       ghostty_terminal_producer_feed / _resize_and_feed
  -> ghostty_terminal_surface_terminal_changed (one wake per read batch)
```

- **Placement.**
  - Put this on an actor per session, like `HerdrTerminalEngine`, with one
    replica per block. Never on the main actor. [remux pattern]
  - Producers must be called one at a time. [fork header: "All calls for one
    producer must be serialized by the caller"]
- **Resize ordering.**
  - The filter hands a `resize` and the bytes before it out in order. The
    bytes after a `resize` belong to the new grid.
  - Apply the resize together with the bytes that follow it, through
    `ghostty_terminal_producer_resize_and_feed`, so the renderer never draws
    the new grid with old content. [fork]
  - This is the same guarantee Herdr's engine relies on.
- **Theme.** Map `theme` onto the surface's colours, or onto OSC 10/11/12/4
  fed locally. A theme the phone requested with `set_theme` comes back
  through this same path, so there is one source of truth.
- **Queries.** The replica must never answer terminal queries (DA, DSR, XTGETTCAP
  and the like), because the server's terminal already answers them.
  [client: rex-start "Replicas never answer terminal queries"] The fork's
  producer has no callbacks or transport, so this holds by construction.
  [fork]
- **Side effects that arrive in-band.**
  - Title (OSC 0/2) and current directory (OSC 7) update the replica, so read
    them from it, or call `terminal.title` / `terminal.pwd`.
  - Bell and clipboard (OSC 52) arrive as block events. Read clipboard
    contents with `terminal.clipboard_read`, under the user's consent rules.
  - Agent status (OSC 7501) arrives through `program_status`, plus
    `block_event`. [spec]
- **Batching.**
  - Coalesce wakes per read, as the tmux settle work did: wait about 3 ms, at
    most 12 ms. [remux: `exp/rex-follow-settle` 55295fb]
  - Rex copies raw PTY reads to clients, so a frame drawn without synchronized
    output can still span several WebSocket messages.
  - Mode 2026 (synchronized output) is honoured by the replica anyway.

### 4.3 Fork API to add (milestone 1)

**Evidence.**

- `libghostty-internal.a` in `ghosttykit-20261128` contains
  `terminal.snapshot.snapshot.Decoder`, `terminal.snapshot.page.Decoder` and
  the `GHOSTSNP` magic. The decoder is compiled in. [fork]
- `ghostty.h` exports only these producer functions: `config_new`, `new`,
  `retain_terminal`, `feed`, `resize`, `resize_and_feed` and `free`, plus
  `ghostty_terminal_release`. It exports no `ghostty_snapshot_*`. [fork]
- Upstream libghostty-vt has `ghostty_snapshot_decoder_*`, but it returns a
  `GhosttyTerminal` of its own and not the fork's `ghostty_terminal_t` that a
  surface draws.

**Proposal:** restore into an existing producer, so the surface and
`RetainedGhosttyTerminal` survive a re-snapshot (1013, an ended stream, a fresh
attach).

```c
typedef enum {
  GHOSTTY_TERMINAL_PRODUCER_RESTORE_NEEDS_MORE,   // consumed all input, snapshot not finished
  GHOSTTY_TERMINAL_PRODUCER_RESTORE_DONE,         // snapshot applied; *consumed bytes were snapshot
  GHOSTTY_TERMINAL_PRODUCER_RESTORE_INVALID,      // not a snapshot / corrupt / unsupported version
  GHOSTTY_TERMINAL_PRODUCER_RESTORE_UNSUPPORTED_VERSION,
  GHOSTTY_TERMINAL_PRODUCER_RESTORE_OUT_OF_MEMORY,
} ghostty_terminal_producer_restore_result_e;

// Begins replacing the producer's terminal content with a Ghostty snapshot.
// The retained terminal and any surface over it stay valid; until DONE the
// surface keeps showing the previous content (or blank).
GHOSTTY_API ghostty_terminal_producer_result_e
ghostty_terminal_producer_restore_begin(ghostty_terminal_producer_t,
                                        size_t max_scrollback);

// Streams snapshot bytes in. Writes how many bytes of `data` the snapshot
// used; on DONE the remainder is live VT input for _feed.
GHOSTTY_API ghostty_terminal_producer_restore_result_e
ghostty_terminal_producer_restore_feed(ghostty_terminal_producer_t,
                                       const uint8_t* data, size_t len,
                                       size_t* consumed);

// The snapshot format versions this build decodes, for diagnostics and the
// "update Remux" message.
GHOSTTY_API void ghostty_snapshot_supported_versions(uint32_t* min, uint32_t* max);
```

**Requirements.**

- Decode incrementally. Snapshots with scrollback can be megabytes.
  rex-start's client buffers the whole thing and caps it at 64 MiB as
  "realistic"; that is fine on a desktop and wasteful on a phone. [client]
- Bound the scrollback the snapshot brings in by `max_scrollback`, trimming the
  oldest lines.
- Apply the snapshot under one hold of the terminal lock, as `resize_and_feed`
  does.
- Test it in the fork against captured Rex streams.

**Find in pane.** The surface also needs a search API over the replica's
retained history. The fork has selection, link and word APIs on the surface,
but no search. [fork] Without one, Find for Rex could only search
`terminal.format` text, which gives no cell coordinates. This is milestone 4
and does not block attach.

### 4.4 Input

| Remux input | Rex call | Notes |
| --- | --- | --- |
| Hardware or software key (`GhosttySurfaceKeyEvent`) | `block.event` `{type:"key", payload:<client.key key object>}`. Use `client.key` only when Rex Lua bindings should apply. | The server encodes against its authoritative modes (kitty, application cursor and so on). The payload fields match Ghostty's key event. [spec] The `block.event` `key` payload shape is assumed to equal `client.key`'s key object; confirm with `/api/help`. |
| Composer text, dictation, shortcuts | `block.event` `{type:"paste",payload:{text}}` for pastes; `com.superlogical.terminal.write {data}` for typed text. | `write` runs concurrently. Keep one write in flight per block, or merge into one call. [spec] Split by JSON-encoded size under `max_message_bytes`, as rex-start does. [client] |
| Bracketed paste | `paste`. The server wraps it according to the program's mode. | [inferred] |
| Touch scroll in a mouse-reporting program | `block.event` `wheel` | Payload unknown (section 2.5). Until it is known: have the surface encode SGR (1006) reports through `write_cb` and send them with `terminal.write`. SGR reports are ASCII and so valid JSON strings. Legacy X10 encodings above 0x7F can't go in a JSON string. |
| Taps and drags for mouse programs | `block.event` `mouse` | Same fallback. |
| Focus in and out | `block.event` `{type:"focus",payload:{action:"in"/"out"}}` | |
| Scrolling the normal screen | **Local.** The viewport scrolls the replica's own scrollback. | Herdr has no equivalent. |

**Ordering and latency.**

- `block.event` and `client.key` run in arrival order on one connection.
  [spec] Pipeline them: send each keystroke without waiting for the previous
  response, and let the server keep the order. Remux's command-completion
  awaits (`sendKeyEventAwaitingCommandCompletion`) then await only their own
  response.
- `terminal.write` is not ordered, so the mouse and wheel fallback must keep
  one write in flight per block. That limits it to one write per round trip.
  Merge every report queued while a write is in flight into the next write,
  so a flick's reports are batched rather than dropped or delayed one by one.
  Rex's iOS app sends 300–600 reports a second after a flick. [remux: 7be39d1]

### 4.5 Size ownership: a policy for phones

**The mechanism** [spec]:

- A terminal has one size, set by its owner.
- `own_block` with `take` claims the block now. With `request`, the caller gets
  only unowned blocks, and waits in line for the rest.
- When the owner disowns, detaches or drops, the block passes to the most
  recent claimer in line, with any `take` ahead of every `request`.
- An owner that reconnects within 60 s gets its blocks back (reason
  `restore`).
- Every change sends `block_owner_changed`.

A `terminal.resize` from a client that doesn't own the block is stored and
applies only once that client becomes the owner. `terminal.size` lists every
client's last requested size. [spec]

**Remux can't draw another client's grid yet.**

- Every pane the phone shows today is at the phone's own grid. tmux follows
  the client size Remux sets, and Herdr follows the phone's size or its direct
  attach lock.
- With `backend_sized_grid` on, a surface whose view holds a different grid
  *keeps its last frame* and does not draw the new grid. [fork header,
  `ghostty_terminal_surface_config_s`] [remux: `TerminalPaneRenderer.swift:793`]
- So showing a Mac-sized grid on the phone (scaled to fit, or panned) is
  **new UI work**, not an existing mechanism.

**What the phone should do:**

1. **Default, as tmux parity: take what is shown.**
   - While a session is in the foreground, `take` the blocks of the shown
     window, then `terminal.resize` them to the phone's grid.
   - This matches what Remux's tmux attach does today. tmux's default
     `window-size latest` resizes windows to the most recently active client,
     which is the phone.
   - It is the counterpart of `claimActiveTmuxViewportIfNeeded` and
     `reclaimActiveTmuxViewport`.
   - Show that a Mac pane is at phone size. Every `block_owner_changed` names
     the owner.
2. **Optional "Don't resize my Mac" mode.**
   - Claim with `request` only. Unowned blocks follow the phone; blocks the Mac
     owns stay at the Mac's size.
   - This needs the new draw-at-another-grid UI described above (milestone 4).
3. **On background, leaving the session or closing the screen,** call
   `session.disown_block`, so ownership goes back to the Mac in line.
   - rex-start owns the focused pane and disowns everything when inactive.
     [client: NOTES-issue-5]
   - If iOS suspends before the call is sent, the drop does it within 60 s
     (reason `lost`). A resume within 60 s brings ownership back (reason
     `restore`).
4. **Stale frames.** Frames sized for an earlier grid may still be in flight
   after a resize. Use the `resize` APC in the stream as the truth, not the
   RPC's reply.

### 4.6 iOS lifecycle and reconnects

- **Backgrounding.** The server keeps the control client and each data stream
  for 60 s. [spec]
  - On return within 60 s:
    - Resume control with `reconnect_token`.
    - Resume each data stream with RESUME and its exact byte count. No
      snapshot is re-sent and no screen is lost.
    - Re-read `session.view`, because events in the gap are lost.
  - After 60 s, or on a 1013, start each visible block fresh: a new ticket,
    HELLO, then restore the snapshot into the same producer (section 4.3).
    One snapshot is cheap, a few kilobytes to a few megabytes.
- **Byte counter.** It must count bytes the parser consumed, never bytes
  NIO read ahead. NIO hands up whole WebSocket frames, so count per frame
  handed to the filter.
- **Reuse Herdr's recovery and health code.**
  - `RecoveryTiming`: 0.5 s backoff doubling to 120 s, 2 s retries in the
    first 30 s after the app wakes.
  - The `TerminalRuntime` stop reasons.
  - Liveness: WebSocket ping every 120 s or sooner. On a phone, ping sooner,
    for example after 10–15 s of silence, so a dead network is noticed before
    the user types. That doesn't break the server's 120 s rule. [inferred]

### 4.7 Efficiency

- **Streams only for what is on screen.** Open a data stream only for blocks in
  the shown window (tab). Each one costs a socket channel and the server's
  output buffer.
- **Hidden blocks.**
  - Keep a hidden block's stream for about 30 s, so swiping between tabs is
    instant.
  - Then end it with close code 1000. Coming back costs one snapshot.
  - Don't let a stream drop uncleanly to keep it alive: the server buffers
    output for 60 s and then answers 1013.
- **Pane and window previews.**
  - The window picker's live tiles can't open extra streams for a block
    already shown, because each client gets one stream per block's data
    source (REJECT `0x02`). Previews must share the main replica.
  - For blocks with no stream, call `terminal.format` in VT format and feed the
    result once into a small throwaway producer. This gives an accurate static
    thumbnail with no long-lived stream.
  - Limits on that approach:
    - `format` returns the screen *and the scrollback*, with no screen-only
      option. [spec]
    - Always set `max_bytes`. Without it, a large history fails with
      `too_large`. With it, the reply returns the first part and an `id` for
      `blob_read`.
    - The spec says `modes` and `ports` "don't wake an idle terminal" and says
      nothing similar for `format`. `format` may un-park a parked terminal.
      [inferred]
    - So fetch previews only for tiles actually on screen. Opening the stream
      instead costs one snapshot, which may be cheaper.
- **Compression.** Data is never compressed. [spec] Bulk output is already as
  small as the program wrote it.
  - SwiftNIO's `NIOWebSocket` has no `permessage-deflate`, so control goes
    uncompressed too, which the server accepts. [spec]
  - SSH compression is optional if JSON volume matters.
- **Back-pressure.** With streamlocal or exec channels, reading on demand
  bounds the server through the SSH window (2 MiB), as `HerdrSSHBridge` does
  today. [remux] The server then holds output, and after 60 s away
  answers 1013 rather than growing without limit. [spec]
- **Events.** Attach with `bootstrap` and `event_scope: "session"`, not
  `all`, so the phone doesn't receive every `block_event` server-wide.
  Attached sessions still deliver their own `block_event`s. [spec]
- **Hosts.** One control connection per server, shared by every Rex session
  Remux shows on that server. [inferred]

---

## 5. Integrating Rex into Remux

### 5.1 Where Rex plugs in [remux]

| Concern | Today | Rex change |
| --- | --- | --- |
| Backend identity | `enum SessionBackend { tmux, herdr }` (`Domain/SessionTarget.swift:144`) with `displayName`, `defaultSessionName` and `minimumSupportedVersion`. | Add `case rex`, with minimum API revision 19 (or the lowest revision tested). |
| Session identity | `SessionLocator { backend; name }`. | Store the Rex **session ID** in the workspace; the label is display-only. Rex labels can change and can repeat. |
| Server configuration | `SavedServer.tmuxExecutablePath` and `herdrExecutablePath`. | `rexEndpoint` (socket path), plus an optional route (`ssh` or `tailscale`). |
| Discovery | `TmuxSessionDiscovery` and `HerdrSessionDiscovery`, run in parallel in `RemuxRootModel.performSessionRefresh`. | `RexSessionDiscovery`: find the endpoint, then `session.list` over a short control connection. Add it as a third task in the group. |
| Runtime | `enum TerminalRuntime { tmux, herdr }`: 28 `case .herdr` switch sites across 5 files. | A third arm, or better the refactor in section 5.5. |
| Screen | `GhosttyTerminalScreenModeling` (rendering, input, actions, selection, find). | `RexTerminalScreenAdapter` over a `RexScreenModel`. |
| Rendering | `TerminalPaneRenderer` over a `RetainedGhosttyTerminal`, using `TerminalPaneRendererFence`. | Reuse unchanged, with a `RexPaneRendererFence` modelled on `HerdrPaneRendererFence`. |
| Logo and picker | `SessionBackendLogo`; the backend picker in RootView. | Rex logo asset, picker entry. Check trademark use first. |

### 5.2 Proposed module layout

```text
RemuxApp/Sources/Rex/
  RexTransport.swift          // byte pipe protocol: streamlocal channel | exec relay | URLSession(TLS)
  RexWebSocket.swift          // NIOWebSocket client over a RexTransport pipe
  RexControlConnection.swift  // actor: hello/welcome, request ids, seq, reconnect_token, ordered lane
  RexControlMessages.swift    // Codable request/response/event types (generated from /api/help)
  RexDataStream.swift         // actor: ticket → HELLO/WELCOME/REJECT, RESUME, exact byte count, close codes
  RexStreamFilter.swift       // rex1 APC extraction by nonce (port of rex-start's StreamFilter)
  RexPaneReplica.swift        // producer + snapshot restore + resize_and_feed (fork §4.3)
  RexTerminalEngine.swift     // actor: replicas per block, wake coalescing, renderer fences
  RexSessionView.swift        // session.view model; revision merge; layout tree → PaneTopologyLayout
  RexOwnership.swift          // request/take/disown policy (§4.5)
  RexInputTranslator.swift    // GhosttySurfaceKeyEvent → client.key / block.event payloads
  RexScreenModel.swift        // @MainActor model: lifecycle, recovery, selection of shown window
  RexTerminalScreenAdapter.swift
  RexSessionDiscovery.swift
RemuxAppTests/Fixtures/RexWire/   // captured control transcripts + data streams (snapshot+bytes), per server build
```

Herdr's split (`Connection` / `Wire` / `Engine` / `ScreenModel` / `Adapter`)
has proven itself, so the Rex module keeps the same names and layers.
`HerdrTerminalAttachment` (popups) is the closest template for
`RexDataStream` and `RexPaneReplica`, because it also feeds raw terminal bytes
into a producer. Rex gives exact byte counts and resume where Herdr gives
neither. [remux]

### 5.3 Mapping the shared screen protocol onto Rex

| `GhosttyTerminal…Modeling` requirement [remux] | Rex |
| --- | --- |
| `topLevelNoun` | `.tab` (a Rex window). |
| `focusPane` | `session.focus_block` |
| `focusTopLevel` / `focusAdjacentTopLevel` | `session.focus_window` / `focus_next_window` or `focus_previous_window` |
| `createTopLevel(inGroup:)` | `session.new_window` with `{layout:{block:{flavor:"com.superlogical.terminal.shell"}}}` |
| `createTopLevelGroup(from:)` | `session.create` (a group is a Rex session) |
| `splitFocusedPane(direction)` | `session.new_split` beside the focused block |
| `setFocusedPaneZoomed` | `session.zoom_block` (the server keeps the layout and draws the zoomed block over the window) |
| `closePane` / `closeTopLevel` | `block.close` / `session.close_window` |
| `renameTopLevel` / `renamePane` | `session.set_window_label` / `session.set_block_label` |
| `askedCloseConfirmation` | Local, plus `client_prompt_requested` / `client.reply` for prompts the server pushes |
| `claimActiveTmuxViewportIfNeeded` / `reclaimActiveTmuxViewport` | `session.own_block` (`request`, then `take`), `terminal.resize` (section 4.5) |
| `refreshPaneMetadata(inTopLevel:)` | `session.view`, plus `terminal.title` / `pwd` / `program_status` |
| `selectedText`, links | Local selection on the replica's surface. No server call. |
| `sendPaste*`, `sendKeyEvent*`, mouse | Section 4.4 |
| `paneCount`, sheet topology projections | From `session.view` layers and split trees. Each `rect` is already a fraction of the window, so no geometry inference is needed. `split_id`s stay stable, which allows matched animations. |
| `TerminalFindModeling` | Off at first, then local search over the replica through a fork search API (section 4.3) |
| `paneCurrentDirectory` (previews) | `terminal.pwd` (OSC 7) or `terminal.process` |

### 5.4 Features Rex enables beyond parity [spec]

- **Agents home.** `program_status` (OSC 7501: idle, working, blocked, done)
  per block, plus `block_event`. This feeds `HerdrAgentPresentation`-style UI
  and notifications, without Herdr's agent detection.
- **Localhost preview.**
  - `terminal.ports` lists listening TCP ports for each block, with the owning
    process, and `ports_changed` events follow.
  - Remux's long-press preview can then offer a block's own dev servers. The
    existing direct-TCPIP forward (`RemuxSessionLiveForward`) carries the
    traffic.
- **Uploads.** `terminal.upload_begin` over `rex.data.bytes.v1`. Rex types the
  uploaded paths into the terminal itself, which matches Remux's attachment UX.
  SFTP stays as the fallback.
- **File preview.** `terminal.list_dir` and `download_begin` resolve paths the
  way the terminal's shell would, so cwd guessing goes away.
- **Floating layers.** These match Herdr popups. Render them with
  `HerdrPopupController`'s presentation.
- **Lua keymaps and actions.** `client.keymap` and `client.action` can fill the
  shortcut palette with the user's own Rex actions.
- **Handoff.** The Mac and the phone see the same session at once.
  `client_joined` and `client_left` can show "also open on studio".

### 5.5 Refactor worth doing before adding a third backend

`TerminalRuntime` is an enum switched in about 28 places. [remux] A third arm
spreads Rex across `RemuxRootModel`, `RootView`, `BackendProblem` and
`SessionTarget`.

The proposal:

- Introduce `protocol TerminalRuntimeModel: AnyObject` with the operations the
  enum forwards (`target`, `isDisconnected`, `paneCurrentDirectory`,
  `handleAppLifecyclePhase`, `applyTerminalSettings`, `setSelected`, `stop`,
  `terminalScreenAdapter`). Hold `any TerminalRuntimeModel`.
- Keep backend-specific branches (Herdr recovery hand-off, tmux `opening`)
  behind narrow optional protocols.

This is a mechanical change that makes the Rex work additive.

### 5.6 Persistence and downgrades [remux]

`SavedWorkspace.init(from:)` decodes `backend` with
`decodeIfPresent(SessionBackend.self, …) ?? .tmux`, and `JSONFileStore` decodes
`[Record]` in one pass. An older build that meets `"backend": "rex"` therefore
throws `JSONFileStoreError.decodeFailed` for the whole file.

What the user sees: at launch, `RemuxRootModel` catches the error and goes to
the failed state ("Remux could not decode workspaces.json"), and the library
doesn't load at all. Nothing is overwritten, so upgrading again recovers.
That is no data loss, but the app is unusable after a downgrade.

Before or with the first Rex build:

- Decode an unknown backend as "unavailable", so the workspace is kept and
  shown disabled.
- Or decode the array leniently, element by element, and keep the raw JSON of
  elements it can't read.
- Ship that tolerance in a TestFlight build before any build that writes `rex`.

### 5.7 Versioning risks

- **API revision.** Send `api_revision` set to the revision the client is built
  against, and `api_min_revision` set to the oldest revision tested.
  - The server translates older shapes, so a newer server keeps working.
    [spec]
  - Check `features` before sending newer fields.
  - Generate Codable types from `/api/help` and keep transcript fixtures in
    the repository, as `RemuxAppTests/Fixtures/HerdrWire` does for Herdr.
- **Snapshot format.**
  - The format is versioned apart from libghostty's ABI. [fork, upstream
    `snapshot.h`]
  - Hashimoto mentions "custom wrappers" around libghostty snapshots [2nd], so
    whether the wire snapshot is exactly upstream's format is unconfirmed.
    rex-start restores it with stock `ghostty-vt`, which is strong evidence
    that it is. [client]
  - Failure mode: a server newer than the pinned fork may send a version the
    fork can't decode (`RESTORE_UNSUPPORTED_VERSION`).
  - Degraded path: show `terminal.format` in VT format in a fresh producer,
    marked read-only and approximate, and tell the user to update Remux.
    Splicing the live stream onto a `format` result is not byte-exact, so
    don't pretend it is.
  - Keep the GhosttyKit pin close to upstream's snapshot version, and test
    captured streams from each Rex release in the fork's CI.
- **Product status.**
  - Rex is proprietary and in preview builds (`0.1.0-preview.21` around
    revision 18, revision 19 around 25 November 2026). [client] [snippet]
  - No public terms of service or reverse-engineering clause was found. The
    API page invites third-party clients. [spec]
  - Check the terms before shipping, and before using Rex's name or logo.

---

## 6. Milestones

1. **Fork groundwork.**
   - Add the producer snapshot-restore API (section 4.3), with tests against
     captured streams.
   - Link `NIOWebSocket` and `NIOHTTP1`.
   - Make workspace decoding tolerant of unknown backends (section 5.6).
2. **Headless Rex core (unit-tested with fixtures).**
   - `RexControlConnection`: hello, revisions, request IDs, the ordered lane,
     the `seq` merge, reconnect tokens.
   - `RexDataStream`: ticket, HELLO, WELCOME, REJECT, RESUME, close codes.
   - `RexStreamFilter`, `RexPaneReplica`.
   - Transport: the exec relay first, which needs no fork change. Then add
     `direct-streamlocal@openssh.com` to `swift-nio-ssh` and switch to it
     before release.
3. **Single-pane attach.**
   - `RexSessionDiscovery`, `SessionBackend.rex`, `RexScreenModel` and the
     adapter.
   - One window, one block. Keys via `block.event`, paste, local scroll,
     selection and copy, recovery.
4. **Full topology.**
   - Windows and tabs, splits and zoom from `session.view`.
   - The ownership policy, including drawing another client's grid for
     "Don't resize my Mac" mode (section 4.5).
   - Previews through `terminal.format`.
   - Floating layers as popups.
5. **Rex-native features.** Agent status, ports and localhost preview, uploads,
   Find (fork search), the keymap and actions palette, Tailscale route.
6. **Performance pass.** Flick scrolling in mouse-reporting programs (now
   `wheel`), settle timing, stream retention for hidden tabs, memory with
   large scrollback.

## 7. Needs a live Rex server

Commit 7be39d1 already measures Rex's iOS app, so these checks can run
against a real server.

1. Capture `/api/help` and `/llms.txt` from the target server build. Settle
   the `mouse`, `wheel` and `key` payload schemas for `block.event`.
2. Record a data stream: snapshot plus bytes, with a resize, a theme, an
   alt-screen program, kitty graphics and `child_exited`. Decode it with the
   fork's restore API and compare against `terminal.format` in VT format.
3. Confirm the snapshot format version Rex sends, against the version upstream
   libghostty decodes.
4. Check the SSH route on Linux and macOS servers:
   - streamlocal to the endpoint;
   - whether `rex` has a stdio relay subcommand;
   - the default socket paths;
   - whether systemd socket activation starts the server on connect.
5. Check what an iOS suspension costs: RESUME within 60 s, the 1013 rate under
   heavy output, and how ownership returns (`lost` and `restore`) with the Mac
   app attached.
6. Measure bandwidth and CPU against tmux and Herdr for the same Claude Code or
   Codex session over a 40 ms link.

## Sources

- Rex API revision 19, as served by a Rex server at `/llms.txt`; copy in
  https://github.com/kivlor/rex-start (`docs/API-rev19.md`)
- rex-start libghostty replica: https://github.com/kivlor/rex-start
  (`crates/rex-terminal`, `crates/rex-conn`, `NOTES-issue-5.md`)
- rexrs generated API (revision 7): https://github.com/a10y/rexrs
- rex-sdk (revision 18): https://github.com/dmmulroy/rex-sdk
- Upstream libghostty-vt `snapshot.h`: https://github.com/ghostty-org/ghostty/tree/main/include/ghostty/vt
- Hashimoto's remarks on architecture and parking, quoted in
  https://github.com/termio-sh/termio (`docs/design/`)
- Superlogical Rex docs (snippets only): https://www.superlogical.com/rex/docs/
- Remux fork GhosttyKit `ghosttykit-20261128`: https://github.com/h3nock/remux-ghostty/releases
