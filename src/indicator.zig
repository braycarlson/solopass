const std = @import("std");

const umbra = @import("umbra");

const Action = @import("action.zig").Action;
const Elapsed = @import("elapsed.zig").Elapsed;
const Session = @import("session.zig").Session;
const Snapshot = @import("snapshot.zig").Snapshot;
const Status = @import("status.zig").Status;
const Table = @import("table.zig").Table;
const TextType = @import("text.zig").TextType;
const Twingate = @import("twingate.zig").Twingate;

const assert = std.debug.assert;
const log = std.log.scoped(.indicator);

const Kind = umbra.Notifier.Notification.Kind;
const Notification = umbra.Notifier.Notification;
const Pixmap = umbra.Icon.Pixmap;

const Item = enum(u32) {
    open = 4,
    quit = 5,
    sign_in = 6,
    status = 1,
    stop = 3,
    toggle = 2,
    _,
};

const ItemOptions = struct {
    enabled: bool,
};

const Body = TextType(umbra.limits.notification_body_bytes_max);
const Label = TextType(label_bytes_max);

const account_count_max: u32 = 8;
const account_item_base: u32 = 100;
const account_label_bytes_max: u32 = 288;
const absent_checks_max: u32 = 2;
const connected_prefix = "Connected for ";
const icon_busy = "busy";
const icon_connected = "connected";
const icon_idle = "disconnected";
const icon_notification = "solopass";
const label_bytes_max: u32 = 64;
const pixmap_dimension: u32 = 32;
const switch_prefix = "Switch to ";
const elapsed_timer_id: u32 = 2;
const presence_interval_ms: u32 = 5 * std.time.ms_per_s;
const presence_timer_id: u32 = 1;
const tooltip_prefix = "Solopass: ";
const busy = Pixmap.from_rgba(@embedFile("busy.rgba"), pixmap_dimension);
const connected = Pixmap.from_rgba(@embedFile("connected.rgba"), pixmap_dimension);
const disconnected = Pixmap.from_rgba(@embedFile("disconnected.rgba"), pixmap_dimension);

const host_functions = [_][]const u8{
    "activate",
    "fail",
    "is_stopping",
    "is_visible",
    "quit",
    "request_path",
    "show",
    "sign_in",
};

const notification_connected: Notification = .{
    .body = "Twingate is connected.",
    .kind = .info,
    .silent = false,
    .title = "Connected",
};

const notification_disconnected: Notification = .{
    .body = "Twingate is no longer connected.",
    .kind = .warning,
    .silent = false,
    .title = "Disconnected",
};

const notification_sign_in: Notification = .{
    .body = "Choose Sign in from the Solopass menu to finish connecting.",
    .kind = .info,
    .silent = false,
    .title = "Sign in to Twingate",
};

comptime {
    assert(busy.height == pixmap_dimension);
    assert(connected.height == pixmap_dimension);
    assert(disconnected.height == pixmap_dimension);
    assert(account_item_base > @backingInt(Item.sign_in));
    assert(account_item_base + account_count_max <= umbra.limits.menu_item_id_max);
    assert(connected_prefix.len + Elapsed.bytes_max <= label_bytes_max);
    assert(icon_notification.len <= umbra.limits.notification_icon_name_bytes_max);
    assert(label_bytes_max <= umbra.limits.menu_label_bytes_max);
    assert(tooltip_prefix.len + label_bytes_max <= umbra.limits.tooltip_bytes_max);
    assert(switch_prefix.len + Twingate.account_bytes_max <= account_label_bytes_max);
    assert(presence_interval_ms * absent_checks_max == 10 * std.time.ms_per_s);
    assert(presence_timer_id != elapsed_timer_id);
}

pub fn IndicatorType(comptime App: type, comptime Host: type) type {
    comptime {
        for (host_functions) |name| {
            if (!@hasDecl(Host, name)) {
                @compileError(@typeName(Host) ++ " has no pub fn " ++ name ++ " for the indicator");
            }
        }
    }

    return struct {
        absent_checks: u32,
        host: *Host,
        io: std.Io,
        label: Label,
        post_mutex: std.Io.Mutex,
        post_pending: std.atomic.Value(bool),
        post_ready: bool,
        runtime: App,
        session: *Session,
        snapshot: Snapshot,

        const Indicator = @This();

        pub const Request = enum(u32) {
            stop = 2,
            synchronize = 1,
        };

        const Previous = struct {
            message_generation: u64,
            observed: bool,
            signing: bool,
            status: Status,
        };

        pub fn main(indicator: *Indicator, io: std.Io, session: *Session, host: *Host) void {
            indicator.init(io, session, host) catch |err| {
                log.err("the indicator could not start: {t}", .{err});
                host.fail();

                return;
            };

            defer indicator.deinit();

            indicator.run();
        }

        pub fn init(
            indicator: *Indicator,
            io: std.Io,
            session: *Session,
            host: *Host,
        ) umbra.Error!void {
            indicator.absent_checks = 0;
            indicator.host = host;
            indicator.io = io;
            indicator.label = .empty;
            indicator.session = session;
            indicator.snapshot = .initial;

            try indicator.runtime.init(.{ .name = "Solopass", .tooltip = "Solopass" });
            errdefer indicator.runtime.deinit();

            _ = try App.IconBuilder.init(&indicator.runtime.icons)
                .pixels(icon_busy, busy)
                .pixels(icon_connected, connected)
                .pixels(icon_idle, disconnected)
                .done();

            try indicator.runtime.icons.set_current(icon_busy);
            try fill(App, &indicator.runtime.menu, &indicator.snapshot, "Checking Twingate");
            try indicator.runtime.bus.attach(Indicator, indicator);

            assert(!indicator.runtime.is_running());
            assert(indicator.snapshot.generation == 0);
        }

        pub fn deinit(indicator: *Indicator) void {
            indicator.post_mutex.lockUncancelable(indicator.io);
            indicator.post_ready = false;
            indicator.post_mutex.unlock(indicator.io);
            indicator.runtime.deinit();

            assert(!indicator.post_ready);
            assert(!indicator.runtime.is_running());
        }

        pub fn prepare(indicator: *Indicator) void {
            indicator.post_mutex = .init;
            indicator.post_pending = .init(false);
            indicator.post_ready = false;

            assert(!indicator.post_ready);
        }

        pub fn wake(indicator: *Indicator, io: std.Io, request: Request) void {
            indicator.post_mutex.lockUncancelable(io);
            defer indicator.post_mutex.unlock(io);

            if (!indicator.post_ready) return;

            if (request == .synchronize) {
                if (indicator.post_pending.swap(true, .acq_rel)) return;
            }

            const code: umbra.Event.Code = @fromBackingInt(@backingInt(request));

            if (indicator.runtime.post(code)) return;
            if (request == .synchronize) indicator.post_pending.store(false, .release);

            log.warn("the indicator did not take a {t} request", .{request});
        }

        pub fn on_app_init(indicator: *Indicator) void {
            assert(indicator.snapshot.generation == 0);

            const timer: App.TimerSet.Timer = .{
                .id = presence_timer_id,
                .interval_ms = presence_interval_ms,
            };

            indicator.runtime.timers.start(timer) catch |err| {
                log.err("the indicator cannot watch for the tray host: {t}", .{err});
            };

            indicator.request_watch();
            indicator.post_open();

            assert(indicator.post_ready);

            if (indicator.host.is_stopping()) {
                indicator.runtime.quit();

                return;
            }

            indicator.synchronize();
        }

        pub fn on_custom(indicator: *Indicator, custom: umbra.Event.Custom) void {
            assert(@backingInt(custom.code) > 0);

            if (indicator.host.is_stopping()) {
                indicator.runtime.quit();

                return;
            }

            const code = @backingInt(custom.code);

            if (code == @backingInt(Request.stop)) {
                indicator.runtime.quit();

                return;
            }

            if (code != @backingInt(Request.synchronize)) {
                log.warn("the indicator received an unknown request {d}", .{code});

                return;
            }

            indicator.post_pending.store(false, .release);
            indicator.synchronize();
        }

        pub fn on_menu_select(indicator: *Indicator, selection: umbra.Event.Selection) void {
            assert(selection.id > 0);

            if (selection.id >= account_item_base) {
                const index = selection.id - account_item_base;

                if (index < account_count_max) {
                    indicator.switch_account(index);
                } else {
                    log.warn("the menu sent an unknown account item {d}", .{selection.id});
                }

                return;
            }

            switch (@as(Item, @fromBackingInt(selection.id))) {
                .open => indicator.host.show(
                    indicator.io,
                    indicator.runtime.tray.get_activation_token(),
                ),
                .quit => indicator.host.quit(),
                .sign_in => indicator.host.sign_in(),
                .status => {},
                .stop => indicator.submit(.stop, ""),
                .toggle => indicator.submit(Action.toggle(indicator.snapshot.status), ""),
                _ => log.warn("the menu sent an unknown item {d}", .{selection.id}),
            }
        }

        pub fn on_timer_tick(indicator: *Indicator, tick: umbra.Event.Tick) void {
            assert(tick.count > 0);

            if (indicator.host.is_stopping()) {
                indicator.runtime.quit();

                return;
            }

            if (tick.id == presence_timer_id) {
                indicator.watch_presence();

                return;
            }

            assert(tick.id == elapsed_timer_id);

            indicator.timer_stop(elapsed_timer_id);
            indicator.synchronize();
        }

        pub fn on_tray_left_click(indicator: *Indicator) void {
            assert(indicator.absent_checks <= absent_checks_max);

            indicator.host.show(indicator.io, indicator.runtime.tray.get_activation_token());
        }

        fn on_request(indicator: *Indicator) void {
            assert(indicator.post_ready);

            indicator.host.activate();
        }

        fn post_open(indicator: *Indicator) void {
            indicator.post_mutex.lockUncancelable(indicator.io);
            defer indicator.post_mutex.unlock(indicator.io);

            assert(!indicator.post_ready);

            indicator.post_ready = true;
        }

        fn request_watch(indicator: *Indicator) void {
            assert(indicator.snapshot.generation == 0);

            var buffer: [umbra.limits.path_bytes_max]u8 = undefined;

            const path = indicator.host.request_path(&buffer) orelse return;

            assert(path.len > 0);

            _ = indicator.runtime.watch(path, Indicator, indicator, on_request) catch |err| {
                log.warn("the indicator cannot watch for an open request: {t}", .{err});
            };
        }

        fn announce(indicator: *Indicator, previous: *const Previous) void {
            assert(indicator.snapshot.generation > 0);

            if (indicator.host.is_visible()) return;

            const snapshot = &indicator.snapshot;
            const connected_before = previous.status == .online and !previous.signing;
            const connected_started = snapshot.is_connected() and !connected_before;
            const dropped = previous.status == .online and snapshot.status != .online;
            const spoke = snapshot.message.generation != previous.message_generation;
            const sign_in_started = snapshot.needs_sign_in() and !previous.signing;

            if (spoke) assert(snapshot.message.generation > previous.message_generation);
            if (dropped) assert(previous.observed);

            if (connected_started) {
                if (previous.observed) indicator.notify(&notification_connected);
            }

            if (dropped) indicator.notify(&notification_disconnected);
            if (sign_in_started) indicator.notify(&notification_sign_in);
            if (spoke) indicator.announce_message();
        }

        fn announce_message(indicator: *Indicator) void {
            assert(indicator.snapshot.message.generation > 0);

            const message = indicator.snapshot.message.text.slice();
            if (message.len == 0) return;

            assert(message.len <= Snapshot.message_bytes_max);

            const kind: Kind = switch (indicator.snapshot.message.kind) {
                .failure => .err,
                .information => .info,
            };

            const notification: Notification = .{
                .body = message,
                .kind = kind,
                .silent = false,
                .title = "Solopass",
            };

            indicator.notify(&notification);
        }

        fn notify(indicator: *Indicator, notification: *const Notification) void {
            assert(notification.title.len > 0);
            assert(notification.title.len <= umbra.limits.notification_title_bytes_max);
            assert(notification.body.len > 0);

            var body: Body = .empty;

            body.set(notification.body);

            var shortened = notification.*;

            shortened.body = body.slice();
            shortened.icon_name = icon_notification;

            indicator.runtime.notifier.send(shortened) catch |err| {
                log.warn("the notification was not shown: {t}", .{err});
            };
        }

        fn present(indicator: *Indicator) void {
            const label = indicator.label.slice();

            assert(label.len > 0);

            var buffer: [umbra.limits.tooltip_bytes_max]u8 = undefined;

            const tooltip = print(&buffer, tooltip_prefix ++ "{s}", .{label});

            assert(tooltip.len <= umbra.limits.tooltip_bytes_max);

            indicator.runtime.icons.set_current(icon_name(&indicator.snapshot)) catch |err| {
                log.warn("the tray icon did not change: {t}", .{err});
            };

            indicator.runtime.tray.set_tooltip(tooltip) catch |err| {
                log.warn("the tooltip did not change: {t}", .{err});
            };

            fill(App, &indicator.runtime.menu, &indicator.snapshot, label) catch |err| {
                log.warn("the menu could not be filled: {t}", .{err});
            };

            indicator.runtime.menu.build() catch |err| {
                log.warn("the menu could not be built: {t}", .{err});
            };
        }

        fn run(indicator: *Indicator) void {
            assert(!indicator.runtime.is_running());
            assert(indicator.snapshot.generation == 0);

            indicator.runtime.run() catch |err| {
                log.err("the indicator stopped: {t}", .{err});
            };

            if (!indicator.host.is_stopping()) indicator.host.fail();
        }

        fn submit(indicator: *Indicator, action: Action, account: []const u8) void {
            assert(account.len <= Snapshot.accounts_bytes_max);
            if (action != .switch_account) assert(account.len == 0);

            if (indicator.session.submit(indicator.io, action, account)) return;

            log.info("{t} was refused while another command runs", .{action});
        }

        fn switch_account(indicator: *Indicator, index: u32) void {
            assert(index < account_count_max);

            const accounts: Table = .init(indicator.snapshot.accounts.slice());
            const line = accounts.row(index) orelse return;

            assert(line.kind == .row);

            if (line.is_current()) return;

            indicator.submit(.switch_account, line.cell(0));
        }

        fn synchronize(indicator: *Indicator) void {
            const previous: Previous = .{
                .message_generation = indicator.snapshot.message.generation,
                .observed = indicator.snapshot.observed,
                .signing = indicator.snapshot.needs_sign_in(),
                .status = indicator.snapshot.status,
            };

            const changed = indicator.session.copy(indicator.io, &indicator.snapshot);
            const now_seconds = std.Io.Clock.boot.now(indicator.io).toSeconds();

            var buffer: [label_bytes_max]u8 = undefined;

            const label = status_line(&buffer, &indicator.snapshot, now_seconds);
            const stale = changed or !std.mem.eql(u8, label, indicator.label.slice());

            assert(label.len > 0);
            assert(label.len <= label_bytes_max);

            if (changed) indicator.announce(&previous);

            indicator.elapsed_schedule(now_seconds);

            if (!stale) return;

            indicator.label.set(label);

            assert(std.mem.eql(u8, indicator.label.slice(), label));

            indicator.present();
        }

        fn elapsed_schedule(indicator: *Indicator, now_seconds: i64) void {
            assert(now_seconds >= 0);

            const running = indicator.runtime.timers.is_running(elapsed_timer_id);
            const elapsed = indicator.snapshot.connected_seconds(now_seconds);

            if (elapsed == null) {
                if (running) indicator.timer_stop(elapsed_timer_id);

                return;
            }

            if (running) return;

            const seconds = elapsed.?;
            const minute: u64 = std.time.s_per_min;
            const remaining_ms: u32 = @intCast((minute - seconds % minute) * std.time.ms_per_s);

            const timer: App.TimerSet.Timer = .{
                .id = elapsed_timer_id,
                .interval_ms = remaining_ms,
            };

            assert(remaining_ms > 0);
            assert(remaining_ms <= minute * std.time.ms_per_s);

            indicator.runtime.timers.start(timer) catch |err| {
                log.warn("the connected time will not advance in the tray: {t}", .{err});
            };
        }

        fn watch_presence(indicator: *Indicator) void {
            assert(indicator.absent_checks <= absent_checks_max);
            defer assert(indicator.absent_checks <= absent_checks_max);

            if (indicator.runtime.tray.is_created()) {
                indicator.absent_checks = 0;

                return;
            }

            if (indicator.absent_checks == absent_checks_max) return;

            indicator.absent_checks += 1;
            if (indicator.absent_checks < absent_checks_max) return;

            indicator.host.fail();
            indicator.timer_stop(presence_timer_id);
        }

        fn timer_stop(indicator: *Indicator, id: u32) void {
            assert(id == presence_timer_id or id == elapsed_timer_id);

            indicator.runtime.timers.stop(id) catch |err| {
                log.warn("the tray timer {d} did not stop: {t}", .{ id, err });
            };

            assert(!indicator.runtime.timers.is_running(id));
        }
    };
}

fn fill(
    comptime App: type,
    menu: *App.Menu,
    snapshot: *const Snapshot,
    label: []const u8,
) umbra.CapacityError!void {
    assert(label.len > 0);
    assert(label.len <= label_bytes_max);

    const idle = snapshot.pending == null;

    menu.clear();

    try menu.add(item(App, @backingInt(Item.status), label, .{ .enabled = false }));
    try menu.add(.separator());

    if (snapshot.needs_sign_in()) {
        try menu.add(item(App, @backingInt(Item.sign_in), "Sign in\u{2026}", .{ .enabled = idle }));
    }

    const stoppable = idle and snapshot.observed and snapshot.status.is_running();
    const toggle = Action.toggle(snapshot.status);

    try menu.add(item(App, @backingInt(Item.toggle), toggle.label(), .{ .enabled = idle }));
    try menu.add(item(App, @backingInt(Item.stop), Action.stop.label(), .{ .enabled = stoppable }));
    try fill_accounts(App, menu, snapshot);
    try menu.add(.separator());
    try menu.add(item(App, @backingInt(Item.open), "Open Solopass", .{ .enabled = true }));
    try menu.add(item(App, @backingInt(Item.quit), "Quit", .{ .enabled = true }));

    assert(!menu.is_empty());
}

fn fill_accounts(
    comptime App: type,
    menu: *App.Menu,
    snapshot: *const Snapshot,
) umbra.CapacityError!void {
    assert(!menu.is_empty());

    const accounts: Table = .init(snapshot.accounts.slice());
    if (accounts.row_count() < 2) return;

    const options: ItemOptions = .{ .enabled = snapshot.pending == null };

    try menu.add(.separator());

    var lines = accounts.lines();
    var index: u32 = 0;

    for (0..lines.remaining) |_| {
        const line = lines.next() orelse break;
        if (line.kind != .row) continue;
        if (index == account_count_max) break;

        defer index += 1;

        if (line.is_current()) continue;

        const email = line.cell(0);
        if (!Twingate.is_account(email)) continue;

        var buffer: [account_label_bytes_max]u8 = undefined;

        const full = print(&buffer, switch_prefix ++ "{s}", .{email});
        const shown = full[0..@min(full.len, umbra.limits.menu_label_bytes_max)];

        try menu.add(item(App, account_item_base + index, shown, options));
    }

    assert(index <= account_count_max);
}

fn icon_name(snapshot: *const Snapshot) []const u8 {
    if (!snapshot.observed) assert(snapshot.status == .unknown);

    const result = switch (snapshot.tone()) {
        .busy => icon_busy,
        .connected => icon_connected,
        .idle, .unknown => icon_idle,
    };

    assert(result.len > 0);

    return result;
}

fn item(comptime App: type, id: u32, label: []const u8, options: ItemOptions) App.Menu.Item {
    assert(id > 0);
    assert(id <= umbra.limits.menu_item_id_max);
    assert(label.len > 0);
    assert(label.len <= umbra.limits.menu_label_bytes_max);

    var result: App.Menu.Item = .action(id, label);

    result.enabled = options.enabled;

    return result;
}

fn print(buffer: []u8, comptime format: []const u8, arguments: anytype) []const u8 {
    comptime assert(format.len > 0);
    comptime assert(@typeInfo(@TypeOf(arguments)) == .@"struct");
    assert(buffer.len > 0);

    const result = std.mem.print(buffer, format, arguments) catch |err| switch (err) {
        error.NoSpaceLeft => unreachable,
    };

    assert(result.len <= buffer.len);

    return result;
}

fn status_line(
    buffer: *[label_bytes_max]u8,
    snapshot: *const Snapshot,
    now_seconds: i64,
) []const u8 {
    assert(now_seconds >= 0);

    if (snapshot.progress()) |progress| return progress;
    if (!snapshot.observed) return "Checking Twingate";

    const seconds = snapshot.connected_seconds(now_seconds) orelse return snapshot.label();
    const elapsed: Elapsed = .{ .seconds = seconds };

    return print(buffer, connected_prefix ++ "{f}", .{elapsed});
}

const testing = std.testing;

const FakeApp = umbra.AppType(umbra.Fake);
const FakeIndicator = IndicatorType(FakeApp, TestHost);
const FakeRequest = FakeIndicator.Request;

const TestHost = struct {
    activations: u32 = 0,
    failed: u32 = 0,
    quits: u32 = 0,
    shows: u32 = 0,
    sign_ins: u32 = 0,
    stopping: bool = false,
    token: [umbra.limits.activation_token_bytes_max]u8 = undefined,
    token_length: u32 = 0,
    visible: bool = false,

    pub fn activate(host: *TestHost) void {
        host.activations += 1;
    }

    pub fn fail(host: *TestHost) void {
        host.failed += 1;
    }

    pub fn is_stopping(host: *const TestHost) bool {
        return host.stopping;
    }

    pub fn is_visible(host: *const TestHost) bool {
        return host.visible;
    }

    pub fn quit(host: *TestHost) void {
        host.quits += 1;
    }

    pub fn request_path(_: *const TestHost, _: *[umbra.limits.path_bytes_max]u8) ?[]const u8 {
        return null;
    }

    pub fn show(host: *TestHost, _: std.Io, token: []const u8) void {
        assert(token.len <= umbra.limits.activation_token_bytes_max);

        @memcpy(host.token[0..token.len], token);

        host.shows += 1;
        host.token_length = @intCast(token.len);
    }

    fn token_seen(host: *const TestHost) []const u8 {
        return host.token[0..host.token_length];
    }

    pub fn sign_in(host: *TestHost) void {
        host.sign_ins += 1;
    }
};

const two_accounts =
    "EMAIL                  \tNETWORK   \tNETWORK URL\n" ++
    "avery.quinn@example.com\tExampleNet\texamplenet.twingate.com\n" ++
    "brayden@example.com\tExample\texample.twingate.com\n";

const account_marked =
    "EMAIL                  \tNETWORK      \tNETWORK URL               \t\n" ++
    "avery.quinn@example.com\tExampleNet   \texamplenet.twingate.com   \t\n" ++
    "tester@example.com     \tSolopass Test\tsolopass-test.twingate.com\t*\n";

const Fixture = struct {
    host: TestHost,
    indicator: FakeIndicator,
    session: Session,

    fn init(fixture: *Fixture, io: std.Io) !void {
        fixture.host = .{};
        fixture.session.init();
        fixture.indicator.prepare();

        try fixture.indicator.init(io, &fixture.session, &fixture.host);
    }

    fn deinit(fixture: *Fixture) void {
        fixture.indicator.deinit();
    }

    fn enabled(fixture: *const Fixture, id: u32) bool {
        assert(id > 0);

        return fixture.indicator.runtime.menu.get_item(id).?.enabled;
    }

    fn label(fixture: *const Fixture, id: u32) []const u8 {
        assert(id > 0);

        return fixture.indicator.runtime.menu.get_item(id).?.get_label();
    }

    fn synchronize(fixture: *Fixture) void {
        const code: umbra.Event.Code = @fromBackingInt(@backingInt(FakeRequest.synchronize));

        fixture.indicator.on_custom(.{ .code = code });
    }
};

test IndicatorType {
    const io = testing.io;

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.session.set_status(io, .online, "", 0);
    fixture.indicator.on_app_init();

    try testing.expectEqualStrings("Connected", fixture.label(@backingInt(Item.status)));
    try testing.expectEqualStrings("Disconnect", fixture.label(@backingInt(Item.toggle)));
}

test "the menu offers to connect while the service is stopped" {
    const io = testing.io;

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.session.set_status(io, .stopped, "", 0);
    fixture.indicator.on_app_init();

    try testing.expectEqualStrings("Not running", fixture.label(@backingInt(Item.status)));
    try testing.expectEqualStrings("Connect", fixture.label(@backingInt(Item.toggle)));
    try testing.expect(!fixture.enabled(@backingInt(Item.status)));
    try testing.expect(fixture.enabled(@backingInt(Item.toggle)));
    try testing.expect(!fixture.enabled(@backingInt(Item.stop)));

    try testing.expectEqualStrings(
        "Solopass: Not running",
        fixture.indicator.runtime.tray.get_tooltip(),
    );

    try testing.expectEqualStrings(icon_idle, fixture.indicator.runtime.icons.get_current_name().?);
    try testing.expect(fixture.indicator.runtime.menu.get_item(account_item_base) == null);
}

test "the toggle submits the action the menu showed" {
    const io = testing.io;

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.session.set_status(io, .online, "", 0);
    fixture.indicator.on_app_init();

    try testing.expectEqualStrings("Disconnect", fixture.label(@backingInt(Item.toggle)));

    fixture.indicator.on_menu_select(.{ .checked = false, .id = @backingInt(Item.toggle) });

    const command = fixture.session.take(io).?;

    try testing.expectEqual(Action.disconnect, command.action);

    fixture.synchronize();

    const progress = fixture.label(@backingInt(Item.status));

    try testing.expectEqualStrings("Disconnecting\u{2026}", progress);
    try testing.expect(!fixture.enabled(@backingInt(Item.toggle)));
    try testing.expectEqualStrings(icon_busy, fixture.indicator.runtime.icons.get_current_name().?);
}

test "each of two accounts becomes a switch item that names the account" {
    const io = testing.io;

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.session.set_status(io, .offline, "", 0);
    fixture.session.set_accounts(io, two_accounts);
    fixture.indicator.on_app_init();

    const second = account_item_base + 1;

    try testing.expectEqualStrings("Switch to brayden@example.com", fixture.label(second));

    fixture.indicator.on_menu_select(.{ .checked = false, .id = second });

    const command = fixture.session.take(io).?;

    try testing.expectEqual(Action.switch_account, command.action);
    try testing.expectEqualStrings("brayden@example.com", command.account.slice());
}

test "the menu offers no switch to the account in use" {
    const io = testing.io;

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.session.set_status(io, .offline, "", 0);
    fixture.session.set_accounts(io, account_marked);
    fixture.indicator.on_app_init();

    const other = fixture.label(account_item_base);

    try testing.expectEqualStrings("Switch to avery.quinn@example.com", other);
    try testing.expect(fixture.indicator.runtime.menu.get_item(account_item_base + 1) == null);

    fixture.indicator.on_menu_select(.{ .checked = false, .id = account_item_base + 1 });

    const absent = fixture.session.take(io);

    try testing.expectEqual(@as(?Session.Command, null), absent);

    fixture.indicator.on_menu_select(.{ .checked = false, .id = account_item_base });

    const command = fixture.session.take(io).?;

    try testing.expectEqualStrings("avery.quinn@example.com", command.account.slice());
}

test "an account item past the menu's accounts submits nothing" {
    testing.log_level = .err;

    const io = testing.io;

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.session.set_accounts(io, two_accounts);
    fixture.indicator.on_app_init();
    fixture.indicator.on_menu_select(.{ .checked = false, .id = account_item_base + 2 });

    fixture.indicator.on_menu_select(.{
        .checked = false,
        .id = account_item_base + account_count_max,
    });

    fixture.indicator.on_menu_select(.{ .checked = false, .id = std.math.maxInt(i32) });

    try testing.expect(fixture.indicator.runtime.menu.get_item(account_item_base + 1) != null);
    try testing.expect(fixture.indicator.runtime.menu.get_item(account_item_base + 2) == null);

    const absent = fixture.session.take(io);

    try testing.expectEqual(@as(?Session.Command, null), absent);
}

test "a hidden window learns of failures and transitions by notification" {
    const io = testing.io;

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.session.set_status(io, .offline, "", 0);
    fixture.indicator.on_app_init();
    fixture.session.set_status(io, .online, "", 10);
    fixture.synchronize();
    fixture.session.set_message(io, .failure, "The password prompt was dismissed.");
    fixture.synchronize();

    const notes = &fixture.indicator.runtime.platform.notifier;

    try testing.expectEqual(@as(u32, 2), notes.recorded_count());
    try testing.expectEqualStrings("Connected", notes.title_at(0));
    try testing.expectEqualStrings("The password prompt was dismissed.", notes.body_at(1));
    try testing.expectEqual(@as(?Kind, .err), notes.kind_at(1));

    fixture.host.visible = true;
    fixture.session.set_status(io, .offline, "", 20);
    fixture.synchronize();

    try testing.expectEqual(@as(u32, 2), notes.recorded_count());
}

test "each notification carries the icon that the desktop entry names" {
    const io = testing.io;

    var buffer: [1024]u8 = undefined;

    const entry = try std.Io.Dir.cwd().readFile(io, "contrib/solopass.desktop", &buffer);

    try testing.expect(std.mem.find(u8, entry, "\nIcon=" ++ icon_notification ++ "\n") != null);

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.session.set_status(io, .offline, "", 0);
    fixture.indicator.on_app_init();
    fixture.session.set_status(io, .online, "", 10);
    fixture.synchronize();
    fixture.session.set_message(io, .failure, "The password prompt was dismissed.");
    fixture.synchronize();
    fixture.session.set_status(io, .offline, "", 20);
    fixture.synchronize();

    const notes = &fixture.indicator.runtime.platform.notifier;

    try testing.expectEqual(@as(u32, 3), notes.recorded_count());
    try testing.expectEqualStrings(icon_notification, notes.icon_name_at(0));
    try testing.expectEqualStrings(icon_notification, notes.icon_name_at(1));
    try testing.expectEqualStrings(icon_notification, notes.icon_name_at(2));
}

test "a sign-in adds a menu item for the host and tells a hidden window once" {
    const io = testing.io;
    const page = "https://login.example.com/authorize?state=abc";

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.session.set_status(io, .starting, "", 0);
    fixture.indicator.on_app_init();

    try testing.expect(fixture.indicator.runtime.menu.get_item(@backingInt(Item.sign_in)) == null);

    fixture.session.set_status(io, .authenticating, page, 1);
    fixture.synchronize();
    fixture.session.set_status(io, .authenticating, page ++ "&retry=1", 2);
    fixture.synchronize();

    const notes = &fixture.indicator.runtime.platform.notifier;

    try testing.expectEqualStrings("Sign in\u{2026}", fixture.label(@backingInt(Item.sign_in)));
    try testing.expect(fixture.enabled(@backingInt(Item.sign_in)));
    try testing.expectEqual(@as(u32, 1), notes.recorded_count());
    try testing.expectEqualStrings("Sign in to Twingate", notes.title_at(0));

    fixture.indicator.on_menu_select(.{ .checked = false, .id = @backingInt(Item.sign_in) });

    try testing.expectEqual(@as(u32, 1), fixture.host.sign_ins);

    const absent = fixture.session.take(io);

    try testing.expectEqual(@as(?Session.Command, null), absent);
}

test "a sign-in on a tunnel that is up shows signing in and announces connected only after it" {
    const io = testing.io;
    const page = "https://login.example.com/authorize?state=abc";

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.session.set_status(io, .offline, "", 0);
    fixture.indicator.on_app_init();
    fixture.session.set_status(io, .online, page, 10);
    fixture.synchronize();

    const notes = &fixture.indicator.runtime.platform.notifier;

    try testing.expectEqualStrings("Signing in", fixture.label(@backingInt(Item.status)));
    try testing.expectEqualStrings("Sign in\u{2026}", fixture.label(@backingInt(Item.sign_in)));
    try testing.expectEqualStrings(icon_busy, fixture.indicator.runtime.icons.get_current_name().?);
    try testing.expectEqual(@as(u32, 1), notes.recorded_count());
    try testing.expectEqualStrings("Sign in to Twingate", notes.title_at(0));

    fixture.session.set_status(io, .online, "", 20);
    fixture.synchronize();

    try testing.expectEqualStrings(
        icon_connected,
        fixture.indicator.runtime.icons.get_current_name().?,
    );

    try testing.expect(fixture.indicator.runtime.menu.get_item(@backingInt(Item.sign_in)) == null);
    try testing.expectEqual(@as(u32, 2), notes.recorded_count());
    try testing.expectEqualStrings("Connected", notes.title_at(1));

    fixture.session.set_status(io, .online, page, 30);
    fixture.synchronize();

    try testing.expectEqual(@as(u32, 3), notes.recorded_count());
    try testing.expectEqualStrings("Sign in to Twingate", notes.title_at(2));

    fixture.session.set_status(io, .offline, "", 40);
    fixture.synchronize();

    try testing.expectEqual(@as(u32, 4), notes.recorded_count());
    try testing.expectEqualStrings("Disconnected", notes.title_at(3));
}

test "a tunnel whose resources still owe a sign-in offers one without a page and tells once" {
    const io = testing.io;

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.session.set_status(io, .offline, "", 0);
    fixture.indicator.on_app_init();
    fixture.session.set_status(io, .online, "", 10);
    fixture.session.set_locked(io, true);
    fixture.synchronize();
    fixture.synchronize();

    const notes = &fixture.indicator.runtime.platform.notifier;

    try testing.expectEqualStrings("Sign-in needed", fixture.label(@backingInt(Item.status)));
    try testing.expectEqualStrings(icon_busy, fixture.indicator.runtime.icons.get_current_name().?);
    try testing.expect(fixture.enabled(@backingInt(Item.sign_in)));
    try testing.expectEqual(@as(u32, 1), notes.recorded_count());
    try testing.expectEqualStrings("Sign in to Twingate", notes.title_at(0));

    fixture.indicator.on_menu_select(.{ .checked = false, .id = @backingInt(Item.sign_in) });

    try testing.expectEqual(@as(u32, 1), fixture.host.sign_ins);
}

test "a tray that never appears hands the session to the window" {
    const io = testing.io;

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.indicator.on_app_init();

    try testing.expect(fixture.indicator.runtime.timers.is_running(presence_timer_id));

    var check: u64 = 0;

    while (check < absent_checks_max * 2) : (check += 1) {
        fixture.indicator.on_timer_tick(.{ .id = presence_timer_id, .count = check + 1 });

        const expected: u32 = if (check + 1 >= absent_checks_max) 1 else 0;

        try testing.expectEqual(expected, fixture.host.failed);
    }

    try testing.expectEqual(absent_checks_max, fixture.indicator.absent_checks);
    try testing.expect(!fixture.indicator.runtime.timers.is_running(presence_timer_id));
}

test "the menu and a left click reach the host" {
    const io = testing.io;

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.indicator.on_app_init();
    fixture.indicator.on_menu_select(.{ .checked = false, .id = @backingInt(Item.open) });
    fixture.indicator.on_tray_left_click();
    fixture.indicator.on_menu_select(.{ .checked = false, .id = @backingInt(Item.quit) });

    try testing.expectEqual(@as(u32, 2), fixture.host.shows);
    try testing.expectEqual(@as(u32, 1), fixture.host.quits);

    const absent = fixture.session.take(io);

    try testing.expectEqual(@as(?Session.Command, null), absent);
}

test "a token from the tray host travels with each request to show the window" {
    const io = testing.io;
    const token = "gnome-shell/Solopass/2541-0-fedora_TIME51234";

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.indicator.runtime.platform.tray.activation_provide(token);
    fixture.indicator.on_tray_left_click();

    try testing.expectEqualStrings(token, fixture.host.token_seen());

    fixture.indicator.runtime.platform.tray.activation_clear();
    fixture.indicator.on_menu_select(.{ .checked = false, .id = @backingInt(Item.open) });

    try testing.expectEqualStrings("", fixture.host.token_seen());

    fixture.indicator.runtime.platform.tray.activation_provide("kwin-17");
    fixture.indicator.on_menu_select(.{ .checked = false, .id = @backingInt(Item.open) });

    try testing.expectEqualStrings("kwin-17", fixture.host.token_seen());
    try testing.expectEqual(@as(u32, 3), fixture.host.shows);
}

test "a stopping host ends the loop before the next event" {
    const io = testing.io;

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.indicator.on_app_init();
    fixture.host.stopping = true;

    const now = fixture.indicator.runtime.now_ms();
    const synchronize: umbra.Event.Code = @fromBackingInt(@backingInt(FakeRequest.synchronize));
    const custom: umbra.Event.Custom = .{ .code = synchronize };
    const runtime = &fixture.indicator.runtime;
    const loop = &runtime.platform.loop;

    try loop.push(.create(.{ .custom = custom }, now));
    try loop.push(.create(.{ .tray_left_click = {} }, now));
    try runtime.platform.loop_run(FakeApp, runtime);

    try testing.expectEqual(@as(u32, 1), loop.dispatch_count());
    try testing.expectEqual(@as(u32, 0), fixture.host.shows);
    try testing.expectEqual(@as(u32, 0), fixture.host.failed);
}

test "a stop request ends the loop before the next event" {
    const io = testing.io;

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    const now = fixture.indicator.runtime.now_ms();
    const stop: umbra.Event.Code = @fromBackingInt(@backingInt(FakeRequest.stop));
    const loop = &fixture.indicator.runtime.platform.loop;

    try loop.push(.create(.{ .custom = .{ .code = stop } }, now));
    try loop.push(.create(.{ .tray_left_click = {} }, now));

    fixture.indicator.run();

    try testing.expectEqual(@as(u32, 1), loop.dispatch_count());
    try testing.expectEqual(@as(u32, 0), fixture.host.shows);
}

test "a stop that lands before the tray starts ends the loop before any event" {
    const io = testing.io;

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    const now = fixture.indicator.runtime.now_ms();
    const loop = &fixture.indicator.runtime.platform.loop;

    fixture.host.stopping = true;

    try loop.push(.create(.{ .tray_left_click = {} }, now));

    fixture.indicator.run();

    try testing.expectEqual(@as(u32, 0), loop.dispatch_count());
    try testing.expectEqual(@as(u32, 0), fixture.host.shows);
    try testing.expectEqual(@as(u32, 0), fixture.host.failed);
    try testing.expectEqual(@as(u64, 0), fixture.indicator.snapshot.generation);
}

test "a burst of session changes reaches the tray as one post until it is served" {
    const io = testing.io;

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    const loop = &fixture.indicator.runtime.platform.loop;

    fixture.indicator.wake(io, .synchronize);

    try testing.expectEqual(@as(u32, 0), loop.posts());

    fixture.indicator.on_app_init();
    fixture.indicator.wake(io, .synchronize);
    fixture.indicator.wake(io, .synchronize);

    try testing.expectEqual(@as(u32, 1), loop.posts());

    fixture.synchronize();
    fixture.indicator.wake(io, .synchronize);

    try testing.expectEqual(@as(u32, 2), loop.posts());
}

test "the connected time advances on its minute while connected and rests otherwise" {
    const io = testing.io;

    var fixture: Fixture = undefined;

    try fixture.init(io);
    defer fixture.deinit();

    fixture.indicator.on_app_init();

    try testing.expect(!fixture.indicator.runtime.timers.is_running(elapsed_timer_id));

    fixture.session.set_status(io, .offline, "", 100);
    fixture.session.set_status(io, .online, "", 100);
    fixture.synchronize();

    try testing.expect(fixture.indicator.runtime.timers.is_running(elapsed_timer_id));

    fixture.indicator.on_timer_tick(.{ .id = elapsed_timer_id, .count = 1 });

    try testing.expect(fixture.indicator.runtime.timers.is_running(elapsed_timer_id));

    fixture.session.set_status(io, .offline, "", 200);
    fixture.synchronize();

    try testing.expect(!fixture.indicator.runtime.timers.is_running(elapsed_timer_id));
}

test "a loop that ends on its own hands the session to the window" {
    var fixture: Fixture = undefined;

    fixture.host = .{};
    fixture.session.init();
    fixture.indicator.prepare();

    FakeIndicator.main(&fixture.indicator, testing.io, &fixture.session, &fixture.host);

    try testing.expectEqual(@as(u32, 1), fixture.host.failed);
    try testing.expectEqual(@as(u32, 1), fixture.indicator.runtime.platform.loop.runs());
}
