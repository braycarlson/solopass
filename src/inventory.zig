const std = @import("std");

const json = @import("json");

const Twingate = @import("twingate.zig").Twingate;

const assert = std.debug.assert;

pub const Inventory = struct {
    resources: []const Resource = &.{},

    const Flow = enum {
        locked,
        pending,
        signed,
    };

    pub const Resource = struct {
        authentication_expires_at: i64 = 0,
        authentication_flow_id: []const u8 = "",
        authentication_state: []const u8 = "",
        name: []const u8 = "",

        pub const json = .{
            .authentication_expires_at = "auth_expires_at",
            .authentication_flow_id = "auth_flow_id",
            .authentication_state = "auth_state",
        };
    };

    pub const Verdict = union(enum) {
        empty,
        locked: []const u8,
        pending,
        settled,

        pub fn is_locked(decision: *const Verdict) bool {
            return switch (decision.*) {
                .empty, .settled => false,
                .locked, .pending => true,
            };
        }
    };

    pub const scratch_bytes_max: u32 = 64 * 1024;

    pub fn parse(region: *json.Region, text: []const u8) json.DecodeError!Inventory {
        assert(text.len <= Twingate.output_bytes_max);

        region.reset();

        var inventory: Inventory = .{};

        const options: json.DecodeOptions = .{ .diagnostic = null, .unknown_members = .ignored };

        try json.decode(Inventory, region, text, &inventory, options);

        assert(inventory.resources.len <= text.len);

        return inventory;
    }

    pub fn verdict(inventory: *const Inventory, now_seconds: i64) Verdict {
        assert(inventory.resources.len <= Twingate.output_bytes_max);

        if (inventory.resources.len == 0) return .empty;

        var pending = false;

        for (inventory.resources) |resource| {
            if (resource.authentication_flow_id.len == 0) continue;

            const flow = inventory.flow_of(resource.authentication_flow_id, now_seconds);

            switch (flow) {
                .locked => {
                    if (Twingate.is_resource(resource.name)) return .{ .locked = resource.name };
                },
                .pending => pending = true,
                .signed => {},
            }
        }

        if (pending) return .pending;

        return .settled;
    }

    fn flow_of(inventory: *const Inventory, flow_id: []const u8, now_seconds: i64) Flow {
        assert(flow_id.len > 0);
        assert(inventory.resources.len > 0);

        var member_count: u32 = 0;
        var pending = false;

        for (inventory.resources) |resource| {
            if (!std.mem.eql(u8, resource.authentication_flow_id, flow_id)) continue;
            if (resource.authentication_expires_at > now_seconds) return .signed;
            if (std.mem.eql(u8, resource.authentication_state, state_pending)) pending = true;

            member_count += 1;
        }

        assert(member_count > 0);

        if (pending) return .pending;

        return .locked;
    }
};

const state_pending = "pending";

const testing = std.testing;

const flow_compute = "104620";
const flow_wiki = "104618";
const instant_seconds: i64 = 1_794_404_654;
const resource_count_max: u32 = 8;
const signed_seconds: i64 = 1_794_966_722;
const text_bytes_max: u32 = 4 * 1024;

const Pair = struct {
    actual: *const Inventory.Resource,
    expected: *const Inventory.Resource,
};

const encode_options: json.EncodeOptions = .{ .null_members = .omitted };

const writer_options: json.Writer.Options = .{
    .indent = 4,
    .layout = .compact,
    .non_finite = .refused,
    .notation = .ecmascript,
    .utf8 = .trusted,
};

const listed =
    \\{"admin_url":"https://example.twingate.com","cas":[],"full_tunnel_time_limit":43200,
    \\"gateways":[],"internet_security":{"mode":1,"status":0},"network_name":"ExampleNet",
    \\"resources":[{"address":"192.0.2.0/24","admin_url":"https://example.twingate.com/r/1",
    \\"auth_expires_at":0,"auth_flow_id":"104620","auth_state":"none",
    \\"can_open_in_browser":true,"client_visibility":1,"global_id":"UmVzb3VyY2U6MQ==",
    \\"id":"1","metadata":{"gateway_id":"","resource_type":1},
    \\"name":"Greenfield Compute Network","open_url":"","type":"ip"},
    \\{"address":"192.0.2.221","admin_url":"https://example.twingate.com/r/2",
    \\"auth_expires_at":0,"auth_flow_id":"104620","auth_state":"none",
    \\"can_open_in_browser":true,"client_visibility":1,"global_id":"UmVzb3VyY2U6Mg==",
    \\"id":"2","metadata":{"gateway_id":"","resource_type":1},
    \\"name":"Shared Build Server 1","open_url":"","type":"ip"}],
    \\"user":{"avatar_url":"","email":"avery.quinn@example.com","first_name":"Avery",
    \\"id":"7","is_admin":false,"last_name":"Quinn"}}
;

fn verdict_from(text: []const u8, now: i64) !Inventory.Verdict {
    assert(text.len > 0);
    assert(text.len <= Twingate.output_bytes_max);
    assert(now > 0);

    var scratch: [Inventory.scratch_bytes_max]u8 = undefined;
    var region: json.Region = .init(&scratch);

    const inventory = try Inventory.parse(&region, text);

    return inventory.verdict(now);
}

fn verdict_of(resources: []const Inventory.Resource, now: i64) !Inventory.Verdict {
    assert(resources.len <= resource_count_max);
    assert(now > 0);

    const inventory: Inventory = .{ .resources = resources };

    var text: [text_bytes_max]u8 = undefined;

    return verdict_from(try inventory_write(&text, &inventory), now);
}

fn inventory_write(text: *[text_bytes_max]u8, inventory: *const Inventory) ![]const u8 {
    assert(inventory.resources.len <= resource_count_max);

    var sink: std.Io.Writer = .fixed(text);
    var writer: json.Writer = .init(&sink, writer_options);

    try json.encode(Inventory, &writer, inventory, encode_options);

    writer.finish();

    const written = sink.buffered();

    assert(written.len > 0);

    return written;
}

fn expect_locked(expected: []const u8, verdict: *const Inventory.Verdict) !void {
    assert(expected.len > 0);

    try testing.expect(verdict.* == .locked);
    try testing.expectEqualStrings(expected, verdict.locked);
}

test Inventory {
    try expect_locked("Greenfield Compute Network", &try verdict_from(listed, instant_seconds));
}

test "a policy with one resource signed in settles every resource it covers" {
    const signed = [_]Inventory.Resource{
        .{ .authentication_flow_id = flow_wiki, .authentication_state = "none", .name = "Grafana" },
        .{
            .authentication_expires_at = signed_seconds,
            .authentication_flow_id = flow_wiki,
            .authentication_state = "none",
            .name = "Wiki",
        },
    };

    const renewing = [_]Inventory.Resource{
        .{ .authentication_flow_id = flow_wiki, .authentication_state = "pending", .name = "Wiki" },
        .{
            .authentication_expires_at = signed_seconds,
            .authentication_flow_id = flow_wiki,
            .authentication_state = "none",
            .name = "Grafana",
        },
    };

    const verdict = try verdict_of(&renewing, instant_seconds);

    try testing.expectEqual(Inventory.Verdict.settled, try verdict_of(&signed, instant_seconds));
    try testing.expectEqual(Inventory.Verdict.settled, verdict);
    try testing.expect(!verdict.is_locked());
}

test "a policy still signing in stays locked, behind a policy whose sign-in never started" {
    const pending = [_]Inventory.Resource{
        .{ .authentication_flow_id = flow_wiki, .authentication_state = "pending", .name = "Wiki" },
        .{ .authentication_flow_id = flow_wiki, .authentication_state = "none", .name = "Grafana" },
    };

    const behind = [_]Inventory.Resource{
        .{ .authentication_flow_id = flow_wiki, .authentication_state = "pending", .name = "Wiki" },
        .{
            .authentication_flow_id = flow_compute,
            .authentication_state = "none",
            .name = "Build cache",
        },
    };

    const verdict = try verdict_of(&pending, instant_seconds);

    try testing.expectEqual(Inventory.Verdict.pending, verdict);
    try testing.expect(verdict.is_locked());
    try expect_locked("Build cache", &try verdict_of(&behind, instant_seconds));
}

test "a sign-in that has expired locks its resources again" {
    const expired = [_]Inventory.Resource{
        .{
            .authentication_expires_at = instant_seconds - 60,
            .authentication_flow_id = flow_wiki,
            .authentication_state = "none",
            .name = "Wiki",
        },
    };

    try expect_locked("Wiki", &try verdict_of(&expired, instant_seconds));
}

test "a resource no policy protects never asks for a sign-in" {
    const unprotected = [_]Inventory.Resource{
        .{ .authentication_state = "none", .name = "Wiki" },
        .{ .authentication_state = "none", .name = "Grafana" },
    };

    const verdict = try verdict_of(&unprotected, instant_seconds);

    try testing.expectEqual(Inventory.Verdict.settled, verdict);
}

test "the first unsettled policy names its first resource the cli can pass as an argument" {
    const mixed = [_]Inventory.Resource{
        .{
            .authentication_expires_at = signed_seconds,
            .authentication_flow_id = flow_wiki,
            .authentication_state = "none",
            .name = "Wiki",
        },
        .{ .authentication_flow_id = flow_compute, .authentication_state = "none", .name = "-h" },
        .{
            .authentication_flow_id = flow_compute,
            .authentication_state = "none",
            .name = "Build cache",
        },
        .{ .authentication_flow_id = flow_wiki, .authentication_state = "none", .name = "Grafana" },
    };

    try expect_locked("Build cache", &try verdict_of(&mixed, instant_seconds));
}

test "a list without resources is empty and output that is not the list is an error" {
    const none = [_]Inventory.Resource{};

    try testing.expectEqual(Inventory.Verdict.empty, try verdict_of(&none, instant_seconds));
    try testing.expectEqual(Inventory.Verdict.empty, try verdict_from("{}", instant_seconds));
    try testing.expectError(error.Malformed, verdict_from("not connected\n", instant_seconds));
    try testing.expectError(error.Mismatch, verdict_from("[]", instant_seconds));
}

test "a written list reads back unchanged and its verdict holds for every policy" {
    const flows = [_][]const u8{ "", flow_wiki, flow_compute };
    const names = [_][]const u8{ "Wiki", "Grafana", "-h", "Greenfield Compute Network" };
    const states = [_][]const u8{ "none", "pending" };
    const expiries = [_]i64{ 0, instant_seconds - 60, instant_seconds, instant_seconds + 60 };

    var prng = std.Random.DefaultPrng.init(0x5eed);
    var resources: [resource_count_max]Inventory.Resource = undefined;
    var text: [text_bytes_max]u8 = undefined;

    for (0..512) |_| {
        const random = prng.random();
        const count = random.uintAtMost(u32, resource_count_max);

        for (resources[0..count]) |*resource| {
            resource.* = .{
                .authentication_expires_at = expiries[random.uintLessThan(u32, expiries.len)],
                .authentication_flow_id = flows[random.uintLessThan(u32, flows.len)],
                .authentication_state = states[random.uintLessThan(u32, states.len)],
                .name = names[random.uintLessThan(u32, names.len)],
            };
        }

        const written: Inventory = .{ .resources = resources[0..count] };
        const encoded = try inventory_write(&text, &written);

        var scratch: [Inventory.scratch_bytes_max]u8 = undefined;
        var region: json.Region = .init(&scratch);

        const read = try Inventory.parse(&region, encoded);

        try testing.expectEqual(written.resources.len, read.resources.len);

        for (written.resources, read.resources) |*expected, *actual| {
            try expect_resource(&.{ .actual = actual, .expected = expected });
        }

        try expect_verdict_holds(&read, &read.verdict(instant_seconds));
    }
}

fn expect_resource(pair: *const Pair) !void {
    const actual = pair.actual;
    const expected = pair.expected;

    assert(expected.name.len > 0);

    try testing.expectEqual(expected.authentication_expires_at, actual.authentication_expires_at);
    try testing.expectEqualStrings(expected.authentication_flow_id, actual.authentication_flow_id);
    try testing.expectEqualStrings(expected.authentication_state, actual.authentication_state);
    try testing.expectEqualStrings(expected.name, actual.name);
}

fn expect_verdict_holds(inventory: *const Inventory, verdict: *const Inventory.Verdict) !void {
    assert(inventory.resources.len <= resource_count_max);

    try testing.expectEqual(inventory.resources.len == 0, verdict.* == .empty);

    var pending = false;

    for (inventory.resources, 0..) |resource, index| {
        if (resource.authentication_flow_id.len == 0) continue;

        var signed = false;
        var signing = false;

        const flow_id = resource.authentication_flow_id;

        for (inventory.resources) |other| {
            if (!std.mem.eql(u8, other.authentication_flow_id, flow_id)) continue;
            if (std.mem.eql(u8, other.authentication_state, "pending")) signing = true;
            if (other.authentication_expires_at > instant_seconds) signed = true;
        }

        if (signed) continue;

        if (signing) {
            pending = true;

            continue;
        }

        if (!Twingate.is_resource(resource.name)) continue;

        try testing.expect(verdict.* == .locked);
        try testing.expectEqualStrings(resource.name, verdict.locked);
        try testing.expect(verdict.locked.ptr == inventory.resources[index].name.ptr);

        return;
    }

    if (inventory.resources.len == 0) return;

    const expected: Inventory.Verdict = if (pending) .pending else .settled;

    try testing.expectEqual(expected, verdict.*);
}

test "signing in to every policy unlocks a list, and starting every sign-in keeps it locked" {
    const flows = [_][]const u8{ "", flow_wiki, flow_compute };
    const names = [_][]const u8{ "Wiki", "Grafana", "-h", "Greenfield Compute Network" };

    var prng = std.Random.DefaultPrng.init(0x5eed);
    var resources: [resource_count_max]Inventory.Resource = undefined;

    for (0..512) |_| {
        const random = prng.random();
        const count = random.uintAtMost(u32, resource_count_max);

        var guarded = false;

        for (resources[0..count]) |*resource| {
            resource.* = .{
                .authentication_flow_id = flows[random.uintLessThan(u32, flows.len)],
                .authentication_state = "pending",
                .name = names[random.uintLessThan(u32, names.len)],
            };

            if (resource.authentication_flow_id.len > 0) guarded = true;
        }

        const list: Inventory = .{ .resources = resources[0..count] };
        const started = list.verdict(instant_seconds);

        for (resources[0..count]) |*resource| {
            resource.authentication_expires_at = instant_seconds + 60;
        }

        const signed = list.verdict(instant_seconds);

        try testing.expectEqual(guarded, started == .pending);
        try testing.expectEqual(guarded, started.is_locked());
        try testing.expectEqual(count == 0, signed == .empty);
        try testing.expect(!signed.is_locked());
    }
}
