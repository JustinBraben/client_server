# client_server

Networking for games with an authoritative server, in Zig, over UDP. A game describes its messages once, and gets a server that holds many clients at once and a client that joins it. Each message is sent reliable, sequenced or unreliable, so a lost packet never holds up the ones behind it, which matters for movement and for client-side prediction. Single-player can run the server in-process and play through a loopback client, as Minecraft does, so single-player and multiplayer share one code path.

It has no dependencies beyond Zig's standard library. You will need Zig `0.17.1`.

## Overview

```zig
const cs = @import("client_server");

const Net = cs.Protocol(.{
    .id = "MYGM".*,          // tells this game's traffic from anything else
    .version = 1,             // bump it when a message changes
    .Join = struct { name: []const u8 },
    .ClientMsg = union(enum) { say: []const u8, input: Input },
    .ServerMsg = union(enum) { said: Said, snapshot: Snapshot, chunk: Chunk },
});
```

The server:

```zig
const server = try Net.Server.create(gpa, io, .{ .max_clients = 16 });
defer server.destroy(); // tells the clients it's stopping
try server.listenUdp(try .parseIp4("0.0.0.0", 7777));

// every tick:
for (try server.poll(tick_arena)) |ev| switch (ev.kind) {
    .join_request => |join| server.accept(ev.client), // or server.reject(ev.client, "why")
    .message => |msg| switch (msg) { ... },
    .disconnected => |reason| ...,
};
try server.send(client_id, .reliable, .{ .chunk = ... });
try server.broadcast(.sequenced, .{ .snapshot = ... });
server.kick(client_id, "why");
server.flush(); // puts this tick's messages on the wire
```

The client:

```zig
const client = try Net.Client.connectUdp(gpa, io, address, .{ .name = "steve" }, .{});
// or, for single-player: try Net.Client.connectLoopback(gpa, io, server, join, .{})
defer client.destroy(); // leaves, if still connected

// every tick:
for (try client.poll(tick_arena)) |ev| switch (ev) {
    .connected => |my_id| ...,
    .message => |msg| ...,
    .disconnected => |reason| ...,
};
try client.send(.sequenced, .{ .input = ... });
client.flush();
```

Nothing here blocks the game's tick. A UDP socket's receiving runs in a task of its own, and sending happens in `flush`. Messages are decoded during `poll` into the arena you pass it: keep the arena until you're done with that tick's events, then reset it.

### Delivery

Every `send`, `broadcast` and `broadcastExcept` names how its message travels:

| Delivery | Guarantee | For |
| --- | --- | --- |
| `.reliable` | arrives once, in order with the other reliable messages; resent until acked | world state, chunks, block edits, chat, joins |
| `.sequenced` | may be lost, but is dropped if a newer one of the same kind (the same tag of the message union) came first | positions, inputs, snapshots: only the newest matters |
| `.unreliable` | may be lost, repeated or come out of order | effects, sounds |

A reliable message can be as long as `Config.max_message_len` (1 MiB by default): it is cut into fragments that each fit a datagram and put back together on the other side. Sequenced and unreliable ones must fit one datagram, about 1.1 KiB.

Sending is paced to `Config.send_rate` per peer (1 MiB/s by default). Reliable messages over that wait for later flushes, while sequenced and unreliable ones always go out at once. `Server.pendingBytes(client)` says how much reliable data is still queued or in flight, so a game streaming a world can hold off sending more chunks while it's high. A peer that lets more than `max_pending_bytes` pile up is dropped as `too_slow`.

### What the library handles

- **Encoding**: `src/codec.zig` turns plain Zig values into bytes and back: ints, floats, bools, enums, arrays, slices, optionals, structs and tagged unions. A type can do its own encoding with `netEncode` / `netDecode`, for compact chunk data say. Decoding checks everything, so a bad or hostile peer gets a protocol error and a disconnect, never a crash.
- **Reliability**: `src/reliability.zig` numbers every packet and acks the other side's (the newest, plus the 32 before it as bits), resends reliable fragments that aren't acked in time, puts them back in order and drops duplicates. It keeps a smoothed round trip time, jitter and loss rate, which `stats()` reports along with bandwidth.
- **The handshake**: the client asks to connect with the protocol id and version. The server answers with a challenge token made from the client's address, keeping no state until the client sends it back with its `Join`; only then does the game see a join request. Spoofed packets cost the server nothing, and since connect requests are padded to full size it never answers with more than it was sent. A wrong version is turned away with a message that says which versions differ, and a full server says so.
- **Keepalive and clock**: the client pings, fast at first and then every `keepalive_ms`. Each answer carries the server's clock, and `Client.serverTime()` estimates it (`Server.time()` reads it) for placing snapshots in time. A peer that's silent for `timeout_ms` is dropped.
- **Disconnects**: every disconnect carries a reason (`left`, `kicked`, `rejected`, `server_full`, `version_mismatch`, `timed_out`, `too_slow`, `protocol_error`, `server_shutdown`...) and a message. It is sent three times, since there is no closing a UDP connection, and the server keeps a closed connection for `linger_ms` to answer any stragglers.
- **Client ids**: `ClientId` is a slot index plus a generation, so an id from a client that left never names the next one in its slot.
- **Garbage**: datagrams that aren't this protocol's, are malformed, or carry the wrong session are ignored.

### Simulating a bad network

`Config.simulate` adds loss, latency, jitter, duplication and reordering to everything a server or client sends, seeded so a run can be repeated:

```zig
const config: cs.Config = .{
    .simulate = .{ .latency_ms = 80, .jitter_ms = 10, .loss = 0.05, .seed = 1 },
};
```

The tests use it to check that nothing is lost or repeated, and a game can use it to feel what a bad connection plays like without leaving the desk.

### Prediction and reconciliation

`zig build run-prediction` (`examples/prediction.zig`) shows how a game hides latency without giving up an authoritative server:

1. The client moves its own player at once from its inputs, and sends each input numbered, `.sequenced`, each message repeating the last few so a lost one is covered by the next.
2. The server applies the inputs in order with the same step function, and sends `.sequenced` snapshots: where the player is, and the last input that got it there.
3. On each snapshot the client goes back to the server's position and replays the inputs the server hasn't applied yet. If both sides agree, that lands exactly where the prediction already was; if the server disagreed (a wall the client didn't know about, say), the player is corrected.
4. Other players are drawn a little in the past, interpolated between the two snapshots around that moment on the server's clock (`serverTime()` less half the round trip, less 100 ms).

Over a simulated 80 ms each way with 5% loss, the example's corrections stay at zero.

### Hot reloading

A game that hot-reloads its code (swapping in a newly built library while it runs) must not keep running code from the old build. The only task client_server runs is a UDP socket's receiver, and none of its state holds function pointers. So:

```zig
// before the reload
server.suspendTasks(); // or client.suspendTasks()
// after it, on the new build's code
try server.resumeTasks();
```

Suspending wakes the receiver with a datagram to itself, so no socket read is cancelled midway. Polling and sending keep working while suspended. Anything that arrives in between may be lost, which the reliability layer already handles: reliable messages come again, and sequenced ones are replaced by newer ones.

### Wire format

See `src/packet.zig`. Every datagram is at most 1200 bytes and starts with the protocol's 4-byte id and a kind: `connect_request`, `refused`, `challenge`, `response`, `session`, `payload` or `disconnect`. A payload carries the session, its sequence number, ack and ack bits, then entries, each one message or one fragment of a reliable message. An entry's data is one `ToServer` or `ToClient` value, encoded by `codec.zig`: a `u8` tag, 0 for the library's control messages (`accepted`, `ping`, `pong`) and 1 for the game's message, followed by the message. Integers are little endian, slices are a `u32` count then the elements, and unions are their tag then the active field.

## Using it in a game

In the game's `build.zig.zon`, add it as a dependency (`zig fetch --save git+https://github.com/JustinBraben/client_server#<commit>`, optionally with `.lazy = true`), then in `build.zig`:

```zig
const cs = b.dependency("client_server", .{});
exe.root_module.addImport("client_server", cs.module("client_server"));
```

While working on both at once, `zig build --fork=<path to your client_server checkout>` builds the game against the local checkout without changing the `.zon`.

## Examples

```
zig build run-echo          # an echo server and client over UDP, in one process
zig build run-integrated    # single-player: a server and a loopback client in one process
zig build run-prediction    # prediction and reconciliation over a simulated laggy link
zig build run-server        # a chat server on UDP port 7777 (args: [port])
zig build run-client        # a chat client (args: [name] [host] [port])
```

For the chat, start the server in one terminal and a client in each of two or more others, e.g. `zig build run-client -- alice`. The first player to join can `/kick` others, everyone can `/list`, and `/quit` leaves.

## Tests

`zig build test` runs the unit tests in `src/` and the integration tests in `tests/`:

- the codec and the datagram format, against truncated and malformed input;
- the reliability layer, through simulated loss, duplication and reordering on a fake clock: reliable messages arrive once and in order, sequenced ones never go backwards, a 1 MiB message is reassembled, sequence numbers wrap, and RTT, loss and pacing are measured right;
- servers and clients over loopback and UDP: joins, rejections, a full server, version mismatches, kicks, broadcasts, timeouts, garbage datagrams, a 1 MiB message through 10% loss, suspending for a hot reload under loss, and shutdown.
