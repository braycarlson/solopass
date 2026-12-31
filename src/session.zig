const std = @import("std");

const Action = @import("action.zig").Action;
const Snapshot = @import("snapshot.zig").Snapshot;
const Status = @import("status.zig").Status;
const TextType = @import("text.zig").TextType;
const Twingate = @import("twingate.zig").Twingate;

const assert = std.debug.assert;

pub const Session = struct {
    command: ?Command,
    journal_signal: std.Io.Event,
    listener: ?Listener,
    mutex: std.Io.Mutex,
    snapshot: Snapshot,
    watched: std.atomic.Value(bool),
    worker_signal: std.Io.Event,

    pub const Command = struct {
        account: Account,
        action: Action,

        pub const Account = TextType(Twingate.account_bytes_max);
    };

    pub const Listener = struct {
        context: *anyopaque,
        notify: *const fn (context: *anyopaque) void,
    };

    pub fn init(session: *Session) void {
        session.* = .{
            .command = null,
            .journal_signal = .unset,
            .listener = null,
            .mutex = .init,
            .snapshot = .initial,
            .watched = .init(false),
            .worker_signal = .unset,
        };

        assert(session.command == null);
        assert(session.snapshot.generation == 0);
    }

    pub fn accept(session: *Session, io: std.Io) void {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        assert(session.snapshot.pending != null);
        assert(!session.snapshot.accepted);

        session.snapshot.accepted = true;
        session.bump();
    }

    pub fn clear_message(session: *Session, io: std.Io) void {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        if (session.snapshot.message.text.length == 0) return;

        session.snapshot.message.text = .empty;
        session.bump();
    }

    pub fn copy(session: *Session, io: std.Io, target: *Snapshot) bool {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        if (target.generation == session.snapshot.generation) return false;

        target.* = session.snapshot;

        assert(target.generation == session.snapshot.generation);

        return true;
    }

    pub fn dismiss_message(session: *Session, io: std.Io, generation: u64) void {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        assert(generation > 0);

        const message = &session.snapshot.message;

        assert(generation <= message.generation);

        if (message.generation != generation) return;
        if (message.text.length == 0) return;

        message.text = .empty;
        session.bump();

        assert(message.text.length == 0);
    }

    pub fn finish(session: *Session, io: std.Io) void {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        assert(session.snapshot.pending != null);
        assert(session.command == null);

        session.snapshot.accepted = false;
        session.snapshot.pending = null;
        session.bump();
    }

    pub fn is_watched(session: *const Session) bool {
        return session.watched.load(.acquire);
    }

    pub fn listen(session: *Session, io: std.Io, listener: Listener) void {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        assert(session.listener == null);

        session.listener = listener;

        assert(session.listener != null);
    }

    pub fn log_request(session: *Session, io: std.Io) ?u64 {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        const log = &session.snapshot.log;
        if (!log.reading()) return null;

        assert(log.requested > log.served);

        return log.requested;
    }

    pub fn needs_sign_in(session: *Session, io: std.Io) bool {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        return session.snapshot.needs_sign_in();
    }

    pub fn request_log(session: *Session, io: std.Io) void {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        const log = &session.snapshot.log;

        log.requested += 1;
        session.bump();
        session.journal_signal.set(io);

        assert(log.reading());
    }

    pub fn replace(session: *Session, io: std.Io, snapshot: *const Snapshot) void {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        assert(snapshot.generation >= session.snapshot.generation);
        assert(snapshot.message.generation >= session.snapshot.message.generation);

        session.snapshot = snapshot.*;

        if (session.listener) |listener| listener.notify(listener.context);
    }

    pub fn set_accounts(session: *Session, io: std.Io, text: []const u8) void {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        assert(text.len <= Twingate.output_bytes_max);

        const snapshot = &session.snapshot;

        if (snapshot.accounts_observed) {
            if (std.mem.eql(u8, snapshot.accounts.slice(), text)) return;
        }

        snapshot.accounts.set(text);
        snapshot.accounts_observed = true;
        session.bump();

        assert(std.mem.eql(u8, snapshot.accounts.slice(), text));
    }

    pub fn set_locked(session: *Session, io: std.Io, locked: bool) void {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        if (session.snapshot.locked == locked) return;

        session.snapshot.locked = locked;
        session.bump();

        assert(session.snapshot.locked == locked);
    }

    pub fn set_log(session: *Session, io: std.Io, served: u64, text: []const u8) void {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        assert(served > 0);
        assert(text.len <= Twingate.output_bytes_max);

        const log = &session.snapshot.log;

        assert(served > log.served);
        assert(served <= log.requested);

        log.served = served;
        log.text.set(text);
        session.bump();
    }

    pub fn set_message(
        session: *Session,
        io: std.Io,
        kind: Snapshot.Message.Kind,
        text: []const u8,
    ) void {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        assert(text.len > 0);
        assert(text.len <= Twingate.output_bytes_max);

        const message = &session.snapshot.message;

        message.text.set(text);
        message.kind = kind;
        message.generation += 1;
        session.bump();
    }

    pub fn set_resources(session: *Session, io: std.Io, text: []const u8) void {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        assert(text.len <= Twingate.output_bytes_max);

        const snapshot = &session.snapshot;

        assert(snapshot.status == .online);

        if (snapshot.resources_observed) {
            if (std.mem.eql(u8, snapshot.resources.slice(), text)) return;
        }

        snapshot.resources.set(text);
        snapshot.resources_observed = true;
        session.bump();

        assert(std.mem.eql(u8, snapshot.resources.slice(), text));
    }

    pub fn set_status(
        session: *Session,
        io: std.Io,
        status: Status,
        detail: []const u8,
        now_seconds: i64,
    ) void {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        assert(detail.len <= Twingate.output_bytes_max);
        assert(now_seconds >= 0);

        const snapshot = &session.snapshot;
        if (snapshot.reports(status, detail)) return;

        if (status == .online) {
            if (snapshot.status == .online) {
                assert(snapshot.observed);
            } else {
                snapshot.online_since_seconds = if (snapshot.observed) now_seconds else null;
            }
        } else {
            snapshot.locked = false;
            snapshot.online_since_seconds = null;
            snapshot.resources = .empty;
            snapshot.resources_observed = false;
        }

        snapshot.status = status;
        snapshot.observed = true;
        snapshot.detail.set(detail);
        session.bump();

        if (status != .online) assert(snapshot.resources.length == 0);
        if (status != .online) assert(!snapshot.locked);
    }

    pub fn settled(session: *Session, io: std.Io) bool {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        assert(session.snapshot.pending != null);
        assert(session.command == null);

        return session.snapshot.settled();
    }

    pub fn submit(session: *Session, io: std.Io, action: Action, account: []const u8) bool {
        if (account.len > Twingate.account_bytes_max) return false;

        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        if (session.command != null) return false;
        if (session.snapshot.pending != null) return false;

        assert(!session.snapshot.accepted);

        var command: Command = .{ .account = .empty, .action = action };

        command.account.set(account);

        session.command = command;
        session.snapshot.pending = action;
        session.bump();
        session.worker_signal.set(io);

        assert(std.mem.eql(u8, session.command.?.account.slice(), account));

        return true;
    }

    pub fn take(session: *Session, io: std.Io) ?Command {
        session.mutex.lockUncancelable(io);
        defer session.mutex.unlock(io);

        const command = session.command orelse return null;

        assert(session.snapshot.pending == command.action);

        session.command = null;

        return command;
    }

    pub fn watch(session: *Session, io: std.Io, watched: bool) void {
        const before = session.watched.swap(watched, .acq_rel);
        if (before == watched) return;

        session.worker_signal.set(io);

        assert(session.is_watched() == watched);
    }

    fn bump(session: *Session) void {
        const generation = session.snapshot.generation;

        session.snapshot.generation = generation + 1;

        if (session.listener) |listener| listener.notify(listener.context);

        assert(session.snapshot.generation > generation);
    }
};

const testing = std.testing;

test Session {
    const io = testing.io;

    var session: Session = undefined;

    session.init();
    session.set_status(io, .offline, "", 10);

    try testing.expect(session.submit(io, .connect, ""));

    const command = session.take(io) orelse return error.CommandMissing;

    try testing.expectEqual(Action.connect, command.action);

    session.finish(io);

    var snapshot: Snapshot = .initial;

    try testing.expect(session.copy(io, &snapshot));
    try testing.expectEqual(Status.offline, snapshot.status);
}

test "a reader copies only when the generation moved" {
    const io = testing.io;

    var session: Session = undefined;
    var snapshot: Snapshot = .initial;

    session.init();

    try testing.expect(!session.copy(io, &snapshot));

    session.set_status(io, .offline, "", 100);

    try testing.expect(session.copy(io, &snapshot));
    try testing.expect(!session.copy(io, &snapshot));
    try testing.expectEqual(Status.offline, snapshot.status);
    try testing.expect(snapshot.observed);

    session.set_status(io, .offline, "", 200);

    try testing.expect(!session.copy(io, &snapshot));
}

test "there is one command in flight at a time" {
    const io = testing.io;

    var session: Session = undefined;

    session.init();

    try testing.expect(session.submit(io, .connect, ""));
    try testing.expect(!session.submit(io, .stop, ""));

    const taken = session.take(io).?;
    const absent = session.take(io);

    try testing.expectEqual(Action.connect, taken.action);
    try testing.expectEqual(@as(?Session.Command, null), absent);
    try testing.expect(!session.submit(io, .stop, ""));

    session.finish(io);

    try testing.expect(session.submit(io, .switch_account, "a@b.c"));

    const command = session.take(io).?;

    try testing.expectEqual(Action.switch_account, command.action);
    try testing.expectEqualStrings("a@b.c", command.account.slice());

    session.finish(io);

    const long: [Twingate.account_bytes_max + 1]u8 = @splat('a');

    try testing.expect(!session.submit(io, .switch_account, &long));
    try testing.expectEqual(@as(?Action, null), session.snapshot.pending);
}

test "the connected clock starts only on an observed transition" {
    const io = testing.io;

    var session: Session = undefined;

    session.init();
    session.set_status(io, .online, "", 1_000);

    try testing.expectEqual(@as(?i64, null), session.snapshot.online_since_seconds);

    session.set_status(io, .offline, "", 1_100);
    session.set_status(io, .online, "", 1_200);
    session.set_status(io, .online, "", 1_300);

    try testing.expectEqual(@as(?i64, 1_200), session.snapshot.online_since_seconds);

    session.set_status(io, .stopped, "", 1_400);

    try testing.expectEqual(@as(?i64, null), session.snapshot.online_since_seconds);
}

test "a tunnel that drops clears its resources in the same update a reader copies" {
    const io = testing.io;

    var session: Session = undefined;
    var snapshot: Snapshot = .initial;

    session.init();
    session.set_status(io, .online, "", 10);
    session.set_resources(io, "NAME\tADDRESS\nWiki\twiki.internal");

    try testing.expect(session.copy(io, &snapshot));
    try testing.expect(snapshot.resources_observed);

    const generation = snapshot.generation;

    session.set_status(io, .offline, "", 20);

    try testing.expect(session.copy(io, &snapshot));
    try testing.expectEqual(generation + 1, snapshot.generation);
    try testing.expectEqual(Status.offline, snapshot.status);
    try testing.expectEqual(@as(usize, 0), snapshot.resources.slice().len);
    try testing.expect(!snapshot.resources_observed);

    session.set_status(io, .online, "", 30);

    try testing.expect(session.copy(io, &snapshot));
    try testing.expect(!snapshot.resources_observed);
}

test "an empty list read still counts as read and an unchanged one moves nothing" {
    const io = testing.io;

    var session: Session = undefined;

    session.init();
    session.set_status(io, .online, "", 10);

    try testing.expect(!session.snapshot.accounts_observed);
    try testing.expect(!session.snapshot.resources_observed);

    const generation = session.snapshot.generation;

    session.set_accounts(io, "");
    session.set_resources(io, "");

    try testing.expect(session.snapshot.accounts_observed);
    try testing.expect(session.snapshot.resources_observed);
    try testing.expectEqual(generation + 2, session.snapshot.generation);

    session.set_accounts(io, "");
    session.set_resources(io, "");

    try testing.expectEqual(generation + 2, session.snapshot.generation);
}

test "an accepted command stays pending until it finishes" {
    const io = testing.io;

    var session: Session = undefined;

    session.init();

    try testing.expect(session.submit(io, .connect, ""));

    const taken = session.take(io).?;

    try testing.expectEqual(Action.connect, taken.action);

    session.accept(io);

    try testing.expect(session.snapshot.accepted);
    try testing.expectEqual(@as(?Action, .connect), session.snapshot.pending);
    try testing.expect(!session.settled(io));

    session.set_status(io, .online, "", 10);

    try testing.expect(session.settled(io));

    session.finish(io);

    try testing.expect(!session.snapshot.accepted);
    try testing.expectEqual(@as(?Action, null), session.snapshot.pending);
    try testing.expect(session.submit(io, .disconnect, ""));
}

test "a sign-in offers a page only when it carries one" {
    const io = testing.io;
    const page = "https://login.example.com/authorize?state=abc";

    var session: Session = undefined;

    session.init();
    session.set_status(io, .authenticating, page, 0);

    try testing.expectEqualStrings(page, session.snapshot.sign_in_url() orelse "");

    session.set_status(io, .authenticating, "", 1);

    try testing.expect(session.snapshot.sign_in_url() == null);

    session.set_status(io, .unknown, page, 2);

    try testing.expect(session.snapshot.sign_in_url() == null);

    session.set_status(io, .online, page, 3);

    try testing.expectEqualStrings(page, session.snapshot.sign_in_url() orelse "");

    session.set_status(io, .online, "", 4);

    try testing.expect(session.snapshot.sign_in_url() == null);
}

test "a lock moves the generation once and goes with the tunnel" {
    const io = testing.io;

    var session: Session = undefined;

    session.init();
    session.set_status(io, .online, "", 10);

    const generation = session.snapshot.generation;

    session.set_locked(io, true);
    session.set_locked(io, true);

    try testing.expect(session.snapshot.locked);
    try testing.expect(session.snapshot.needs_sign_in());
    try testing.expectEqual(generation + 1, session.snapshot.generation);

    session.set_status(io, .offline, "", 20);

    try testing.expect(!session.snapshot.locked);
    try testing.expect(!session.snapshot.needs_sign_in());

    session.set_status(io, .online, "", 30);

    try testing.expect(session.snapshot.is_connected());
}

test "a session asks for a sign-in while a page shows or a resource is locked online" {
    const io = testing.io;
    const page = "https://login.example.com/authorize?state=0";

    var session: Session = undefined;

    session.init();

    try testing.expect(!session.needs_sign_in(io));

    session.set_status(io, .authenticating, page, 10);

    try testing.expect(session.needs_sign_in(io));

    session.set_status(io, .online, "", 20);

    try testing.expect(!session.needs_sign_in(io));

    session.set_locked(io, true);

    try testing.expect(session.needs_sign_in(io));

    session.set_status(io, .offline, "", 30);

    try testing.expect(!session.needs_sign_in(io));
    try testing.expectEqual(session.snapshot.needs_sign_in(), session.needs_sign_in(io));
}

test "a message replaces the last one and counts each time it is set" {
    const io = testing.io;

    var session: Session = undefined;

    session.init();
    session.set_message(io, .failure, "The password prompt was dismissed.");
    session.set_message(io, .information, "Switched account.");

    const message = &session.snapshot.message;

    try testing.expectEqual(@as(u64, 2), message.generation);
    try testing.expectEqual(Snapshot.Message.Kind.information, message.kind);
    try testing.expectEqualStrings("Switched account.", message.text.slice());

    session.clear_message(io);

    try testing.expectEqual(@as(usize, 0), message.text.slice().len);
    try testing.expectEqual(@as(u64, 2), message.generation);
}

test "a dismissal clears only the message it was raised for" {
    const io = testing.io;

    var session: Session = undefined;

    session.init();
    session.set_message(io, .information, "Switched account.");

    const first = session.snapshot.message.generation;

    session.set_message(io, .failure, "The password prompt was dismissed.");

    const second = session.snapshot.message.generation;
    const generation = session.snapshot.generation;

    session.dismiss_message(io, first);

    const message = session.snapshot.message.text.slice();

    try testing.expectEqual(generation, session.snapshot.generation);
    try testing.expectEqualStrings("The password prompt was dismissed.", message);

    session.dismiss_message(io, second);

    try testing.expectEqual(generation + 1, session.snapshot.generation);
    try testing.expectEqual(@as(u32, 0), session.snapshot.message.text.length);

    session.dismiss_message(io, second);

    try testing.expectEqual(generation + 1, session.snapshot.generation);
}

test "a log request stays outstanding until a read serves the newest one" {
    const io = testing.io;

    var session: Session = undefined;
    var snapshot: Snapshot = .initial;

    session.init();

    try testing.expectEqual(@as(?u64, null), session.log_request(io));

    session.request_log(io);

    try testing.expect(session.copy(io, &snapshot));
    try testing.expect(snapshot.log.reading());

    const first = session.log_request(io) orelse return error.RequestMissing;

    session.request_log(io);
    session.set_log(io, first, "older");

    const log = &session.snapshot.log;

    try testing.expect(log.reading());
    try testing.expectEqualStrings("older", log.text.slice());

    const second = session.log_request(io) orelse return error.RequestMissing;

    try testing.expect(second > first);

    session.set_log(io, second, "newer");

    try testing.expect(!log.reading());
    try testing.expectEqual(@as(?u64, null), session.log_request(io));
    try testing.expectEqualStrings("newer", log.text.slice());
    try testing.expect(session.copy(io, &snapshot));
    try testing.expectEqualStrings("newer", snapshot.log.text.slice());
}

test "a change reaches the listener once, and each request wakes the thread that serves it" {
    const io = testing.io;

    const Counter = struct {
        count: u32 = 0,

        fn notify(context: *anyopaque) void {
            const counter: *@This() = @ptrCast(@alignCast(context));

            counter.count += 1;
        }
    };

    var counter: Counter = .{};
    var session: Session = undefined;

    session.init();
    session.listen(io, .{ .context = &counter, .notify = Counter.notify });
    session.set_locked(io, true);
    session.set_locked(io, true);

    try testing.expectEqual(@as(u32, 1), counter.count);
    try testing.expect(!session.worker_signal.isSet());
    try testing.expect(session.submit(io, .connect, ""));
    try testing.expect(session.worker_signal.isSet());
    try testing.expectEqual(@as(u32, 2), counter.count);
    try testing.expect(!session.journal_signal.isSet());

    session.request_log(io);

    try testing.expect(session.journal_signal.isSet());

    session.worker_signal.reset();
    session.watch(io, true);

    try testing.expect(session.is_watched());
    try testing.expect(session.worker_signal.isSet());

    session.worker_signal.reset();
    session.watch(io, true);

    try testing.expect(!session.worker_signal.isSet());
}

test "a replaced snapshot carries the sender's generation and reaches the listener" {
    const io = testing.io;

    const Counter = struct {
        count: u32 = 0,

        fn notify(context: *anyopaque) void {
            const counter: *@This() = @ptrCast(@alignCast(context));

            counter.count += 1;
        }
    };

    const Sessions = struct {
        mirror: Session,
        sent: Snapshot,
        shown: Snapshot,
        source: Session,
    };

    const sessions = try testing.allocator.create(Sessions);
    defer testing.allocator.destroy(sessions);

    var counter: Counter = .{};

    sessions.source.init();
    sessions.mirror.init();
    sessions.mirror.listen(io, .{ .context = &counter, .notify = Counter.notify });
    sessions.source.set_locked(io, true);
    sessions.source.set_message(io, .failure, "The password prompt was dismissed.");
    sessions.sent = .initial;

    try testing.expect(sessions.source.copy(io, &sessions.sent));

    sessions.mirror.replace(io, &sessions.sent);
    sessions.shown = .initial;

    try testing.expect(sessions.mirror.copy(io, &sessions.shown));
    try testing.expectEqual(sessions.source.snapshot.generation, sessions.shown.generation);
    try testing.expect(sessions.shown.locked);

    try testing.expectEqualStrings(
        "The password prompt was dismissed.",
        sessions.shown.message.text.slice(),
    );

    try testing.expectEqual(@as(u32, 1), counter.count);
}
