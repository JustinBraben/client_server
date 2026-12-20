//! `Protocol(spec)`: a server and a client for one game's messages, over UDP or
//! in-process loopback.
//!
//! The server's tick calls `poll` for what happened since the last one (join
//! requests, messages, disconnects), answers with `accept`, `reject`, `send`,
//! `broadcast` and `kick`, and ends with `flush`, which packs what was sent into
//! datagrams. Nothing blocks. The client mirrors it.
//!
//! Every message is sent with a `Delivery`:
//! - `.reliable` arrives once and in order, resent until it does: world state,
//!   chunks, block edits, chat;
//! - `.sequenced` may be lost, but is dropped if a newer message of the same kind
//!   (the same tag of the message union) came first: positions, inputs, snapshots;
//! - `.unreliable` may be lost, repeated or come out of order.
//!
//! A connection's life (see `packet.zig` for the datagrams):
//! 1. The client sends a connect request with the protocol's id and version, padded
//!    to full size. A wrong version or a full server is turned away here.
//! 2. The server answers with a challenge: a token made from the client's address,
//!    keeping no state, so spoofed requests cost it nothing.
//! 3. The client sends the token back with its `Join`. The server gives it a session
//!    and its game sees `join_request`, then calls `accept` or `reject`.
//! 4. Once accepted, both sides exchange messages. The client pings, which also
//!    estimates the server's clock (`serverTime`), and either side drops a peer it
//!    hasn't heard from in `timeout_ms`.
//! 5. Either side ends it with a disconnect (a reason and a message), sent three
//!    times since datagrams may be lost.

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;
const Allocator = std.mem.Allocator;
const codec = @import("codec.zig");
const packet = @import("packet.zig");
const reliability = @import("reliability.zig");
const Endpoint = reliability.Endpoint;
const socket = @import("socket.zig");
const Address = socket.Address;
const sim = @import("sim.zig");

pub const Delivery = packet.Delivery;
pub const Stats = reliability.Stats;

pub const Config = struct {
    /// players joined (or waiting for `accept`) at once; more are turned away with
    /// `server_full`
    max_clients: u16 = 32,
    /// largest reliable message either side accepts
    max_message_len: u32 = 1024 * 1024,
    /// bytes per second sent to each peer at most; reliable messages beyond it wait
    send_rate: u32 = 1024 * 1024,
    /// reliable bytes queued for one peer and not yet acked; past this it counts as
    /// too slow and is dropped
    max_pending_bytes: usize = 32 * 1024 * 1024,
    /// datagrams received and not yet polled; more are dropped
    inbound_packets: u32 = 8192,
    /// a client pings at least this often (faster at first, to learn the clock)
    keepalive_ms: u32 = 1000,
    /// a peer that sends nothing for this long, the handshake included, is dropped
    timeout_ms: u32 = 15_000,
    /// how often a client repeats its handshake until answered
    retry_ms: u32 = 250,
    /// how long a server remembers a closed connection, to answer its stragglers
    linger_ms: u32 = 2000,
    /// simulated loss, latency and so on, applied to everything this side sends
    simulate: sim.Conditions = .none,

    fn endpointOptions(c: Config) reliability.Options {
        return .{
            .max_message_len = c.max_message_len,
            .send_rate = c.send_rate,
            .max_pending_bytes = c.max_pending_bytes,
            .max_assembling_bytes = @max(8 * 1024 * 1024, 2 * @as(usize, c.max_message_len)),
        };
    }
};

/// A client of a server, valid until it disconnects: the slot is then reused with
/// another generation, so an old id never names a new client.
pub const ClientId = packed struct(u32) {
    index: u16,
    generation: u16,

    pub fn eql(a: ClientId, b: ClientId) bool {
        return a.index == b.index and a.generation == b.generation;
    }

    pub fn format(self: ClientId, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("#{d}.{d}", .{ self.index, self.generation });
    }
};

pub const DisconnectReason = struct {
    kind: Kind,
    /// for the player to read; for `kicked` and `rejected`, what the game gave
    message: []const u8 = "",

    pub const Kind = enum(u8) {
        /// the connection ended without a reason given
        closed,
        /// the peer said goodbye: the client left, or the server stopped
        left,
        /// the server's game kicked the client
        kicked,
        /// the server's game turned the join down
        rejected,
        server_full,
        /// the client was built for another protocol version
        version_mismatch,
        timed_out,
        /// the other side couldn't keep up with what was sent to it
        too_slow,
        /// a message that didn't decode, or came at the wrong time
        protocol_error,
        connection_lost,
        server_shutdown,
        _,
    };
};

pub const Spec = struct {
    /// tells this game's packets from anything else on the port
    id: [4]u8,
    /// bump it whenever a message type changes
    version: u32,
    /// what a client sends to join, such as its name; it must encode to at most
    /// `packet.max_join_len` bytes
    Join: type = void,
    /// the game's messages from clients to the server: a `union(enum)` usually
    ClientMsg: type,
    /// and from the server to clients
    ServerMsg: type,
};

pub fn Protocol(comptime spec: Spec) type {
    return struct {
        pub const id = spec.id;
        pub const version = spec.version;
        pub const Join = spec.Join;
        pub const ClientMsg = spec.ClientMsg;
        pub const ServerMsg = spec.ServerMsg;

        /// The library's own messages, inside payload packets.
        pub const ClientControl = union(enum(u8)) {
            /// the client's clock, in nanoseconds; answered with `pong`
            ping: u64 = 0,
        };

        pub const ServerControl = union(enum(u8)) {
            /// the game accepted the join
            accepted: ClientId = 0,
            pong: Pong = 1,
        };

        pub const Pong = struct {
            client_time: u64,
            server_time: u64,
        };

        /// Every message a client sends.
        pub const ToServer = union(enum(u8)) {
            control: ClientControl = 0,
            game: ClientMsg = 1,
        };

        /// Every message a server sends.
        pub const ToClient = union(enum(u8)) {
            control: ServerControl = 0,
            game: ServerMsg = 1,
        };

        pub const Server = ServerType(@This());
        pub const Client = ClientType(@This());
    };
}

fn nowNs(io: Io) i64 {
    return @intCast(Io.Timestamp.now(io, .awake).nanoseconds);
}

fn msToNs(ms: u32) i64 {
    return @as(i64, ms) * std.time.ns_per_ms;
}

/// The key a sequenced message is ordered by: its union tag, so each kind of
/// message has a stream of its own.
fn sequenceKey(comptime T: type, msg: T) u8 {
    return switch (@typeInfo(T)) {
        .@"union" => |u| if (u.tag_type != null) @truncate(@backingInt(std.meta.activeTag(msg))) else 0,
        else => 0,
    };
}

fn reasonKind(raw: u8) DisconnectReason.Kind {
    return @fromBackingInt(@intCast(raw));
}

fn truncateReason(message: []const u8) []const u8 {
    return message[0..@min(message.len, packet.max_reason_len)];
}

fn randomNonZero(io: Io) u64 {
    var bytes: [8]u8 = undefined;
    while (true) {
        io.random(&bytes);
        const v = std.mem.readInt(u64, &bytes, .little);
        if (v != 0) return v;
    }
}

/// Sends a connection's payload packets to its address.
const ConnOut = struct {
    outlet: *socket.Outlet,
    io: Io,
    now: i64,
    dest: Address,

    pub fn datagram(o: ConnOut, bytes: []const u8) void {
        o.outlet.send(o.io, o.now, o.dest, bytes);
    }
};

fn sendPacket(
    outlet: *socket.Outlet,
    io: Io,
    now: i64,
    to: Address,
    magic: [4]u8,
    p: packet.Packet,
) void {
    var buf: [packet.max_packet]u8 = undefined;
    outlet.send(io, now, to, packet.write(&buf, magic, p));
}

fn ServerType(comptime P: type) type {
    return struct {
        const Server = @This();

        pub const Event = struct {
            client: ClientId,
            kind: union(enum) {
                /// a client wants to join: `accept` or `reject` it
                join_request: P.Join,
                message: P.ClientMsg,
                /// the client is gone and its id won't be used again
                disconnected: DisconnectReason,
            },
        };

        pub const SendError = error{
            /// the client isn't joined (or is already gone)
            NotConnected,
            /// over `max_message_len`, or for `.unreliable` and `.sequenced`, over
            /// what fits one packet
            MessageTooLong,
            OutOfMemory,
        };

        const State = enum {
            /// the game has its join request
            pending,
            joined,
            /// gone for the game; kept a while to answer stragglers
            closing,
        };

        const Conn = struct {
            address: Address,
            nonce: u64,
            session: u64,
            state: State,
            endpoint: Endpoint,
            last_received: i64,
            closing_since: i64 = 0,
            /// the game heard of the disconnect
            reported: bool = false,
            /// it pinged: answer right away, so the pong's time is fresh
            flush_now: bool = false,
            /// why it closed; the message is owned
            reason: DisconnectReason = .{ .kind = .closed },
        };

        const Slot = struct {
            generation: u16 = 0,
            conn: ?*Conn = null,
        };

        gpa: Allocator,
        io: Io,
        config: Config,
        inbox: socket.Inbox,
        outlet: socket.Outlet,
        slots: []Slot,
        by_address: std.AutoHashMapUnmanaged(socket.Key, u16) = .empty,
        secret: [16]u8,
        start: i64,
        /// the datagrams being handled by `poll`
        batch: std.ArrayList(socket.Datagram) = .empty,
        /// the events of the last `poll`, built in its arena
        events: std.ArrayList(Event) = .empty,

        /// The server lives on the heap: its receive task and loopback clients keep
        /// pointers into it.
        pub fn create(gpa: Allocator, io: Io, config: Config) !*Server {
            const self = try gpa.create(Server);
            errdefer gpa.destroy(self);
            // room for closed connections lingering on top of the players
            const slots = try gpa.alloc(Slot, 2 * @as(usize, config.max_clients) + 8);
            @memset(slots, .{});
            var secret: [16]u8 = undefined;
            io.random(&secret);
            self.* = .{
                .gpa = gpa,
                .io = io,
                .config = config,
                .inbox = .init(gpa, config.inbound_packets),
                .outlet = .init(gpa, config.simulate),
                .slots = slots,
                .secret = secret,
                .start = nowNs(io),
            };
            return self;
        }

        /// Tells every client the server is stopping and frees everything.
        pub fn destroy(self: *Server) void {
            const now = nowNs(self.io);
            for (self.slots) |*slot| {
                const conn = slot.conn orelse continue;
                if (conn.state != .closing) self.tellDisconnect(conn, .server_shutdown, "server stopped", now);
                self.release(slot, conn);
            }
            // what the simulator holds goes out now
            self.outlet.pump(self.io, std.math.maxInt(i64));
            self.stopListening();
            if (self.outlet.hub) |hub| {
                hub.unregister(self.io, self.outlet.hub_id);
                hub.unref(self.io);
            }
            self.outlet.deinit();
            for (self.batch.items) |d| self.gpa.free(d.data);
            self.batch.deinit(self.gpa);
            self.inbox.deinit();
            self.by_address.deinit(self.gpa);
            self.gpa.free(self.slots);
            self.gpa.destroy(self);
        }

        /// Takes clients over UDP on `address`; port 0 picks a free one (see
        /// `udpAddress`).
        pub fn listenUdp(self: *Server, address: net.IpAddress) !void {
            if (self.outlet.udp != null) return error.AlreadyListening;
            self.outlet.udp = try .open(self.gpa, self.io, address, &self.inbox);
        }

        /// The address the UDP socket is bound to.
        pub fn udpAddress(self: *const Server) ?net.IpAddress {
            const udp = self.outlet.udp orelse return null;
            return udp.localAddress();
        }

        /// Closes the UDP socket. Clients over it time out, unless kicked first;
        /// loopback clients stay.
        pub fn stopListening(self: *Server) void {
            if (self.outlet.udp) |udp| {
                udp.close();
                self.outlet.udp = null;
            }
        }

        /// Stops the UDP receive task, before a hot reload swaps the code out. Polling
        /// and sending still work; nothing new arrives over UDP until `resumeTasks`.
        pub fn suspendTasks(self: *Server) void {
            if (self.outlet.udp) |udp| udp.suspendTasks();
        }

        /// Starts it again, after the reload.
        pub fn resumeTasks(self: *Server) !void {
            if (self.outlet.udp) |udp| try udp.resumeTasks();
        }

        pub const Loopback = struct {
            hub: *socket.Hub,
            address: u32,
        };

        /// The process's loopback hub, for `Client.connectLoopback`.
        pub fn loopbackHub(self: *Server) !Loopback {
            if (self.outlet.hub == null) {
                const hub = try socket.Hub.create(self.gpa);
                errdefer hub.unref(self.io);
                self.outlet.hub_id = try hub.register(self.io, &self.inbox);
                self.outlet.hub = hub;
            }
            return .{ .hub = self.outlet.hub.?, .address = self.outlet.hub_id };
        }

        /// Nanoseconds since the server was created: the clock `Client.serverTime`
        /// estimates.
        pub fn time(self: *const Server) i64 {
            return nowNs(self.io) - self.start;
        }

        /// What happened since the last poll. Messages are decoded into `arena`, and
        /// the returned slice lives there too: keep the arena until done with them,
        /// then reset it (once per tick, say).
        pub fn poll(self: *Server, arena: Allocator) Allocator.Error![]Event {
            const io = self.io;
            self.events = .empty;
            const now = nowNs(io);
            self.outlet.pump(io, now);

            self.inbox.drain(io, &self.batch);
            defer {
                for (self.batch.items) |d| self.gpa.free(d.data);
                self.batch.clearRetainingCapacity();
            }
            for (self.batch.items) |d| try self.handle(arena, d, now);

            for (self.slots) |*slot| {
                const conn = slot.conn orelse continue;
                if (conn.state != .closing and now - conn.last_received > msToNs(self.config.timeout_ms)) {
                    self.close(conn, .timed_out, "timed out", .tell, now);
                }
                if (conn.state == .closing) {
                    if (!conn.reported) {
                        conn.reported = true;
                        const reason: DisconnectReason = .{
                            .kind = conn.reason.kind,
                            .message = try arena.dupe(u8, conn.reason.message),
                        };
                        try self.events.append(arena, .{
                            .client = self.idOf(slot),
                            .kind = .{ .disconnected = reason },
                        });
                    }
                    if (now - conn.closing_since > msToNs(self.config.linger_ms)) self.release(slot, conn);
                } else if (conn.flush_now or conn.endpoint.ackDue()) {
                    conn.flush_now = false;
                    self.flushConn(conn, now);
                }
            }
            return self.events.items;
        }

        /// Sends what was queued since the last flush, and anything due again. Call
        /// it at the end of every tick.
        pub fn flush(self: *Server) void {
            const now = nowNs(self.io);
            for (self.slots) |slot| {
                const conn = slot.conn orelse continue;
                if (conn.state != .closing) self.flushConn(conn, now);
            }
            self.outlet.pump(self.io, now);
        }

        fn flushConn(self: *Server, conn: *Conn, now: i64) void {
            conn.endpoint.flush(now, P.id, conn.session, ConnOut{
                .outlet = &self.outlet,
                .io = self.io,
                .now = now,
                .dest = conn.address,
            });
        }

        const Sink = struct {
            server: *Server,
            arena: Allocator,
            slot: *Slot,
            now: i64,

            pub fn message(s: Sink, delivery: Delivery, data: []const u8) error{ BadMessage, OutOfMemory }!void {
                const msg = codec.decodeBytes(P.ToServer, data, s.arena) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.BadMessage,
                };
                const conn = s.slot.conn.?;
                if (conn.state == .closing) return;
                switch (msg) {
                    .game => |game| {
                        if (conn.state != .joined) {
                            // a reliable message can't come before the accept it follows
                            if (delivery == .reliable) return error.BadMessage;
                            return;
                        }
                        try s.server.events.append(s.arena, .{
                            .client = s.server.idOf(s.slot),
                            .kind = .{ .message = game },
                        });
                    },
                    .control => |c| switch (c) {
                        .ping => |t| {
                            s.server.queueControl(conn, .unreliable, .{ .pong = .{
                                .client_time = t,
                                .server_time = @intCast(s.now - s.server.start),
                            } });
                            conn.flush_now = true;
                        },
                    },
                }
            }
        };

        fn handle(
            self: *Server,
            arena: Allocator,
            d: socket.Datagram,
            now: i64,
        ) Allocator.Error!void {
            const p = packet.parse(P.id, d.data) orelse return;
            switch (p) {
                .connect_request => |c| {
                    if (c.version != P.version) {
                        var buf: [96]u8 = undefined;
                        const message = std.fmt.bufPrint(
                            &buf,
                            "server is version {d}, client is version {d}",
                            .{ P.version, c.version },
                        ) catch unreachable;
                        return self.refuse(d.from, c.nonce, .version_mismatch, message, now);
                    }
                    if (self.by_address.get(d.from.key()) == null and self.playerCount() >= self.config.max_clients)
                        return self.refuse(d.from, c.nonce, .server_full, "server is full", now);
                    self.send_packet(d.from, .{ .challenge = .{
                        .nonce = c.nonce,
                        .token = self.token(d.from, c.nonce, self.bucket(now)),
                    } }, now);
                },
                .response => |r| try self.handleResponse(arena, d.from, r.nonce, r.token, r.join, now),
                .payload => |payload| {
                    const index = self.by_address.get(d.from.key()) orelse return;
                    const slot = &self.slots[index];
                    const conn = slot.conn orelse return;
                    if (conn.session != payload.session) return;
                    if (conn.state == .closing) {
                        // it didn't hear the disconnect
                        return self.send_packet(conn.address, .{ .disconnect = .{
                            .session = conn.session,
                            .reason = @backingInt(conn.reason.kind),
                            .message = truncateReason(conn.reason.message),
                        } }, now);
                    }
                    conn.last_received = now;
                    const sink: Sink = .{ .server = self, .arena = arena, .slot = slot, .now = now };
                    conn.endpoint.receive(now, payload, sink) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.MessageTooLong => self.close(
                            conn,
                            .protocol_error,
                            "message too long",
                            .tell,
                            now,
                        ),
                        error.Malformed, error.BadMessage => self.close(
                            conn,
                            .protocol_error,
                            "bad message",
                            .tell,
                            now,
                        ),
                    };
                },
                .disconnect => |g| {
                    const index = self.by_address.get(d.from.key()) orelse return;
                    const conn = self.slots[index].conn orelse return;
                    if (conn.session != g.session or conn.state == .closing) return;
                    self.close(conn, reasonKind(g.reason), g.message, .quietly, now);
                },
                // only servers send these
                .refused, .challenge, .session => {},
            }
        }

        fn handleResponse(
            self: *Server,
            arena: Allocator,
            from: Address,
            nonce: u64,
            tok: u64,
            join_bytes: []const u8,
            now: i64,
        ) Allocator.Error!void {
            const b = self.bucket(now);
            if (tok != self.token(from, nonce, b) and tok != self.token(from, nonce, b -% 1)) return;

            if (self.by_address.get(from.key())) |index| {
                if (self.slots[index].conn) |conn| {
                    if (conn.nonce == nonce) {
                        // it didn't hear our answer
                        if (conn.state == .closing)
                            return self.refuse(from, nonce, conn.reason.kind, conn.reason.message, now);
                        return self.send_packet(from, .{ .session = .{
                            .nonce = nonce,
                            .session = conn.session,
                        } }, now);
                    }
                    // the same address joining afresh: the old connection is over
                    self.close(conn, .left, "joined again", .quietly, now);
                }
                _ = self.by_address.remove(from.key());
            }

            if (self.playerCount() >= self.config.max_clients)
                return self.refuse(from, nonce, .server_full, "server is full", now);
            const join = codec.decodeBytes(P.Join, join_bytes, arena) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.refuse(from, nonce, .protocol_error, "bad join", now),
            };
            const index = for (self.slots, 0..) |s, i| {
                if (s.conn == null) break i;
            } else return self.refuse(from, nonce, .server_full, "server is full", now);

            const conn = try self.gpa.create(Conn);
            errdefer self.gpa.destroy(conn);
            try self.by_address.put(self.gpa, from.key(), @intCast(index));
            conn.* = .{
                .address = from,
                .nonce = nonce,
                .session = randomNonZero(self.io),
                .state = .pending,
                .endpoint = .init(self.gpa, self.config.endpointOptions()),
                .last_received = now,
            };
            const slot = &self.slots[index];
            slot.conn = conn;
            self.send_packet(from, .{ .session = .{ .nonce = nonce, .session = conn.session } }, now);
            try self.events.append(arena, .{
                .client = self.idOf(slot),
                .kind = .{ .join_request = join },
            });
        }

        fn bucket(self: *const Server, now: i64) u64 {
            return @intCast(@divFloor(now - self.start, 10 * std.time.ns_per_s));
        }

        /// What a client must send back to show it gets packets at its address.
        fn token(self: *const Server, from: Address, nonce: u64, b: u64) u64 {
            const k = from.key();
            var msg: [1 + 2 + 16 + 8 + 8]u8 = undefined;
            msg[0] = k.kind;
            std.mem.writeInt(u16, msg[1..3], k.port, .little);
            @memcpy(msg[3..19], &k.bytes);
            std.mem.writeInt(u64, msg[19..27], nonce, .little);
            std.mem.writeInt(u64, msg[27..35], b, .little);
            return std.crypto.auth.siphash.SipHash64(2, 4).toInt(&msg, &self.secret);
        }

        fn send_packet(self: *Server, to: Address, p: packet.Packet, now: i64) void {
            sendPacket(&self.outlet, self.io, now, to, P.id, p);
        }

        fn refuse(
            self: *Server,
            to: Address,
            nonce: u64,
            kind: DisconnectReason.Kind,
            message: []const u8,
            now: i64,
        ) void {
            self.send_packet(to, .{ .refused = .{
                .nonce = nonce,
                .reason = @backingInt(kind),
                .message = truncateReason(message),
            } }, now);
        }

        /// Lets a client that asked to join in.
        pub fn accept(self: *Server, client: ClientId) void {
            const conn = self.lookup(client) orelse return;
            if (conn.state != .pending) return;
            conn.state = .joined;
            self.queueControl(conn, .reliable, .{ .accepted = client });
        }

        /// Turns a join request down, telling the client why.
        pub fn reject(self: *Server, client: ClientId, message: []const u8) void {
            const conn = self.lookup(client) orelse return;
            self.close(conn, .rejected, message, .tell, nowNs(self.io));
        }

        /// Disconnects a client, telling it why. Its `disconnected` event comes from the
        /// next poll.
        pub fn kick(self: *Server, client: ClientId, message: []const u8) void {
            const conn = self.lookup(client) orelse return;
            self.close(conn, .kicked, message, .tell, nowNs(self.io));
        }

        /// Queues a message to a joined client, for the next `flush`.
        pub fn send(
            self: *Server,
            client: ClientId,
            delivery: Delivery,
            msg: P.ServerMsg,
        ) SendError!void {
            const conn = self.lookup(client) orelse return error.NotConnected;
            if (conn.state != .joined) return error.NotConnected;
            const data = try codec.encodeAlloc(self.gpa, P.ToClient{ .game = msg });
            try self.queueTo(conn, delivery, sequenceKey(P.ServerMsg, msg), data);
        }

        /// Queues a message to every joined client.
        pub fn broadcast(self: *Server, delivery: Delivery, msg: P.ServerMsg) SendError!void {
            return self.broadcastExcept(null, delivery, msg);
        }

        /// Queues a message to every joined client but one, such as the one it's about.
        pub fn broadcastExcept(
            self: *Server,
            except: ?ClientId,
            delivery: Delivery,
            msg: P.ServerMsg,
        ) SendError!void {
            const data = try codec.encodeAlloc(self.gpa, P.ToClient{ .game = msg });
            defer self.gpa.free(data);
            const key = sequenceKey(P.ServerMsg, msg);
            for (self.slots) |*slot| {
                const conn = slot.conn orelse continue;
                if (conn.state != .joined) continue;
                if (except) |e| if (e.eql(self.idOf(slot))) continue;
                try self.queueTo(conn, delivery, key, try self.gpa.dupe(u8, data));
            }
        }

        fn queueTo(
            self: *Server,
            conn: *Conn,
            delivery: Delivery,
            key: u8,
            data: []u8,
        ) SendError!void {
            conn.endpoint.queue(delivery, key, data) catch |err| switch (err) {
                error.TooMuchPending => self.close(conn, .too_slow, "too slow to keep up", .tell, nowNs(self.io)),
                error.MessageTooLong => return error.MessageTooLong,
                error.OutOfMemory => return error.OutOfMemory,
            };
        }

        fn queueControl(
            self: *Server,
            conn: *Conn,
            delivery: Delivery,
            control: P.ServerControl,
        ) void {
            const data = codec.encodeAlloc(self.gpa, P.ToClient{ .control = control }) catch return;
            self.queueTo(conn, delivery, 0, data) catch {};
        }

        /// Whether a client is joined.
        pub fn isJoined(self: *Server, client: ClientId) bool {
            const conn = self.lookup(client) orelse return false;
            return conn.state == .joined;
        }

        /// The smoothed round trip time to a client.
        pub fn roundTrip(self: *Server, client: ClientId) ?Io.Duration {
            const conn = self.lookup(client) orelse return null;
            return .fromNanoseconds(conn.endpoint.roundTrip() orelse return null);
        }

        /// Round trip, loss and bandwidth of a client's connection.
        pub fn stats(self: *Server, client: ClientId) ?Stats {
            const conn = self.lookup(client) orelse return null;
            return conn.endpoint.stats();
        }

        /// Reliable bytes queued for a client and not yet acked: hold off sending more
        /// (more chunks, say) while this is high.
        pub fn pendingBytes(self: *Server, client: ClientId) usize {
            const conn = self.lookup(client) orelse return 0;
            return conn.endpoint.pending_bytes;
        }

        /// Clients joined or waiting for `accept`.
        pub fn playerCount(self: *const Server) usize {
            var count: usize = 0;
            for (self.slots) |slot| {
                const conn = slot.conn orelse continue;
                if (conn.state == .pending or conn.state == .joined) count += 1;
            }
            return count;
        }

        /// Connections in any state, the closed ones still lingering included.
        pub fn connectionCount(self: *const Server) usize {
            var count: usize = 0;
            for (self.slots) |slot| count += @intFromBool(slot.conn != null);
            return count;
        }

        fn idOf(self: *const Server, slot: *const Slot) ClientId {
            const index = (@intFromPtr(slot) - @intFromPtr(self.slots.ptr)) / @sizeOf(Slot);
            return .{ .index = @intCast(index), .generation = slot.generation };
        }

        fn lookup(self: *Server, client: ClientId) ?*Conn {
            if (client.index >= self.slots.len) return null;
            const slot = &self.slots[client.index];
            if (slot.generation != client.generation) return null;
            const conn = slot.conn orelse return null;
            return if (conn.state == .closing) null else conn;
        }

        fn tellDisconnect(
            self: *Server,
            conn: *Conn,
            kind: DisconnectReason.Kind,
            message: []const u8,
            now: i64,
        ) void {
            for (0..3) |_| self.send_packet(conn.address, .{ .disconnect = .{
                .session = conn.session,
                .reason = @backingInt(kind),
                .message = truncateReason(message),
            } }, now);
        }

        fn close(
            self: *Server,
            conn: *Conn,
            kind: DisconnectReason.Kind,
            message: []const u8,
            how: enum { tell, quietly },
            now: i64,
        ) void {
            if (conn.state == .closing) return;
            self.gpa.free(conn.reason.message);
            conn.reason = .{ .kind = kind, .message = self.gpa.dupe(u8, message) catch "" };
            if (how == .tell) self.tellDisconnect(conn, kind, message, now);
            conn.state = .closing;
            conn.closing_since = now;
        }

        fn release(self: *Server, slot: *Slot, conn: *Conn) void {
            const index: u16 = @intCast((@intFromPtr(slot) - @intFromPtr(self.slots.ptr)) / @sizeOf(Slot));
            const key = conn.address.key();
            if (self.by_address.get(key)) |i| if (i == index) {
                _ = self.by_address.remove(key);
            };
            conn.endpoint.deinit();
            self.gpa.free(conn.reason.message);
            self.gpa.destroy(conn);
            slot.conn = null;
            slot.generation +%= 1;
        }
    };
}

fn ClientType(comptime P: type) type {
    return struct {
        const Client = @This();

        pub const Event = union(enum) {
            /// the server let us in
            connected: ClientId,
            message: P.ServerMsg,
            /// the connection is over; the client does nothing more but `destroy`
            disconnected: DisconnectReason,
        };

        pub const State = enum {
            /// asking to join, waiting for the server's game to accept
            joining,
            connected,
            closed,
        };

        pub const SendError = error{
            NotConnected,
            MessageTooLong,
            OutOfMemory,
        };

        const Phase = enum {
            /// sending connect requests
            request,
            /// sending the challenge back with the join
            response,
            /// has a session, waiting for `accepted`
            session,
            connected,
            closed,
        };

        const ClockSample = struct {
            rtt: i64,
            offset: i64,
        };

        gpa: Allocator,
        io: Io,
        config: Config,
        inbox: socket.Inbox,
        outlet: socket.Outlet,
        server: Address,
        phase: Phase = .request,
        nonce: u64,
        token: u64 = 0,
        /// the encoded `Join`
        join: []u8,
        session: u64 = 0,
        endpoint: Endpoint,
        /// ours, once the server accepted us
        id: ?ClientId = null,
        last_received: i64,
        last_handshake: i64 = 0,
        last_ping: i64 = 0,
        pongs: u32 = 0,
        clock: [8]ClockSample = undefined,
        clock_len: usize = 0,
        clock_next: usize = 0,
        /// server time minus ours, from the best recent ping
        offset_ns: ?i64 = null,
        /// the game heard of the disconnect
        reported: bool = false,
        /// why it closed; the message is owned
        reason: DisconnectReason = .{ .kind = .closed },
        batch: std.ArrayList(socket.Datagram) = .empty,
        events: std.ArrayList(Event) = .empty,

        /// Asks a server over UDP to join. The answer comes from `poll`.
        pub fn connectUdp(
            gpa: Allocator,
            io: Io,
            address: net.IpAddress,
            join: P.Join,
            config: Config,
        ) !*Client {
            const self = try create(gpa, io, .{ .ip = address }, join, config);
            errdefer self.destroy();
            const any: net.IpAddress = switch (address) {
                .ip4 => .{ .ip4 = .unspecified(0) },
                .ip6 => .{ .ip6 = .unspecified(0) },
            };
            self.outlet.udp = try .open(gpa, io, any, &self.inbox);
            self.sendHandshake(nowNs(io));
            return self;
        }

        /// Asks a server in this process to join, such as single-player's.
        pub fn connectLoopback(
            gpa: Allocator,
            io: Io,
            server: *P.Server,
            join: P.Join,
            config: Config,
        ) !*Client {
            const lb = try server.loopbackHub();
            const self = try create(gpa, io, .{ .loopback = lb.address }, join, config);
            errdefer self.destroy();
            lb.hub.ref(io);
            self.outlet.hub = lb.hub;
            self.outlet.hub_id = try lb.hub.register(io, &self.inbox);
            self.sendHandshake(nowNs(io));
            return self;
        }

        fn create(
            gpa: Allocator,
            io: Io,
            server: Address,
            join: P.Join,
            config: Config,
        ) !*Client {
            const encoded = try codec.encodeAlloc(gpa, join);
            errdefer gpa.free(encoded);
            if (encoded.len > packet.max_join_len) return error.JoinTooLong;
            const self = try gpa.create(Client);
            const now = nowNs(io);
            self.* = .{
                .gpa = gpa,
                .io = io,
                .config = config,
                .inbox = .init(gpa, config.inbound_packets),
                .outlet = .init(gpa, config.simulate),
                .server = server,
                .nonce = randomNonZero(io),
                .join = encoded,
                .endpoint = .init(gpa, config.endpointOptions()),
                .last_received = now,
            };
            return self;
        }

        /// Leaves (if still connected) and frees the client.
        pub fn destroy(self: *Client) void {
            const io = self.io;
            if (self.phase != .closed) self.closeWith(.left, "left", .tell, nowNs(io));
            self.outlet.pump(io, std.math.maxInt(i64));
            if (self.outlet.udp) |udp| udp.close();
            if (self.outlet.hub) |hub| {
                hub.unregister(io, self.outlet.hub_id);
                hub.unref(io);
            }
            self.outlet.deinit();
            self.endpoint.deinit();
            self.gpa.free(self.join);
            self.gpa.free(self.reason.message);
            for (self.batch.items) |d| self.gpa.free(d.data);
            self.batch.deinit(self.gpa);
            self.inbox.deinit();
            self.gpa.destroy(self);
        }

        /// Leaves the server. The `disconnected` event comes from the next `poll`.
        pub fn disconnect(self: *Client) void {
            self.closeWith(.left, "left", .tell, nowNs(self.io));
        }

        pub fn state(self: *const Client) State {
            return switch (self.phase) {
                .request, .response, .session => .joining,
                .connected => .connected,
                .closed => .closed,
            };
        }

        /// Stops the UDP receive task, before a hot reload swaps the code out.
        pub fn suspendTasks(self: *Client) void {
            if (self.outlet.udp) |udp| udp.suspendTasks();
        }

        /// Starts it again, after the reload.
        pub fn resumeTasks(self: *Client) !void {
            if (self.outlet.udp) |udp| try udp.resumeTasks();
        }

        /// What happened since the last poll. Messages are decoded into `arena`, and
        /// the returned slice lives there too.
        pub fn poll(self: *Client, arena: Allocator) Allocator.Error![]Event {
            const io = self.io;
            self.events = .empty;
            const now = nowNs(io);
            if (self.phase != .closed) {
                self.outlet.pump(io, now);
                self.inbox.drain(io, &self.batch);
                defer {
                    for (self.batch.items) |d| self.gpa.free(d.data);
                    self.batch.clearRetainingCapacity();
                }
                for (self.batch.items) |d| {
                    if (!d.from.eql(self.server)) continue;
                    try self.handle(arena, d, now);
                    if (self.phase == .closed) break;
                }
            }

            switch (self.phase) {
                .closed => {},
                .request, .response, .session, .connected => if (now - self.last_received >
                    msToNs(self.config.timeout_ms))
                {
                    const message = if (self.phase == .request or self.phase == .response)
                        "the server didn't answer"
                    else
                        "the server timed out";
                    self.closeWith(.timed_out, message, .tell, now);
                } else if (self.phase == .request or self.phase == .response) {
                    if (now - self.last_handshake >= msToNs(self.config.retry_ms)) self.sendHandshake(now);
                } else {
                    // ping fast at first, to learn the server's clock
                    const interval = if (self.pongs < 8) msToNs(100) else msToNs(self.config.keepalive_ms);
                    if (now - self.last_ping >= interval) {
                        self.last_ping = now;
                        self.queueControl(.{ .ping = @intCast(now) });
                    }
                    if (self.endpoint.ackDue()) self.flushEndpoint(now);
                },
            }

            if (self.phase == .closed and !self.reported) {
                self.reported = true;
                const reason: DisconnectReason = .{
                    .kind = self.reason.kind,
                    .message = try arena.dupe(u8, self.reason.message),
                };
                try self.events.append(arena, .{ .disconnected = reason });
            }
            return self.events.items;
        }

        /// Sends what was queued since the last flush, and anything due again. Call
        /// it at the end of every tick.
        pub fn flush(self: *Client) void {
            const now = nowNs(self.io);
            if (self.phase == .session or self.phase == .connected) self.flushEndpoint(now);
            self.outlet.pump(self.io, now);
        }

        fn flushEndpoint(self: *Client, now: i64) void {
            self.endpoint.flush(now, P.id, self.session, ConnOut{
                .outlet = &self.outlet,
                .io = self.io,
                .now = now,
                .dest = self.server,
            });
        }

        const Sink = struct {
            client: *Client,
            arena: Allocator,
            now: i64,

            pub fn message(s: Sink, delivery: Delivery, data: []const u8) error{ BadMessage, OutOfMemory }!void {
                const self = s.client;
                const msg = codec.decodeBytes(P.ToClient, data, s.arena) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.BadMessage,
                };
                if (self.phase == .closed) return;
                switch (msg) {
                    .game => |game| {
                        if (self.phase != .connected) {
                            // an unreliable message can overtake the accept
                            if (delivery == .reliable) return error.BadMessage;
                            return;
                        }
                        try self.events.append(s.arena, .{ .message = game });
                    },
                    .control => |c| switch (c) {
                        .accepted => |client| {
                            if (self.phase != .session) return error.BadMessage;
                            self.phase = .connected;
                            self.id = client;
                            try self.events.append(s.arena, .{ .connected = client });
                        },
                        .pong => |pong| self.takePong(pong, s.now),
                    },
                }
            }
        };

        fn handle(
            self: *Client,
            arena: Allocator,
            d: socket.Datagram,
            now: i64,
        ) Allocator.Error!void {
            const p = packet.parse(P.id, d.data) orelse return;
            switch (p) {
                .refused => |r| if (r.nonce == self.nonce and self.phase != .connected) {
                    self.closeWith(reasonKind(r.reason), r.message, .quietly, now);
                },
                .challenge => |c| if (c.nonce == self.nonce and self.phase == .request) {
                    self.last_received = now;
                    self.token = c.token;
                    self.phase = .response;
                    self.sendHandshake(now);
                },
                .session => |s| if (s.nonce == self.nonce and self.phase == .response) {
                    self.last_received = now;
                    self.session = s.session;
                    self.phase = .session;
                    self.last_ping = 0;
                },
                .payload => |payload| {
                    if (self.session == 0 or payload.session != self.session) return;
                    if (self.phase != .session and self.phase != .connected) return;
                    self.last_received = now;
                    const sink: Sink = .{ .client = self, .arena = arena, .now = now };
                    self.endpoint.receive(now, payload, sink) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.MessageTooLong => self.closeWith(.protocol_error, "message too long", .tell, now),
                        error.Malformed, error.BadMessage => self.closeWith(
                            .protocol_error,
                            "bad message from the server",
                            .tell,
                            now,
                        ),
                    };
                },
                .disconnect => |g| if (self.session != 0 and g.session == self.session) {
                    self.closeWith(reasonKind(g.reason), g.message, .quietly, now);
                },
                // only clients send these
                .connect_request, .response => {},
            }
        }

        fn takePong(self: *Client, pong: P.Pong, now: i64) void {
            self.pongs +|= 1;
            const rtt = now - @as(i64, @intCast(pong.client_time));
            if (rtt < 0) return;
            const sample: ClockSample = .{
                .rtt = rtt,
                .offset = @as(i64, @intCast(pong.server_time)) + @divTrunc(rtt, 2) - now,
            };
            self.clock[self.clock_next] = sample;
            self.clock_next = (self.clock_next + 1) % self.clock.len;
            self.clock_len = @min(self.clock_len + 1, self.clock.len);
            // the quickest round trip is the one least delayed one way or the other
            var best = self.clock[0];
            for (self.clock[0..self.clock_len]) |c| if (c.rtt < best.rtt) {
                best = c;
            };
            self.offset_ns = best.offset;
        }

        /// The server's clock (`Server.time`) now, estimated from pings: to place
        /// snapshots in time, interpolating other players a little behind it.
        pub fn serverTime(self: *const Client) ?i64 {
            const offset = self.offset_ns orelse return null;
            return nowNs(self.io) + offset;
        }

        /// Queues a message to the server, once connected, for the next `flush`.
        pub fn send(self: *Client, delivery: Delivery, msg: P.ClientMsg) SendError!void {
            if (self.phase != .connected) return error.NotConnected;
            const data = try codec.encodeAlloc(self.gpa, P.ToServer{ .game = msg });
            self.endpoint.queue(delivery, sequenceKey(P.ClientMsg, msg), data) catch |err| switch (err) {
                error.TooMuchPending => self.closeWith(.too_slow, "can't send fast enough", .tell, nowNs(self.io)),
                error.MessageTooLong => return error.MessageTooLong,
                error.OutOfMemory => return error.OutOfMemory,
            };
        }

        /// The smoothed round trip time to the server.
        pub fn roundTrip(self: *const Client) ?Io.Duration {
            return .fromNanoseconds(self.endpoint.roundTrip() orelse return null);
        }

        /// Round trip, loss and bandwidth of the connection.
        pub fn stats(self: *const Client) Stats {
            return self.endpoint.stats();
        }

        /// Reliable bytes queued and not yet acked.
        pub fn pendingBytes(self: *const Client) usize {
            return self.endpoint.pending_bytes;
        }

        fn queueControl(self: *Client, control: P.ClientControl) void {
            const data = codec.encodeAlloc(self.gpa, P.ToServer{ .control = control }) catch return;
            self.endpoint.queue(.unreliable, 0, data) catch {};
        }

        fn sendHandshake(self: *Client, now: i64) void {
            self.last_handshake = now;
            const p: packet.Packet = switch (self.phase) {
                .request => .{ .connect_request = .{ .version = P.version, .nonce = self.nonce } },
                .response => .{ .response = .{ .nonce = self.nonce, .token = self.token, .join = self.join } },
                else => return,
            };
            sendPacket(&self.outlet, self.io, now, self.server, P.id, p);
        }

        fn closeWith(
            self: *Client,
            kind: DisconnectReason.Kind,
            message: []const u8,
            how: enum { tell, quietly },
            now: i64,
        ) void {
            if (self.phase == .closed) return;
            self.gpa.free(self.reason.message);
            self.reason = .{ .kind = kind, .message = self.gpa.dupe(u8, message) catch "" };
            if (how == .tell and self.session != 0) {
                for (0..3) |_| sendPacket(&self.outlet, self.io, now, self.server, P.id, .{ .disconnect = .{
                    .session = self.session,
                    .reason = @backingInt(kind),
                    .message = truncateReason(message),
                } });
            }
            self.phase = .closed;
        }
    };
}
