//! The datagrams client_server sends, byte for byte. Everything is little endian, and
//! every datagram is at most `max_packet` bytes, under the usual internet MTU.
//!
//! Each starts with the protocol's 4-byte id and a `Kind`:
//!
//! | Kind | Direction | Fields |
//! | --- | --- | --- |
//! | `connect_request` | client to server | u32 version, u64 nonce, zeros up to `max_packet` |
//! | `refused` | server to client | u64 nonce, u8 reason, u16 length, message |
//! | `challenge` | server to client | u64 nonce, u64 token |
//! | `response` | client to server | u64 nonce, u64 token, u16 length, the encoded `Join` |
//! | `session` | server to client | u64 nonce, u64 session |
//! | `payload` | both | u64 session, u16 seq, u16 ack, u32 ack bits, entries |
//! | `disconnect` | both | u64 session, u8 reason, u16 length, message |
//!
//! A connect request is padded to full size so a server never answers with more than it
//! was sent: it can't be used to flood someone else with a spoofed address.
//!
//! A payload's entries each carry one message (or one fragment of a reliable one):
//! u8 delivery, then for `sequenced` u8 key and u16 seq, for `reliable` u16 id, u16
//! fragment index and u16 fragment count; then u16 length and the bytes.

const std = @import("std");

pub const max_packet = 1200;

pub const Kind = enum(u8) {
    connect_request = 1,
    refused = 2,
    challenge = 3,
    response = 4,
    session = 5,
    payload = 6,
    disconnect = 7,
};

pub const Delivery = enum(u8) {
    /// may be lost, duplicated or come out of order
    unreliable = 0,
    /// may be lost, but never comes after a newer one of the same message kind
    sequenced = 1,
    /// arrives once, in order, resent until it does
    reliable = 2,
};

pub const Packet = union(Kind) {
    connect_request: struct { version: u32, nonce: u64 },
    refused: struct { nonce: u64, reason: u8, message: []const u8 },
    challenge: struct { nonce: u64, token: u64 },
    response: struct { nonce: u64, token: u64, join: []const u8 },
    session: struct { nonce: u64, session: u64 },
    payload: Payload,
    disconnect: struct { session: u64, reason: u8, message: []const u8 },
};

pub const Payload = struct {
    session: u64,
    seq: u16,
    ack: u16,
    ack_bits: u32,
    /// the raw entries; read them with `Entries`
    entries: []const u8,
};

/// Bytes before a payload's entries.
pub const payload_header_len = 4 + 1 + 8 + 2 + 2 + 4;

pub const Entry = struct {
    delivery: Delivery,
    /// sequenced: which kind of message, and its number among those
    key: u8 = 0,
    seq: u16 = 0,
    /// reliable: the message, and which part of it this is
    id: u16 = 0,
    frag_index: u16 = 0,
    frag_count: u16 = 1,
    data: []const u8,

    pub fn headerLen(delivery: Delivery) usize {
        return switch (delivery) {
            .unreliable => 1 + 2,
            .sequenced => 1 + 1 + 2 + 2,
            .reliable => 1 + 2 + 2 + 2 + 2,
        };
    }

    pub fn size(e: Entry) usize {
        return headerLen(e.delivery) + e.data.len;
    }
};

/// Most bytes one entry can carry, in an otherwise empty payload.
pub const max_entry_data = max_packet - payload_header_len - Entry.headerLen(.reliable);

/// Reads a datagram, or returns null for anything that isn't one of ours or is
/// malformed. The result points into `bytes`.
pub fn parse(magic: [4]u8, bytes: []const u8) ?Packet {
    if (bytes.len > max_packet) return null;
    var r: Reader = .{ .bytes = bytes };
    const head = r.take(4) orelse return null;
    if (!std.mem.eql(u8, head, &magic)) return null;
    const kind = std.enums.fromInt(Kind, r.int(u8) orelse return null) orelse return null;
    const p: Packet = switch (kind) {
        .connect_request => blk: {
            if (bytes.len != max_packet) return null;
            const version = r.int(u32) orelse return null;
            const nonce = r.int(u64) orelse return null;
            r.pos = bytes.len;
            break :blk .{ .connect_request = .{ .version = version, .nonce = nonce } };
        },
        .refused => .{ .refused = .{
            .nonce = r.int(u64) orelse return null,
            .reason = r.int(u8) orelse return null,
            .message = r.sized() orelse return null,
        } },
        .challenge => .{ .challenge = .{
            .nonce = r.int(u64) orelse return null,
            .token = r.int(u64) orelse return null,
        } },
        .response => .{ .response = .{
            .nonce = r.int(u64) orelse return null,
            .token = r.int(u64) orelse return null,
            .join = r.sized() orelse return null,
        } },
        .session => .{ .session = .{
            .nonce = r.int(u64) orelse return null,
            .session = r.int(u64) orelse return null,
        } },
        .payload => blk: {
            const payload: Payload = .{
                .session = r.int(u64) orelse return null,
                .seq = r.int(u16) orelse return null,
                .ack = r.int(u16) orelse return null,
                .ack_bits = r.int(u32) orelse return null,
                .entries = bytes[r.pos..],
            };
            // check the entries now, so a bad payload is dropped whole
            var it: Entries = .{ .bytes = payload.entries };
            while (it.next() catch return null) |_| {}
            r.pos = bytes.len;
            break :blk .{ .payload = payload };
        },
        .disconnect => .{ .disconnect = .{
            .session = r.int(u64) orelse return null,
            .reason = r.int(u8) orelse return null,
            .message = r.sized() orelse return null,
        } },
    };
    if (r.pos != bytes.len) return null;
    return p;
}

/// Writes a datagram that isn't a payload (see `Builder` for those) into `buffer`.
pub fn write(buffer: *[max_packet]u8, magic: [4]u8, p: Packet) []u8 {
    var w: Writer = .{ .buffer = buffer };
    w.bytes(&magic);
    w.int(u8, @backingInt(std.meta.activeTag(p)));
    switch (p) {
        .connect_request => |c| {
            w.int(u32, c.version);
            w.int(u64, c.nonce);
            @memset(buffer[w.len..], 0);
            w.len = max_packet;
        },
        .refused => |c| {
            w.int(u64, c.nonce);
            w.int(u8, c.reason);
            w.sized(c.message);
        },
        .challenge => |c| {
            w.int(u64, c.nonce);
            w.int(u64, c.token);
        },
        .response => |c| {
            w.int(u64, c.nonce);
            w.int(u64, c.token);
            w.sized(c.join);
        },
        .session => |c| {
            w.int(u64, c.nonce);
            w.int(u64, c.session);
        },
        .payload => unreachable,
        .disconnect => |c| {
            w.int(u64, c.session);
            w.int(u8, c.reason);
            w.sized(c.message);
        },
    }
    return buffer[0..w.len];
}

/// Longest message that fits in a `refused` or `disconnect`.
pub const max_reason_len = max_packet - (4 + 1 + 8 + 1 + 2);

/// Longest encoded `Join` that fits in a `response`.
pub const max_join_len = max_packet - (4 + 1 + 8 + 8 + 2);

/// A payload datagram being filled with entries.
pub const Builder = struct {
    buffer: [max_packet]u8 = undefined,
    len: usize = payload_header_len,

    pub fn reset(b: *Builder) void {
        b.len = payload_header_len;
    }

    pub fn isEmpty(b: *const Builder) bool {
        return b.len == payload_header_len;
    }

    pub fn fits(b: *const Builder, e: Entry) bool {
        return b.len + e.size() <= max_packet;
    }

    pub fn add(b: *Builder, e: Entry) void {
        std.debug.assert(b.fits(e));
        var w: Writer = .{ .buffer = &b.buffer, .len = b.len };
        w.int(u8, @backingInt(e.delivery));
        switch (e.delivery) {
            .unreliable => {},
            .sequenced => {
                w.int(u8, e.key);
                w.int(u16, e.seq);
            },
            .reliable => {
                w.int(u16, e.id);
                w.int(u16, e.frag_index);
                w.int(u16, e.frag_count);
            },
        }
        w.sized(e.data);
        b.len = w.len;
    }

    /// Fills in the header and returns the datagram.
    pub fn finish(
        b: *Builder,
        magic: [4]u8,
        session: u64,
        seq: u16,
        ack: u16,
        ack_bits: u32,
    ) []u8 {
        var w: Writer = .{ .buffer = &b.buffer };
        w.bytes(&magic);
        w.int(u8, @backingInt(Kind.payload));
        w.int(u64, session);
        w.int(u16, seq);
        w.int(u16, ack);
        w.int(u32, ack_bits);
        return b.buffer[0..b.len];
    }
};

/// Reads a payload's entries.
pub const Entries = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn next(it: *Entries) error{Malformed}!?Entry {
        if (it.pos == it.bytes.len) return null;
        var r: Reader = .{ .bytes = it.bytes, .pos = it.pos };
        const raw = r.int(u8) orelse return error.Malformed;
        const delivery = std.enums.fromInt(Delivery, raw) orelse return error.Malformed;
        var e: Entry = .{ .delivery = delivery, .data = &.{} };
        switch (delivery) {
            .unreliable => {},
            .sequenced => {
                e.key = r.int(u8) orelse return error.Malformed;
                e.seq = r.int(u16) orelse return error.Malformed;
            },
            .reliable => {
                e.id = r.int(u16) orelse return error.Malformed;
                e.frag_index = r.int(u16) orelse return error.Malformed;
                e.frag_count = r.int(u16) orelse return error.Malformed;
                if (e.frag_count == 0 or e.frag_index >= e.frag_count) return error.Malformed;
            },
        }
        e.data = r.sized() orelse return error.Malformed;
        it.pos = r.pos;
        return e;
    }
};

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(r: *Reader, n: usize) ?[]const u8 {
        if (r.bytes.len - r.pos < n) return null;
        defer r.pos += n;
        return r.bytes[r.pos..][0..n];
    }

    fn int(r: *Reader, comptime T: type) ?T {
        const b = r.take(@sizeOf(T)) orelse return null;
        return std.mem.readInt(T, b[0..@sizeOf(T)], .little);
    }

    fn sized(r: *Reader) ?[]const u8 {
        const len = r.int(u16) orelse return null;
        return r.take(len);
    }
};

const Writer = struct {
    buffer: *[max_packet]u8,
    len: usize = 0,

    fn bytes(w: *Writer, b: []const u8) void {
        @memcpy(w.buffer[w.len..][0..b.len], b);
        w.len += b.len;
    }

    fn int(w: *Writer, comptime T: type, value: T) void {
        std.mem.writeInt(T, w.buffer[w.len..][0..@sizeOf(T)], value, .little);
        w.len += @sizeOf(T);
    }

    fn sized(w: *Writer, b: []const u8) void {
        w.int(u16, @intCast(b.len));
        w.bytes(b);
    }
};

// ---- tests ----

const testing = std.testing;
const test_magic = "TEST".*;

test "every kind round trips" {
    var buffer: [max_packet]u8 = undefined;
    const packets = [_]Packet{
        .{ .connect_request = .{ .version = 7, .nonce = 0x1122334455667788 } },
        .{ .refused = .{ .nonce = 1, .reason = 5, .message = "server is full" } },
        .{ .challenge = .{ .nonce = 2, .token = 3 } },
        .{ .response = .{ .nonce = 4, .token = 5, .join = "steve" } },
        .{ .session = .{ .nonce = 6, .session = 7 } },
        .{ .disconnect = .{ .session = 8, .reason = 2, .message = "kicked" } },
    };
    for (packets) |p| {
        const bytes = write(&buffer, test_magic, p);
        const back = parse(test_magic, bytes) orelse return error.TestUnexpectedResult;
        try testing.expectEqualDeep(p, back);
    }
    // a connect request is always full size
    try testing.expectEqual(max_packet, write(&buffer, test_magic, packets[0]).len);
}

test "payload entries round trip" {
    var b: Builder = .{};
    const entries = [_]Entry{
        .{ .delivery = .unreliable, .data = "a" },
        .{ .delivery = .sequenced, .key = 3, .seq = 65535, .data = "bb" },
        .{ .delivery = .reliable, .id = 9, .frag_index = 1, .frag_count = 3, .data = "ccc" },
        .{ .delivery = .reliable, .id = 10, .data = "" },
    };
    for (entries) |e| b.add(e);
    const bytes = b.finish(test_magic, 42, 100, 99, 0xdeadbeef);
    const p = (parse(test_magic, bytes) orelse return error.TestUnexpectedResult).payload;
    try testing.expectEqual(42, p.session);
    try testing.expectEqual(100, p.seq);
    try testing.expectEqual(99, p.ack);
    try testing.expectEqual(0xdeadbeef, p.ack_bits);
    var it: Entries = .{ .bytes = p.entries };
    for (entries) |e| try testing.expectEqualDeep(e, (try it.next()).?);
    try testing.expectEqual(null, try it.next());
}

test "a full payload holds exactly max_entry_data" {
    var b: Builder = .{};
    const data: [max_entry_data]u8 = @splat(1);
    const e: Entry = .{ .delivery = .reliable, .data = &data };
    try testing.expect(b.fits(e));
    b.add(e);
    try testing.expectEqual(max_packet, b.len);
    try testing.expect(!b.fits(.{ .delivery = .unreliable, .data = "" }));
}

test "anything malformed or foreign is dropped" {
    var buffer: [max_packet]u8 = undefined;
    const good = write(&buffer, test_magic, .{ .challenge = .{ .nonce = 1, .token = 2 } });
    // another protocol, truncated, trailing bytes, unknown kind
    try testing.expectEqual(null, parse("NOPE".*, good));
    for (0..good.len) |len| try testing.expectEqual(null, parse(test_magic, good[0..len]));
    var longer: [64]u8 = undefined;
    @memcpy(longer[0..good.len], good);
    try testing.expectEqual(null, parse(test_magic, longer[0 .. good.len + 1]));
    var bad_kind: [64]u8 = undefined;
    @memcpy(bad_kind[0..good.len], good);
    bad_kind[4] = 99;
    try testing.expectEqual(null, parse(test_magic, bad_kind[0..good.len]));
    // a connect request that isn't padded to full size
    const req = write(&buffer, test_magic, .{ .connect_request = .{ .version = 1, .nonce = 1 } });
    try testing.expectEqual(null, parse(test_magic, req[0..100]));
    // oversized
    const huge: [max_packet + 1]u8 = @splat(0);
    try testing.expectEqual(null, parse(test_magic, &huge));

    // a payload with a bad entry: unknown delivery, fragment index past the count,
    // length past the end
    var b: Builder = .{};
    b.add(.{ .delivery = .reliable, .id = 1, .frag_index = 0, .frag_count = 2, .data = "x" });
    const payload = b.finish(test_magic, 1, 1, 0, 0);
    var copy: [max_packet]u8 = undefined;
    @memcpy(copy[0..payload.len], payload);
    copy[payload_header_len] = 7;
    try testing.expectEqual(null, parse(test_magic, copy[0..payload.len]));
    @memcpy(copy[0..payload.len], payload);
    copy[payload_header_len + 3] = 5; // frag_index = 5 of 2
    try testing.expectEqual(null, parse(test_magic, copy[0..payload.len]));
    @memcpy(copy[0..payload.len], payload);
    try testing.expectEqual(null, parse(test_magic, copy[0 .. payload.len - 1]));
}
