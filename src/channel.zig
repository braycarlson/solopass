const std = @import("std");

const Session = @import("session.zig").Session;
const Snapshot = @import("snapshot.zig").Snapshot;
const TextType = @import("text.zig").TextType;

const assert = std.debug.assert;

pub const FromWindow = union(enum) {
    dismiss: u64,
    geometry: Geometry,
    log,
    message: Message,
    submit: Session.Command,
};

pub const Geometry = struct {
    height: i32,
    left: i32,
    top: i32,
    width: i32,
};

pub const Message = struct {
    kind: Snapshot.Message.Kind,
    text: Snapshot.Message.Text,
};

pub const ReceiveError = std.Io.Reader.Error || error{MessageMalformed};

pub const Start = struct {
    geometry: ?Geometry,
    token: Token,
};

pub const ToWindow = union(enum) {
    close,
    raise: Token,
    sign_in,
    snapshot: Snapshot,
    start: Start,
};

pub const Token = TextType(token_bytes_max);

const Header = extern struct {
    kind: u32,
    size: u32,
};

pub const token_bytes_max: u32 = 4096;
pub const window_argument = "--window";

comptime {
    assert(@sizeOf(Header) == 8);
    assert(@sizeOf(ToWindow) <= 256 * 1024);
    assert(@sizeOf(FromWindow) <= 4 * 1024);
    assert(window_argument.len > 2);
}

pub fn receive(
    comptime Payload: type,
    reader: *std.Io.Reader,
    message: *Payload,
) ReceiveError!void {
    comptime assert(@typeInfo(Payload) == .@"union");

    var header: Header = undefined;

    try reader.readSliceAll(std.mem.asBytes(&header));

    const kind = std.enums.fromInt(std.meta.Tag(Payload), header.kind) orelse {
        return error.MessageMalformed;
    };

    switch (kind) {
        inline else => |tag| try receive_body(Payload, tag, reader, message, header.size),
    }

    assert(std.meta.activeTag(message.*) == kind);
}

fn receive_body(
    comptime Payload: type,
    comptime tag: std.meta.Tag(Payload),
    reader: *std.Io.Reader,
    message: *Payload,
    size: u32,
) ReceiveError!void {
    comptime assert(@hasField(Payload, @tagName(tag)));

    const name = @tagName(tag);

    if (size != @sizeOf(@FieldType(Payload, name))) return error.MessageMalformed;

    message.* = @unionInit(Payload, name, undefined);

    try reader.readSliceAll(std.mem.asBytes(&@field(message.*, name)));
}

pub fn send(
    comptime Payload: type,
    writer: *std.Io.Writer,
    message: *const Payload,
) std.Io.Writer.Error!void {
    comptime assert(@typeInfo(Payload) == .@"union");

    switch (message.*) {
        inline else => |*body, tag| try send_body(Payload, tag, writer, body),
    }
}

pub fn send_body(
    comptime Payload: type,
    comptime tag: std.meta.Tag(Payload),
    writer: *std.Io.Writer,
    body: *const @FieldType(Payload, @tagName(tag)),
) std.Io.Writer.Error!void {
    comptime assert(@hasField(Payload, @tagName(tag)));

    const header: Header = .{
        .kind = @backingInt(tag),
        .size = @sizeOf(@TypeOf(body.*)),
    };

    comptime assert(@sizeOf(@TypeOf(body.*)) <= @sizeOf(Payload));

    assert(header.kind == @backingInt(tag));

    try writer.writeAll(std.mem.asBytes(&header));
    try writer.writeAll(std.mem.asBytes(body));
    try writer.flush();
}

const testing = std.testing;

fn round_trip(comptime Payload: type, message: *const Payload, received: *Payload) !void {
    const buffer = try testing.allocator.create([@sizeOf(ToWindow) + @sizeOf(Header)]u8);
    defer testing.allocator.destroy(buffer);

    var writer: std.Io.Writer = .fixed(buffer);

    try send(Payload, &writer, message);

    var reader: std.Io.Reader = .fixed(writer.buffered());

    try receive(Payload, &reader, received);

    try testing.expectEqual(@as(usize, 0), reader.bufferedLen());
}

test send {
    var token: Token = .empty;

    token.set("gnome-shell/Solopass/2541-0-fedora_TIME51234");

    const received = try testing.allocator.create(ToWindow);
    defer testing.allocator.destroy(received);

    const raise: ToWindow = .{ .raise = token };

    try round_trip(ToWindow, &raise, received);
    try testing.expectEqualStrings(token.slice(), received.raise.slice());

    const sign_in: ToWindow = .sign_in;

    try round_trip(ToWindow, &sign_in, received);
    try testing.expect(received.* == .sign_in);
}

test receive {
    const sent = try testing.allocator.create(ToWindow);
    defer testing.allocator.destroy(sent);

    const received = try testing.allocator.create(ToWindow);
    defer testing.allocator.destroy(received);

    sent.* = .{ .snapshot = .initial };
    sent.snapshot.generation = 41;
    sent.snapshot.status = .online;

    try round_trip(ToWindow, sent, received);
    try testing.expectEqual(@as(u64, 41), received.snapshot.generation);
    try testing.expectEqual(sent.snapshot.status, received.snapshot.status);

    var command: Session.Command = .{ .account = .empty, .action = .switch_account };

    command.account.set("someone@example.com");

    const up: FromWindow = .{ .submit = command };

    var answer: FromWindow = undefined;

    try round_trip(FromWindow, &up, &answer);
    try testing.expectEqualStrings("someone@example.com", answer.submit.account.slice());
    try testing.expect(answer.submit.action == .switch_account);
}

test "a frame with an unknown kind or the wrong size is refused, and a cut frame ends the stream" {
    var received: FromWindow = undefined;

    const unknown: Header = .{ .kind = 99, .size = 8 };
    var reader: std.Io.Reader = .fixed(std.mem.asBytes(&unknown));

    try testing.expectError(error.MessageMalformed, receive(FromWindow, &reader, &received));

    const tag: u32 = @backingInt(std.meta.Tag(FromWindow).dismiss);
    const wrong: Header = .{ .kind = tag, .size = 4 };

    reader = .fixed(std.mem.asBytes(&wrong));

    try testing.expectError(error.MessageMalformed, receive(FromWindow, &reader, &received));

    const cut: Header = .{ .kind = tag, .size = 8 };

    reader = .fixed(std.mem.asBytes(&cut));

    try testing.expectError(error.EndOfStream, receive(FromWindow, &reader, &received));
}
