//! `Protocol(spec)`: a server and a client for one game's messages.
//!
//! The server owns any number of connections, over TCP and loopback at once. Its tick
//! calls `poll` for what happened since the last one (joins, messages, disconnects)
//! and answers with `accept`, `reject`, `send`, `broadcast` and `kick`; none of these
//! block, network I/O runs in tasks of its own. The client mirrors it.
//!
//! On the wire, every frame is one `ToServer` or `ToClient` (see `codec.zig`): either
//! a control message the library handles, or one of the game's messages.
//!
//! A connection's life:
//! 1. The client sends `hello` with the protocol's id and version and the game's
//!    `Join` (a name, a token...). A wrong id or version is turned away here.
//! 2. The server's game sees `join_request` and calls `accept` or `reject`.
//! 3. Once accepted, both sides exchange game messages. Each side pings the other
//!    every `keepalive_ms`, and drops a peer it hasn't heard from in `timeout_ms`.
//! 4. Either side ends it with a `disconnect` (a reason and a message), sent before
//!    the connection closes, so the other side can say why.

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;
const Allocator = std.mem.Allocator;
const codec = @import("codec.zig");
const transport = @import("transport.zig");
const Connection = transport.Connection;
const link = @import("link.zig");
const Link = link.Link;

const log = std.log.scoped(.client_server);

pub const Config = struct {
    /// players joined (or waiting for `accept`) at once; more are turned away with
    /// `server_full`
    max_clients: u16 = 32,
    /// connections still in the handshake, on top of `max_clients`
    max_handshakes: u16 = 8,
    /// largest frame either side accepts; a bigger one ends the connection
    max_frame_len: u32 = 4 * 1024 * 1024,
    /// frames queued for one connection before it counts as too slow and is dropped
    outbound_frames: u32 = 4096,
    /// frames received and not yet polled, for all connections together
    inbound_frames: u32 = 8192,
    keepalive_ms: u32 = 1000,
    /// a peer that sends nothing for this long, the handshake included, is dropped
    timeout_ms: u32 = 15_000,
    /// how long a closing connection gets to send its last frames
    close_timeout_ms: u32 = 2000,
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
        /// the connection closed without a disconnect message
        closed,
        /// the peer said goodbye: the client left, or the server stopped
        left,
        /// the server's game kicked the client
        kicked,
        /// the server's game turned the join down
        rejected,
        server_full,
        /// the client was built for another protocol id or version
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
    /// what a client sends to join, such as its name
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

        pub const Hello = struct {
            magic: [4]u8,
            version: u32,
            join: Join,
        };

        pub const Disconnect = struct {
            kind: DisconnectReason.Kind,
            message: []const u8,
        };

        /// The messages of the library itself.
        pub fn Control(comptime Greeting: type) type {
            return union(enum(u8)) {
                /// client to server, first and only once
                hello: Greeting = 0,
                /// server to client: joined
                accepted: ClientId = 1,
                /// with a timestamp, sent back in `pong`
                ping: u64 = 2,
                pong: u64 = 3,
                disconnect: Disconnect = 4,
            };
        }

        /// Everything a client sends.
        pub const ToServer = union(enum(u8)) {
            control: Control(Hello) = 0,
            game: ClientMsg = 1,
        };

        /// Everything a server sends. It never sends `hello`, so its Join type stays out.
        pub const ToClient = union(enum(u8)) {
            control: Control(void) = 0,
            game: ServerMsg = 1,
        };

        /// The start of a hello, which the server checks before decoding the rest:
        /// another version may have another `Join`.
        const HelloHead = struct {
            envelope: u8,
            control: u8,
            magic: [4]u8,
            version: u32,
        };

        pub const Server = ServerType(@This());
        pub const Client = ClientType(@This());
    };
}

fn nowNs(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).nanoseconds;
}

fn msToNs(ms: u32) i96 {
    return @as(i96, ms) * std.time.ns_per_ms;
}

fn reasonFromEnd(end: link.End) DisconnectReason {
    return switch (end) {
        .closed => .{ .kind = .closed, .message = "connection closed" },
        .connection_lost => .{ .kind = .connection_lost, .message = "connection lost" },
        .frame_too_long => .{ .kind = .protocol_error, .message = "message too long" },
        .out_of_memory => .{ .kind = .connection_lost, .message = "out of memory" },
    };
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
            /// the message encodes to more than `max_frame_len`
            MessageTooLong,
            OutOfMemory,
        };

        const State = enum {
            /// waiting for hello
            handshaking,
            /// the game has its join request
            pending,
            joined,
            /// its last frames are going out; nothing more is read or sent
            closing,
        };

        const Conn = struct {
            link: Link,
            state: State,
            /// the game saw its join request, so it hears of the disconnect
            announced: bool = false,
            last_received: i96,
            last_ping: i96,
            closing_since: i96 = 0,
            rtt_ns: ?i96 = null,
            /// why it is closing; the message is owned
            reason: DisconnectReason = .{ .kind = .closed },
        };

        const Slot = struct {
            generation: u16 = 0,
            conn: ?*Conn = null,
        };

        gpa: Allocator,
        io: Io,
        config: Config,
        inbox: link.Inbox,
        inbox_buffer: []link.Item,
        slots: []Slot,
        listener: ?transport.tcp.Listener = null,
        accept_task: ?Io.Future(void) = null,
        /// the events of the last `poll`, built in its arena
        events: std.ArrayList(Event) = .empty,

        /// The server lives on the heap: its tasks keep pointers into it.
        pub fn create(gpa: Allocator, io: Io, config: Config) !*Server {
            const self = try gpa.create(Server);
            errdefer gpa.destroy(self);
            const inbox_buffer = try gpa.alloc(link.Item, config.inbound_frames);
            errdefer gpa.free(inbox_buffer);
            const slots = try gpa.alloc(Slot, @as(usize, config.max_clients) + config.max_handshakes);
            @memset(slots, .{});
            self.* = .{
                .gpa = gpa,
                .io = io,
                .config = config,
                .inbox = .init(inbox_buffer),
                .inbox_buffer = inbox_buffer,
                .slots = slots,
            };
            return self;
        }

        /// Tells every client the server is stopping, gives them `close_timeout_ms`
        /// to hear it, then closes everything.
        pub fn destroy(self: *Server) void {
            const io = self.io;
            const gpa = self.gpa;
            self.stopListening();
            for (self.slots) |*slot| {
                if (slot.conn) |conn| self.beginClose(conn, .server_shutdown, "server stopped");
            }
            // wait for the clients to close their ends
            const deadline = nowNs(io) + msToNs(self.config.close_timeout_ms);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            while (self.connectionCount() > 0 and nowNs(io) < deadline) {
                _ = arena.reset(.retain_capacity);
                _ = self.poll(arena.allocator()) catch break;
                io.sleep(.fromMilliseconds(5), .awake) catch break;
            }
            for (self.slots) |*slot| {
                if (slot.conn) |conn| self.release(slot, conn);
            }
            self.inbox.close(io);
            var rest: [64]link.Item = undefined;
            while (true) {
                const n = self.inbox.getUncancelable(io, &rest, 0) catch break;
                if (n == 0) break;
                for (rest[0..n]) |item| item.deinit(gpa);
            }
            gpa.free(self.inbox_buffer);
            gpa.free(self.slots);
            gpa.destroy(self);
        }

        /// Accepts TCP connections on `address` (port 0 picks a free port; see
        /// `tcpAddress`).
        pub fn listenTcp(self: *Server, address: net.IpAddress) !void {
            if (self.listener != null) return error.AlreadyListening;
            self.listener = try .listen(self.io, address);
            errdefer {
                self.listener.?.deinit(self.io);
                self.listener = null;
            }
            self.accept_task = try self.io.concurrent(acceptLoop, .{self});
        }

        /// The address the TCP listener is bound to.
        pub fn tcpAddress(self: *const Server) ?net.IpAddress {
            const l = &(self.listener orelse return null);
            return l.localAddress();
        }

        /// Stops accepting TCP connections. The ones already made stay.
        pub fn stopListening(self: *Server) void {
            if (self.accept_task) |*task| {
                task.cancel(self.io);
                self.accept_task = null;
            }
            if (self.listener) |*l| {
                l.deinit(self.io);
                self.listener = null;
            }
        }

        /// A connection to this server in the same process, for `Client.connect`.
        /// The server picks it up on its next `poll`.
        pub fn loopback(self: *Server) !Connection {
            const ends = try transport.loopback.pair(self.gpa, self.io);
            errdefer ends[1].destroy();
            try self.addConnection(ends[0]);
            return ends[1];
        }

        /// Takes over a connection of any transport, as if the TCP listener had
        /// accepted it. The server picks it up on its next `poll`.
        pub fn addConnection(self: *Server, connection: Connection) !void {
            self.inbox.putOne(self.io, .{
                .slot = 0,
                .generation = 0,
                .what = .{ .connection = connection },
            }) catch |err| {
                connection.destroy();
                return err;
            };
        }

        fn acceptLoop(self: *Server) void {
            const io = self.io;
            const listener = &self.listener.?;
            while (true) {
                const max = self.config.max_frame_len;
                const conn = listener.accept(self.gpa, io, max) catch |err| switch (err) {
                    error.Canceled => return,
                    else => {
                        log.warn("accept failed: {t}", .{err});
                        // don't spin on a listener that keeps failing
                        io.sleep(.fromMilliseconds(100), .awake) catch return;
                        continue;
                    },
                };
                self.inbox.putOne(io, .{
                    .slot = 0,
                    .generation = 0,
                    .what = .{ .connection = conn },
                }) catch {
                    conn.destroy();
                    return;
                };
            }
        }

        /// What happened since the last poll. Messages are decoded into `arena`, and
        /// the returned slice lives there too: keep the arena until done with them,
        /// then reset it (once per tick, say).
        pub fn poll(self: *Server, arena: Allocator) Allocator.Error![]Event {
            const io = self.io;
            self.events = .empty;
            const now = nowNs(io);

            var items: [64]link.Item = undefined;
            while (true) {
                const n = self.inbox.getUncancelable(io, &items, 0) catch 0;
                if (n == 0) break;
                for (items[0..n], 0..) |item, i| self.handle(arena, item, now) catch |err| {
                    for (items[i + 1 .. n]) |rest| rest.deinit(self.gpa);
                    return err;
                };
            }

            for (self.slots) |*slot| {
                const conn = slot.conn orelse continue;
                if (conn.state == .closing) {
                    if (now - conn.closing_since > msToNs(self.config.close_timeout_ms)) {
                        try self.finalize(arena, slot, conn);
                    }
                } else if (now - conn.last_received > msToNs(self.config.timeout_ms)) {
                    self.beginClose(conn, .timed_out, "timed out");
                } else if (conn.state == .joined and
                    now - conn.last_ping >= msToNs(self.config.keepalive_ms))
                {
                    conn.last_ping = now;
                    self.sendControl(conn, .{ .ping = @intCast(now) });
                }
            }
            return self.events.items;
        }

        fn handle(self: *Server, arena: Allocator, item: link.Item, now: i96) Allocator.Error!void {
            switch (item.what) {
                .connection => |c| self.adopt(c, now),
                .frame => |f| {
                    defer self.gpa.free(f);
                    const slot = self.current(item) orelse return;
                    const conn = slot.conn.?;
                    if (conn.state == .closing) return;
                    conn.last_received = now;
                    try self.handleFrame(arena, slot, conn, f, now);
                },
                .ended => |end| {
                    const slot = self.current(item) orelse return;
                    const conn = slot.conn.?;
                    if (conn.state != .closing) conn.reason = try self.ownedReason(reasonFromEnd(end));
                    try self.finalize(arena, slot, conn);
                },
            }
        }

        /// The slot of an item's connection, unless the connection is already gone.
        fn current(self: *Server, item: link.Item) ?*Slot {
            if (item.slot >= self.slots.len) return null;
            const slot = &self.slots[item.slot];
            if (slot.conn == null or slot.generation != item.generation) return null;
            return slot;
        }

        fn adopt(self: *Server, c: Connection, now: i96) void {
            const index = for (self.slots, 0..) |slot, i| {
                if (slot.conn == null) break i;
            } else {
                log.warn("too many connections, dropping one", .{});
                c.destroy();
                return;
            };
            const slot = &self.slots[index];
            const conn = self.gpa.create(Conn) catch {
                c.destroy();
                return;
            };
            conn.* = .{
                .link = undefined,
                .state = .handshaking,
                .last_received = now,
                .last_ping = now,
            };
            conn.link.start(
                self.gpa,
                self.io,
                c,
                &self.inbox,
                @intCast(index),
                slot.generation,
                self.config.outbound_frames,
            ) catch |err| {
                log.warn("can't start a connection: {t}", .{err});
                self.gpa.destroy(conn);
                c.destroy();
                return;
            };
            slot.conn = conn;
        }

        fn handleFrame(
            self: *Server,
            arena: Allocator,
            slot: *Slot,
            conn: *Conn,
            f: []const u8,
            now: i96,
        ) Allocator.Error!void {
            const id = self.idOf(slot);
            if (conn.state == .handshaking) {
                var head_reader: Io.Reader = .fixed(f);
                const head = codec.decode(P.HelloHead, &head_reader, arena) catch
                    return self.beginClose(conn, .protocol_error, "expected a hello");
                if (head.envelope != 0 or head.control != 0)
                    return self.beginClose(conn, .protocol_error, "expected a hello");
                if (!std.mem.eql(u8, &head.magic, &P.id))
                    return self.beginClose(conn, .version_mismatch, "not this game's server");
                if (head.version != P.version) {
                    const message = try std.fmt.allocPrint(
                        arena,
                        "server is version {d}, client is version {d}",
                        .{ P.version, head.version },
                    );
                    return self.beginClose(conn, .version_mismatch, message);
                }
            }

            const msg = codec.decodeBytes(P.ToServer, f, arena) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.beginClose(conn, .protocol_error, "bad message"),
            };
            switch (msg) {
                .game => |game| {
                    if (conn.state != .joined)
                        return self.beginClose(conn, .protocol_error, "message before joining");
                    try self.events.append(arena, .{ .client = id, .kind = .{ .message = game } });
                },
                .control => |control| switch (control) {
                    .hello => |hello| {
                        if (conn.state != .handshaking)
                            return self.beginClose(conn, .protocol_error, "hello twice");
                        if (self.playerCount() >= self.config.max_clients)
                            return self.beginClose(conn, .server_full, "server is full");
                        conn.state = .pending;
                        conn.announced = true;
                        try self.events.append(arena, .{
                            .client = id,
                            .kind = .{ .join_request = hello.join },
                        });
                    },
                    .ping => |stamp| self.sendControl(conn, .{ .pong = stamp }),
                    .pong => |stamp| conn.rtt_ns = now - @as(i96, stamp),
                    .disconnect => |d| {
                        // it closes its end next; take its reason and wait for that
                        self.close(conn, d.kind, d.message, .quietly);
                    },
                    .accepted => return self.beginClose(conn, .protocol_error, "unexpected message"),
                },
            }
        }

        /// Lets a client that asked to join in.
        pub fn accept(self: *Server, client: ClientId) void {
            const conn = self.lookup(client) orelse return;
            if (conn.state != .pending) return;
            conn.state = .joined;
            self.sendControl(conn, .{ .accepted = client });
        }

        /// Turns a join request down, telling the client why.
        pub fn reject(self: *Server, client: ClientId, message: []const u8) void {
            const conn = self.lookup(client) orelse return;
            self.beginClose(conn, .rejected, message);
        }

        /// Disconnects a client, telling it why. Its `disconnected` event comes later.
        pub fn kick(self: *Server, client: ClientId, message: []const u8) void {
            const conn = self.lookup(client) orelse return;
            self.beginClose(conn, .kicked, message);
        }

        /// Sends a message to a joined client.
        pub fn send(self: *Server, client: ClientId, msg: P.ServerMsg) SendError!void {
            const conn = self.lookup(client) orelse return error.NotConnected;
            if (conn.state != .joined) return error.NotConnected;
            const f = try self.encode(.{ .game = msg });
            self.queue(conn, f);
        }

        /// Sends a message to every joined client.
        pub fn broadcast(self: *Server, msg: P.ServerMsg) SendError!void {
            return self.broadcastExcept(null, msg);
        }

        /// Sends a message to every joined client but one, such as the one it's about.
        pub fn broadcastExcept(self: *Server, except: ?ClientId, msg: P.ServerMsg) SendError!void {
            const f = try self.encode(.{ .game = msg });
            defer self.gpa.free(f);
            for (self.slots) |*slot| {
                const conn = slot.conn orelse continue;
                if (conn.state != .joined) continue;
                if (except) |e| if (e.eql(self.idOf(slot))) continue;
                self.queue(conn, try self.gpa.dupe(u8, f));
            }
        }

        /// Whether a client is joined.
        pub fn isJoined(self: *Server, client: ClientId) bool {
            const conn = self.lookup(client) orelse return false;
            return conn.state == .joined;
        }

        /// The last round trip time measured to a client, from the keepalive pings.
        pub fn roundTrip(self: *Server, client: ClientId) ?Io.Duration {
            const conn = self.lookup(client) orelse return null;
            return .fromNanoseconds(conn.rtt_ns orelse return null);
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

        /// Connections in any state, those still in the handshake or closing included.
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

        fn encode(self: *Server, msg: P.ToClient) SendError![]u8 {
            const f = try codec.encodeAlloc(self.gpa, msg);
            if (f.len > self.config.max_frame_len) {
                self.gpa.free(f);
                return error.MessageTooLong;
            }
            return f;
        }

        fn queue(self: *Server, conn: *Conn, f: []u8) void {
            if (!conn.link.queue(f)) self.beginClose(conn, .too_slow, "too slow to keep up");
        }

        fn sendControl(self: *Server, conn: *Conn, control: P.Control(void)) void {
            const f = self.encode(.{ .control = control }) catch return;
            self.queue(conn, f);
        }

        fn ownedReason(self: *Server, reason: DisconnectReason) Allocator.Error!DisconnectReason {
            return .{ .kind = reason.kind, .message = try self.gpa.dupe(u8, reason.message) };
        }

        /// Sends the client a disconnect with the reason, then closes once it's out.
        fn beginClose(self: *Server, conn: *Conn, kind: DisconnectReason.Kind, message: []const u8) void {
            self.close(conn, kind, message, .tell);
        }

        fn close(
            self: *Server,
            conn: *Conn,
            kind: DisconnectReason.Kind,
            message: []const u8,
            how: enum { tell, quietly },
        ) void {
            if (conn.state == .closing) return;
            conn.reason = self.ownedReason(.{ .kind = kind, .message = message }) catch
                .{ .kind = kind };
            if (how == .tell) {
                const goodbye: P.Disconnect = .{ .kind = kind, .message = message };
                if (self.encode(.{ .control = .{ .disconnect = goodbye } })) |f| {
                    _ = conn.link.queue(f);
                } else |_| {}
            }
            conn.state = .closing;
            conn.closing_since = nowNs(self.io);
            conn.link.finish();
        }

        fn finalize(self: *Server, arena: Allocator, slot: *Slot, conn: *Conn) Allocator.Error!void {
            const id = self.idOf(slot);
            if (conn.announced) {
                const reason: DisconnectReason = .{
                    .kind = conn.reason.kind,
                    .message = try arena.dupe(u8, conn.reason.message),
                };
                try self.events.append(arena, .{ .client = id, .kind = .{ .disconnected = reason } });
            }
            self.release(slot, conn);
        }

        fn release(self: *Server, slot: *Slot, conn: *Conn) void {
            conn.link.stop();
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
            /// hello sent, waiting for the server to accept it
            joining,
            connected,
            /// its last frames are going out
            closing,
            closed,
        };

        pub const SendError = error{
            NotConnected,
            MessageTooLong,
            OutOfMemory,
        };

        gpa: Allocator,
        io: Io,
        config: Config,
        inbox: link.Inbox,
        inbox_buffer: []link.Item,
        link: Link,
        state: State,
        /// ours, once the server accepted us
        id: ?ClientId = null,
        last_received: i96,
        last_ping: i96,
        closing_since: i96 = 0,
        rtt_ns: ?i96 = null,
        /// why it is closing; the message is owned
        reason: DisconnectReason = .{ .kind = .closed },
        events: std.ArrayList(Event) = .empty,

        /// Connects to a server over TCP and asks to join. The answer comes from `poll`.
        pub fn connectTcp(
            gpa: Allocator,
            io: Io,
            address: net.IpAddress,
            join: P.Join,
            config: Config,
        ) !*Client {
            const c = try transport.tcp.connect(gpa, io, address, config.max_frame_len);
            return connect(gpa, io, c, join, config);
        }

        /// Connects to a server in this process, such as single-player's.
        pub fn connectLoopback(
            gpa: Allocator,
            io: Io,
            server: *P.Server,
            join: P.Join,
            config: Config,
        ) !*Client {
            return connect(gpa, io, try server.loopback(), join, config);
        }

        /// Joins over a connection of any transport, which it takes over.
        pub fn connect(
            gpa: Allocator,
            io: Io,
            connection: Connection,
            join: P.Join,
            config: Config,
        ) !*Client {
            errdefer connection.destroy();
            const self = try gpa.create(Client);
            errdefer gpa.destroy(self);
            const inbox_buffer = try gpa.alloc(link.Item, config.inbound_frames);
            errdefer gpa.free(inbox_buffer);
            const now = nowNs(io);
            self.* = .{
                .gpa = gpa,
                .io = io,
                .config = config,
                .inbox = .init(inbox_buffer),
                .inbox_buffer = inbox_buffer,
                .link = undefined,
                .state = .joining,
                .last_received = now,
                .last_ping = now,
            };
            const hello = try codec.encodeAlloc(gpa, P.ToServer{ .control = .{ .hello = .{
                .magic = P.id,
                .version = P.version,
                .join = join,
            } } });
            errdefer gpa.free(hello);
            try self.link.start(gpa, io, connection, &self.inbox, 0, 0, config.outbound_frames);
            // the queue is empty, so this can't fail
            _ = self.link.queue(hello);
            return self;
        }

        /// Leaves (if still connected), waits up to `close_timeout_ms` for the server
        /// to hear it, and frees the client.
        pub fn destroy(self: *Client) void {
            const io = self.io;
            const gpa = self.gpa;
            if (self.state != .closed) {
                self.beginClose(.left, "left");
                const deadline = nowNs(io) + msToNs(self.config.close_timeout_ms);
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                while (self.state != .closed and nowNs(io) < deadline) {
                    _ = arena.reset(.retain_capacity);
                    _ = self.poll(arena.allocator()) catch break;
                    if (self.state != .closed) io.sleep(.fromMilliseconds(5), .awake) catch break;
                }
                if (self.state != .closed) self.release();
            }
            self.inbox.close(io);
            var rest: [64]link.Item = undefined;
            while (true) {
                const n = self.inbox.getUncancelable(io, &rest, 0) catch break;
                if (n == 0) break;
                for (rest[0..n]) |item| item.deinit(gpa);
            }
            gpa.free(self.inbox_buffer);
            gpa.destroy(self);
        }

        /// Leaves the server. The `disconnected` event comes from a later `poll`.
        pub fn disconnect(self: *Client) void {
            self.beginClose(.left, "left");
        }

        /// What happened since the last poll. Messages are decoded into `arena`, and
        /// the returned slice lives there too.
        pub fn poll(self: *Client, arena: Allocator) Allocator.Error![]Event {
            const io = self.io;
            self.events = .empty;
            if (self.state == .closed) return self.events.items;
            const now = nowNs(io);

            var items: [64]link.Item = undefined;
            outer: while (true) {
                const n = self.inbox.getUncancelable(io, &items, 0) catch 0;
                if (n == 0) break;
                for (items[0..n], 0..) |item, i| {
                    self.handle(arena, item, now) catch |err| {
                        for (items[i + 1 .. n]) |rest| rest.deinit(self.gpa);
                        return err;
                    };
                    if (self.state == .closed) {
                        for (items[i + 1 .. n]) |rest| rest.deinit(self.gpa);
                        break :outer;
                    }
                }
            }

            switch (self.state) {
                .closed => {},
                .closing => if (now - self.closing_since > msToNs(self.config.close_timeout_ms)) {
                    try self.finalize(arena);
                },
                .joining, .connected => if (now - self.last_received > msToNs(self.config.timeout_ms)) {
                    self.beginClose(.timed_out, "server timed out");
                } else if (self.state == .connected and
                    now - self.last_ping >= msToNs(self.config.keepalive_ms))
                {
                    self.last_ping = now;
                    self.sendControl(.{ .ping = @intCast(now) });
                },
            }
            return self.events.items;
        }

        fn handle(self: *Client, arena: Allocator, item: link.Item, now: i96) Allocator.Error!void {
            switch (item.what) {
                .connection => |c| c.destroy(),
                .frame => |f| {
                    defer self.gpa.free(f);
                    if (self.state == .closing) return;
                    self.last_received = now;
                    try self.handleFrame(arena, f, now);
                },
                .ended => |end| {
                    if (self.state != .closing) self.setReason(reasonFromEnd(end));
                    try self.finalize(arena);
                },
            }
        }

        fn handleFrame(self: *Client, arena: Allocator, f: []const u8, now: i96) Allocator.Error!void {
            const msg = codec.decodeBytes(P.ToClient, f, arena) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.beginClose(.protocol_error, "bad message from the server"),
            };
            switch (msg) {
                .game => |game| {
                    if (self.state != .connected)
                        return self.beginClose(.protocol_error, "message before joining");
                    try self.events.append(arena, .{ .message = game });
                },
                .control => |control| switch (control) {
                    .accepted => |client| {
                        if (self.state != .joining)
                            return self.beginClose(.protocol_error, "accepted twice");
                        self.state = .connected;
                        self.id = client;
                        try self.events.append(arena, .{ .connected = client });
                    },
                    .ping => |stamp| self.sendControl(.{ .pong = stamp }),
                    .pong => |stamp| self.rtt_ns = now - @as(i96, stamp),
                    .disconnect => |d| {
                        // the server closes its end next
                        self.setReason(.{ .kind = d.kind, .message = d.message });
                        self.state = .closing;
                        self.closing_since = now;
                        self.link.finish();
                    },
                    .hello => return self.beginClose(.protocol_error, "unexpected message"),
                },
            }
        }

        /// Sends a message to the server, once connected.
        pub fn send(self: *Client, msg: P.ClientMsg) SendError!void {
            if (self.state != .connected) return error.NotConnected;
            const f = try codec.encodeAlloc(self.gpa, P.ToServer{ .game = msg });
            if (f.len > self.config.max_frame_len) {
                self.gpa.free(f);
                return error.MessageTooLong;
            }
            if (!self.link.queue(f)) self.beginClose(.too_slow, "can't send fast enough");
        }

        /// The last round trip time measured to the server.
        pub fn roundTrip(self: *const Client) ?Io.Duration {
            return .fromNanoseconds(self.rtt_ns orelse return null);
        }

        fn sendControl(self: *Client, control: P.Control(P.Hello)) void {
            const f = codec.encodeAlloc(self.gpa, P.ToServer{ .control = control }) catch return;
            if (!self.link.queue(f)) self.beginClose(.too_slow, "can't send fast enough");
        }

        fn setReason(self: *Client, reason: DisconnectReason) void {
            self.gpa.free(self.reason.message);
            self.reason = .{
                .kind = reason.kind,
                .message = self.gpa.dupe(u8, reason.message) catch "",
            };
        }

        fn beginClose(self: *Client, kind: DisconnectReason.Kind, message: []const u8) void {
            if (self.state == .closing or self.state == .closed) return;
            self.setReason(.{ .kind = kind, .message = message });
            const tell = codec.encodeAlloc(self.gpa, P.ToServer{
                .control = .{ .disconnect = .{ .kind = kind, .message = message } },
            }) catch null;
            if (tell) |f| _ = self.link.queue(f);
            self.state = .closing;
            self.closing_since = nowNs(self.io);
            self.link.finish();
        }

        fn finalize(self: *Client, arena: Allocator) Allocator.Error!void {
            const reason: DisconnectReason = .{
                .kind = self.reason.kind,
                .message = try arena.dupe(u8, self.reason.message),
            };
            try self.events.append(arena, .{ .disconnected = reason });
            self.release();
        }

        fn release(self: *Client) void {
            self.link.stop();
            self.gpa.free(self.reason.message);
            self.reason = .{ .kind = self.reason.kind };
            self.state = .closed;
        }
    };
}
