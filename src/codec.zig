//! Binary encoding of plain Zig values, for messages sent over the network.
//!
//! Everything is little endian and has no padding or type information: both sides
//! must agree on the types, which the handshake's protocol id and version are for.
//!
//! | Type | Encoding |
//! | --- | --- |
//! | `void`, zero-sized types | nothing |
//! | `bool` | one byte, 0 or 1 |
//! | integers | the smallest whole number of bytes that holds them (`u3` takes 1); `usize` and `isize` as 64 bits |
//! | floats | their bits, as an integer of the same size |
//! | enums | their integer value, as their tag type |
//! | arrays, vectors | the elements in order |
//! | slices | u32 element count, then the elements; a sentinel isn't sent |
//! | single-item pointers | the value they point at |
//! | optionals | one byte, 0 for null or 1 followed by the value |
//! | structs, tuples | the fields in declaration order; `comptime` fields are skipped |
//! | packed structs and unions | their backing integer |
//! | tagged unions | the tag, as its enum, then the active field |
//!
//! A struct, union or enum can encode itself instead by declaring
//!
//! ```zig
//! pub fn netEncode(self: T, w: *std.Io.Writer) std.Io.Writer.Error!void
//! pub fn netDecode(r: *std.Io.Reader, arena: std.mem.Allocator) codec.DecodeError!T
//! ```
//!
//! Decoding never trusts the input: a bad bool, enum value or union tag, a slice longer
//! than what is left of the input, or input that ends early is an error, never a crash.
//! Slices and pointers are allocated in `arena`; free them all at once with the arena.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

pub const DecodeError = error{
    /// the input ended in the middle of a value
    EndOfStream,
    ReadFailed,
    /// a bool that isn't 0 or 1, or an integer out of its type's range
    InvalidValue,
    /// an enum value or union tag that the type doesn't have
    InvalidTag,
    /// a slice longer than the rest of the input could hold
    TooLong,
    /// input left over after the value, from `decodeBytes`
    TrailingBytes,
    OutOfMemory,
};

/// Most elements of a slice of zero-sized values, which take no input to decode.
pub const max_zero_size_slice_len = 1 << 16;

/// Writes `value` to `w`. Doesn't flush.
pub fn encode(w: *Writer, value: anytype) Writer.Error!void {
    const T = @TypeOf(value);
    if (comptime hasCustom(T)) return value.netEncode(w);

    switch (@typeInfo(T)) {
        .void => {},
        .bool => try w.writeByte(@intFromBool(value)),
        .int => try writeInt(w, T, value),
        .float => |info| try writeInt(w, @Int(.unsigned, info.bits), @bitCast(value)),
        .@"enum" => |info| try writeInt(w, info.tag_type, @backingInt(value)),
        .array => |info| if (info.child == u8) {
            try w.writeAll(&value);
        } else {
            for (value) |elem| try encode(w, elem);
        },
        .vector => |info| {
            const array: [info.len]info.child = value;
            try encode(w, array);
        },
        .pointer => |info| switch (info.size) {
            .one => try encode(w, value.*),
            .slice => {
                const len = std.math.cast(u32, value.len) orelse return error.WriteFailed;
                try writeInt(w, u32, len);
                if (info.child == u8) {
                    try w.writeAll(value);
                } else {
                    for (value) |elem| try encode(w, elem);
                }
            },
            .many, .c => @compileError("can't encode a many-item pointer: " ++ @typeName(T)),
        },
        .optional => if (value) |v| {
            try w.writeByte(1);
            try encode(w, v);
        } else {
            try w.writeByte(0);
        },
        .@"struct" => |info| {
            if (info.backing_integer) |Int| return writeInt(w, Int, @bitCast(value));
            inline for (info.field_names, info.field_attrs) |name, attrs| {
                if (!attrs.@"comptime") try encode(w, @field(value, name));
            }
        },
        .@"union" => |info| {
            if (info.backing_integer) |Int| return writeInt(w, Int, @bitCast(value));
            const Tag = info.tag_type orelse
                @compileError("can't encode an untagged union: " ++ @typeName(T));
            const tag: Tag = value;
            try encode(w, tag);
            switch (value) {
                inline else => |payload| try encode(w, payload),
            }
        },
        else => @compileError("can't encode " ++ @typeName(T)),
    }
}

/// Reads a `T` from `r`, allocating its slices and pointers in `arena`.
///
/// `r` must already hold all of the input in its buffer, as `Reader.fixed` does (a
/// frame from `frame.read`): slice lengths are checked against what is buffered.
pub fn decode(comptime T: type, r: *Reader, arena: Allocator) DecodeError!T {
    if (comptime hasCustom(T)) return T.netDecode(r, arena);

    switch (@typeInfo(T)) {
        .void => return {},
        .bool => return switch (try r.takeByte()) {
            0 => false,
            1 => true,
            else => error.InvalidValue,
        },
        .int => return readInt(r, T),
        .float => |info| return @bitCast(try readInt(r, @Int(.unsigned, info.bits))),
        .@"enum" => |info| {
            const raw = try r.takeInt(WireInt(info.tag_type), .little);
            return switch (info.mode) {
                .exhaustive => std.enums.fromInt(T, raw) orelse error.InvalidTag,
                .nonexhaustive => @fromBackingInt(@intCast(std.math.cast(info.tag_type, raw) orelse
                    return error.InvalidTag)),
            };
        },
        .array => |info| {
            var result: T = undefined;
            if (info.child == u8) {
                try r.readSliceAll(&result);
            } else {
                for (&result) |*elem| elem.* = try decode(info.child, r, arena);
            }
            return result;
        },
        .vector => |info| return try decode([info.len]info.child, r, arena),
        .pointer => |info| switch (info.size) {
            .one => {
                const ptr = try arena.create(info.child);
                ptr.* = try decode(info.child, r, arena);
                return ptr;
            },
            .slice => {
                const len = try readInt(r, u32);
                const min = comptime minSize(info.child);
                // a slice can't be longer than the input that holds it, so a bad length
                // can't make us allocate more than the input's size
                if (min == 0) {
                    if (len > max_zero_size_slice_len) return error.TooLong;
                } else if (@as(u64, len) * min > r.bufferedLen()) {
                    return error.TooLong;
                }
                const sentinel = comptime info.sentinel();
                const slice = if (sentinel) |s|
                    try arena.allocSentinel(info.child, len, s)
                else
                    try arena.alloc(info.child, len);
                if (info.child == u8) {
                    try r.readSliceAll(slice);
                } else {
                    for (slice) |*elem| elem.* = try decode(info.child, r, arena);
                }
                return slice;
            },
            .many, .c => @compileError("can't decode a many-item pointer: " ++ @typeName(T)),
        },
        .optional => |info| return switch (try r.takeByte()) {
            0 => null,
            1 => try decode(info.child, r, arena),
            else => error.InvalidValue,
        },
        .@"struct" => |info| {
            if (info.backing_integer) |Int| return @bitCast(try readInt(r, Int));
            var result: T = undefined;
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (!attrs.@"comptime") @field(result, name) = try decode(Field, r, arena);
            }
            return result;
        },
        .@"union" => |info| {
            if (info.backing_integer) |Int| return @bitCast(try readInt(r, Int));
            const Tag = info.tag_type orelse
                @compileError("can't decode an untagged union: " ++ @typeName(T));
            const tag = try decode(Tag, r, arena);
            switch (tag) {
                inline else => |t| {
                    const Payload = @FieldType(T, @tagName(t));
                    return @unionInit(T, @tagName(t), try decode(Payload, r, arena));
                },
            }
        },
        else => @compileError("can't decode " ++ @typeName(T)),
    }
}

/// Encodes `value` into a new slice owned by `gpa`.
pub fn encodeAlloc(gpa: Allocator, value: anytype) Allocator.Error![]u8 {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    encode(&out.writer, value) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Decodes a `T` that must take up all of `bytes`.
pub fn decodeBytes(comptime T: type, bytes: []const u8, arena: Allocator) DecodeError!T {
    var r: Reader = .fixed(bytes);
    const value = try decode(T, &r, arena);
    if (r.bufferedLen() != 0) return error.TrailingBytes;
    return value;
}

fn hasCustom(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => @hasDecl(T, "netEncode") and @hasDecl(T, "netDecode"),
        else => false,
    };
}

/// The integer type that `T` goes over the wire as.
fn WireInt(comptime T: type) type {
    if (T == usize) return u64;
    if (T == isize) return i64;
    return std.math.ByteAlignedInt(T);
}

fn writeInt(w: *Writer, comptime T: type, value: T) Writer.Error!void {
    const W = WireInt(T);
    try w.writeInt(W, value, .little);
}

fn readInt(r: *Reader, comptime T: type) DecodeError!T {
    const W = WireInt(T);
    const raw = try r.takeInt(W, .little);
    return std.math.cast(T, raw) orelse error.InvalidValue;
}

/// The fewest bytes a `T` can take on the wire.
fn minSize(comptime T: type) usize {
    if (hasCustom(T)) return 0;
    return switch (@typeInfo(T)) {
        .void => 0,
        .bool, .optional => 1,
        .int => @sizeOf(WireInt(T)),
        .float => |info| info.bits / 8,
        .@"enum" => |info| @sizeOf(WireInt(info.tag_type)),
        .array => |info| info.len * minSize(info.child),
        .vector => |info| info.len * minSize(info.child),
        .pointer => |info| switch (info.size) {
            .one => minSize(info.child),
            else => 4,
        },
        .@"struct" => |info| {
            if (info.backing_integer) |Int| return @sizeOf(WireInt(Int));
            var size: usize = 0;
            for (info.field_types, info.field_attrs) |Field, attrs| {
                if (!attrs.@"comptime") size += minSize(Field);
            }
            return size;
        },
        .@"union" => |info| {
            if (info.backing_integer) |Int| return @sizeOf(WireInt(Int));
            return if (info.tag_type) |Tag| minSize(Tag) else 0;
        },
        else => 0,
    };
}

// ---- tests ----

const testing = std.testing;

fn roundTrip(value: anytype) !@TypeOf(value) {
    const bytes = try encodeAlloc(testing.allocator, value);
    defer testing.allocator.free(bytes);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const decoded = try decodeBytes(@TypeOf(value), bytes, arena.allocator());
    // compare before the arena frees what `decoded` points at
    try testing.expectEqualDeep(value, decoded);
    return value;
}

test "integers, floats and bools" {
    _ = try roundTrip(@as(u8, 200));
    _ = try roundTrip(@as(i16, -12345));
    _ = try roundTrip(@as(u32, 0xdeadbeef));
    _ = try roundTrip(@as(i64, std.math.minInt(i64)));
    _ = try roundTrip(@as(u3, 5));
    _ = try roundTrip(@as(i24, -70000));
    _ = try roundTrip(@as(usize, 1 << 40));
    _ = try roundTrip(@as(f32, -1.5));
    _ = try roundTrip(@as(f64, 1e300));
    _ = try roundTrip(true);
    _ = try roundTrip(false);
}

test "integers are little endian and byte aligned" {
    const bytes = try encodeAlloc(testing.allocator, @as(u32, 0x01020304));
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, &.{ 4, 3, 2, 1 }, bytes);

    const small = try encodeAlloc(testing.allocator, @as(u3, 7));
    defer testing.allocator.free(small);
    try testing.expectEqualSlices(u8, &.{7}, small);
}

const Color = enum(u8) { red = 1, green = 5, blue = 9 };

const Shape = union(enum) {
    point,
    circle: f32,
    rect: struct { w: u16, h: u16 },
    named: []const u8,
};

const Packed = packed struct(u16) { a: u4, b: u8, c: u4 };

const Everything = struct {
    id: u32,
    name: []const u8,
    tags: []const []const u8,
    color: Color,
    shape: Shape,
    maybe: ?i16,
    nothing: ?u8,
    pos: [3]f64,
    vec: @Vector(2, i32),
    hash: [4]u8,
    flags: Packed,
    pair: struct { u8, bool },
    zname: [:0]const u8,
    boxed: *const u64,
    unit: void,
    comptime version: u8 = 1,
};

test "a struct with every kind of field" {
    const boxed: u64 = 77;
    _ = try roundTrip(Everything{
        .id = 42,
        .name = "steve",
        .tags = &.{ "a", "", "ccc" },
        .color = .green,
        .shape = .{ .rect = .{ .w = 3, .h = 4 } },
        .maybe = -7,
        .nothing = null,
        .pos = .{ 1.5, -2.25, 1e9 },
        .vec = .{ -1, 1 },
        .hash = .{ 1, 2, 3, 4 },
        .flags = .{ .a = 3, .b = 200, .c = 15 },
        .pair = .{ 9, true },
        .zname = "zero",
        .boxed = &boxed,
        .unit = {},
    });
}

test "every union field" {
    _ = try roundTrip(Shape.point);
    _ = try roundTrip(Shape{ .circle = 2.5 });
    _ = try roundTrip(Shape{ .named = "hexagon" });
    _ = try roundTrip(@as([]const Shape, &.{ .point, .{ .circle = 1 } }));
}

test "a sentinel slice decodes with its sentinel" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bytes = try encodeAlloc(arena.allocator(), @as([:0]const u8, "hi"));
    const s = try decodeBytes([:0]const u8, bytes, arena.allocator());
    try testing.expectEqualStrings("hi", s);
    try testing.expectEqual(0, s.ptr[s.len]);
}

test "truncated input" {
    const bytes = try encodeAlloc(testing.allocator, Everything{
        .id = 1,
        .name = "abc",
        .tags = &.{},
        .color = .red,
        .shape = .point,
        .maybe = null,
        .nothing = null,
        .pos = .{ 0, 0, 0 },
        .vec = .{ 0, 0 },
        .hash = .{ 0, 0, 0, 0 },
        .flags = .{ .a = 0, .b = 0, .c = 0 },
        .pair = .{ 0, false },
        .zname = "",
        .boxed = &@as(u64, 0),
        .unit = {},
    });
    defer testing.allocator.free(bytes);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (0..bytes.len) |len| {
        // cut inside a slice, the slice's length is longer than what's left
        if (decodeBytes(Everything, bytes[0..len], arena.allocator())) |_| {
            return error.TestUnexpectedResult;
        } else |err| switch (err) {
            error.EndOfStream, error.TooLong => {},
            else => return err,
        }
    }
}

test "bad values are errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.InvalidValue, decodeBytes(bool, &.{2}, a));
    try testing.expectError(error.InvalidValue, decodeBytes(?u8, &.{ 3, 0 }, a));
    try testing.expectError(error.InvalidValue, decodeBytes(u3, &.{8}, a));
    try testing.expectError(error.InvalidTag, decodeBytes(Color, &.{2}, a));
    try testing.expectError(error.InvalidTag, decodeBytes(Shape, &.{7}, a));
    try testing.expectError(error.TrailingBytes, decodeBytes(u8, &.{ 1, 2 }, a));
}

test "a slice longer than the input is refused before allocating" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // claims 4 billion u32s in 4 bytes
    try testing.expectError(
        error.TooLong,
        decodeBytes([]const u32, &.{ 0xff, 0xff, 0xff, 0xff, 1, 2, 3, 4 }, arena.allocator()),
    );
    try testing.expectError(
        error.TooLong,
        decodeBytes([]const void, &.{ 0xff, 0xff, 0xff, 0xff }, arena.allocator()),
    );
}

const Rle = struct {
    /// stored expanded, sent as (count, byte) runs
    bytes: []const u8,

    pub fn netEncode(self: Rle, w: *Writer) Writer.Error!void {
        var i: usize = 0;
        while (i < self.bytes.len) {
            var run: usize = 1;
            while (i + run < self.bytes.len and run < 255 and self.bytes[i + run] == self.bytes[i]) run += 1;
            try w.writeByte(@intCast(run));
            try w.writeByte(self.bytes[i]);
            i += run;
        }
        try w.writeByte(0);
    }

    pub fn netDecode(r: *Reader, arena: Allocator) DecodeError!Rle {
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            const run = try r.takeByte();
            if (run == 0) break;
            try out.appendNTimes(arena, try r.takeByte(), run);
        }
        return .{ .bytes = out.items };
    }
};

test "custom encoding" {
    const value: struct { before: u8, rle: Rle, after: u8 } = .{
        .before = 1,
        .rle = .{ .bytes = "aaaaabbbc" },
        .after = 2,
    };
    const bytes = try encodeAlloc(testing.allocator, value);
    defer testing.allocator.free(bytes);
    // 1, (5 a) (3 b) (1 c) 0, 2
    try testing.expectEqual(1 + 7 + 1, bytes.len);
    _ = try roundTrip(value);
}
