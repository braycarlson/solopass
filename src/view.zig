const std = @import("std");

const ghost = @import("ghost");
const snapshot_options = @import("snapshot_options");

const Action = @import("action.zig").Action;
const Elapsed = @import("elapsed.zig").Elapsed;
const Snapshot = @import("snapshot.zig").Snapshot;
const Status = @import("status.zig").Status;
const Table = @import("table.zig").Table;
const theme = @import("theme.zig");

const assert = std.debug.assert;

const Animation = ghost.Animation;
const Attribute = ghost.Attribute;
const Busy = ghost.Busy;
const ButtonVariant = ghost.ButtonVariant;
const Event = ghost.Event;
const Margins = ghost.Margins;
const Scheme = theme.Scheme;
const Timer = ghost.Timer;
const Tone = ghost.Tone;
const Widget = ghost.Widget;

pub const account_count_max: u32 = 8;
pub const resource_count_max: u32 = 256;
pub const window_height_default: u32 = 680;
pub const window_height_min: i32 = 520;
pub const window_margins: Margins = .{ .left = 24, .top = 22, .right = 4, .bottom = 0 };
pub const window_width_default: u32 = 560;
pub const window_width_min: i32 = 380;

pub const capacity: ghost.Capacity = .{
    .width_max = 3840,
    .height_max = 2400,
    .widgets_max = 1280,
    .windows_max = 4,
};

pub const Choice = union(enum) {
    act: Action,
    autostart: bool,
    dismiss: u64,
    log: bool,
    scheme: Scheme,
    sign_in,
    switch_account: u32,
};

pub const State = struct {
    autostart: bool,
    connected_seconds: ?u64,
    log_open: bool,
    snapshot: *const Snapshot,
};

const Preference = struct {
    name: []const u8,
    title: []const u8,
};

const AccountKey = struct {
    hash: u64,
    observed: bool,
    pending: bool,
};

const ResourceKey = struct {
    hash: u64,
    observed: bool,
    online: bool,
};

const connected_prefix = "Connected for ";
const describe_bytes_max: u32 = 160;
const detail_bytes_max: u32 = 512;
const headline_checking = "Checking";
const message_duration_ns: u64 = 2500 * std.time.ns_per_ms;
const message_fade_ns: u64 = 300 * std.time.ns_per_ms;
const message_height: i32 = 34;
const row_children_max: u32 = 2 * resource_count_max;
const status_line_height: i32 = 28;
const widget_width_max: i32 = 16384;

const class_banner_failure = [_]Attribute{.{ .name = "class", .value = "banner-failure" }};
const class_banner_information = [_]Attribute{.{ .name = "class", .value = "banner-info" }};
const class_brand = [_]Attribute{.{ .name = "class", .value = "brand" }};
const class_caption = [_]Attribute{.{ .name = "class", .value = "caption" }};
const class_caption_md = [_]Attribute{.{ .name = "class", .value = "caption-md" }};
const class_display = [_]Attribute{.{ .name = "class", .value = "display" }};
const class_entry = [_]Attribute{.{ .name = "class", .value = "entry" }};
const class_overline = [_]Attribute{.{ .name = "class", .value = "overline" }};
const class_section = [_]Attribute{.{ .name = "class", .value = "section" }};

const row_margins: Margins = .{ .left = 16, .top = 12, .right = 16, .bottom = 12 };
const zero_margins: Margins = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };

comptime {
    assert(resource_count_max > account_count_max);
    assert(connected_prefix.len + Elapsed.bytes_max + ".".len <= describe_bytes_max);
    assert(window_width_min < window_width_default);
    assert(window_height_min < window_height_default);
}

pub fn ViewType(comptime Application: type) type {
    return struct {
        account_buttons: [account_count_max]?Widget,
        account_children: [2 * account_count_max]Widget,
        account_children_count: u32,
        account_key: ?AccountKey,
        accounts_card: Widget,
        autostart_switch: Widget,
        badge: Widget,
        dark_switch: Widget,
        detail_buffer: [describe_bytes_max]u8,
        detail_label: Widget,
        dismiss_button: Widget,
        headline_label: Widget,
        log_close_button: Widget,
        log_dialog: Widget,
        log_hash: ?u64,
        log_label: Widget,
        log_open: bool,
        log_open_button: Widget,
        log_refresh_button: Widget,
        message_bar: Widget,
        message_fade: ?Animation,
        message_generation: u64,
        message_label: Widget,
        message_slot: Widget,
        message_timer: ?Timer,
        refresh_button: Widget,
        resource_children: [row_children_max]Widget,
        resource_children_count: u32,
        resource_details: [resource_count_max][detail_bytes_max]u8,
        resource_key: ?ResourceKey,
        resources_card: Widget,
        sheet: theme.Sheet,
        sign_in_button: Widget,
        stop_button: Widget,
        toggle_button: Widget,
        window: Widget,

        const Self = ViewType(Application);
        pub const Error = ghost.AddError || ghost.TextError || ghost.CapacityError;

        pub fn init(view: *Self, application: *Application, window: Widget) Error!void {
            assert(application.tree.is_live(window));

            theme.sheet_parse(&view.sheet);

            view.window = window;
            view.account_buttons = @splat(null);
            view.account_children_count = 0;
            view.account_key = null;
            view.resource_children_count = 0;
            view.resource_key = null;
            view.log_hash = null;
            view.log_open = false;
            view.message_generation = 0;
            view.message_timer = null;
            view.message_fade = null;

            application.stylesheet_set(window, &view.sheet.base);

            application.size_minimum_set(window, .{
                .width = window_width_min,
                .height = window_height_min,
            });

            try view.build_header(application);
            try view.build_message_slot(application);
            try view.build_body(application);
            try view.build_log_dialog(application);

            assert(application.tree.is_live(view.badge));
            assert(application.tree.is_live(view.log_dialog));
        }

        pub fn synchronize(
            view: *Self,
            application: *Application,
            state: *const State,
        ) Error!void {
            if (state.connected_seconds != null) assert(state.snapshot.status == .online);
            if (state.connected_seconds) |seconds| assert(seconds <= Elapsed.seconds_max);
            if (state.snapshot.resources_observed) assert(state.snapshot.status == .online);

            try view.synchronize_header(application, state.snapshot);
            try view.synchronize_message(application, &state.snapshot.message);
            try view.synchronize_connection(application, state);
            try view.synchronize_accounts(application, state.snapshot);
            try view.synchronize_resources(application, state.snapshot);
            view.synchronize_preferences(application, state.autostart);
            try view.synchronize_log(application, state);
        }

        pub fn handle(
            view: *Self,
            application: *Application,
            event: Event,
            state: *const State,
        ) ?Choice {
            assert(application.tree.is_live(view.window));

            return switch (event) {
                .clicked => |target| view.handle_click(target, state),
                .toggled => |toggle| view.handle_toggle(application, toggle, state),
                .dismissed => |dismissed| view.handle_dismiss(dismissed.widget),
                .timer_expired => |timer| view.handle_timer(application, timer),
                .animation_finished => |animation| view.handle_animation(animation),
                else => null,
            };
        }

        fn build_header(view: *Self, application: *Application) Error!void {
            assert(application.tree.is_live(view.window));

            const row = try application.add(view.window, .{ .box = .{
                .orientation = .horizontal,
                .spacing = 12,
                .margins = .{ .left = 0, .top = 0, .right = 20, .bottom = 16 },
            } });

            const brand = try application.add(row, .{ .label = .{ .text = "Solopass" } });

            try application.properties_set(brand, &class_brand);

            _ = try application.add(row, .{ .spacer = .{ .stretch = 1 } });

            view.badge = try application.add(row, .{ .badge = .{
                .text = headline_checking,
                .tone = .warning,
                .size = .medium,
                .fill = .tonal,
                .dot = .{},
                .busy = .idle,
            } });

            try application.name_set(view.badge, "badge");

            assert(application.tree.is_live(view.badge));
        }

        fn build_message_slot(view: *Self, application: *Application) Error!void {
            assert(application.tree.is_live(view.window));

            const frame = try application.add(view.window, .{ .box = .{
                .orientation = .horizontal,
                .spacing = 0,
                .margins = .{ .left = 0, .top = 0, .right = 20, .bottom = 16 },
            } });

            view.message_slot = try application.add(frame, .{ .box = .{
                .orientation = .horizontal,
                .spacing = 0,
                .margins = zero_margins,
            } });

            try application.name_set(view.message_slot, "slot");
            application.stretch_set(view.message_slot, 1);

            application.size_minimum_set(view.message_slot, .{
                .width = 0,
                .height = message_height,
            });

            application.size_maximum_set(view.message_slot, .{
                .width = widget_width_max,
                .height = message_height,
            });

            view.message_bar = try application.add(view.message_slot, .{ .box = .{
                .orientation = .horizontal,
                .spacing = 8,
                .margins = .{ .left = 14, .top = 0, .right = 4, .bottom = 0 },
            } });

            try application.name_set(view.message_bar, "message");
            application.stretch_set(view.message_bar, 1);
            try application.properties_set(view.message_bar, &class_banner_failure);
            application.visibility_set(view.message_bar, .hidden);

            view.message_label = try application.add(view.message_bar, .{ .label = .{
                .text = "",
            } });

            application.stretch_set(view.message_label, 1);

            application.size_policies_set(view.message_label, .{
                .horizontal = .ignored,
                .vertical = .preferred,
            });

            try application.properties_set(view.message_label, &class_banner_failure);

            view.dismiss_button = try application.add(view.message_bar, .{ .button = .{
                .text = "",
                .variant = .text,
                .size = .small,
                .glyph = .close,
            } });

            try application.name_set(view.dismiss_button, "dismiss");

            assert(application.tree.is_live(view.dismiss_button));
        }

        fn build_body(view: *Self, application: *Application) Error!void {
            assert(application.tree.is_live(view.window));

            const scroll = try application.add(view.window, .{ .scroll_view = .{
                .horizontal_bar = .always_off,
                .vertical_bar = .as_needed,
                .widget_resizable = .resizable,
            } });

            application.stretch_set(scroll, 1);

            const column = try application.add(scroll, .{ .box = .{
                .orientation = .vertical,
                .spacing = 0,
                .margins = .{ .left = 0, .top = 0, .right = 20, .bottom = 24 },
            } });

            try view.build_connection_card(application, column);
            try view.build_accounts_section(application, column);
            try view.build_resources_section(application, column);
            try view.build_preferences_section(application, column);

            assert(application.tree.is_live(view.dark_switch));
        }

        fn build_connection_card(
            view: *Self,
            application: *Application,
            parent: Widget,
        ) Error!void {
            assert(application.tree.is_live(parent));

            const card = try application.add(parent, .{ .card = .{
                .orientation = .vertical,
                .spacing = 0,
                .margins = Margins.uniform(20),
                .variant = .outlined,
            } });

            const title_row = try application.add(card, .{ .box = .{
                .orientation = .horizontal,
                .spacing = 8,
                .margins = zero_margins,
            } });

            const title = try application.add(title_row, .{ .label = .{ .text = "Connection" } });

            try application.properties_set(title, &class_overline);

            _ = try application.add(title_row, .{ .spacer = .{ .stretch = 1 } });

            view.log_open_button = try application.add(title_row, .{ .button = .{
                .text = "Service log",
                .variant = .text,
                .size = .small,
            } });

            try application.name_set(view.log_open_button, "log");

            try spacer_height(application, card, 6);

            view.headline_label = try application.add(card, .{ .label = .{
                .text = headline_checking,
            } });

            try application.properties_set(view.headline_label, &class_display);

            try spacer_height(application, card, 4);
            try view.build_status_line(application, card);
            try spacer_height(application, card, 14);
            try view.build_actions(application, card);

            assert(application.tree.is_live(view.stop_button));
        }

        fn build_status_line(view: *Self, application: *Application, card: Widget) Error!void {
            assert(application.tree.is_live(card));

            const status_row = try application.add(card, .{ .box = .{
                .orientation = .horizontal,
                .spacing = 12,
                .margins = zero_margins,
            } });

            application.size_minimum_set(status_row, .{ .width = 0, .height = status_line_height });

            application.size_maximum_set(status_row, .{
                .width = widget_width_max,
                .height = status_line_height,
            });

            view.detail_label = try application.add(status_row, .{ .label = .{ .text = "" } });

            application.stretch_set(view.detail_label, 1);

            application.size_policies_set(view.detail_label, .{
                .horizontal = .ignored,
                .vertical = .preferred,
            });

            try application.properties_set(view.detail_label, &class_caption_md);

            view.sign_in_button = try application.add(status_row, .{ .button = .{
                .text = "Sign in",
                .variant = .filled,
                .size = .small,
            } });

            try application.name_set(view.sign_in_button, "sign-in");
            application.visibility_set(view.sign_in_button, .hidden);

            assert(application.tree.is_live(view.sign_in_button));
        }

        fn build_actions(view: *Self, application: *Application, card: Widget) Error!void {
            assert(application.tree.is_live(card));

            const row = try application.add(card, .{ .box = .{
                .orientation = .horizontal,
                .spacing = 10,
                .margins = zero_margins,
            } });

            view.toggle_button = try application.add(row, .{ .button = .{
                .text = "Connect",
                .variant = .filled,
                .size = .medium,
            } });

            try application.name_set(view.toggle_button, "toggle");
            application.stretch_set(view.toggle_button, 1);

            application.size_policies_set(view.toggle_button, .{
                .horizontal = .ignored,
                .vertical = .fixed,
            });

            view.stop_button = try application.add(row, .{ .button = .{
                .text = "Stop service",
                .variant = .tonal,
                .size = .medium,
            } });

            try application.name_set(view.stop_button, "stop");
            application.stretch_set(view.stop_button, 1);

            application.size_policies_set(view.stop_button, .{
                .horizontal = .ignored,
                .vertical = .fixed,
            });

            assert(application.tree.is_live(view.toggle_button));
        }

        fn build_accounts_section(
            view: *Self,
            application: *Application,
            parent: Widget,
        ) Error!void {
            assert(application.tree.is_live(parent));

            const header = try application.add(parent, .{ .box = .{
                .orientation = .horizontal,
                .spacing = 0,
                .margins = .{ .left = 2, .top = 28, .right = 0, .bottom = 10 },
            } });

            const title = try application.add(header, .{ .label = .{ .text = "Accounts" } });

            try application.properties_set(title, &class_section);

            view.accounts_card = try application.add(parent, .{ .card = .{
                .orientation = .vertical,
                .spacing = 0,
                .margins = zero_margins,
                .variant = .outlined,
            } });

            assert(application.tree.is_live(view.accounts_card));
        }

        fn build_resources_section(
            view: *Self,
            application: *Application,
            parent: Widget,
        ) Error!void {
            assert(application.tree.is_live(parent));

            const header = try application.add(parent, .{ .box = .{
                .orientation = .horizontal,
                .spacing = 8,
                .margins = .{ .left = 2, .top = 24, .right = 0, .bottom = 6 },
            } });

            const title = try application.add(header, .{ .label = .{ .text = "Resources" } });

            try application.properties_set(title, &class_section);

            _ = try application.add(header, .{ .spacer = .{ .stretch = 1 } });

            view.refresh_button = try application.add(header, .{ .button = .{
                .text = "Refresh",
                .variant = .text,
                .size = .small,
            } });

            try application.name_set(view.refresh_button, "refresh");

            view.resources_card = try application.add(parent, .{ .card = .{
                .orientation = .vertical,
                .spacing = 0,
                .margins = zero_margins,
                .variant = .outlined,
            } });

            assert(application.tree.is_live(view.resources_card));
        }

        fn build_preferences_section(
            view: *Self,
            application: *Application,
            parent: Widget,
        ) Error!void {
            assert(application.tree.is_live(parent));

            const header = try application.add(parent, .{ .box = .{
                .orientation = .horizontal,
                .spacing = 0,
                .margins = .{ .left = 2, .top = 28, .right = 0, .bottom = 10 },
            } });

            const title = try application.add(header, .{ .label = .{ .text = "Preferences" } });

            try application.properties_set(title, &class_section);

            const card = try application.add(parent, .{ .card = .{
                .orientation = .vertical,
                .spacing = 0,
                .margins = zero_margins,
                .variant = .outlined,
            } });

            view.autostart_switch = try build_preference_row(application, card, &.{
                .name = "autostart",
                .title = "Start at login",
            });

            _ = try application.add(card, .{ .separator = .{ .orientation = .horizontal } });

            view.dark_switch = try build_preference_row(application, card, &.{
                .name = "dark",
                .title = "Dark mode",
            });

            assert(application.tree.is_live(view.autostart_switch));
            assert(application.tree.is_live(view.dark_switch));
        }

        fn build_log_dialog(view: *Self, application: *Application) Error!void {
            assert(application.tree.is_live(view.window));

            view.log_dialog = try application.add(view.window, .{ .dialog = .{
                .title = "Service log",
                .width = 4096,
                .height = 4096,
                .orientation = .vertical,
                .spacing = 16,
                .margins = Margins.uniform(20),
            } });

            try view.build_log_header(application);

            const panel = try application.add(view.log_dialog, .{ .card = .{
                .orientation = .vertical,
                .spacing = 0,
                .margins = zero_margins,
                .variant = .outlined,
            } });

            application.stretch_set(panel, 1);

            const scroll = try application.add(panel, .{ .scroll_view = .{
                .horizontal_bar = .always_off,
                .vertical_bar = .as_needed,
                .widget_resizable = .resizable,
            } });

            application.stretch_set(scroll, 1);

            const inner = try application.add(scroll, .{ .box = .{
                .orientation = .vertical,
                .spacing = 0,
                .margins = Margins.uniform(12),
            } });

            view.log_label = try application.add(inner, .{ .label = .{
                .text = "",
                .wrap = .word,
            } });

            try application.properties_set(view.log_label, &class_entry);

            _ = try application.add(inner, .{ .spacer = .{ .stretch = 1 } });

            assert(application.tree.is_live(view.log_label));
        }

        fn build_log_header(view: *Self, application: *Application) Error!void {
            assert(application.tree.is_live(view.log_dialog));

            const header = try application.add(view.log_dialog, .{ .box = .{
                .orientation = .horizontal,
                .spacing = 4,
                .margins = zero_margins,
            } });

            const title = try application.add(header, .{ .label = .{ .text = "Service log" } });

            try application.properties_set(title, &class_brand);

            _ = try application.add(header, .{ .spacer = .{ .stretch = 1 } });

            view.log_refresh_button = try application.add(header, .{ .button = .{
                .text = "Refresh",
                .variant = .text,
                .size = .small,
            } });

            try application.name_set(view.log_refresh_button, "log-refresh");

            view.log_close_button = try application.add(header, .{ .button = .{
                .text = "Close",
                .variant = .text,
                .size = .small,
            } });

            try application.name_set(view.log_close_button, "log-close");

            assert(application.tree.is_live(view.log_close_button));
        }

        fn synchronize_header(
            view: *Self,
            application: *Application,
            snapshot: *const Snapshot,
        ) Error!void {
            if (!snapshot.observed) assert(snapshot.tone() == .busy);

            const title = headline(snapshot);
            const busy: Busy = if (snapshot.progress() == null) .idle else .busy;
            const tone = badge_tone(snapshot.tone());

            try application.text_set(view.badge, title);
            application.busy_set(view.badge, busy);
            application.tone_set(view.badge, tone);

            assert(application.busy_of(view.badge) == busy);
        }

        fn synchronize_message(
            view: *Self,
            application: *Application,
            message: *const Snapshot.Message,
        ) Error!void {
            assert(message.text.length <= Snapshot.message_bytes_max);

            if (message.text.length == 0) {
                view.message_cancel(application);
                application.visibility_set(view.message_bar, .hidden);
                view.message_generation = 0;

                return;
            }

            const text = message.text.slice();
            const is_information = message.kind == .information;

            const bar_classes = if (is_information)
                &class_banner_information
            else
                &class_banner_failure;

            try application.properties_set(view.message_bar, bar_classes);
            try application.properties_set(view.message_label, bar_classes);
            try application.properties_set(view.dismiss_button, bar_classes);
            try application.text_set(view.message_label, text);

            const tip = if (application.label_elided(view.message_label)) text else "";

            try application.tooltip_set(view.message_label, tip);
            application.visibility_set(view.message_bar, .visible);

            if (message.generation != view.message_generation) {
                view.message_cancel(application);
                try application.widget_opacity_set(view.message_bar, 1);
                view.message_generation = message.generation;

                if (is_information) {
                    view.message_timer = try application.timer_start(
                        message_duration_ns,
                        .one_shot,
                    );
                }
            }

            assert(view.message_generation == message.generation);
        }

        fn message_cancel(view: *Self, application: *Application) void {
            assert(application.tree.is_live(view.message_bar));

            if (view.message_timer) |timer| {
                application.timer_stop(timer);
                view.message_timer = null;
            }

            if (view.message_fade) |animation| {
                application.animation_stop(animation);
                view.message_fade = null;
            }

            assert(view.message_timer == null);
            assert(view.message_fade == null);
        }

        fn synchronize_connection(
            view: *Self,
            application: *Application,
            state: *const State,
        ) Error!void {
            const snapshot = state.snapshot;
            const idle = snapshot.pending == null;
            const title = headline(snapshot);
            const detail = describe(&view.detail_buffer, state);

            try application.text_set(view.headline_label, title);
            try application.text_set(view.detail_label, detail);

            const detail_tip = if (application.label_elided(view.detail_label)) detail else "";

            try application.tooltip_set(view.detail_label, detail_tip);

            const sign_in_visible = snapshot.needs_sign_in();

            application.visibility_set(
                view.sign_in_button,
                if (sign_in_visible) .visible else .hidden,
            );

            application.availability_set(
                view.sign_in_button,
                if (idle) .enabled else .disabled,
            );

            const progress = snapshot.progress();
            const toggle = Action.toggle(snapshot.status);
            const toggle_text = progress orelse toggle.label();
            const toggle_filled = progress != null or toggle == .connect;
            const toggle_variant: ButtonVariant = if (toggle_filled) .filled else .tonal;
            const toggleable = progress != null or idle;

            try application.text_set(view.toggle_button, toggle_text);
            application.button_variant_set(view.toggle_button, toggle_variant);
            application.busy_set(view.toggle_button, if (progress == null) .idle else .busy);

            application.availability_set(
                view.toggle_button,
                if (toggleable) .enabled else .disabled,
            );

            const stoppable = idle and snapshot.status.is_running();
            const stop_variant: ButtonVariant = if (snapshot.status == .online)
                .destructive
            else
                .tonal;

            application.button_variant_set(view.stop_button, stop_variant);

            application.availability_set(
                view.stop_button,
                if (stoppable) .enabled else .disabled,
            );

            assert(application.tree.is_live(view.toggle_button));
        }

        fn synchronize_accounts(
            view: *Self,
            application: *Application,
            snapshot: *const Snapshot,
        ) Error!void {
            assert(snapshot.accounts.length <= Snapshot.accounts_bytes_max);

            const key: AccountKey = .{
                .hash = std.hash.Wyhash.hash(0, snapshot.accounts.slice()),
                .observed = snapshot.accounts_observed,
                .pending = snapshot.pending != null,
            };

            if (view.account_key) |previous| {
                if (std.meta.eql(previous, key)) return;
            }

            view.account_key = key;
            view.clear_accounts(application);

            const accounts: Table = .init(snapshot.accounts.slice());
            const switchable = snapshot.pending == null and accounts.row_count() >= 2;

            var lines = accounts.lines();
            var drawn: u32 = 0;
            var rows: u32 = 0;

            for (0..lines.remaining) |_| {
                const line = lines.next() orelse break;

                if (line.kind == .header) continue;
                if (drawn == account_count_max) break;
                if (drawn > 0) try view.add_account_divider(application);

                switch (line.kind) {
                    .header => unreachable,
                    .note => try view.add_account_note(application, &line),
                    .row => {
                        try view.add_account_row(application, &line, rows, switchable);
                        rows += 1;
                    },
                }

                drawn += 1;
            }

            assert(rows <= drawn);
            assert(drawn <= account_count_max);

            if (drawn == 0) try view.add_account_empty(application, accounts_placeholder(snapshot));
        }

        fn clear_accounts(view: *Self, application: *Application) void {
            assert(view.account_children_count <= view.account_children.len);

            for (view.account_children[0..view.account_children_count]) |child| {
                application.remove(child);
            }

            view.account_children_count = 0;
            view.account_buttons = @splat(null);

            assert(view.account_children_count == 0);
        }

        fn add_account_divider(view: *Self, application: *Application) Error!void {
            assert(view.account_children_count < view.account_children.len);

            const rule = try application.add(view.accounts_card, .{
                .separator = .{ .orientation = .horizontal },
            });

            view.account_children[view.account_children_count] = rule;
            view.account_children_count += 1;

            assert(view.account_children_count <= view.account_children.len);
        }

        fn add_account_empty(view: *Self, application: *Application, text: []const u8) Error!void {
            assert(text.len > 0);
            assert(view.account_children_count < view.account_children.len);

            const row = try empty_row(application, view.accounts_card, text);

            view.account_children[view.account_children_count] = row;
            view.account_children_count += 1;
        }

        fn add_account_note(
            view: *Self,
            application: *Application,
            line: *const Table.Line,
        ) Error!void {
            assert(line.kind == .note);
            assert(view.account_children_count < view.account_children.len);

            const row = try note_row(application, view.accounts_card, line.text);

            view.account_children[view.account_children_count] = row;
            view.account_children_count += 1;
        }

        fn add_account_row(
            view: *Self,
            application: *Application,
            line: *const Table.Line,
            index: u32,
            switchable: bool,
        ) Error!void {
            assert(line.kind == .row);
            assert(index < account_count_max);

            const row = try application.add(view.accounts_card, .{ .box = .{
                .orientation = .horizontal,
                .spacing = 12,
                .margins = row_margins,
            } });

            view.account_children[view.account_children_count] = row;
            view.account_children_count += 1;

            const labels = try application.add(row, .{ .box = .{
                .orientation = .vertical,
                .spacing = 2,
                .margins = zero_margins,
            } });

            application.stretch_set(labels, 1);

            _ = try application.add(labels, .{ .label = .{ .text = line.cell(0) } });

            const network = try application.add(labels, .{ .label = .{ .text = line.cell(1) } });

            try application.properties_set(network, &class_caption);

            if (line.is_current()) {
                const current = try application.add(row, .{ .label = .{ .text = "Current" } });

                try application.name_set(current, "current");
                try application.properties_set(current, &class_caption);

                return;
            }

            if (!switchable) return;

            const switch_button = try application.add(row, .{ .button = .{
                .text = "Switch",
                .variant = .tonal,
                .size = .small,
            } });

            view.account_buttons[index] = switch_button;
        }

        fn synchronize_resources(
            view: *Self,
            application: *Application,
            snapshot: *const Snapshot,
        ) Error!void {
            const online = snapshot.observed and snapshot.status == .online;
            const refreshable = online and snapshot.pending == null;

            application.availability_set(
                view.refresh_button,
                if (refreshable) .enabled else .disabled,
            );

            const key: ResourceKey = .{
                .hash = std.hash.Wyhash.hash(0, snapshot.resources.slice()),
                .observed = snapshot.resources_observed,
                .online = snapshot.status == .online,
            };

            if (view.resource_key) |previous| {
                if (std.meta.eql(previous, key)) return;
            }

            view.resource_key = key;
            view.clear_resources(application);

            if (resources_placeholder(snapshot)) |placeholder| {
                try view.add_resource_empty(application, placeholder);

                return;
            }

            const resources: Table = .init(snapshot.resources.slice());

            var lines = resources.lines();
            var drawn: u32 = 0;

            for (0..lines.remaining) |_| {
                const line = lines.next() orelse break;

                if (line.kind == .header) continue;
                if (drawn == resource_count_max) break;
                if (drawn > 0) try view.add_resource_divider(application);

                try view.add_resource_row(application, &line, drawn);
                drawn += 1;
            }

            assert(drawn <= resource_count_max);

            if (drawn == 0) {
                try view.add_resource_empty(
                    application,
                    "No resources are shared with this account.",
                );
            }
        }

        fn clear_resources(view: *Self, application: *Application) void {
            assert(view.resource_children_count <= view.resource_children.len);

            for (view.resource_children[0..view.resource_children_count]) |child| {
                application.remove(child);
            }

            view.resource_children_count = 0;

            assert(view.resource_children_count == 0);
        }

        fn add_resource_divider(view: *Self, application: *Application) Error!void {
            assert(view.resource_children_count < view.resource_children.len);

            const rule = try application.add(view.resources_card, .{
                .separator = .{ .orientation = .horizontal },
            });

            view.resource_children[view.resource_children_count] = rule;
            view.resource_children_count += 1;
        }

        fn add_resource_empty(view: *Self, application: *Application, text: []const u8) Error!void {
            assert(text.len > 0);
            assert(view.resource_children_count < view.resource_children.len);

            const row = try empty_row(application, view.resources_card, text);

            view.resource_children[view.resource_children_count] = row;
            view.resource_children_count += 1;
        }

        fn add_resource_row(
            view: *Self,
            application: *Application,
            line: *const Table.Line,
            index: u32,
        ) Error!void {
            assert(line.kind != .header);
            assert(index < resource_count_max);

            if (line.kind == .note) {
                const row = try note_row(application, view.resources_card, line.text);

                view.resource_children[view.resource_children_count] = row;
                view.resource_children_count += 1;

                return;
            }

            const row = try application.add(view.resources_card, .{ .box = .{
                .orientation = .vertical,
                .spacing = 2,
                .margins = row_margins,
            } });

            view.resource_children[view.resource_children_count] = row;
            view.resource_children_count += 1;

            _ = try application.add(row, .{ .label = .{ .text = line.cell(0) } });

            const detail = join_details(&view.resource_details[index], line);
            const caption = try application.add(row, .{ .label = .{ .text = detail } });

            try application.properties_set(caption, &class_caption);
        }

        fn synchronize_preferences(view: *Self, application: *Application, autostart: bool) void {
            assert(application.tree.is_live(view.autostart_switch));
            assert(application.tree.is_live(view.dark_switch));

            const dark = application.color_scheme_of() == .dark;

            application.check_state_set(
                view.autostart_switch,
                if (autostart) .checked else .unchecked,
            );

            application.check_state_set(
                view.dark_switch,
                if (dark) .checked else .unchecked,
            );
        }

        fn synchronize_log(view: *Self, application: *Application, state: *const State) Error!void {
            assert(application.tree.is_live(view.log_dialog));

            if (state.log_open != view.log_open) {
                view.log_open = state.log_open;

                if (state.log_open) {
                    application.popover_open(view.log_dialog);
                } else {
                    application.popover_close(view.log_dialog);
                }
            }

            if (!state.log_open) return;

            const reading = state.snapshot.log.reading();
            const entries = state.snapshot.log.text.slice();
            const has_entries = entries.len > 0;

            application.busy_set(view.log_refresh_button, if (reading) .busy else .idle);

            const shown = if (has_entries)
                entries
            else if (reading)
                "Reading the log\u{2026}"
            else
                "The Twingate service has not logged anything.";

            const hash = log_text_hash(has_entries, shown);

            if (view.log_hash == hash) return;

            const classes = if (has_entries) &class_entry else &class_caption;

            try application.properties_set(view.log_label, classes);
            try application.text_set(view.log_label, shown);
            view.log_hash = hash;
        }

        fn handle_click(view: *const Self, target: Widget, state: *const State) ?Choice {
            assert(state.snapshot.message.text.length <= Snapshot.message_bytes_max);

            if (target == view.log_close_button) return .{ .log = false };

            if (target == view.log_refresh_button) {
                if (state.snapshot.log.reading()) return null;

                return .{ .log = true };
            }

            if (view.log_open) return null;

            if (target == view.dismiss_button) {
                if (state.snapshot.message.text.length == 0) return null;

                return .{ .dismiss = state.snapshot.message.generation };
            }

            if (target == view.log_open_button) return .{ .log = true };
            if (target == view.sign_in_button) return .sign_in;
            if (target == view.refresh_button) return .{ .act = .refresh };

            if (target == view.toggle_button) {
                const busy = state.snapshot.pending != null or state.snapshot.progress() != null;

                if (busy) return null;

                return .{ .act = Action.toggle(state.snapshot.status) };
            }

            if (target == view.stop_button) {
                if (state.snapshot.pending != null) return null;

                return .{ .act = .stop };
            }

            for (view.account_buttons, 0..) |button, index| {
                if (button == target) return .{ .switch_account = @intCast(index) };
            }

            return null;
        }

        fn handle_toggle(
            view: *const Self,
            application: *const Application,
            toggle: Event.Toggle,
            state: *const State,
        ) ?Choice {
            assert(application.tree.is_live(toggle.widget));
            assert(@backingInt(toggle.state) <= @backingInt(ghost.CheckState.checked));
            assert(application.tree.is_live(view.autostart_switch));
            assert(application.tree.is_live(view.dark_switch));

            if (view.log_open) return null;

            if (toggle.widget == view.autostart_switch) {
                const enabled = toggle.state == .checked;

                if (enabled == state.autostart) return null;

                return .{ .autostart = enabled };
            }

            if (toggle.widget == view.dark_switch) {
                const scheme: Scheme = if (toggle.state == .checked) .dark else .light;
                const active = theme.scheme_of(application.color_scheme_of());

                if (scheme == active) return null;

                return .{ .scheme = scheme };
            }

            return null;
        }

        fn handle_dismiss(view: *Self, target: Widget) ?Choice {
            assert(view.window != view.log_dialog);

            if (target != view.log_dialog) return null;
            if (!view.log_open) return null;

            view.log_open = false;

            return .{ .log = false };
        }

        fn handle_timer(view: *Self, application: *Application, timer: Timer) ?Choice {
            assert(application.tree.is_live(view.message_bar));

            const active = view.message_timer orelse return null;

            if (timer != active) return null;

            view.message_timer = null;

            view.message_fade = application.animation_start(.{
                .property = .{ .opacity = view.message_bar },
                .start_float = 1,
                .end_float = 0,
                .duration = message_fade_ns,
                .easing = .linear,
            }) catch return .{ .dismiss = view.message_generation };

            return null;
        }

        fn handle_animation(view: *Self, animation: Animation) ?Choice {
            assert(view.message_generation <= std.math.maxInt(u64));

            const active = view.message_fade orelse return null;

            if (animation != active) return null;

            view.message_fade = null;

            if (view.message_generation == 0) return null;

            return .{ .dismiss = view.message_generation };
        }

        fn build_preference_row(
            application: *Application,
            card: Widget,
            preference: *const Preference,
        ) Error!Widget {
            assert(application.tree.is_live(card));
            assert(preference.title.len > 0);
            assert(preference.name.len > 0);

            const row = try application.add(card, .{ .box = .{
                .orientation = .horizontal,
                .spacing = 12,
                .margins = row_margins,
            } });

            const caption = try application.add(row, .{ .label = .{ .text = preference.title } });

            application.stretch_set(caption, 1);

            const toggle = try application.add(row, .{ .toggle_switch = .{} });

            try application.name_set(toggle, preference.name);
            try application.label_target_set(caption, toggle);

            return toggle;
        }

        fn empty_row(application: *Application, parent: Widget, text: []const u8) Error!Widget {
            assert(application.tree.is_live(parent));
            assert(text.len > 0);

            const row = try application.add(parent, .{ .box = .{
                .orientation = .horizontal,
                .spacing = 0,
                .margins = row_margins,
            } });

            application.size_minimum_set(row, .{ .width = 0, .height = 60 });

            const caption = try application.add(row, .{ .label = .{ .text = text } });

            application.stretch_set(caption, 1);
            try application.properties_set(caption, &class_caption_md);

            return row;
        }

        fn note_row(application: *Application, parent: Widget, text: []const u8) Error!Widget {
            assert(application.tree.is_live(parent));
            assert(text.len > 0);

            const row = try application.add(parent, .{ .box = .{
                .orientation = .vertical,
                .spacing = 0,
                .margins = row_margins,
            } });

            const caption = try application.add(row, .{ .label = .{
                .text = text,
                .wrap = .word,
            } });

            try application.properties_set(caption, &class_caption);

            return row;
        }

        fn spacer_height(application: *Application, parent: Widget, height: i32) Error!void {
            assert(application.tree.is_live(parent));
            assert(height > 0);

            const gap = try application.add(parent, .{ .spacer = .{ .stretch = 0 } });

            application.size_minimum_set(gap, .{ .width = 0, .height = height });
            application.size_maximum_set(gap, .{ .width = widget_width_max, .height = height });
        }
    };
}

fn accounts_placeholder(snapshot: *const Snapshot) []const u8 {
    assert(snapshot.accounts.length <= Snapshot.accounts_bytes_max);

    if (snapshot.accounts_observed) return "No accounts yet.";

    assert(snapshot.accounts.length == 0);

    return "Reading the accounts\u{2026}";
}

fn badge_tone(tone: Status.Tone) Tone {
    assert(@backingInt(tone) <= @backingInt(Status.Tone.unknown));

    const result: Tone = switch (tone) {
        .busy => .warning,
        .connected => .success,
        .idle, .unknown => .neutral,
    };

    assert(@backingInt(result) <= @backingInt(Tone.critical));

    return result;
}

fn connected_detail(buffer: *[describe_bytes_max]u8, seconds: u64) []const u8 {
    assert(seconds <= Elapsed.seconds_max);

    const elapsed: Elapsed = .{ .seconds = seconds };

    var writer: std.Io.Writer = .fixed(buffer);

    writer.print(connected_prefix ++ "{f}.", .{elapsed}) catch |err| switch (err) {
        error.WriteFailed => unreachable,
    };

    const result = writer.buffered();

    assert(std.mem.startsWith(u8, result, connected_prefix));
    assert(std.mem.endsWith(u8, result, "."));

    return result;
}

fn describe(buffer: *[describe_bytes_max]u8, state: *const State) []const u8 {
    const snapshot = state.snapshot;

    if (snapshot.activity()) |action| return pending_detail(action, snapshot.accepted);
    if (!snapshot.observed) return "Reading the state of the Twingate service.";

    const result = switch (snapshot.status) {
        .authenticating => sign_in_detail(snapshot),
        .connecting, .starting => "Twingate is bringing the tunnel up.",
        .offline => "The service is running, but the tunnel is down.",
        .online => online_detail(buffer, state),
        .stopped => "The Twingate service is not running.",
        .stopping => "Twingate is shutting the service down.",
        .unknown => unknown_detail(snapshot),
    };

    assert(result.len > 0);

    return result;
}

fn headline(snapshot: *const Snapshot) []const u8 {
    if (!snapshot.observed) assert(snapshot.status == .unknown);

    if (snapshot.progress()) |progress| return progress;
    if (!snapshot.observed) return headline_checking;

    return snapshot.label();
}

fn join_details(buffer: *[detail_bytes_max]u8, line: *const Table.Line) []const u8 {
    assert(line.kind == .row);

    var writer: std.Io.Writer = .fixed(buffer);
    var cells = std.mem.splitScalar(u8, line.text, '\t');
    var position: u32 = 0;

    _ = cells.next();

    while (cells.next()) |raw| : (position += 1) {
        assert(position < line.text.len);

        const value = std.mem.trim(u8, raw, " ");

        if (value.len == 0) continue;

        part_write(&writer, value) catch |err| switch (err) {
            error.WriteFailed => break,
        };
    }

    return writer.buffered();
}

fn log_text_hash(has_entries: bool, content: []const u8) u64 {
    assert(content.len > 0);
    assert(content.len <= ghost.limits.text_bytes_max);

    return std.hash.Wyhash.hash(@intFromBool(has_entries), content);
}

fn online_detail(buffer: *[describe_bytes_max]u8, state: *const State) []const u8 {
    assert(state.snapshot.status == .online);

    if (state.snapshot.needs_sign_in()) return "Some resources are waiting for you to sign in.";

    const seconds = state.connected_seconds orelse return "Private resources are reachable.";

    return connected_detail(buffer, seconds);
}

fn part_write(writer: *std.Io.Writer, part: []const u8) std.Io.Writer.Error!void {
    assert(part.len > 0);

    if (writer.end > 0) try writer.writeAll(" \u{00b7} ");

    try writer.writeAll(part);
}

fn pending_detail(action: Action, accepted: bool) []const u8 {
    assert(@backingInt(action) <= @backingInt(Action.switch_account));

    const detail = switch (action) {
        .connect => if (accepted)
            "Twingate is bringing the tunnel up."
        else
            "Approve the system prompt to connect.",
        .disconnect => "Closing the tunnel.",
        .refresh => "Reading the accounts and resources again.",
        .sign_in => "Opening the sign-in page in the browser.",
        .stop => if (accepted)
            "Twingate is shutting the service down."
        else
            "Approve the system prompt to stop the service.",
        .switch_account => "Approve the system prompt to switch accounts.",
    };

    assert(detail.len > 0);
    assert(std.mem.endsWith(u8, detail, "."));

    return detail;
}

fn resources_placeholder(snapshot: *const Snapshot) ?[]const u8 {
    if (!snapshot.resources_observed) assert(snapshot.resources.length == 0);

    if (snapshot.status != .online) return "No resources while disconnected.";
    if (!snapshot.resources_observed) return "Reading the resources you can reach\u{2026}";

    return null;
}

fn sign_in_detail(snapshot: *const Snapshot) []const u8 {
    assert(snapshot.observed);
    assert(snapshot.status == .authenticating);

    if (snapshot.sign_in_url() != null) return "Twingate is waiting for you to sign in.";

    return "Twingate is signing in.";
}

fn unknown_detail(snapshot: *const Snapshot) []const u8 {
    assert(snapshot.observed);
    assert(snapshot.status == .unknown);

    const detail = snapshot.detail.slice();

    if (detail.len == 0) return "Twingate reported a state Solopass does not recognise.";

    return detail;
}

const testing = std.testing;

const red_margin: u8 = 96;
const snapshot_height: u32 = 760;
const snapshot_width: u32 = 560;

const test_capacity: ghost.Capacity = .{
    .width_max = snapshot_width,
    .height_max = snapshot_height,
    .widgets_max = 512,
    .windows_max = 2,
};

const TestHarness = ghost.HarnessType(test_capacity);
const TestView = ViewType(TestHarness.Application);

const message_dismissed = "The password prompt was dismissed.";

const account_one =
    "EMAIL                  \tNETWORK   \tNETWORK URL\n" ++
    "avery.quinn@example.com\tExampleNet\texamplenet.twingate.com\n";

const account_two = account_one ++ "brayden@example.com\tExample\texample.twingate.com\n";

const account_marked =
    "EMAIL                  \tNETWORK      \tNETWORK URL               \t\n" ++
    "avery.quinn@example.com\tExampleNet   \texamplenet.twingate.com   \t\n" ++
    "tester@example.com     \tSolopass Test\tsolopass-test.twingate.com\t*\n";

const journal_entries =
    "[2026-11-08T13:55:56.218519-0600] [INFO] [client] [382705] Connected to the network\n" ++
    "[2026-11-08T13:55:51.104112-0600] [INFO] [client] [382705] Resources updated\n" ++
    "[2026-11-08T13:55:50.913020-0600] [WARNING] [client] [382705] cryptsetup: Device " ++
    "nvme2n1p2 not found\n" ++
    "[2026-11-08T13:55:48.002318-0600] [INFO] [client] [382705] Authenticating\n" ++
    "[2026-11-08T13:55:47.551906-0600] [INFO] [client] [382705] Starting the client\n";

const resource_list =
    "NAME\tADDRESS\tALIAS\n" ++
    "Wiki\twiki.internal\twiki.corp\n" ++
    "Grafana\t10.0.4.12\t\n" ++
    "Build cache\t*.cache.internal\t\n";

const Held = struct {
    autostart_top: i32,
    badge_left: i32,
    toggle_top: i32,
};

const Stage = struct {
    choice: ?Choice,
    font_storage: theme.FontStorage,
    harness: TestHarness,
    snapshot: Snapshot,
    state: State,
    view: TestView,
    window: Widget,

    fn create(scheme: Scheme) !*Stage {
        const stage = try testing.allocator.create(Stage);
        errdefer testing.allocator.destroy(stage);

        const fonts = theme.fonts_load(testing.io, &stage.font_storage);

        try stage.harness.init(.{
            .font = fonts.regular,
            .font_faces = fonts.faces,
            .color_scheme = theme.color_scheme_of(scheme),
            .palette = theme.palette_overrides,
        });

        errdefer stage.harness.deinit();

        stage.window = try stage.harness.application.window_open(.{
            .title = "Solopass",
            .application = "solopass",
            .width = snapshot_width,
            .height = snapshot_height,
            .orientation = .vertical,
            .margins = window_margins,
            .spacing = 0,
        });

        try stage.view.init(&stage.harness.application, stage.window);
        stage.choice = null;
        stage.prepare(.offline, account_one);

        return stage;
    }

    fn destroy(stage: *Stage) void {
        assert(stage.harness.application.tree.is_live(stage.window));

        stage.harness.deinit();
        testing.allocator.destroy(stage);
    }

    fn prepare(stage: *Stage, status: Status, accounts: []const u8) void {
        assert(accounts.len <= Snapshot.accounts_bytes_max);

        stage.choice = null;
        stage.snapshot = .initial;
        stage.snapshot.observed = true;
        stage.snapshot.status = status;
        stage.snapshot.accounts.set(accounts);
        stage.snapshot.accounts_observed = true;
        stage.snapshot.resources_observed = status == .online;

        stage.state = .{
            .autostart = false,
            .connected_seconds = null,
            .log_open = false,
            .snapshot = &stage.snapshot,
        };
    }

    fn synchronize(stage: *Stage) !void {
        assert(stage.state.snapshot == &stage.snapshot);

        try stage.view.synchronize(&stage.harness.application, &stage.state);
        try stage.harness.settle();
        stage.drain();
    }

    fn drain(stage: *Stage) void {
        assert(stage.harness.log_count <= stage.harness.log.len);

        for (stage.harness.events()) |event| {
            if (stage.view.handle(&stage.harness.application, event, &stage.state)) |picked| {
                stage.choice = picked;

                switch (picked) {
                    .dismiss => |generation| stage.dismiss(generation),
                    else => {},
                }
            }
        }
    }

    fn dismiss(stage: *Stage, generation: u64) void {
        const message = &stage.snapshot.message;

        assert(generation > 0);
        assert(generation <= message.generation);

        if (message.generation == generation) message.text = .empty;
    }

    fn message_set(stage: *Stage, kind: Snapshot.Message.Kind, text: []const u8) void {
        assert(text.len > 0);
        assert(text.len <= Snapshot.message_bytes_max);

        const message = &stage.snapshot.message;

        message.generation += 1;
        message.kind = kind;
        message.text.set(text);
    }

    fn click_widget(stage: *Stage, target: Widget) !void {
        assert(stage.harness.application.tree.is_live(target));

        try stage.synchronize();

        const application = &stage.harness.application;
        const rect = application.rect_of(target);
        const point = rect.centered(.{ .width = 0, .height = 0 }).position();
        const slot = application.nodes[application.tree.slot(target)].window;

        stage.harness.application.platform.inject(.{ .pointer_motion = .{
            .window = slot,
            .position = point,
            .modifiers = .none,
        } });

        stage.harness.application.platform.inject(.{ .pointer_button = .{
            .window = slot,
            .position = point,
            .button = .left,
            .action = .press,
            .modifiers = .none,
        } });

        stage.harness.application.platform.inject(.{ .pointer_button = .{
            .window = slot,
            .position = point,
            .button = .left,
            .action = .release,
            .modifiers = .none,
        } });

        try stage.harness.settle();
        stage.drain();
    }

    fn key_escape(stage: *Stage) !void {
        assert(stage.harness.application.tree.is_live(stage.window));

        const application = &stage.harness.application;
        const slot = application.nodes[application.tree.slot(stage.window)].window;

        stage.harness.application.platform.inject(.{ .key = .{
            .window = slot,
            .key = .escape,
            .action = .press,
            .modifiers = .none,
            .text = undefined,
            .text_length = 0,
        } });

        stage.harness.application.platform.inject(.{ .key = .{
            .window = slot,
            .key = .escape,
            .action = .release,
            .modifiers = .none,
            .text = undefined,
            .text_length = 0,
        } });

        try stage.harness.settle();
        stage.drain();
    }

    fn advance_ms(stage: *Stage, milliseconds: u64) !void {
        assert(milliseconds > 0);

        stage.harness.application.platform.advance(milliseconds * std.time.ns_per_ms);
        try stage.harness.settle();
        stage.drain();
    }

    fn held_of(stage: *Stage) Held {
        const application = &stage.harness.application;

        const held: Held = .{
            .autostart_top = application.rect_of(stage.view.autostart_switch).row,
            .badge_left = application.rect_of(stage.view.badge).column,
            .toggle_top = application.rect_of(stage.view.toggle_button).row,
        };

        assert(held.autostart_top > held.toggle_top);

        return held;
    }

    fn expect_held(stage: *Stage, held: *const Held) !void {
        try stage.synchronize();

        const application = &stage.harness.application;

        try testing.expectEqual(held.toggle_top, application.rect_of(stage.view.toggle_button).row);

        try testing.expectEqual(
            held.autostart_top,
            application.rect_of(stage.view.autostart_switch).row,
        );

        try testing.expectEqual(held.badge_left, application.rect_of(stage.view.badge).column);
    }

    fn color_at(stage: *const Stage, point: ghost.Point) ghost.Color {
        assert(point.column >= 0);
        assert(point.row >= 0);

        const application = &stage.harness.application;
        const slot = application.nodes[application.tree.slot(stage.window)].window;
        const extent = application.renderer.base.windows[slot].extent;
        const column: u32 = @intCast(point.column);
        const row: u32 = @intCast(point.row);

        assert(column < extent.width);
        assert(row < extent.height);

        const pixels = application.renderer.pixels_of(slot);

        return @bitCast(pixels[@as(usize, row) * extent.width + column]);
    }

    fn window_background(stage: *const Stage) ?ghost.Color {
        assert(stage.harness.application.tree.is_live(stage.window));

        const application = &stage.harness.application;
        const slot = application.nodes[application.tree.slot(stage.window)].window;
        const window = &application.platform.windows[slot];

        assert(window.state == .open);

        return window.background;
    }

    fn save_snapshot(stage: *Stage, name: []const u8) !void {
        assert(name.len > 0);

        if (!snapshot_options.enabled) return;

        const io = testing.io;
        const application = &stage.harness.application;
        const slot = application.nodes[application.tree.slot(stage.window)].window;
        const extent = application.renderer.base.windows[slot].extent;
        const pixels = application.renderer.pixels_of(slot);

        assert(@as(usize, extent.width) * extent.height == pixels.len);

        const shown = stage.harness.snapshot.pixels[0..pixels.len];

        @memcpy(shown, pixels);

        const image = ghost.Image.init(shown, .{
            .width = extent.width,
            .height = extent.height,
        });

        const encoded = try ghost.png.encode(
            &image,
            &stage.harness.snapshot.encode,
            &stage.harness.snapshot.bytes,
        );

        var path_buffer: [1024]u8 = undefined;

        const path = try std.mem.print(
            &path_buffer,
            "{s}/{s}",
            .{ snapshot_options.directory, name },
        );

        try std.Io.Dir.cwd().createDirPath(io, snapshot_options.directory);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = encoded });
    }
};

fn reads_red(color: ghost.Color) bool {
    assert(color.alpha == 255);

    if (color.red -| color.green < red_margin) return false;

    return color.red -| color.blue >= red_margin;
}

test ViewType {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    try stage.click_widget(stage.view.toggle_button);

    try testing.expectEqual(@as(?Choice, .{ .act = .connect }), stage.choice);
}

test "the primary button connects while the service is stopped" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.stopped, account_one);

    try stage.synchronize();
    try stage.save_snapshot("stopped.png");
    try stage.click_widget(stage.view.toggle_button);

    try testing.expectEqual(Choice{ .act = .connect }, stage.choice.?);
    try testing.expect(!stage.harness.application.is_shown(stage.view.sign_in_button));
}

test "the primary button connects while the tunnel is down" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.offline, account_one);

    try stage.synchronize();
    try stage.save_snapshot("disconnected.png");
    try stage.click_widget(stage.view.toggle_button);

    try testing.expectEqual(Choice{ .act = .connect }, stage.choice.?);
    try testing.expect(!stage.harness.application.is_shown(stage.view.sign_in_button));
}

test "a connected session disconnects and lists its resources" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.online, account_one);
    stage.snapshot.resources.set(resource_list);
    stage.state.connected_seconds = 2 * 3600 + 14 * 60;
    stage.state.autostart = true;

    try stage.synchronize();
    try stage.save_snapshot("connected.png");
    try stage.click_widget(stage.view.toggle_button);

    try testing.expectEqual(Choice{ .act = .disconnect }, stage.choice.?);

    stage.choice = null;

    try stage.click_widget(stage.view.refresh_button);

    try testing.expectEqual(Choice{ .act = .refresh }, stage.choice.?);
}

test "each of two accounts offers a switch" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.offline, account_two);

    try stage.synchronize();
    try stage.save_snapshot("accounts.png");

    try testing.expect(stage.view.account_buttons[0] != null);
    try testing.expect(stage.view.account_buttons[1] != null);
    try testing.expect(stage.view.account_buttons[2] == null);

    try stage.click_widget(stage.view.account_buttons[1].?);

    try testing.expectEqual(Choice{ .switch_account = 1 }, stage.choice.?);
}

test "the account in use reads as current and offers no switch" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.offline, account_marked);

    try stage.synchronize();
    try stage.save_snapshot("current.png");

    try testing.expect(stage.view.account_buttons[0] != null);
    try testing.expect(stage.view.account_buttons[1] == null);

    try stage.click_widget(stage.view.account_buttons[0].?);

    try testing.expectEqual(Choice{ .switch_account = 0 }, stage.choice.?);
}

test "a failure sits in the slot under the header, moves nothing, and stays until dismissed" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.offline, account_one);

    try stage.synchronize();

    const held = stage.held_of();

    stage.message_set(.failure, message_dismissed);

    try stage.expect_held(&held);
    try stage.save_snapshot("failure.png");

    const application = &stage.harness.application;
    const slot_rect = application.rect_of(stage.view.message_slot);
    const bar_rect = application.rect_of(stage.view.message_bar);
    const badge_rect = application.rect_of(stage.view.badge);

    try testing.expect(application.is_shown(stage.view.message_bar));
    try testing.expect(slot_rect.row > badge_rect.bottom());
    try testing.expectEqual(slot_rect.row, bar_rect.row);
    try testing.expectEqual(message_height, bar_rect.height);

    try stage.advance_ms(3000);
    try testing.expect(application.is_shown(stage.view.message_bar));

    const generation = stage.snapshot.message.generation;

    try stage.click_widget(stage.view.dismiss_button);

    try testing.expectEqual(@as(?Choice, .{ .dismiss = generation }), stage.choice);

    try stage.synchronize();
    try testing.expect(!application.is_shown(stage.view.message_bar));
    try stage.expect_held(&held);
}

test "an information message leaves by itself, and one raised while it fades shows in full" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.online, account_one);
    stage.message_set(.information, "Switched account.");

    try stage.synchronize();
    try stage.save_snapshot("information.png");
    try testing.expect(stage.harness.application.is_shown(stage.view.message_bar));

    try stage.advance_ms(2600);
    try testing.expect(stage.view.message_fade != null);

    stage.message_set(.information, "Switched account.");

    try stage.synchronize();
    try testing.expect(stage.view.message_fade == null);
    try testing.expect(stage.harness.application.is_shown(stage.view.message_bar));

    try stage.advance_ms(2600);
    try stage.advance_ms(500);
    try stage.synchronize();

    try testing.expect(!stage.harness.application.is_shown(stage.view.message_bar));
    try testing.expectEqual(@as(u32, 0), stage.snapshot.message.text.length);
}

test "the login switch asks for the opposite value" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.offline, account_one);

    try stage.click_widget(stage.view.autostart_switch);

    try testing.expectEqual(Choice{ .autostart = true }, stage.choice.?);

    stage.choice = null;
    stage.state.autostart = true;

    try stage.click_widget(stage.view.autostart_switch);

    try testing.expectEqual(Choice{ .autostart = false }, stage.choice.?);
}

test "the dark mode switch asks for the scheme the window is not in" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.offline, account_one);

    try stage.click_widget(stage.view.dark_switch);

    try testing.expectEqual(Choice{ .scheme = .light }, stage.choice.?);

    stage.choice = null;
    try stage.harness.application.color_scheme_set(.light);

    try stage.click_widget(stage.view.dark_switch);

    try testing.expectEqual(Choice{ .scheme = .dark }, stage.choice.?);
}

test "each action is inert while a command runs" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.offline, account_two);
    stage.snapshot.pending = .connect;

    try stage.synchronize();
    try stage.save_snapshot("pending.png");
    try stage.click_widget(stage.view.toggle_button);
    try stage.click_widget(stage.view.stop_button);

    try testing.expectEqual(@as(?Choice, null), stage.choice);
    try testing.expect(stage.view.account_buttons[0] == null);
    try testing.expect(stage.view.account_buttons[1] == null);
}

test "a privileged action asks for its prompt only until Twingate accepts it" {
    const prompt = "system prompt";

    for ([_]Action{ .connect, .stop }) |action| {
        try testing.expect(std.mem.find(u8, pending_detail(action, false), prompt) != null);
        try testing.expect(std.mem.find(u8, pending_detail(action, true), prompt) == null);
    }

    try testing.expect(std.mem.find(u8, pending_detail(.disconnect, false), prompt) == null);
    try testing.expect(std.mem.find(u8, pending_detail(.disconnect, true), prompt) == null);
}

test "a tunnel on its way up keeps the toggle busy and the service stoppable" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.connecting, account_two);

    try stage.synchronize();
    try stage.save_snapshot("connecting.png");
    try stage.click_widget(stage.view.toggle_button);

    try testing.expectEqual(@as(?Choice, null), stage.choice);

    try stage.click_widget(stage.view.stop_button);

    try testing.expectEqual(@as(?Choice, .{ .act = .stop }), stage.choice);
}

test "a sign-in offers its page on the status line and moves nothing" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.authenticating, account_one);

    try stage.synchronize();
    try testing.expect(!stage.harness.application.is_shown(stage.view.sign_in_button));

    const held = stage.held_of();

    stage.snapshot.detail.set("https://login.example.com/authorize?state=abc");

    try stage.expect_held(&held);
    try stage.save_snapshot("signing-in.png");
    try stage.click_widget(stage.view.sign_in_button);

    try testing.expectEqual(@as(?Choice, .sign_in), stage.choice);

    stage.choice = null;
    stage.snapshot.detail.set("");

    try stage.expect_held(&held);
    try testing.expect(!stage.harness.application.is_shown(stage.view.sign_in_button));

    try stage.click_widget(stage.view.toggle_button);

    try testing.expectEqual(@as(?Choice, .{ .act = .disconnect }), stage.choice);
}

test "a resource sign-in offers its page while the tunnel stays up" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.online, account_one);
    stage.snapshot.detail.set("https://login.example.com/authorize?state=abc");

    var buffer: [describe_bytes_max]u8 = undefined;

    const detail = describe(&buffer, &stage.state);

    try testing.expectEqualStrings("Some resources are waiting for you to sign in.", detail);
    try testing.expectEqualStrings("Signing in", headline(&stage.snapshot));
    try testing.expectEqual(Status.Tone.busy, stage.snapshot.tone());

    try stage.synchronize();
    try stage.save_snapshot("resource-sign-in.png");
    try stage.click_widget(stage.view.sign_in_button);

    try testing.expectEqual(@as(?Choice, .sign_in), stage.choice);

    stage.choice = null;

    try stage.click_widget(stage.view.toggle_button);

    try testing.expectEqual(@as(?Choice, .{ .act = .disconnect }), stage.choice);
}

test "a tunnel whose resources still owe a sign-in offers one without a page" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.online, account_one);
    stage.snapshot.locked = true;

    try testing.expectEqualStrings("Sign-in needed", headline(&stage.snapshot));

    try stage.click_widget(stage.view.sign_in_button);

    try testing.expectEqual(@as(?Choice, .sign_in), stage.choice);
}

test "the service log opens from the connection card and closes on its link or escape" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.online, account_one);

    try stage.click_widget(stage.view.log_open_button);

    try testing.expectEqual(@as(?Choice, .{ .log = true }), stage.choice);

    stage.choice = null;
    stage.snapshot.log.requested = 1;
    stage.snapshot.log.served = 1;
    stage.snapshot.log.text.set(journal_entries);
    stage.state.log_open = true;

    try stage.synchronize();
    try stage.advance_ms(400);
    try stage.save_snapshot("log.png");
    try stage.click_widget(stage.view.log_refresh_button);

    try testing.expectEqual(@as(?Choice, .{ .log = true }), stage.choice);

    stage.choice = null;

    try stage.click_widget(stage.view.log_close_button);

    try testing.expectEqual(@as(?Choice, .{ .log = false }), stage.choice);

    stage.choice = null;

    try stage.key_escape();

    try testing.expectEqual(@as(?Choice, .{ .log = false }), stage.choice);
}

test "the page under the service log takes no clicks" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.offline, account_two);
    stage.state.log_open = true;

    try stage.synchronize();
    try stage.advance_ms(400);
    try stage.click_widget(stage.view.toggle_button);
    try stage.click_widget(stage.view.autostart_switch);

    try testing.expectEqual(@as(?Choice, null), stage.choice);
    try testing.expect(stage.harness.application.popover_is_open(stage.view.log_dialog));
}

test "a log read in flight keeps refresh busy until it is served" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    stage.prepare(.offline, account_one);
    stage.snapshot.log.requested = 1;
    stage.state.log_open = true;

    try stage.synchronize();
    try stage.advance_ms(400);
    try stage.save_snapshot("log-reading.png");
    try stage.click_widget(stage.view.log_refresh_button);

    try testing.expectEqual(@as(?Choice, null), stage.choice);

    stage.snapshot.log.served = 1;

    try stage.click_widget(stage.view.log_refresh_button);

    try testing.expectEqual(@as(?Choice, .{ .log = true }), stage.choice);
}

test "a connected session in light mode disconnects from its card" {
    const stage = try Stage.create(.light);
    defer stage.destroy();

    stage.prepare(.online, account_two);
    stage.snapshot.resources.set(resource_list);
    stage.state.connected_seconds = 2 * 3600 + 14 * 60;
    stage.state.autostart = true;

    try stage.synchronize();
    try stage.save_snapshot("connected-light.png");
    try stage.click_widget(stage.view.toggle_button);

    try testing.expectEqual(Choice{ .act = .disconnect }, stage.choice.?);
}

test "a failure banner and the service log in light mode answer their links" {
    const stage = try Stage.create(.light);
    defer stage.destroy();

    stage.prepare(.offline, account_marked);
    stage.message_set(.failure, message_dismissed);

    try stage.synchronize();
    try stage.save_snapshot("failure-light.png");

    const generation = stage.snapshot.message.generation;

    try stage.click_widget(stage.view.dismiss_button);

    try testing.expectEqual(@as(?Choice, .{ .dismiss = generation }), stage.choice);

    stage.choice = null;
    stage.snapshot.log.requested = 1;
    stage.snapshot.log.served = 1;
    stage.snapshot.log.text.set(journal_entries);
    stage.state.log_open = true;

    try stage.synchronize();
    try stage.advance_ms(400);
    try stage.save_snapshot("log-light.png");
    try stage.click_widget(stage.view.log_close_button);

    try testing.expectEqual(@as(?Choice, .{ .log = false }), stage.choice);
}

test "a tunnel on its way up in light mode keeps the toggle busy" {
    const stage = try Stage.create(.light);
    defer stage.destroy();

    stage.prepare(.connecting, account_two);

    try stage.synchronize();
    try stage.save_snapshot("connecting-light.png");
    try stage.click_widget(stage.view.toggle_button);

    try testing.expectEqual(@as(?Choice, null), stage.choice);

    try stage.click_widget(stage.view.stop_button);

    try testing.expectEqual(@as(?Choice, .{ .act = .stop }), stage.choice);
}

test "the stop button turns red while the tunnel is up and stays neutral otherwise" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    const Case = struct {
        status: Status,
        variant: ButtonVariant,
    };

    const cases = [_]Case{
        .{ .status = .authenticating, .variant = .tonal },
        .{ .status = .connecting, .variant = .tonal },
        .{ .status = .offline, .variant = .tonal },
        .{ .status = .online, .variant = .destructive },
        .{ .status = .starting, .variant = .tonal },
        .{ .status = .stopped, .variant = .tonal },
        .{ .status = .stopping, .variant = .tonal },
        .{ .status = .unknown, .variant = .tonal },
    };

    comptime assert(cases.len == std.enums.values(Status).len);

    const application = &stage.harness.application;

    for (cases) |case| {
        stage.prepare(case.status, account_one);

        try stage.synchronize();

        const stop = application.rect_of(stage.view.stop_button);
        const variant = application.button_variant_of(stage.view.stop_button);

        const fill = stage.color_at(.{
            .column = stop.column + 6,
            .row = stop.row + @divFloor(stop.height, 2),
        });

        try testing.expectEqual(case.variant, variant);
        try testing.expectEqual(case.variant == .destructive, reads_red(fill));
    }
}

test "the dark scheme lifts each card above a darker page, and a scheme round trip keeps it" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    const application = &stage.harness.application;

    try stage.synchronize();

    const toggle = application.rect_of(stage.view.toggle_button);
    const card_point: ghost.Point = .{ .column = toggle.column - 10, .row = toggle.row };
    const page_point: ghost.Point = .{ .column = 12, .row = 11 };

    try testing.expectEqual(theme.night_surface, stage.color_at(card_point));
    try testing.expectEqual(theme.night, stage.color_at(page_point));
    try testing.expectEqual(@as(?ghost.Color, theme.night), stage.window_background());

    try application.color_scheme_set(.light);
    try stage.synchronize();

    const light_page = stage.color_at(page_point);

    try testing.expectEqual(application.theme.palette.surface, stage.color_at(card_point));
    try testing.expectEqual(application.theme.palette.window, light_page);
    try testing.expectEqual(@as(?ghost.Color, light_page), stage.window_background());

    try application.color_scheme_set(.dark);

    try testing.expectEqual(theme.night, application.theme.palette.window);
    try testing.expectEqual(@as(?ghost.Color, theme.night), stage.window_background());

    try stage.synchronize();

    try testing.expectEqual(theme.night_surface, stage.color_at(card_point));
    try testing.expectEqual(theme.night, stage.color_at(page_point));
}

test "an accent or text scale change keeps the dark page and the platform background in step" {
    const stage = try Stage.create(.dark);
    defer stage.destroy();

    const application = &stage.harness.application;
    const page_point: ghost.Point = .{ .column = 12, .row = 11 };

    try stage.synchronize();

    var appearance = application.platform.appearance();

    appearance.accent = ghost.Color.rgb(0x26a269);
    application.platform.appearance_change(appearance);
    try stage.synchronize();

    try testing.expectEqual(appearance.accent.?, application.theme.palette.highlight);
    try testing.expectEqual(theme.night, stage.color_at(page_point));
    try testing.expectEqual(@as(?ghost.Color, theme.night), stage.window_background());

    application.platform.text_scale_set(1.5);
    try stage.synchronize();

    try testing.expectEqual(theme.night, stage.color_at(page_point));
    try testing.expectEqual(@as(?ghost.Color, theme.night), stage.window_background());
}

test "the resources read as unreachable offline and as reading until the first list arrives" {
    var snapshot: Snapshot = .initial;

    snapshot.observed = true;
    snapshot.status = .offline;

    const offline = resources_placeholder(&snapshot) orelse return error.PlaceholderMissing;

    snapshot.status = .online;

    const reading = resources_placeholder(&snapshot) orelse return error.PlaceholderMissing;

    snapshot.resources_observed = true;

    try testing.expect(resources_placeholder(&snapshot) == null);
    try testing.expect(std.mem.startsWith(u8, offline, "No resources "));
    try testing.expect(std.mem.startsWith(u8, reading, "Reading "));
}

test "the accounts read as reading until the first list arrives and as none after it" {
    var snapshot: Snapshot = .initial;

    try testing.expect(std.mem.startsWith(u8, accounts_placeholder(&snapshot), "Reading "));

    snapshot.accounts_observed = true;

    try testing.expect(std.mem.startsWith(u8, accounts_placeholder(&snapshot), "No accounts "));
}

test "a resource row joins its details and skips the empty ones" {
    var buffer: [detail_bytes_max]u8 = undefined;

    const resources: Table = .init(resource_list);
    const wiki = resources.row(0) orelse return error.RowMissing;
    const grafana = resources.row(1) orelse return error.RowMissing;
    const wiki_details = join_details(&buffer, &wiki);

    try testing.expectEqualStrings("Wiki", wiki.cell(0));
    try testing.expectEqualStrings("wiki.internal \u{00b7} wiki.corp", wiki_details);
    try testing.expectEqualStrings("10.0.4.12", join_details(&buffer, &grafana));
}

test "the connected detail names the time connected and fits its buffer" {
    var buffer: [describe_bytes_max]u8 = undefined;

    const widest = connected_detail(&buffer, Elapsed.seconds_max);

    try testing.expect(widest.len <= describe_bytes_max);
    try testing.expectEqualStrings("Connected for 2h 14m.", connected_detail(&buffer, 8040));
    try testing.expectEqualStrings("Connected for under a minute.", connected_detail(&buffer, 0));
}
