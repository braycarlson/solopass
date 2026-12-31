const std = @import("std");

const ghost = @import("ghost");
const umbra = @import("umbra");

const Action = @import("action.zig").Action;
const Appearance = @import("appearance.zig").Appearance;
const Autostart = @import("autostart.zig").Autostart;
const service_start = @import("autostart.zig").service_start;
const channel = @import("channel.zig");
const core_module = @import("core.zig");
const Elapsed = @import("elapsed.zig").Elapsed;
const Session = @import("session.zig").Session;
const Snapshot = @import("snapshot.zig").Snapshot;
const Table = @import("table.zig").Table;
const theme = @import("theme.zig");
const view_module = @import("view.zig");

const assert = std.debug.assert;
const log = std.log.scoped(.solopass);

const Application = ghost.ApplicationType(view_module.capacity, ghost.Native);
const Core = core_module.Core;
const Environ = std.process.Environ;
const FromWindow = channel.FromWindow;
const Geometry = channel.Geometry;
const Host = core_module.Host;
const Scheme = theme.Scheme;
const ToWindow = channel.ToWindow;
const View = view_module.ViewType(Application);
const Widget = ghost.Widget;

pub const std_options: std.Options = .{ .signal_stack_size = null };

const App = struct {
    appearance: ?Appearance,
    autostart: ?Autostart,
    autostart_enabled: bool,
    host: Host,
    io: std.Io,
    link: *std.Io.Writer,
    log_open: bool,
    minute_timer: ?ghost.Timer,
    session: Session,
    snapshot: Snapshot,

    fn init(app: *App, io: std.Io, link: *std.Io.Writer, begin: *const channel.Start) void {
        assert(begin.token.length <= channel.token_bytes_max);

        app.appearance = appearance_find(io);
        app.autostart = autostart_find(io);
        app.autostart_enabled = false;
        app.host = .init(io);
        app.io = io;
        app.link = link;
        app.log_open = false;
        app.minute_timer = null;
        app.snapshot = .initial;
        app.session.init();
        app.session.listen(io, .{ .context = app, .notify = App.notify });
        app.host.show(io, begin.token.slice());

        assert(app.host.showing.load(.acquire));
        assert(app.snapshot.generation == 0);
    }

    fn apply(app: *App, application: *Application, choice: view_module.Choice) void {
        if (choice == .dismiss) assert(app.snapshot.message.text.length > 0);
        if (choice == .sign_in) assert(app.snapshot.needs_sign_in());

        switch (choice) {
            .act => |action| app.submit(action, ""),
            .autostart => |enabled| app.set_autostart(enabled),
            .dismiss => |generation| app.send(&.{ .dismiss = generation }),
            .log => |open| app.show_log(open),
            .scheme => |scheme| app.set_scheme(application, scheme),
            .sign_in => app.sign_in(application),
            .switch_account => |index| app.switch_account(index),
        }
    }

    fn message_send(app: *App, kind: Snapshot.Message.Kind, text: []const u8) void {
        assert(text.len > 0);
        assert(text.len <= Snapshot.message_bytes_max);

        var message: FromWindow = .{ .message = .{ .kind = kind, .text = .empty } };

        message.message.text.set(text);
        app.send(&message);
    }

    fn minute_schedule(
        app: *App,
        application: *Application,
        connected_seconds: ?u64,
    ) void {
        if (connected_seconds) |seconds| assert(seconds <= Elapsed.seconds_max);

        const seconds = connected_seconds orelse {
            if (app.minute_timer) |timer| {
                application.timer_stop(timer);
                app.minute_timer = null;
            }

            return;
        };

        if (!app.host.is_visible()) return;
        if (app.minute_timer != null) return;

        const minute: u64 = std.time.s_per_min;
        const remaining_ns = (minute - seconds % minute) * std.time.ns_per_s;

        assert(remaining_ns > 0);
        assert(remaining_ns <= minute * std.time.ns_per_s);

        app.minute_timer = application.timer_start(remaining_ns, .one_shot) catch |err| {
            log.warn("the session clock timer did not start: {t}", .{err});

            return;
        };
    }

    fn notify(context: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(context));

        assert(app.session.listener != null);
        assert(app.link.buffer.len > 0);

        app.host.refresh();
    }

    fn report(app: *App, comptime prefix: []const u8, err: anyerror) void {
        comptime assert(prefix.len > 0);
        comptime assert(prefix.len + ".".len <= message_bytes_max);

        var buffer: [message_bytes_max]u8 = undefined;

        const text = std.mem.print(&buffer, prefix ++ ": {t}.", .{err}) catch prefix ++ ".";

        assert(std.mem.startsWith(u8, text, prefix));
        assert(std.mem.endsWith(u8, text, "."));

        log.warn("{s}", .{text});
        app.message_send(.failure, text);
    }

    fn save_scheme(app: *App, scheme: Scheme) void {
        const appearance = if (app.appearance) |*found| found else {
            app.message_send(
                .failure,
                "Solopass has no configuration directory to save the theme in.",
            );

            return;
        };

        appearance.save(app.io, scheme) catch |err| {
            app.report("The theme could not be saved", err);
        };
    }

    fn send(app: *App, message: *const FromWindow) void {
        assert(app.session.listener != null);
        assert(app.link.buffer.len > 0);

        channel.send(FromWindow, app.link, message) catch |err| {
            log.warn("the tray process did not take the {t} message: {t}", .{ message.*, err });
        };
    }

    fn set_autostart(app: *App, enabled: bool) void {
        assert(enabled != app.autostart_enabled);

        const autostart = if (app.autostart) |*found| found else {
            app.message_send(.failure, "Start at login is unavailable on this desktop.");

            return;
        };

        if (enabled) {
            autostart.enable(app.io) catch |err| switch (err) {
                error.ServiceMissing => app.message_send(
                    .failure,
                    "Start at login needs the Solopass service installed.",
                ),
                else => app.report("Start at login could not be turned on", err),
            };
        } else {
            autostart.disable(app.io) catch |err| {
                app.report("Start at login could not be turned off", err);
            };
        }

        app.autostart_enabled = autostart.is_enabled(app.io);
    }

    fn set_scheme(app: *App, application: *Application, scheme: Scheme) void {
        const target = theme.color_scheme_of(scheme);

        assert(application.color_scheme_of() != target);

        application.color_scheme_set(target) catch |err| {
            log.warn("the display did not take the theme: {t}", .{err});
        };

        app.save_scheme(scheme);

        assert(application.color_scheme_of() == target);
    }

    fn show(app: *App, application: *Application, window: Widget) void {
        assert(application.tree.is_live(window));

        var buffer: [activation_token_bytes_max + 1]u8 = undefined;

        const token = app.host.activation.take(app.io, &buffer);

        assert(token.len <= activation_token_bytes_max);

        application.window_show(window) catch |err| {
            log.warn("the window did not show: {t}", .{err});

            return;
        };

        application.window_activate(window, .{ .token = token }) catch |err| {
            log.warn("the window did not activate: {t}", .{err});
        };

        app.host.visible.store(true, .release);

        assert(app.host.is_visible());
    }

    fn show_log(app: *App, open: bool) void {
        if (!open) assert(app.log_open);

        app.log_open = open;

        if (open) app.send(&.log);

        assert(app.log_open == open);
    }

    fn sign_in(app: *App, application: *Application) void {
        const url = app.sign_in_prepare() orelse return;

        assert(url.len > 0);

        application.url_open(url) catch |err| {
            log.warn("the sign-in page did not open: {t}", .{err});
            app.message_send(.failure, "The sign-in page did not open in a browser.");
        };
    }

    fn sign_in_prepare(app: *App) ?[]const u8 {
        if (!app.snapshot.needs_sign_in()) return null;

        const url = app.snapshot.sign_in_url() orelse {
            if (app.snapshot.pending == null) app.submit(.sign_in, "");

            return null;
        };

        const status = app.snapshot.status;

        assert(url.len > 0);
        assert(status == .authenticating or status == .online);

        return url;
    }

    fn state_current(app: *const App) view_module.State {
        const now_seconds = std.Io.Clock.boot.now(app.io).toSeconds();

        assert(now_seconds >= 0);

        return .{
            .autostart = app.autostart_enabled,
            .connected_seconds = app.snapshot.connected_seconds(now_seconds),
            .log_open = app.log_open,
            .snapshot = &app.snapshot,
        };
    }

    fn step(
        app: *App,
        application: *Application,
        view: *View,
        window: Widget,
        changed: bool,
    ) View.Error!bool {
        assert(!app.host.is_stopping());
        assert(application.tree.is_live(window));

        if (app.host.quitting.load(.acquire)) return false;

        const generation = app.snapshot.generation;
        const copied = app.session.copy(app.io, &app.snapshot);

        if (copied) assert(app.snapshot.generation > generation);
        if (!copied) assert(app.snapshot.generation == generation);

        if (app.host.signing_in.swap(false, .acq_rel)) app.sign_in(application);

        const showing = app.host.showing.swap(false, .acq_rel);

        var needed = changed;

        if (copied) needed = true;
        if (showing) needed = true;

        if (needed) {
            if (app.autostart) |*autostart| app.autostart_enabled = autostart.is_enabled(app.io);

            const state = app.state_current();

            try view.synchronize(application, &state);
            app.minute_schedule(application, state.connected_seconds);
        }

        if (showing) app.show(application, window);

        return true;
    }

    fn submit(app: *App, action: Action, account: []const u8) void {
        assert(account.len <= Snapshot.accounts_bytes_max);
        assert(app.snapshot.pending == null);

        if (action != .switch_account) assert(account.len == 0);

        var command: Session.Command = .{ .account = .empty, .action = action };

        command.account.set(account);
        app.send(&.{ .submit = command });
    }

    fn switch_account(app: *App, index: u32) void {
        assert(index < view_module.account_count_max);

        const accounts: Table = .init(app.snapshot.accounts.slice());
        const line = accounts.row(index) orelse return;

        assert(line.kind == .row);
        assert(!line.is_current());

        app.submit(.switch_account, line.cell(0));
    }
};

const Desktop = struct {
    environ: Environ,
    gnome: bool,
    io: std.Io,
};

const EventOutcome = enum {
    changed,
    close,
    unchanged,
};

const IconBuffer = struct {
    image: [1]ghost.Image,
    pixels: [icon_side * icon_side]u32,
    value: ghost.Icon,
};

const Mode = enum {
    background,
    launch,
    window,
};

const PrimaryOptions = struct {
    activation: ?[]const u8,
    instance: ?*const umbra.Instance,
};

const TrayStorage = struct {
    core: Core,
    instance: umbra.Instance,

    fn create() error{OutOfMemory}!*TrayStorage {
        const pages = std.heap.page_allocator;
        const size = @sizeOf(TrayStorage);

        const memory = pages.rawAlloc(size, .of(TrayStorage), @returnAddress()) orelse {
            return error.OutOfMemory;
        };

        assert(std.mem.isAligned(@intFromPtr(memory), @alignOf(TrayStorage)));

        return @ptrCast(@alignCast(memory));
    }
};

const WakerBox = struct {
    waker: Application.Waker,

    fn wake(context: *anyopaque) void {
        const box: *WakerBox = @ptrCast(@alignCast(context));

        box.waker.wake(wake_payload) catch |err| switch (err) {
            error.WakeQueueFull => {},
        };
    }
};

const WindowStorage = struct {
    app: App,
    application: Application,
    font_storage: theme.FontStorage,
    icon_buffer: IconBuffer,
    icon_scratch: ghost.png.Scratch,
    input: std.Io.File.Reader,
    input_buffer: [stream_buffer_bytes]u8,
    message: ToWindow,
    output: std.Io.File.Writer,
    output_buffer: [stream_buffer_bytes]u8,
    view: View,

    fn create() error{OutOfMemory}!*WindowStorage {
        const pages = std.heap.page_allocator;
        const size = @sizeOf(WindowStorage);

        const memory = pages.rawAlloc(size, .of(WindowStorage), @returnAddress()) orelse {
            return error.OutOfMemory;
        };

        assert(std.mem.isAligned(@intFromPtr(memory), @alignOf(WindowStorage)));

        return @ptrCast(@alignCast(memory));
    }
};

const activation_token_bytes_max = core_module.activation_token_bytes_max;
const activation_variable = "XDG_ACTIVATION_TOKEN";
const background_argument = "--background";
const config_name = "solopass";
const coordinate_magnitude_max: u32 = 1 << 16;
const desktop_key = "XDG_CURRENT_DESKTOP";
const desktop_name_count_max: u32 = 16;
const desktop_name_gnome = "GNOME";
const frame_count_max: u64 = 1 << 48;
const icon_side: u32 = 256;
const message_bytes_max: u32 = 160;
const message_round_max: u64 = 1 << 48;
const reader_stack_bytes: u32 = 512 * 1024;
const scheme_fallback: Scheme = .dark;
const stream_buffer_bytes: u32 = 4096;
const systemd_name = "systemd";
const wake_payload: u64 = 1;

comptime {
    assert(message_bytes_max <= Snapshot.message_bytes_max);
    assert(reader_stack_bytes >= 4 * @sizeOf(ToWindow));
    assert(stream_buffer_bytes >= @sizeOf(FromWindow));
}

pub fn main(init: std.process.Init) u8 {
    assert(init.minimal.args.vector.len > 0);

    const result = switch (mode_of(init.minimal.args)) {
        .background => tray: {
            const storage = TrayStorage.create() catch |err| break :tray err;
            defer std.heap.page_allocator.destroy(storage);

            break :tray background(&init, storage);
        },
        .launch => tray: {
            const storage = TrayStorage.create() catch |err| break :tray err;
            defer std.heap.page_allocator.destroy(storage);

            break :tray launch(&init, storage);
        },
        .window => window: {
            const storage = WindowStorage.create() catch |err| break :window err;

            break :window window_start(&init, storage);
        },
    };

    result catch |err| {
        log.err("solopass stopped: {t}", .{err});

        return 1;
    };

    return 0;
}

fn activation_token(environ: *const Environ.Map) []const u8 {
    const token = environ.get(activation_variable) orelse return "";
    if (token.len > activation_token_bytes_max) return "";

    assert(token.len <= umbra.Instance.token_bytes_max);

    return token;
}

fn appearance_find(io: std.Io) ?Appearance {
    var buffer: [umbra.limits.path_bytes_max]u8 = undefined;

    const directory = umbra.App.config_dir(io, &buffer, config_name) catch |err| {
        log.warn("the configuration directory is unknown: {t}", .{err});

        return null;
    };

    assert(std.mem.endsWith(u8, directory, config_name));

    return Appearance.init(directory) catch |err| {
        log.warn("the configuration directory is too long for the appearance: {t}", .{err});

        return null;
    };
}

fn autostart_find(io: std.Io) ?Autostart {
    var buffer: [umbra.limits.path_bytes_max]u8 = undefined;

    const directory = umbra.App.config_dir(io, &buffer, systemd_name) catch |err| {
        log.warn("the systemd configuration directory is unknown: {t}", .{err});

        return null;
    };

    assert(std.mem.endsWith(u8, directory, systemd_name));

    return Autostart.init(directory, .user) catch |err| {
        log.warn("the systemd configuration directory is too long for the link: {t}", .{err});

        return null;
    };
}

fn background(init: *const std.process.Init, storage: *TrayStorage) !void {
    const alone: PrimaryOptions = .{ .activation = null, .instance = null };
    const instance = instance_find(init.io, storage) orelse return primary(init, storage, &alone);

    if (!try instance.claim(init.io)) return;
    defer instance.release(init.io);

    try primary(init, storage, &.{ .activation = null, .instance = instance });
}

fn desktop_gnome(environ: *const Environ.Map) bool {
    const desktops = environ.get(desktop_key) orelse return false;
    var names = std.mem.splitScalar(u8, desktops, ':');
    var count: u32 = 0;

    while (names.next()) |name| : (count += 1) {
        assert(count <= desktop_name_count_max);

        if (count == desktop_name_count_max) return false;
        if (std.mem.eql(u8, name, desktop_name_gnome)) return true;
    }

    assert(count > 0);

    return false;
}

fn geometry_of(application: *Application, window: Widget) ?Geometry {
    assert(application.tree.is_live(window));

    const position = application.window_position_of(window) orelse return null;
    const rect = application.rect_of(window);

    if (rect.width <= 0) return null;
    if (rect.height <= 0) return null;
    if (@abs(position.column) > coordinate_magnitude_max) return null;
    if (@abs(position.row) > coordinate_magnitude_max) return null;

    return .{
        .height = rect.height,
        .left = position.column,
        .top = position.row,
        .width = rect.width,
    };
}

fn handle_event(
    app: *App,
    application: *Application,
    view: *View,
    event: ghost.Event,
) EventOutcome {
    assert(application.tree.is_live(view.window));
    assert(@tagName(event).len > 0);

    switch (event) {
        .close_requested, .quit_requested => return .close,
        .color_scheme_changed => return .changed,
        .woken => return .unchanged,
        .timer_expired => |timer| {
            if (app.minute_timer == timer) {
                app.minute_timer = null;

                return .changed;
            }
        },
        else => {},
    }

    const state = app.state_current();

    if (view.handle(application, event, &state)) |choice| {
        app.apply(application, choice);

        return .changed;
    }

    return .unchanged;
}

fn icon_decode(
    scratch: *ghost.png.Scratch,
    target: *IconBuffer,
) ?*const ghost.Icon {
    assert(target.pixels.len == icon_side * icon_side);
    assert(scratch.rows.len == 2);

    const bytes = @embedFile("icon");

    const decoded = ghost.png.decode(bytes, scratch, &target.pixels) catch |err| {
        log.warn("the window icon did not decode: {t}", .{err});

        return null;
    };

    assert(decoded.width == icon_side);
    assert(decoded.height == icon_side);

    target.image[0] = decoded;
    target.value = .{ .images = target.image[0..1] };

    return &target.value;
}

fn instance_find(io: std.Io, storage: *TrayStorage) ?*umbra.Instance {
    var buffer: [umbra.limits.path_bytes_max]u8 = undefined;

    const directory = umbra.App.state_dir(io, &buffer, config_name) catch |err| {
        log.warn("the state directory is unknown, so this instance runs alone: {t}", .{err});

        return null;
    };

    storage.instance.init(directory) catch |err| {
        log.warn("the state directory is too long, so this instance runs alone: {t}", .{err});

        return null;
    };

    assert(storage.instance.lock == null);

    return &storage.instance;
}

fn launch(init: *const std.process.Init, storage: *TrayStorage) !void {
    const token = activation_token(init.environ_map);
    const alone: PrimaryOptions = .{ .activation = token, .instance = null };
    const instance = instance_find(init.io, storage) orelse return primary(init, storage, &alone);

    try instance.request(init.io, token);

    if (!try instance.claim(init.io)) return;

    instance.release(init.io);

    if (service_start(init.io)) return;

    if (!try instance.claim(init.io)) return;
    defer instance.release(init.io);

    try primary(init, storage, &.{ .activation = null, .instance = instance });
}

fn mode_of(arguments: std.process.Args) Mode {
    assert(arguments.vector.len > 0);

    const vector = arguments.vector;

    if (vector.len < 2) return .launch;

    return mode_of_argument(std.mem.span(vector[1]));
}

fn mode_of_argument(argument: []const u8) Mode {
    assert(argument.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, argument, channel.window_argument)) return .window;
    if (std.mem.eql(u8, argument, background_argument)) return .background;

    return .launch;
}

fn primary(
    init: *const std.process.Init,
    storage: *TrayStorage,
    options: *const PrimaryOptions,
) !void {
    if (options.instance) |claimed| assert(claimed.lock != null);
    if (options.activation) |token| assert(token.len <= activation_token_bytes_max);

    const core = &storage.core;

    try core.init(init.gpa, init.io, init.environ_map, options.instance);
    defer core.deinit();

    if (options.activation) |token| core.host.show(init.io, token);

    assert(!core.host.is_stopping());

    core.run();
}

fn run(app: *App, application: *Application, view: *View, window: Widget) !void {
    assert(app.host.waker != null);
    assert(application.tree.is_live(window));

    if (!try app.step(application, view, window, true)) return;

    var frame_index: u64 = 0;

    while (frame_index < frame_count_max) : (frame_index += 1) {
        try application.dispatch(.{ .timeout = null });

        var changed = false;
        var closed = false;

        for (0..ghost.limits.events_max) |_| {
            const event = application.next() orelse break;

            switch (handle_event(app, application, view, event)) {
                .changed => changed = true,
                .close => closed = true,
                .unchanged => {},
            }
        }

        if (closed) return;
        if (!try app.step(application, view, window, changed)) return;
    }
}

fn scheme_initial(app: *const App, application: *const Application, io: std.Io) ?Scheme {
    const saved = if (app.appearance) |*found| scheme_load(io, found) else null;

    if (saved) |found| return found;
    if (application.appearance.color_scheme != null) return null;

    return scheme_fallback;
}

fn scheme_initial_apply(app: *const App, application: *Application, io: std.Io) !void {
    assert(app.host.waker == null);

    if (scheme_initial(app, application, io)) |scheme| {
        try application.color_scheme_set(theme.color_scheme_of(scheme));

        assert(theme.scheme_of(application.color_scheme_of()) == scheme);
    }

    if (application.color_scheme_of() == .dark) {
        assert(std.meta.eql(application.theme.palette.window, theme.night));
    }
}

fn scheme_load(io: std.Io, appearance: *const Appearance) ?Scheme {
    assert(appearance.path_length > 0);

    return appearance.load(io) catch |err| switch (err) {
        error.FileNotFound => null,
        else => {
            log.warn("the saved appearance was not read: {t}", .{err});

            return null;
        },
    };
}

fn size_initial(last: ?Geometry) ghost.Size {
    if (last) |found| assert(found.width > 0);
    if (last) |found| assert(found.height > 0);

    const found = last orelse return .{
        .width = view_module.window_width_default,
        .height = view_module.window_height_default,
    };

    const width = std.math.clamp(
        found.width,
        view_module.window_width_min,
        @as(i32, @intCast(view_module.capacity.width_max)),
    );

    const height = std.math.clamp(
        found.height,
        view_module.window_height_min,
        @as(i32, @intCast(view_module.capacity.height_max)),
    );

    assert(width >= view_module.window_width_min);
    assert(height >= view_module.window_height_min);

    return .{ .width = width, .height = height };
}

fn window_reader_run(storage: *WindowStorage) void {
    const app = &storage.app;

    assert(app.session.listener != null);

    var round: u64 = 0;

    while (round < message_round_max) : (round += 1) {
        channel.receive(ToWindow, &storage.input.interface, &storage.message) catch |err| {
            log.debug("the tray process stopped talking: {t}", .{err});

            break;
        };

        window_receive(app, &storage.message);
    }

    app.host.quit();
}

fn window_receive(app: *App, message: *const ToWindow) void {
    assert(app.session.listener != null);
    assert(app.link.buffer.len > 0);

    switch (message.*) {
        .close => app.host.quit(),
        .raise => |*token| app.host.show(app.io, token.slice()),
        .sign_in => app.host.sign_in(),
        .snapshot => |*snapshot| app.session.replace(app.io, snapshot),
        .start => log.warn("the window received a second start", .{}),
    }
}

fn window_session(storage: *WindowStorage, desktop: *const Desktop, last: ?Geometry) !void {
    const app = &storage.app;

    assert(app.host.waker == null);

    if (last) |found| assert(found.width > 0);

    const application = &storage.application;
    const view = &storage.view;
    const fonts = theme.fonts_load(desktop.io, &storage.font_storage);

    try application.init(&desktop.environ, .{
        .font = fonts.regular,
        .font_faces = fonts.faces,
        .color_scheme = null,
        .palette = theme.palette_overrides,
        .platform = .{ .display = if (desktop.gnome) .x11 else .automatic },
    });

    defer application.deinit();

    try scheme_initial_apply(app, application, desktop.io);

    const size = size_initial(last);

    const flags: ghost.WindowFlags = .{
        .frame = .framed,
        .stacking = .normal,
        .maximize_button = if (desktop.gnome) .absent else .shown,
    };

    const window = try application.window_open(.{
        .title = "Solopass",
        .application = "solopass",
        .width = @intCast(size.width),
        .height = @intCast(size.height),
        .orientation = .vertical,
        .margins = view_module.window_margins,
        .spacing = 0,
        .icon = icon_decode(&storage.icon_scratch, &storage.icon_buffer),
        .flags = flags,
        .visibility = .hidden,
    });

    try view.init(application, window);

    if (last) |found| {
        application.window_move(window, .{ .column = found.left, .row = found.top }) catch |err| {
            log.warn("the window did not take its last position: {t}", .{err});
        };
    }

    var waker_box: WakerBox = .{ .waker = application.waker() };

    app.host.attach(.{ .context = &waker_box, .wake = WakerBox.wake });
    defer app.host.detach();

    try run(app, application, view, window);

    assert(app.host.waker != null);

    if (geometry_of(application, window)) |found| app.send(&.{ .geometry = found });
}

fn window_start(init: *const std.process.Init, storage: *WindowStorage) !void {
    const io = init.io;

    storage.input = std.Io.File.stdin().readerStreaming(io, &storage.input_buffer);
    storage.output = std.Io.File.stdout().writerStreaming(io, &storage.output_buffer);

    try channel.receive(ToWindow, &storage.input.interface, &storage.message);
    if (storage.message != .start) return error.WindowStartMissing;

    const app = &storage.app;
    const begin = storage.message.start;

    app.init(io, &storage.output.interface, &begin);

    try channel.receive(ToWindow, &storage.input.interface, &storage.message);

    window_receive(app, &storage.message);

    const options: std.Thread.SpawnConfig = .{ .stack_size = reader_stack_bytes };
    const reader = try std.Thread.spawn(options, window_reader_run, .{storage});

    reader.detach();

    const desktop: Desktop = .{
        .environ = init.minimal.environ,
        .gnome = desktop_gnome(init.environ_map),
        .io = io,
    };

    try window_session(storage, &desktop, begin.geometry);
}

const testing = std.testing;

const temporary_options: std.Io.Dir.OpenOptions = .{
    .access_sub_paths = true,
    .follow_symlinks = true,
    .iterate = false,
};

const two_accounts =
    "EMAIL                  \tNETWORK   \tNETWORK URL\n" ++
    "avery.quinn@example.com\tExampleNet\texamplenet.twingate.com\n" ++
    "brayden@example.com\tExample\texample.twingate.com\n";

const sent_count_max: u32 = 8;

fn test_app(app: *App, link: *std.Io.Writer) void {
    assert(link.buffer.len > 0);

    app.appearance = null;
    app.autostart = null;
    app.autostart_enabled = false;
    app.host = .init(testing.io);
    app.io = testing.io;
    app.link = link;
    app.log_open = false;
    app.minute_timer = null;
    app.snapshot = .initial;
    app.session.init();
    app.session.listen(testing.io, .{ .context = app, .notify = App.notify });

    assert(app.session.listener != null);
}

fn test_sent(link: *std.Io.Writer, messages: *[sent_count_max]FromWindow) !u32 {
    var reader: std.Io.Reader = .fixed(link.buffered());
    var count: u32 = 0;

    while (count < sent_count_max) : (count += 1) {
        channel.receive(FromWindow, &reader, &messages[count]) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
    }

    assert(count <= sent_count_max);

    return count;
}

test main {
    const Main = fn (std.process.Init) u8;

    try testing.expect(@TypeOf(main) == Main);
}

test "a desktop list is GNOME only when one of its entries is exactly GNOME" {
    var environ: Environ.Map = .init(testing.allocator);
    defer environ.deinit();

    try testing.expect(!desktop_gnome(&environ));

    const cases = [_]struct { desktops: []const u8, gnome: bool }{
        .{ .desktops = "GNOME", .gnome = true },
        .{ .desktops = "ubuntu:GNOME", .gnome = true },
        .{ .desktops = "GNOME-Flashback:GNOME", .gnome = true },
        .{ .desktops = "1:2:3:4:5:6:7:8:9:10:11:12:13:14:15:GNOME", .gnome = true },
        .{ .desktops = "1:2:3:4:5:6:7:8:9:10:11:12:13:14:15:16:GNOME", .gnome = false },
        .{ .desktops = "", .gnome = false },
        .{ .desktops = "KDE", .gnome = false },
        .{ .desktops = "X-Cinnamon", .gnome = false },
        .{ .desktops = "gnome", .gnome = false },
        .{ .desktops = "GNOME-Classic", .gnome = false },
    };

    for (cases) |case| {
        try environ.put(desktop_key, case.desktops);
        try testing.expectEqual(case.gnome, desktop_gnome(&environ));
    }
}

test "a report names its prefix and error, or the prefix alone once both overflow" {
    testing.log_level = .err;

    const app = try testing.allocator.create(App);
    defer testing.allocator.destroy(app);

    var buffer: [sent_count_max * @sizeOf(FromWindow)]u8 = undefined;
    var link: std.Io.Writer = .fixed(&buffer);

    test_app(app, &link);
    app.report("Start at login could not be turned off", error.AccessDenied);

    const prefix_long: [message_bytes_max - 1]u8 = @splat('x');

    app.report(&prefix_long, error.AccessDenied);

    var messages: [sent_count_max]FromWindow = undefined;

    try testing.expectEqual(@as(u32, 2), try test_sent(&link, &messages));

    try testing.expectEqualStrings(
        "Start at login could not be turned off: AccessDenied.",
        messages[0].message.text.slice(),
    );

    try testing.expectEqual(Snapshot.Message.Kind.failure, messages[0].message.kind);
    try testing.expectEqualStrings(prefix_long ++ ".", messages[1].message.text.slice());
}

test "the start at login switch reports a missing systemd folder, a missing service, and a toggle" {
    const app = try testing.allocator.create(App);
    defer testing.allocator.destroy(app);

    var buffer: [sent_count_max * @sizeOf(FromWindow)]u8 = undefined;
    var link: std.Io.Writer = .fixed(&buffer);

    test_app(app, &link);
    app.set_autostart(true);

    var messages: [sent_count_max]FromWindow = undefined;

    try testing.expectEqual(@as(u32, 1), try test_sent(&link, &messages));

    try testing.expectEqualStrings(
        "Start at login is unavailable on this desktop.",
        messages[0].message.text.slice(),
    );

    try testing.expect(!app.autostart_enabled);

    var temporary = testing.tmpDir(temporary_options);
    defer temporary.cleanup();

    var path: [Autostart.path_bytes_max]u8 = undefined;

    const length = try temporary.dir.realPath(testing.io, &path);
    const directory = try std.mem.print(path[length..], "{s}/systemd", .{path[0..length]});

    app.autostart = try Autostart.init(directory, .none);
    app.set_autostart(true);

    try testing.expectEqual(@as(u32, 2), try test_sent(&link, &messages));

    try testing.expectEqualStrings(
        "Start at login needs the Solopass service installed.",
        messages[1].message.text.slice(),
    );

    try testing.expect(!app.autostart_enabled);

    try temporary.dir.createDirPath(testing.io, "systemd/user");

    try temporary.dir.writeFile(testing.io, .{
        .sub_path = "systemd/user/solopass.service",
        .data = "[Unit]\n",
    });

    app.set_autostart(true);

    try testing.expect(app.autostart_enabled);
    try testing.expect(app.autostart.?.is_enabled(testing.io));

    app.set_autostart(false);

    try testing.expect(!app.autostart_enabled);
    try testing.expect(!app.autostart.?.is_enabled(testing.io));
    try testing.expectEqual(@as(u32, 2), try test_sent(&link, &messages));
}

test "a theme saves to the appearance, or reports a desktop without a configuration directory" {
    const app = try testing.allocator.create(App);
    defer testing.allocator.destroy(app);

    var buffer: [sent_count_max * @sizeOf(FromWindow)]u8 = undefined;
    var link: std.Io.Writer = .fixed(&buffer);

    test_app(app, &link);
    app.save_scheme(.light);

    var messages: [sent_count_max]FromWindow = undefined;

    try testing.expectEqual(@as(u32, 1), try test_sent(&link, &messages));

    try testing.expectEqualStrings(
        "Solopass has no configuration directory to save the theme in.",
        messages[0].message.text.slice(),
    );

    var temporary = testing.tmpDir(temporary_options);
    defer temporary.cleanup();

    var path: [Appearance.path_bytes_max]u8 = undefined;

    const length = try temporary.dir.realPath(testing.io, &path);
    const directory = try std.mem.print(path[length..], "{s}/solopass", .{path[0..length]});
    const appearance = try Appearance.init(directory);

    app.appearance = appearance;

    for ([_]Scheme{ .light, .dark }) |scheme| {
        app.save_scheme(scheme);

        try testing.expectEqual(@as(?Scheme, scheme), scheme_load(testing.io, &appearance));
    }

    try testing.expectEqual(@as(u32, 1), try test_sent(&link, &messages));
}

test "a missing or unreadable appearance reads as no saved scheme" {
    testing.log_level = .err;

    const io = testing.io;

    var temporary = testing.tmpDir(temporary_options);
    defer temporary.cleanup();

    var buffer: [Appearance.path_bytes_max]u8 = undefined;

    const length = try temporary.dir.realPath(io, &buffer);
    const directory = try std.mem.print(buffer[length..], "{s}/solopass", .{buffer[0..length]});
    const appearance = try Appearance.init(directory);

    try testing.expectEqual(@as(?Scheme, null), scheme_load(io, &appearance));

    try appearance.save(io, .light);
    try testing.expectEqual(@as(?Scheme, .light), scheme_load(io, &appearance));

    try temporary.dir.writeFile(io, .{ .sub_path = "solopass/appearance", .data = "blue\n" });
    try testing.expectEqual(@as(?Scheme, null), scheme_load(io, &appearance));
}

test "an account switch submits the email of its row and ignores a row past the list" {
    const app = try testing.allocator.create(App);
    defer testing.allocator.destroy(app);

    var buffer: [sent_count_max * @sizeOf(FromWindow)]u8 = undefined;
    var link: std.Io.Writer = .fixed(&buffer);

    test_app(app, &link);
    app.snapshot.accounts.set(two_accounts);
    app.switch_account(1);
    app.switch_account(2);
    app.switch_account(0);

    var messages: [sent_count_max]FromWindow = undefined;

    try testing.expectEqual(@as(u32, 2), try test_sent(&link, &messages));
    try testing.expectEqual(Action.switch_account, messages[0].submit.action);
    try testing.expectEqualStrings("brayden@example.com", messages[0].submit.account.slice());
    try testing.expectEqualStrings("avery.quinn@example.com", messages[1].submit.account.slice());
}

test "a sign-in with no page to open asks the worker to start one, once and only while idle" {
    const app = try testing.allocator.create(App);
    defer testing.allocator.destroy(app);

    var buffer: [sent_count_max * @sizeOf(FromWindow)]u8 = undefined;
    var link: std.Io.Writer = .fixed(&buffer);

    test_app(app, &link);
    app.snapshot.observed = true;
    app.snapshot.status = .offline;

    try testing.expectEqual(@as(?[]const u8, null), app.sign_in_prepare());

    var messages: [sent_count_max]FromWindow = undefined;

    try testing.expectEqual(@as(u32, 0), try test_sent(&link, &messages));

    app.snapshot.status = .online;
    app.snapshot.locked = true;

    try testing.expectEqual(@as(?[]const u8, null), app.sign_in_prepare());

    try testing.expectEqual(@as(u32, 1), try test_sent(&link, &messages));
    try testing.expectEqual(Action.sign_in, messages[0].submit.action);

    app.snapshot.pending = .sign_in;

    try testing.expectEqual(@as(?[]const u8, null), app.sign_in_prepare());

    try testing.expectEqual(@as(u32, 1), try test_sent(&link, &messages));
}

test "the service log opens with a read, reads again on refresh, and closes without one" {
    const app = try testing.allocator.create(App);
    defer testing.allocator.destroy(app);

    var buffer: [sent_count_max * @sizeOf(FromWindow)]u8 = undefined;
    var link: std.Io.Writer = .fixed(&buffer);

    test_app(app, &link);
    app.show_log(true);

    try testing.expect(app.log_open);

    app.show_log(true);
    app.show_log(false);

    var messages: [sent_count_max]FromWindow = undefined;

    try testing.expect(!app.log_open);
    try testing.expectEqual(@as(u32, 2), try test_sent(&link, &messages));
    try testing.expect(messages[0] == .log);
    try testing.expect(messages[1] == .log);
}

test "the window process takes a snapshot, a raise, a sign-in, and a close" {
    const app = try testing.allocator.create(App);
    defer testing.allocator.destroy(app);

    const message = try testing.allocator.create(ToWindow);
    defer testing.allocator.destroy(message);

    var buffer: [64]u8 = undefined;
    var link: std.Io.Writer = .fixed(&buffer);

    test_app(app, &link);

    message.* = .{ .snapshot = .initial };
    message.snapshot.generation = 7;
    message.snapshot.status = .online;
    window_receive(app, message);

    try testing.expect(app.session.copy(testing.io, &app.snapshot));
    try testing.expectEqual(@as(u64, 7), app.snapshot.generation);

    var token: channel.Token = .empty;

    token.set("kwin-1");
    window_receive(app, &.{ .raise = token });

    var token_buffer: [activation_token_bytes_max + 1]u8 = undefined;

    const raised = app.host.activation.take(testing.io, &token_buffer);

    try testing.expectEqualStrings("kwin-1", raised);

    window_receive(app, &.sign_in);

    try testing.expect(app.host.signing_in.load(.acquire));
    try testing.expect(!app.host.quitting.load(.acquire));

    window_receive(app, &.close);

    try testing.expect(app.host.quitting.load(.acquire));
}

test "the first argument picks the window, the background, or a launch, and only as itself" {
    try testing.expectEqual(Mode.window, mode_of_argument("--window"));
    try testing.expectEqual(Mode.background, mode_of_argument("--background"));
    try testing.expectEqual(Mode.launch, mode_of_argument("--windowed"));
    try testing.expectEqual(Mode.launch, mode_of_argument("--background-only"));
    try testing.expectEqual(Mode.launch, mode_of_argument(""));
}
