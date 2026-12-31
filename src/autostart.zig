const std = @import("std");

const assert = std.debug.assert;
const log = std.log.scoped(.autostart);

const Dir = std.Io.Dir;

pub const Autostart = struct {
    link: [path_bytes_max]u8,
    link_length: u32,
    manager: Manager,
    unit: [path_bytes_max]u8,
    unit_length: u32,

    pub const DisableError = Dir.DeleteFileError;

    pub const EnableError = error{ServiceMissing} ||
        Dir.AccessError ||
        Dir.CreateDirPathError ||
        Dir.SymLinkError;

    pub const InitError = error{NameTooLong};

    pub const Manager = enum {
        none,
        user,
    };

    pub const path_bytes_max: u32 = 1024;

    pub fn init(directory: []const u8, manager: Manager) InitError!Autostart {
        assert(directory.len > 0);
        assert(directory[0] == '/');

        if (directory.len > path_bytes_max - link_suffix.len) return error.NameTooLong;

        var autostart: Autostart = .{
            .link = undefined,
            .link_length = @intCast(directory.len + link_suffix.len),
            .manager = manager,
            .unit = undefined,
            .unit_length = @intCast(directory.len + unit_suffix.len),
        };

        @memcpy(autostart.link[0..directory.len], directory);
        @memcpy(autostart.link[directory.len..autostart.link_length], link_suffix);
        @memcpy(autostart.unit[0..directory.len], directory);
        @memcpy(autostart.unit[directory.len..autostart.unit_length], unit_suffix);

        assert(std.mem.endsWith(u8, autostart.link_path(), link_suffix));
        assert(std.mem.endsWith(u8, autostart.unit_path(), unit_suffix));

        return autostart;
    }

    pub fn disable(autostart: *const Autostart, io: std.Io) DisableError!void {
        const path = autostart.link_path();

        assert(std.mem.endsWith(u8, path, link_suffix));

        Dir.deleteFileAbsolute(io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };

        autostart.reload(io);
    }

    pub fn enable(autostart: *const Autostart, io: std.Io) EnableError!void {
        const link = autostart.link_path();

        assert(std.mem.endsWith(u8, link, link_suffix));

        Dir.accessAbsolute(io, autostart.unit_path(), access_options) catch |err| switch (err) {
            error.FileNotFound => return error.ServiceMissing,
            else => return err,
        };

        try Dir.cwd().createDirPath(io, autostart.wants_directory());

        const flags: Dir.SymLinkFlags = .{ .is_directory = false };

        Dir.cwd().symLink(io, link_target, link, flags) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };

        autostart.reload(io);
    }

    pub fn is_enabled(autostart: *const Autostart, io: std.Io) bool {
        const path = autostart.link_path();

        assert(std.mem.endsWith(u8, path, link_suffix));

        Dir.accessAbsolute(io, path, access_options) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => {
                log.debug("the start at login link was not read: {t}", .{err});

                return false;
            },
        };

        return true;
    }

    fn link_path(autostart: *const Autostart) []const u8 {
        assert(autostart.link_length > link_suffix.len);
        assert(autostart.link_length <= path_bytes_max);

        return autostart.link[0..autostart.link_length];
    }

    fn reload(autostart: *const Autostart, io: std.Io) void {
        assert(autostart.link_length > autostart.unit_length);

        switch (autostart.manager) {
            .none => {},
            .user => {
                const reloaded = systemctl(io, &.{ "systemctl", "--user", "daemon-reload" });

                if (!reloaded) log.warn("the user manager did not reload its units", .{});
            },
        }
    }

    fn unit_path(autostart: *const Autostart) []const u8 {
        assert(autostart.unit_length > unit_suffix.len);
        assert(autostart.unit_length < autostart.link_length);

        return autostart.unit[0..autostart.unit_length];
    }

    fn wants_directory(autostart: *const Autostart) []const u8 {
        const link = autostart.link_path();
        const length = link.len - unit_name.len - 1;

        assert(link[length] == '/');
        assert(length > autostart.unit_length - unit_suffix.len);

        return link[0..length];
    }
};

const access_options: Dir.AccessOptions = .{
    .execute = false,
    .follow_symlinks = true,
    .read = false,
    .write = false,
};

const link_suffix = "/user/graphical-session.target.wants/" ++ unit_name;
const link_target = "../" ++ unit_name;
const unit_name = "solopass.service";
const unit_suffix = "/user/" ++ unit_name;

comptime {
    assert(link_suffix.len > unit_suffix.len);
    assert(link_suffix.len < Autostart.path_bytes_max);
    assert(std.mem.endsWith(u8, link_suffix, link_target[2..]));
}

pub fn service_start(io: std.Io) bool {
    const started = systemctl(io, &.{ "systemctl", "--user", "start", unit_name });

    if (!started) log.warn("the user manager did not start {s}", .{unit_name});

    return started;
}

fn systemctl(io: std.Io, argv: []const []const u8) bool {
    assert(argv.len > 2);
    assert(std.mem.eql(u8, argv[0], "systemctl"));
    assert(std.mem.eql(u8, argv[1], "--user"));

    var child = std.process.spawn(io, .{
        .argv = argv,
        .stderr = .ignore,
        .stdin = .ignore,
        .stdout = .ignore,
    }) catch |err| {
        log.warn("systemctl did not run: {t}", .{err});

        return false;
    };

    const term = systemctl_wait(io, &child) orelse return false;

    const succeeded = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };

    return succeeded;
}

fn systemctl_wait(io: std.Io, child: *std.process.Child) ?std.process.Child.Term {
    return child.wait(io) catch |err| {
        log.warn("systemctl did not finish: {t}", .{err});

        return null;
    };
}

const testing = std.testing;

const temporary_options: Dir.OpenOptions = .{
    .access_sub_paths = true,
    .follow_symlinks = true,
    .iterate = false,
};

fn test_directory(temporary: *testing.TmpDir, buffer: *[Autostart.path_bytes_max]u8) ![]const u8 {
    const length = try temporary.dir.realPath(testing.io, buffer);

    assert(length > 0);

    return std.mem.print(buffer[length..], "{s}/systemd", .{buffer[0..length]});
}

fn test_install(autostart: *const Autostart) !void {
    const path = autostart.unit_path();
    const directory = Dir.path.dirname(path).?;

    assert(std.mem.endsWith(u8, path, unit_suffix));
    assert(directory.len + 1 + unit_name.len == path.len);

    try Dir.cwd().createDirPath(testing.io, directory);
    try Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "[Unit]\n" });
}

test Autostart {
    const io = testing.io;

    var temporary = testing.tmpDir(temporary_options);
    defer temporary.cleanup();

    var buffer: [Autostart.path_bytes_max]u8 = undefined;

    const autostart: Autostart = try .init(try test_directory(&temporary, &buffer), .none);

    try test_install(&autostart);
    try autostart.enable(io);

    try testing.expect(autostart.is_enabled(io));
}

test "an enable links the installed unit, and a disable removes the link twice over" {
    const io = testing.io;

    var temporary = testing.tmpDir(temporary_options);
    defer temporary.cleanup();

    var directory_buffer: [Autostart.path_bytes_max]u8 = undefined;
    var link_buffer: [Autostart.path_bytes_max]u8 = undefined;

    const directory = try test_directory(&temporary, &directory_buffer);
    const autostart: Autostart = try .init(directory, .none);

    try test_install(&autostart);

    try testing.expect(!autostart.is_enabled(io));
    try autostart.enable(io);
    try autostart.enable(io);
    try testing.expect(autostart.is_enabled(io));

    const length = try Dir.cwd().readLink(io, autostart.link_path(), &link_buffer);

    try testing.expectEqualStrings(link_target, link_buffer[0..length]);

    try autostart.disable(io);
    try testing.expect(!autostart.is_enabled(io));
    try autostart.disable(io);
    try testing.expect(!autostart.is_enabled(io));
}

test "an enable without the installed unit is refused and links nothing" {
    const io = testing.io;

    var temporary = testing.tmpDir(temporary_options);
    defer temporary.cleanup();

    var buffer: [Autostart.path_bytes_max]u8 = undefined;

    const autostart: Autostart = try .init(try test_directory(&temporary, &buffer), .none);

    try testing.expectError(error.ServiceMissing, autostart.enable(io));
    try testing.expect(!autostart.is_enabled(io));

    try testing.expectError(
        error.FileNotFound,
        Dir.accessAbsolute(io, autostart.wants_directory(), access_options),
    );
}

test "a directory fits only while the link path stays within its bound" {
    var directory: [Autostart.path_bytes_max]u8 = @splat('a');

    directory[0] = '/';

    const fitting = directory[0 .. Autostart.path_bytes_max - link_suffix.len];
    const autostart: Autostart = try .init(fitting, .none);

    try testing.expectEqual(Autostart.path_bytes_max, autostart.link_length);
    const overlong = directory[0 .. fitting.len + 1];

    try testing.expectError(error.NameTooLong, Autostart.init(overlong, .none));
    try testing.expectError(error.NameTooLong, Autostart.init(&directory, .none));
}
