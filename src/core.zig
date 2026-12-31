const std = @import("std");

const umbra = @import("umbra");

const Action = @import("action.zig").Action;
const channel = @import("channel.zig");
const IndicatorType = @import("indicator.zig").IndicatorType;
const Journal = @import("journal.zig").Journal;
const Session = @import("session.zig").Session;
const Snapshot = @import("snapshot.zig").Snapshot;
const Twingate = @import("twingate.zig").Twingate;
const Worker = @import("worker.zig").Worker;

const assert = std.debug.assert;
const log = std.log.scoped(.core);

const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const FromWindow = channel.FromWindow;
const Indicator = IndicatorType(umbra.App, Host);
const ToWindow = channel.ToWindow;

pub const Core = struct {
    child: ?std.process.Child,
    close_due: bool,
    group: std.Io.Group,
    host: Host,
    indicator: Indicator,
    indicator_thread: ?std.Thread,
    io: std.Io,
    journal: Journal,
    mutex: std.Io.Mutex,
    raise_due: bool,
    raise_token: channel.Token,
    reader_buffer: [stream_buffer_bytes]u8,
    reader_thread: ?std.Thread,
    sent: Snapshot,
    session: Session,
    sign_in_due: bool,
    snapshot: Snapshot,
    start: channel.Start,
    worker: Worker,
    writer_buffer: [stream_buffer_bytes]u8,
    writer_signal: std.Io.Event,
    writer_thread: ?std.Thread,

    pub const InitError = Allocator.Error || std.Io.ConcurrentError;

    pub fn init(
        core: *Core,
        gpa: Allocator,
        io: std.Io,
        environment: *const Environ.Map,
        instance: ?*const umbra.Instance,
    ) InitError!void {
        assert(environment.count() <= std.math.maxInt(u32));

        if (instance) |claimed| assert(claimed.lock != null);

        const paths: Twingate.Paths = .system;

        core.child = null;
        core.close_due = false;
        core.group = .init;
        core.host = .init(io);
        core.host.instance = instance;
        core.indicator_thread = null;
        core.io = io;
        core.mutex = .init;
        core.raise_due = false;
        core.raise_token = .empty;
        core.reader_thread = null;
        core.sign_in_due = false;
        core.start = .{ .geometry = null, .token = .empty };
        core.writer_signal = .unset;
        core.writer_thread = null;
        core.session.init();
        core.indicator.prepare();
        core.session.listen(io, .{ .context = core, .notify = Core.notify });

        try core.worker.init(gpa, io, &core.session, &paths, environment);
        errdefer core.worker.deinit();

        try core.journal.init(gpa, io, &core.session, &paths, environment);
        errdefer core.journal.deinit();

        try core.tasks_start();

        core.indicator_start();

        assert(core.child == null);
        assert(core.session.listener != null);
    }

    pub fn deinit(core: *Core) void {
        assert(core.child == null);
        assert(!core.host.is_stopping());

        core.tasks_stop();
        core.journal.deinit();
        core.worker.deinit();

        assert(core.host.is_stopping());
    }

    pub fn run(core: *Core) void {
        assert(core.child == null);

        core.host.activate();

        var round: u64 = 0;

        while (round < window_round_max) : (round += 1) {
            assert(core.host.waker == null);

            const request = core.host.request_await(core.child != null);

            switch (request) {
                .closed => {
                    core.window_reap();

                    if (core.host.failed.load(.acquire)) return;
                },
                .open => {
                    if (!core.window_open()) {
                        if (core.host.failed.load(.acquire)) return;
                    }
                },
                .quit => {
                    if (core.child != null) core.window_close();

                    return;
                },
                .sign_in => core.sign_in(),
            }
        }
    }

    fn close_request(core: *Core) void {
        core.mutex.lockUncancelable(core.io);

        assert(core.child != null);
        assert(core.writer_thread != null);

        core.close_due = true;
        core.mutex.unlock(core.io);
        core.writer_signal.set(core.io);
    }

    fn geometry_set(core: *Core, geometry: channel.Geometry) void {
        core.mutex.lockUncancelable(core.io);
        defer core.mutex.unlock(core.io);

        assert(geometry.height > 0);
        assert(geometry.width > 0);

        core.start.geometry = geometry;
    }

    fn indicator_start(core: *Core) void {
        assert(core.indicator_thread == null);

        const arguments = .{ &core.indicator, core.io, &core.session, &core.host };
        const options: std.Thread.SpawnConfig = .{ .stack_size = indicator_stack_bytes };

        core.indicator_thread = std.Thread.spawn(options, Indicator.main, arguments) catch |err| {
            log.err("the indicator thread did not start: {t}", .{err});
            core.host.fail();

            return;
        };

        assert(core.indicator_thread != null);
    }

    fn notify(context: *anyopaque) void {
        const core: *Core = @ptrCast(@alignCast(context));

        assert(core.session.listener != null);
        assert(core.session.snapshot.generation > 0);

        core.indicator.wake(core.io, .synchronize);
        core.writer_signal.set(core.io);
    }

    fn raise_request(core: *Core, token: []const u8) void {
        core.mutex.lockUncancelable(core.io);

        assert(core.child != null);
        assert(core.writer_thread != null);
        assert(token.len <= activation_token_bytes_max);

        core.raise_token.set(token);
        core.raise_due = true;
        core.mutex.unlock(core.io);
        core.writer_signal.set(core.io);
    }

    fn sign_in(core: *Core) void {
        if (core.child != null) {
            assert(core.writer_thread != null);

            core.sign_in_request();

            return;
        }

        assert(core.writer_thread == null);

        _ = core.session.copy(core.io, &core.snapshot);

        const snapshot = &core.snapshot;

        if (!snapshot.needs_sign_in()) return;

        const url = snapshot.sign_in_url() orelse {
            if (snapshot.pending == null) core.submit(.sign_in);

            return;
        };

        assert(url.len > 0);

        core.sign_in_open(url);
    }

    fn sign_in_open(core: *Core, url: []const u8) void {
        assert(url.len > 0);
        assert(core.child == null);

        if (!std.mem.startsWith(u8, url, "https://")) {
            log.warn("the sign-in address is not https", .{});
            core.session.set_message(core.io, .failure, message_sign_in);

            return;
        }

        const argv = [_][]const u8{ opener_program, url };

        var child = std.process.spawn(core.io, .{
            .argv = &argv,
            .stderr = .ignore,
            .stdin = .ignore,
            .stdout = .ignore,
        }) catch |err| {
            log.warn("{s} did not start: {t}", .{ opener_program, err });
            core.session.set_message(core.io, .failure, message_sign_in);

            return;
        };

        const term = opener_wait(core.io, &child) orelse return;

        const opened = switch (term) {
            .exited => |code| code == 0,
            else => false,
        };

        if (opened) return;

        core.session.set_message(core.io, .failure, message_sign_in);
    }

    fn sign_in_request(core: *Core) void {
        core.mutex.lockUncancelable(core.io);

        assert(core.child != null);
        assert(core.writer_thread != null);

        core.sign_in_due = true;
        core.mutex.unlock(core.io);
        core.writer_signal.set(core.io);
    }

    fn start_prepare(core: *Core, token: []const u8) void {
        core.mutex.lockUncancelable(core.io);

        assert(core.reader_thread == null);
        assert(core.writer_thread == null);
        assert(token.len <= activation_token_bytes_max);

        core.close_due = false;
        core.raise_due = false;
        core.sign_in_due = false;
        core.start.token.set(token);
        core.mutex.unlock(core.io);
        core.writer_signal.reset();
    }

    fn submit(core: *Core, action: Action) void {
        assert(action != .switch_account);
        assert(core.session.listener != null);

        if (core.session.submit(core.io, action, "")) return;

        log.info("{t} was refused while another command runs", .{action});
    }

    fn tasks_start(core: *Core) std.Io.ConcurrentError!void {
        try core.group.concurrent(core.io, Worker.run, .{&core.worker});
        errdefer core.group.cancel(core.io);

        try core.group.concurrent(core.io, Journal.run, .{&core.journal});

        assert(core.session.listener != null);
    }

    fn tasks_stop(core: *Core) void {
        core.host.stopping.store(true, .release);
        core.indicator.wake(core.io, .stop);
        core.group.cancel(core.io);

        if (core.indicator_thread) |thread| thread.join();

        core.indicator_thread = null;

        assert(core.reader_thread == null);
        assert(core.writer_thread == null);
        assert(!core.host.is_visible());
    }

    fn window_apply(core: *Core, message: *const FromWindow) void {
        assert(core.session.listener != null);

        switch (message.*) {
            .dismiss => |generation| {
                assert(generation > 0);

                core.session.dismiss_message(core.io, generation);
            },
            .geometry => |geometry| core.geometry_set(geometry),
            .log => core.session.request_log(core.io),
            .message => |*body| core.session.set_message(core.io, body.kind, body.text.slice()),
            .submit => |*command| core.window_submit(command),
        }
    }

    fn window_close(core: *Core) void {
        assert(core.child != null);

        core.close_request();
        core.window_reap();

        assert(core.child == null);
    }

    fn window_open(core: *Core) bool {
        _ = core.host.showing.swap(false, .acq_rel);

        var buffer: [activation_token_bytes_max + 1]u8 = undefined;

        const token = core.host.activation.take(core.io, &buffer);

        assert(token.len <= activation_token_bytes_max);

        if (core.child == null) return core.window_spawn(token);

        assert(core.writer_thread != null);

        core.raise_request(token);

        return true;
    }

    fn window_reap(core: *Core) void {
        assert(core.child != null);

        core.close_request();

        if (core.writer_thread) |thread| thread.join();
        if (core.reader_thread) |thread| thread.join();

        core.window_wait();

        core.child = null;
        core.reader_thread = null;
        core.writer_thread = null;
        _ = core.host.closed.swap(false, .acq_rel);
        core.host.visible.store(false, .release);
        core.session.watch(core.io, false);

        assert(core.child == null);
        assert(!core.session.is_watched());
    }

    fn window_spawn(core: *Core, token: []const u8) bool {
        assert(core.child == null);
        assert(token.len <= activation_token_bytes_max);

        var path: [path_bytes_max]u8 = undefined;

        const length = std.process.executablePath(core.io, &path) catch |err| {
            log.err("the window has no program to start: {t}", .{err});

            return false;
        };

        const argv = [_][]const u8{ path[0..length], channel.window_argument };

        const child = std.process.spawn(core.io, .{
            .argv = &argv,
            .stderr = .inherit,
            .stdin = .pipe,
            .stdout = .pipe,
        }) catch |err| {
            log.err("the window did not start: {t}", .{err});

            return false;
        };

        core.child = child;
        core.start_prepare(token);

        if (!core.window_threads()) {
            core.child.?.kill(core.io);
            core.child = null;

            return false;
        }

        core.host.visible.store(true, .release);
        core.session.watch(core.io, true);

        assert(core.reader_thread != null);
        assert(core.writer_thread != null);

        return true;
    }

    fn window_submit(core: *Core, command: *const Session.Command) void {
        assert(command.account.length <= Snapshot.accounts_bytes_max);

        if (command.action != .switch_account) assert(command.account.length == 0);
        if (core.session.submit(core.io, command.action, command.account.slice())) return;

        log.info("{t} was refused while another command runs", .{command.action});
    }

    fn window_threads(core: *Core) bool {
        assert(core.reader_thread == null);
        assert(core.writer_thread == null);

        const options: std.Thread.SpawnConfig = .{ .stack_size = bridge_stack_bytes };

        core.writer_thread = std.Thread.spawn(options, writer_run, .{core}) catch |err| {
            log.err("the window writer did not start: {t}", .{err});

            return false;
        };

        core.reader_thread = std.Thread.spawn(options, reader_run, .{core}) catch |err| {
            log.err("the window reader did not start: {t}", .{err});

            core.close_request();

            if (core.writer_thread) |thread| thread.join();

            core.writer_thread = null;

            return false;
        };

        assert(core.writer_thread != null);

        return true;
    }

    fn window_wait(core: *Core) void {
        var child = core.child.?;

        const term = child.wait(core.io) catch |err| {
            log.warn("the window process was not reaped: {t}", .{err});

            return;
        };

        log.debug("the window process ended: {any}", .{term});
    }
};

pub const Activation = struct {
    bytes: [activation_token_bytes_max]u8,
    length: u32,
    mutex: std.Io.Mutex,

    pub const empty: Activation = .{ .bytes = undefined, .length = 0, .mutex = .init };

    pub fn store(activation: *Activation, io: std.Io, token: []const u8) void {
        activation.mutex.lockUncancelable(io);
        defer activation.mutex.unlock(io);

        assert(token.len <= activation_token_bytes_max);

        @memcpy(activation.bytes[0..token.len], token);

        activation.length = @intCast(token.len);

        assert(std.mem.eql(u8, activation.bytes[0..activation.length], token));
    }

    pub fn take(
        activation: *Activation,
        io: std.Io,
        buffer: *[activation_token_bytes_max + 1]u8,
    ) [:0]const u8 {
        activation.mutex.lockUncancelable(io);
        defer activation.mutex.unlock(io);

        const length = activation.length;

        assert(length <= activation_token_bytes_max);

        @memcpy(buffer[0..length], activation.bytes[0..length]);

        buffer[length] = 0;
        activation.length = 0;

        assert(activation.length == 0);

        return buffer[0..length :0];
    }
};

pub const Host = struct {
    activation: Activation,
    closed: std.atomic.Value(bool),
    failed: std.atomic.Value(bool),
    instance: ?*const umbra.Instance,
    io: std.Io,
    mutex: std.Io.Mutex,
    quitting: std.atomic.Value(bool),
    showing: std.atomic.Value(bool),
    signal: std.Io.Event,
    signing_in: std.atomic.Value(bool),
    stopping: std.atomic.Value(bool),
    visible: std.atomic.Value(bool),
    waker: ?Waker,

    pub const Waker = struct {
        context: *anyopaque,
        wake: *const fn (*anyopaque) void,
    };

    pub const Request = enum {
        closed,
        open,
        quit,
        sign_in,
    };

    pub fn init(io: std.Io) Host {
        const host: Host = .{
            .activation = .empty,
            .closed = .init(false),
            .failed = .init(false),
            .instance = null,
            .io = io,
            .mutex = .init,
            .quitting = .init(false),
            .showing = .init(false),
            .signal = .unset,
            .signing_in = .init(false),
            .stopping = .init(false),
            .visible = .init(false),
            .waker = null,
        };

        assert(host.waker == null);
        assert(host.activation.length == 0);

        return host;
    }

    pub fn activate(host: *Host) void {
        const instance = host.instance orelse return;

        var token: umbra.Instance.Token = undefined;

        const taken = instance.take(host.io, &token) catch |err| {
            log.warn("an open request was not read: {t}", .{err});

            return;
        };

        if (!taken) return;

        assert(token.length <= activation_token_bytes_max);

        host.show(host.io, token.slice());
    }

    pub fn fail(host: *Host) void {
        host.failed.store(true, .release);
        host.wake();

        assert(host.failed.load(.acquire));
    }

    pub fn is_stopping(host: *const Host) bool {
        return host.stopping.load(.acquire);
    }

    pub fn is_visible(host: *const Host) bool {
        return host.visible.load(.acquire);
    }

    pub fn quit(host: *Host) void {
        host.quitting.store(true, .release);
        host.wake();

        assert(host.quitting.load(.acquire));
    }

    pub fn request_path(
        host: *const Host,
        buffer: *[umbra.limits.path_bytes_max]u8,
    ) ?[]const u8 {
        const instance = host.instance orelse return null;
        const path = instance.request_path(buffer);

        assert(path.len > 0);

        return path;
    }

    pub fn show(host: *Host, io: std.Io, token: []const u8) void {
        assert(token.len <= activation_token_bytes_max);

        host.activation.store(io, token);
        host.showing.store(true, .release);
        host.wake();
    }

    pub fn sign_in(host: *Host) void {
        host.signing_in.store(true, .release);
        host.wake();
    }

    pub fn attach(host: *Host, waker: Waker) void {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);

        assert(host.waker == null);

        host.waker = waker;

        assert(host.waker != null);
    }

    pub fn detach(host: *Host) void {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);

        assert(host.waker != null);

        host.waker = null;
        host.visible.store(false, .release);

        assert(host.waker == null);
        assert(!host.is_visible());
    }

    pub fn refresh(host: *Host) void {
        if (!host.is_visible()) return;

        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);

        const waker = host.waker orelse return;

        waker.wake(waker.context);
    }

    fn request_await(host: *Host, window_running: bool) Request {
        var round: u64 = 0;

        while (round < request_round_max) : (round += 1) {
            host.signal.reset();

            if (host.request_take(window_running)) |request| return request;

            host.signal.waitUncancelable(host.io);
        }

        return .quit;
    }

    fn request_take(host: *Host, window_running: bool) ?Request {
        assert(host.waker == null);

        if (!window_running) assert(!host.is_visible());

        if (host.quitting.load(.acquire)) return .quit;
        if (host.closed.swap(false, .acq_rel)) return .closed;
        if (host.showing.load(.acquire)) return .open;
        if (host.signing_in.swap(false, .acq_rel)) return .sign_in;

        if (!window_running) {
            if (host.failed.load(.acquire)) return .open;
        }

        return null;
    }

    fn wake(host: *Host) void {
        host.signal.set(host.io);

        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);

        const waker = host.waker orelse return;

        waker.wake(waker.context);
    }
};

const Work = struct {
    close: bool,
    raise: bool,
    sign_in: bool,
    token: channel.Token,
};

pub const activation_token_bytes_max = umbra.limits.activation_token_bytes_max;

const bridge_stack_bytes: u32 = 256 * 1024;
const indicator_stack_bytes: u32 = std.Thread.SpawnConfig.default_stack_size;
const message_round_max: u64 = 1 << 48;
const message_sign_in = "The sign-in page did not open in a browser.";
const opener_program = "xdg-open";
const path_bytes_max: u32 = umbra.limits.path_bytes_max;
const request_round_max: u64 = 1 << 48;
const stream_buffer_bytes: u32 = 4096;
const window_round_max: u64 = 1 << 32;

comptime {
    assert(bridge_stack_bytes >= 2 * @sizeOf(channel.Start));
    assert(stream_buffer_bytes >= @sizeOf(FromWindow));
    assert(channel.token_bytes_max >= activation_token_bytes_max);
}

fn opener_wait(io: std.Io, child: *std.process.Child) ?std.process.Child.Term {
    return child.wait(io) catch |err| {
        log.warn("{s} was not reaped: {t}", .{ opener_program, err });

        return null;
    };
}

fn reader_run(core: *Core) void {
    assert(core.session.listener != null);
    assert(core.child != null);

    const output = core.child.?.stdout.?;

    var file_reader = output.readerStreaming(core.io, &core.reader_buffer);
    var round: u64 = 0;

    while (round < message_round_max) : (round += 1) {
        var message: FromWindow = undefined;

        channel.receive(FromWindow, &file_reader.interface, &message) catch |err| switch (err) {
            error.EndOfStream => break,
            else => {
                log.warn("the window sent an unreadable message: {t}", .{err});

                break;
            },
        };

        core.window_apply(&message);
    }

    core.host.closed.store(true, .release);
    core.host.wake();
    core.writer_signal.set(core.io);
}

fn writer_run(core: *Core) void {
    assert(core.session.listener != null);
    assert(core.child != null);

    const input = core.child.?.stdin.?;

    var file_writer = input.writerStreaming(core.io, &core.writer_buffer);
    const writer = &file_writer.interface;

    if (!writer_start(core, writer)) return;

    var round: u64 = 0;

    while (round < message_round_max) : (round += 1) {
        if (!writer_round(core, writer)) return;
    }
}

fn writer_round(core: *Core, writer: *std.Io.Writer) bool {
    core.writer_signal.waitUncancelable(core.io);
    core.writer_signal.reset();

    const work = work_take(core);

    if (work.close) {
        channel.send(ToWindow, writer, &.close) catch |err| {
            log.debug("the window had already gone: {t}", .{err});
        };

        return false;
    }

    work_send(core, writer, &work) catch |err| switch (err) {
        error.WriteFailed => return false,
    };

    return true;
}

fn writer_start(core: *Core, writer: *std.Io.Writer) bool {
    core.mutex.lockUncancelable(core.io);

    const start = core.start;

    core.mutex.unlock(core.io);
    core.sent = .initial;

    assert(start.token.length <= channel.token_bytes_max);

    channel.send_body(ToWindow, .start, writer, &start) catch |err| switch (err) {
        error.WriteFailed => return false,
    };

    _ = core.session.copy(core.io, &core.sent);

    channel.send_body(ToWindow, .snapshot, writer, &core.sent) catch |err| switch (err) {
        error.WriteFailed => return false,
    };

    return true;
}

fn work_send(core: *Core, writer: *std.Io.Writer, work: *const Work) std.Io.Writer.Error!void {
    assert(!work.close);

    if (core.session.copy(core.io, &core.sent)) {
        assert(core.sent.generation > 0);

        try channel.send_body(ToWindow, .snapshot, writer, &core.sent);
    }

    if (work.raise) {
        assert(work.token.length <= channel.token_bytes_max);

        try channel.send_body(ToWindow, .raise, writer, &work.token);
    }

    if (work.sign_in) try channel.send(ToWindow, writer, &.sign_in);
}

fn work_take(core: *Core) Work {
    core.mutex.lockUncancelable(core.io);
    defer core.mutex.unlock(core.io);

    const work: Work = .{
        .close = core.close_due,
        .raise = core.raise_due,
        .sign_in = core.sign_in_due,
        .token = core.raise_token,
    };

    core.raise_due = false;
    core.sign_in_due = false;

    assert(!core.raise_due);
    assert(work.token.length <= channel.token_bytes_max);

    return work;
}

const testing = std.testing;

test "a window message reaches the session, and the size waits for the next start" {
    const io = testing.io;

    const Counter = struct {
        count: u32 = 0,

        fn notify(context: *anyopaque) void {
            const counter: *@This() = @ptrCast(@alignCast(context));

            counter.count += 1;
        }
    };

    const core = try testing.allocator.create(Core);
    defer testing.allocator.destroy(core);

    var counter: Counter = .{};

    core.io = io;
    core.mutex = .init;
    core.start = .{ .geometry = null, .token = .empty };
    core.session.init();
    core.session.listen(io, .{ .context = &counter, .notify = Counter.notify });

    var command: Session.Command = .{ .account = .empty, .action = .switch_account };

    command.account.set("brayden@example.com");
    core.window_apply(&.{ .submit = command });

    const taken = core.session.take(io) orelse return error.CommandMissing;

    try testing.expectEqual(Action.switch_account, taken.action);
    try testing.expectEqualStrings("brayden@example.com", taken.account.slice());

    var text: Snapshot.Message.Text = .empty;

    text.set("The sign-in page did not open in a browser.");
    core.window_apply(&.{ .message = .{ .kind = .failure, .text = text } });

    const message = &core.session.snapshot.message;

    try testing.expectEqualStrings(text.slice(), message.text.slice());

    core.window_apply(&.{ .dismiss = message.generation });

    try testing.expectEqual(@as(u32, 0), message.text.length);

    core.window_apply(&.log);

    try testing.expectEqual(@as(u64, 1), core.session.snapshot.log.requested);

    const geometry: channel.Geometry = .{ .height = 680, .left = 40, .top = 30, .width = 560 };

    core.window_apply(&.{ .geometry = geometry });

    try testing.expectEqual(@as(i32, 560), core.start.geometry.?.width);
    try testing.expect(counter.count >= 3);
}

test Host {
    const io = testing.io;

    var host: Host = .init(io);

    host.show(io, "token");

    try testing.expectEqual(Host.Request.open, host.request_await(false));

    host.showing.store(false, .release);
    host.sign_in();

    try testing.expectEqual(Host.Request.sign_in, host.request_await(false));

    host.closed.store(true, .release);

    try testing.expectEqual(Host.Request.closed, host.request_await(true));

    host.quit();

    try testing.expectEqual(Host.Request.quit, host.request_await(true));

    var failing: Host = .init(io);

    failing.fail();

    try testing.expectEqual(Host.Request.open, failing.request_await(false));

    const Shower = struct {
        fn run(target: *Host, shower_io: std.Io) void {
            shower_io.sleep(.fromMilliseconds(20), .awake) catch |err| switch (err) {
                error.Canceled => return,
            };

            target.show(shower_io, "");
        }
    };

    var waiting: Host = .init(io);

    const spawn: std.Thread.SpawnConfig = .{ .stack_size = indicator_stack_bytes };
    const thread = try std.Thread.spawn(spawn, Shower.run, .{ &waiting, io });

    try testing.expectEqual(Host.Request.open, waiting.request_await(true));

    thread.join();

    try testing.expect(waiting.waker == null);
}

test "a token waits for the window once, and the latest request's token wins" {
    const io = testing.io;

    var activation: Activation = .empty;
    var buffer: [activation_token_bytes_max + 1]u8 = undefined;

    const initial = activation.take(io, &buffer);

    try testing.expectEqualStrings("", initial);

    activation.store(io, "kwin-17");
    activation.store(io, "gnome-shell/Solopass/2541-0-fedora_TIME51234");

    const token = activation.take(io, &buffer);

    try testing.expectEqualStrings("gnome-shell/Solopass/2541-0-fedora_TIME51234", token);
    try testing.expectEqual(@as(u8, 0), token.ptr[token.len]);

    const repeated = activation.take(io, &buffer);

    try testing.expectEqualStrings("", repeated);

    const longest: [activation_token_bytes_max]u8 = @splat('t');

    activation.store(io, &longest);

    const full = activation.take(io, &buffer);

    try testing.expectEqualStrings(&longest, full);

    activation.store(io, "kwin-17");
    activation.store(io, "");

    const cleared = activation.take(io, &buffer);

    try testing.expectEqualStrings("", cleared);
}
