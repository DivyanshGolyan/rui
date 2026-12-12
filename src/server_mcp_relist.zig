const std = @import("std");
const hs = @import("host_settings.zig");
const relist = @import("mcp/relist.zig");
const offered = @import("mcp/offered.zig");
const Listing = @import("mcp/Listing.zig");
const Transport = @import("mcp/Transport.zig");
const tools = @import("tools.zig");
const stderr = @import("stderr.zig");
const store_module = @import("store.zig");
const server_mcp_settings = @import("server_mcp_settings.zig");
const Server = server_mcp_settings.Server;
const Connections = server_mcp_settings.Connections;
const Name = @FieldType(Server, "label");
const Listen = @import("server_mcp_listen.zig").Listen;
const listen_core = @import("mcp/listen.zig");

comptime {
    std.debug.assert(hs.max_mcp_servers <= tools.HostToolSet.max_servers);
}

pub const Relist = struct {
    const Packed = packed struct(u64) { state: u2, last: u2, listen: u2, tools: u26, left_out: u32 };

    const View = struct {
        finished: std.atomic.Value(u64) = .init(0),
        status: std.atomic.Value(u64) = .init(0),
        auth_required: std.atomic.Value(bool) = .init(false),
    };

    allocator: std.mem.Allocator,
    servers: server_mcp_settings.Registry = .{},
    seed: u64,
    slots: [hs.max_mcp_servers]relist.Slot = @splat(.{}),
    asks: [hs.max_mcp_servers]std.atomic.Value(u64) = @splat(std.atomic.Value(u64).init(0)),
    pending: [hs.max_mcp_servers]?*offered.Pending = @splat(null),
    views: [hs.max_mcp_servers]View = @splat(.{}),
    tools: [hs.max_mcp_servers]u28 = @splat(0),
    left_out: [hs.max_mcp_servers]u32 = @splat(0),
    held: ?*[hs.max_mcp_servers]bool = null,
    current: ?std.heap.ArenaAllocator = null,
    kept: [hs.max_mcp_servers]Kept = @splat(.{}),
    reprobed: [hs.max_mcp_servers]u64 = @splat(0),
    listen: Listen,

    io: ?std.Io = null,
    live: server_mcp_settings.Live = undefined,
    mutex: std.Io.Mutex = .init,
    edits: [hs.max_mcp_servers * 2]?Edit = @splat(null),
    capacity: ?*@import("McpCapacity.zig") = null,

    const Edit = struct { label: Name, target: ?*Server, force: bool };
    pub const Snapshot = struct {
        status: enum { connected, connecting, disconnected, authentication_required },
        tools: usize = 0,
        left_out: usize = 0,
        failure: ?[]const u8 = null,
    };

    pub fn enableLive(self: *Relist, io: std.Io, connections: *Connections) void {
        self.io = io;
        self.live = .init(self.allocator, io, connections, &self.servers);
    }

    pub fn lock(self: *Relist) void {
        if (self.io) |io| self.mutex.lockUncancelable(io);
    }

    pub fn unlock(self: *Relist) void {
        if (self.io) |io| self.mutex.unlock(io);
    }

    pub fn inspectServer(self: *Relist, name: []const u8) ?Snapshot {
        self.lock();
        defer self.unlock();
        for (self.edits) |entry| if (entry) |edit| {
            if (std.mem.eql(u8, name, edit.label.slice())) return if (edit.target != null) .{ .status = .connecting } else null;
        };
        const index = self.servers.indexOf(name) orelse return null;
        const view = self.status(index);
        const auth = self.views[index].auth_required.load(.acquire);
        return .{
            .status = switch (view.last) {
                .listed => .connected,
                .never => .connecting,
                .failed => if (auth) .authentication_required else .disconnected,
            },
            .tools = view.tools,
            .left_out = view.left_out,
            .failure = if (view.last != .failed) null else if (auth) "Authentication required" else "Could not list MCP tools",
        };
    }

    pub fn reconcile(self: *Relist, settings: *const hs.Settings, name: []const u8, force: bool) !void {
        if (self.io == null) return error.McpUnavailable;
        var edit: Edit = .{ .label = .{}, .target = null, .force = force };
        try edit.label.set(name);
        for (settings.tools.mcp.slice(), 0..) |*config, index| {
            if (!std.mem.eql(u8, settings.tools.mcp.names[index].slice(), name) or !config.enabled.value) continue;
            const use: @import("McpCapacity.zig").Use = if (config.stdio == null) .http else .child;
            if (self.capacity) |budget| try budget.acquire(use);
            errdefer if (self.capacity) |budget| budget.release(use);
            edit.target = try self.live.prepare(settings, index);
            break;
        }
        errdefer if (edit.target) |server| self.dispose(server);
        self.lock();
        defer self.unlock();
        var free: ?*?Edit = null;
        var projected = self.servers.len;
        var replace: ?*?Edit = null;
        for (&self.edits) |*entry| {
            const prior = entry.* orelse {
                free = entry;
                continue;
            };
            if (prior.label.eql(name)) {
                replace = entry;
                continue;
            }
            const exists = self.servers.indexOf(prior.label.slice()) != null;
            if (!exists and prior.target != null) projected += 1;
            if (exists and prior.target == null) projected -= 1;
        }
        const exists = self.servers.indexOf(name) != null;
        if (!exists and edit.target != null and projected >= hs.max_mcp_servers) return error.McpQueueFull;
        if (replace) |entry| {
            const prior = entry.*.?;
            if (prior.target) |server| self.dispose(server);
            edit.force = edit.force or prior.force or prior.target == null;
            entry.* = if (exists or edit.target != null) edit else null;
        } else if (exists or edit.target != null) {
            const entry = free orelse return error.McpQueueFull;
            entry.* = edit;
        }
    }

    fn dispose(self: *Relist, server: *Server) void {
        const use: @import("McpCapacity.zig").Use = if (server.transport == .stdio) .child else if (server.dynamic) .http else .startup_http;
        Connections.dispose(self.allocator, server);
        if (self.capacity) |budget| budget.release(use);
    }

    fn retire(self: *Relist, server: *Server) void {
        server.next_retired = self.servers.retired;
        self.servers.retired = server;
    }

    fn drain(self: *Relist, now_ms: u64, mode: enum { serving, shutdown }) void {
        var link = &self.servers.retired;
        while (link.*) |server| {
            if (mode == .serving and server.pins != 0) {
                link = &server.next_retired;
                continue;
            }
            if (server.transport == .stdio) if (server.transport.stdio.connection) |child| {
                child.shutdown(now_ms);
                child.step(now_ms);
                if (!child.isReaped()) {
                    link = &server.next_retired;
                    continue;
                }
            };
            link.* = server.next_retired;
            self.dispose(server);
        }
    }

    fn closeLive(self: *Relist) void {
        const io = self.io orelse return;
        for (self.edits) |entry| if (entry) |edit| {
            if (edit.target) |server| self.dispose(server);
        };
        for (self.servers.slice()) |server| {
            if (server.fallback) |old| self.retire(old);
            self.retire(server);
        }
        while (self.servers.retired != null) {
            self.drain(server_mcp_settings.nowMs(io), .shutdown);
            if (self.servers.retired != null) io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn applyEdits(self: *Relist, store: *store_module.Store, now_ms: u64) !bool {
        if (self.io == null) return false;
        var changed = false;
        {
            self.lock();
            defer self.unlock();
            for (&self.edits) |*entry| {
                const edit = entry.* orelse continue;
                if (edit.target != null) continue;
                entry.* = null;
                const index = self.servers.indexOf(edit.label.slice()) orelse continue;
                self.remove(index);
                changed = true;
            }
            for (&self.edits) |*entry| {
                const edit = entry.* orelse continue;
                const server = edit.target.?;
                const index = self.servers.indexOf(server.name()) orelse self.servers.len;
                if (index == self.servers.len) {
                    std.debug.assert(index < hs.max_mcp_servers);
                    self.servers.len += 1;
                } else {
                    self.cancelListing(index, index);
                    const previous = self.servers.entries[index];
                    const working = previous.fallback orelse previous;
                    if (previous != working) self.retire(previous);
                    if (edit.force) {
                        self.retire(working);
                        self.kept[index].deinit();
                        self.kept[index] = .{ .arena = .init(self.allocator) };
                    } else server.fallback = working;
                }
                self.servers.entries[index] = server;
                const generation = self.ask(index);
                self.slots[index] = .{ .asked = generation };
                self.publishView(index);
                entry.* = null;
                changed = true;
            }
        }
        if (changed) try self.publish(store, store.hostTools().host_tool_set, &.{});
        self.drain(now_ms, .serving);
        return changed;
    }

    fn cancelListing(self: *Relist, index: usize, last: usize) void {
        self.listen.discard(index, last);
        if (self.pending[index]) |pending| pending.finish();
        self.pending[index] = self.pending[last];
        self.pending[last] = null;
    }

    fn remove(self: *Relist, index: usize) void {
        const server = self.servers.entries[index];
        if (server.fallback) |old| self.retire(old);
        self.retire(server);
        self.servers.len -= 1;
        const last = self.servers.len;
        self.cancelListing(index, last);
        self.kept[index].deinit();
        inline for (.{ "kept", "slots", "asks", "reprobed", "tools", "left_out", "views" }) |field| {
            @field(self, field)[index] = @field(self, field)[last];
        }
        self.servers.entries[index] = self.servers.entries[last];
        self.kept[last] = .{};
        self.slots[last] = .{};
        self.asks[last] = .init(0);
        self.reprobed[last] = 0;
        self.tools[last] = 0;
        self.left_out[last] = 0;
        self.views[last] = .{};
    }

    const Kept = struct {
        arena: ?std.heap.ArenaAllocator = null,
        entries: []const Listing.Entry = &.{},
        left_out: u32 = 0,

        fn copy(allocator: std.mem.Allocator, listed: []const Listing.Entry, left_out: u32) !Kept {
            var arena = std.heap.ArenaAllocator.init(allocator);
            errdefer arena.deinit();
            const memory = arena.allocator();
            const entries = try memory.alloc(Listing.Entry, listed.len);
            for (listed, entries) |entry, *each| each.* = .{
                .name = try memory.dupe(u8, entry.name),
                .description = if (entry.description) |text| try memory.dupe(u8, text) else null,
                .input_schema = try memory.dupe(u8, entry.input_schema),
            };
            return .{ .arena = arena, .entries = entries, .left_out = left_out };
        }

        fn deinit(self: *Kept) void {
            if (self.arena) |*arena| arena.deinit();
            self.* = .{};
        }
    };

    pub fn init(allocator: std.mem.Allocator, servers: []server_mcp_settings.Server, seed: u64) Relist {
        var owner: Relist = .{ .allocator = allocator, .seed = seed, .listen = Listen.init(allocator, seed) };
        for (servers, 0..) |*server, index| owner.servers.entries[index] = server;
        owner.servers.len = servers.len;
        return owner;
    }

    pub fn deinit(self: *Relist) void {
        self.listen.deinit();
        for (&self.pending) |*slot_pending| {
            if (slot_pending.*) |pending| pending.finish();
            slot_pending.* = null;
        }
        for (&self.kept) |*each| each.deinit();
        if (self.current) |*arena| arena.deinit();
        self.current = null;
        self.closeLive();
    }

    pub fn ask(self: *Relist, index: usize) u64 {
        return self.asks[index].fetchAdd(1, .acq_rel) + 1;
    }

    pub const Asked = struct { server: Name, generation: u64 };

    pub fn signedIn(self: *Relist, url: []const u8) void {
        self.lock();
        defer self.unlock();
        for (self.servers.slice(), 0..) |server, index| {
            if (server.transport != .http) continue;
            const target = &server.transport.http;
            if (target.sign_in != null and target.url.eql(url)) _ = self.ask(index);
        }
    }

    pub fn askAll(self: *Relist, only: ?[]const u8, out: *[hs.max_mcp_servers]Asked) usize {
        self.lock();
        defer self.unlock();
        var count: usize = 0;
        for (self.servers.slice(), 0..) |server, index| {
            if (only) |name| if (!std.mem.eql(u8, name, server.name())) continue;
            out[count] = .{ .server = server.label, .generation = self.ask(index) };
            count += 1;
        }
        return count;
    }

    pub fn status(self: *const Relist, index: usize) relist.Status {
        const view = &self.views[index];
        const finished = view.finished.load(.acquire);
        const packed_status: Packed = @bitCast(view.status.load(.acquire));
        return .{ .state = @fromBackingInt(@intCast(packed_status.state)), .last = @fromBackingInt(@intCast(packed_status.last)), .finished = finished, .tools = packed_status.tools, .left_out = packed_status.left_out };
    }

    pub fn streamState(self: *const Relist, index: usize) listen_core.State {
        const packed_status: Packed = @bitCast(self.views[index].status.load(.acquire));
        return @fromBackingInt(@intCast(packed_status.listen));
    }

    fn publishView(self: *Relist, index: usize) void {
        const slot = &self.slots[index];
        const view = &self.views[index];
        const packed_status: Packed = .{ .state = @backingInt(slot.state), .last = @backingInt(slot.last), .listen = @backingInt(self.listen.state(index)), .tools = @intCast(self.tools[index]), .left_out = self.left_out[index] };
        view.status.store(@bitCast(packed_status), .release);
        view.finished.store(slot.finished, .release);
    }

    pub fn listing(self: *const Relist) bool {
        for (self.pending) |pending| if (pending != null) return true;
        return false;
    }

    pub fn wakeAt(self: *const Relist) ?u64 {
        var earliest: ?u64 = self.listen.wakeAt(self.servers.slice());
        if (self.servers.wakeAt()) |at| earliest = if (earliest) |prior| @min(prior, at) else at;
        for (self.slots[0..self.servers.len], self.servers.slice()) |*slot, server| {
            if (server.link() != .probing) {
                if (slot.wakeAt()) |at| earliest = if (earliest) |prior| @min(prior, at) else at;
            }
        }
        return earliest;
    }

    pub fn startup(self: *Relist, io: std.Io, store: *store_module.Store, saved: ?*const tools.HostToolSet, stop: ?*const std.atomic.Value(bool)) !void {
        var held: [hs.max_mcp_servers]bool = @splat(false);
        self.held = &held;
        defer self.held = null;
        for (0..self.servers.len) |index| _ = self.ask(index);
        while (true) {
            if (stop) |cancel| if (cancel.load(.acquire)) return error.Stopped;
            var failure: ?anyerror = null;
            _ = self.service(store, server_mcp_settings.nowMs(io), &failure);
            if (failure) |err| return err;
            if (self.firstAttemptsEnded()) break;
            var fds: [hs.max_mcp_servers * server_mcp_settings.pollfds_per_child]std.posix.pollfd = undefined;
            const polled = self.servers.pollfds(&fds);
            var http_client: ?*Transport = null;
            for (self.pending[0..self.servers.len], held[0..self.servers.len]) |slot_pending, waiting| if (slot_pending) |pending| if (!waiting) {
                if (pending.httpClient()) |client| http_client = client;
            };
            if (polled.len == 0) {
                if (http_client) |client| client.wait(100) else _ = std.posix.poll(polled, 100) catch {};
            } else _ = std.posix.poll(polled, if (http_client != null) 5 else 100) catch {};
        }
        try self.publish(store, saved, held[0..self.servers.len]);
        const now_ms = server_mcp_settings.nowMs(io);
        for (0..self.servers.len) |index| if (held[index]) self.settle(index, .listed, now_ms);
        for (0..self.servers.len) |index| self.publishView(index);
    }

    fn firstAttemptsEnded(self: *const Relist) bool {
        for (self.slots[0..self.servers.len], 0..) |slot, index| if (slot.finished == 0 and !self.held.?[index]) return false;
        return true;
    }

    pub fn settleForTesting(self: *Relist, io: std.Io, store: *store_module.Store, now_ms: u64) !?anyerror {
        if (!@import("builtin").is_test) @compileError("test-only driver");
        const poll = @import("test_poll");
        const Drive = struct {
            owner: *Relist,
            store: *store_module.Store,
            now_ms: u64,
            failure: ?anyerror = null,
            fn settled(drive: *@This()) bool {
                _ = drive.owner.service(drive.store, drive.now_ms, &drive.failure);
                if (drive.failure != null) return true;
                if (drive.owner.listing()) return false;
                for (drive.owner.slots[0..drive.owner.servers.len]) |*slot| if (slot.due(drive.now_ms)) return false;
                for (drive.owner.listen.lines[0..drive.owner.servers.len]) |line| if (line.state == .opening) return false;
                return true;
            }
        };
        var drive: Drive = .{ .owner = self, .store = store, .now_ms = now_ms };
        try poll.waitUntil(io, poll.after(io, .fromSeconds(30)), &drive, Drive.settled);
        return drive.failure;
    }

    pub fn service(self: *Relist, store: *store_module.Store, now_ms: u64, failure: *?anyerror) bool {
        var progress = self.applyEdits(store, now_ms) catch |err| {
            failure.* = err;
            return false;
        };
        var ready = self.servers.service(self.allocator, now_ms);
        while (ready.findFirstSet()) |index| {
            ready.unset(index);
            if (self.held == null) _ = self.ask(index);
            self.listen.reset(index, .{ .reconnect = now_ms });
            progress = true;
        }
        for (0..self.servers.len) |index| {
            const want = self.asks[index].load(.acquire);
            if (want != self.reprobed[index]) {
                self.reprobed[index] = want;
                self.listen.reset(index, .reprobe);
            }
        }
        if (self.held == null) {
            var asked = self.listen.service(self.servers.slice(), now_ms);
            while (asked.findFirstSet()) |index| {
                asked.unset(index);
                _ = self.ask(index);
            }
            for (0..self.servers.len) |index| self.publishView(index);
        }
        for (0..self.servers.len) |index| {
            const want = self.asks[index].load(.acquire);
            while (self.slots[index].asked < want) {
                _ = self.slots[index].want();
                progress = true;
            }
        }
        for (0..self.servers.len) |index| {
            if (self.held) |held| if (held[index]) continue;
            const slot = &self.slots[index];
            if (self.pending[index]) |pending| switch (pending.advance(now_ms)) {
                .waiting => if (pending.expired(now_ms)) {
                    self.diagnoseFailure(index);
                    self.settle(index, .failed, now_ms);
                    progress = true;
                },
                .listed => {
                    progress = true;
                    if (self.held) |held| {
                        held[index] = true;
                        continue;
                    }
                    var landed: [hs.max_mcp_servers]bool = @splat(false);
                    landed[index] = true;
                    self.publish(store, store.hostTools().host_tool_set, landed[0..self.servers.len]) catch |err| {
                        failure.* = err;
                        self.settle(index, .failed, now_ms);
                        return progress;
                    };
                    self.settle(index, .listed, now_ms);
                },
                .failed => {
                    self.diagnoseFailure(index);
                    self.settle(index, .failed, now_ms);
                    progress = true;
                },
            };
            if (self.pending[index] == null and self.servers.entries[index].link() != .probing and slot.due(now_ms)) {
                slot.begin();
                self.publishView(index);
                progress = true;
                self.pending[index] = self.startList(index, now_ms) catch {
                    self.diagnoseFailure(index);
                    self.settle(index, .authentication_required, now_ms);
                    continue;
                };
                if (self.pending[index] == null) {
                    self.diagnoseFailure(index);
                    self.settle(index, .failed, now_ms);
                }
            }
        }
        return progress;
    }

    fn startList(self: *Relist, index: usize, now_ms: u64) error{AuthenticationRequired}!?*offered.Pending {
        const server = self.servers.entries[index];
        server.listing_generation = null;
        const target: Listing.Target = switch (server.link()) {
            .http => switch (server.httpTarget() orelse return null) {
                .ready => |ready| ready: {
                    server.listing_generation = ready.generation;
                    break :ready .{ .http = ready.server };
                },
                .hold => return null,
                .sign_in => return error.AuthenticationRequired,
            },
            .connected => |connection| .{ .stdio = connection },
            .probing, .unavailable => return null,
        };
        return offered.Pending.start(self.allocator, target, server.name(), server_mcp_settings.client, now_ms);
    }

    fn settle(self: *Relist, index: usize, result: enum { listed, failed, authentication_required }, now_ms: u64) void {
        const server = self.servers.entries[index];
        const pending = self.pending[index];
        const refusal = if (pending) |list| list.listing.auth_refusal else null;
        const outcome: relist.Outcome = switch (result) {
            .listed => listed: {
                if (self.slots[index].last == .failed) self.listen.reset(index, .reprobe);
                if (server.fallback) |old| self.retire(old);
                server.fallback = null;
                break :listed .{ .listed = .{
                    .ttl_ms = pending.?.ttlMs(),
                    .seed = relist.mix(self.seed, index, self.slots[index].started, now_ms),
                } };
            },
            .failed, .authentication_required => .failed,
        };
        if (refusal) |reason| {
            if (server.listing_generation) |generation| server.transport.http.sign_in.?.refused(generation, if (reason == .unauthorized) .unauthorized else .insufficient_scope);
        }
        self.views[index].auth_required.store(result == .authentication_required or refusal != null, .release);
        if (pending) |list| list.finish();
        self.pending[index] = null;
        self.slots[index].end(outcome, now_ms);
        self.publishView(index);
    }

    fn countOwned(set: *const tools.HostToolSet, name: []const u8) u28 {
        var count: usize = 0;
        for (set.records) |record| {
            if (record.owner == .mcp and std.mem.eql(u8, record.server, name)) count += 1;
        }
        return @intCast(count);
    }

    fn diagnoseFailure(self: *const Relist, index: usize) void {
        stderr.diagnostic("rui: MCP server {s} did not list its tools; keeping its saved tools\n", .{self.servers.entries[index].name()});
    }

    fn publish(self: *Relist, store: *store_module.Store, base: ?*const tools.HostToolSet, landed: []const bool) !void {
        var next: [hs.max_mcp_servers]Kept = @splat(.{});
        errdefer for (&next) |*each| each.deinit();
        for (landed, 0..) |listed, index| if (listed) {
            const pending = self.pending[index].?;
            next[index] = try Kept.copy(self.allocator, pending.listed(), pending.leftOut());
        };
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const memory = arena.allocator();
        const sources = try memory.alloc(offered.Source, self.servers.len);
        for (self.servers.slice(), sources, 0..) |server, *source, index| {
            const kept = if (next[index].arena != null) &next[index] else &self.kept[index];
            source.* = .{
                .server = server.name(),
                .listed = if (kept.arena != null) kept.entries else null,
                .listed_left_out = kept.left_out,
            };
        }
        var report: offered.Report = .{};
        const set = try offered.merge(memory, base, sources, &report);
        for (report.drops) |drop| stderr.diagnostic("rui: MCP server {s}: tool {s} left out: {s}\n", .{ self.servers.entries[drop.source].name(), drop.name, drop.reason.text() });
        const owned = try memory.create(tools.HostToolSet);
        owned.* = set;
        try store_module.opening.saveHostToolSet(store, owned);

        for (&next, &self.kept) |*copy, *kept| if (copy.arena != null) {
            kept.deinit();
            kept.* = copy.*;
            copy.* = .{};
        };
        for (self.servers.slice(), 0..) |server, index| {
            self.tools[index] = countOwned(owned, server.name());
            self.left_out[index] = sources[index].listed_left_out + report.droppedFrom(index);
            self.publishView(index);
        }
        if (self.current) |*previous| previous.deinit();
        self.current = arena;
    }
};

fn listReply(comptime names: []const []const u8) []const u8 {
    const Script = @import("mcp/test_server.zig");
    const body = comptime blk: {
        var text: []const u8 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[";
        for (names, 0..) |name, index| {
            if (index != 0) text = text ++ ",";
            text = text ++ "{\"name\":\"" ++ name ++ "\",\"inputSchema\":{\"type\":\"object\"}}";
        }
        break :blk text ++ "]}}";
    };
    return Script.jsonReply(body);
}

test "a re-list of one server decides every server's names from the lists now in force" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    const io = std.testing.io;
    var docs_script: Script = .{ .reply = listReply(&.{"search"}) };
    try docs_script.start();
    defer docs_script.stop();
    var notes_script: Script = .{ .reply = listReply(&.{"keep"}), .more = &.{
        listReply(&.{ "search", "keep" }),
        listReply(&.{ "search", "keep", "docs__search" }),
        listReply(&.{"keep"}),
    } };
    try notes_script.start();
    defer notes_script.stop();
    var docs_url: [128]u8 = undefined;
    var notes_url: [128]u8 = undefined;
    var docs: server_mcp_settings.Server = .{ .background_after_ms = null };
    try docs.label.set("docs");
    @memcpy(docs.transport.http.token.bytes[0..6], "secret");
    docs.transport.http.token.len = 6;
    try docs.transport.http.url.set(try std.fmt.bufPrint(&docs_url, "http://127.0.0.1:{d}/mcp", .{docs_script.port}));
    try docs.attach(&mcp_client);
    var notes: server_mcp_settings.Server = .{ .background_after_ms = null };
    try notes.label.set("notes");
    @memcpy(notes.transport.http.token.bytes[0..6], "secret");
    notes.transport.http.token.len = 6;
    try notes.transport.http.url.set(try std.fmt.bufPrint(&notes_url, "http://127.0.0.1:{d}/mcp", .{notes_script.port}));
    try notes.attach(&mcp_client);
    var servers = [_]server_mcp_settings.Server{ docs, notes };
    var owner = Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;

    _ = owner.ask(0);
    _ = owner.ask(1);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expectEqualStrings("docs", storage.hostTools().host_tool_set.records[storage.hostTools().host_tool_set.find("search").?].server);

    _ = owner.ask(1);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    var set = storage.hostTools().host_tool_set;
    try std.testing.expectEqual(@as(?usize, null), set.find("search"));
    try std.testing.expectEqualStrings("docs", set.records[set.find("docs__search").?].server);
    try std.testing.expectEqualStrings("notes", set.records[set.find("notes__search").?].server);
    try std.testing.expectEqual(1, owner.status(0).tools);
    try std.testing.expectEqual(0, owner.status(0).left_out);

    _ = owner.ask(1);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    set = storage.hostTools().host_tool_set;
    try std.testing.expectEqual(0, owner.status(0).tools);
    try std.testing.expectEqual(1, owner.status(0).left_out);
    try std.testing.expectEqualStrings("notes", set.records[set.find("docs__search").?].server);

    _ = owner.ask(1);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    set = storage.hostTools().host_tool_set;
    try std.testing.expectEqualStrings("docs", set.records[set.find("search").?].server);
    try std.testing.expectEqual(@as(?usize, null), set.find("docs__search"));
    try std.testing.expectEqual(1, owner.status(0).tools);
    try std.testing.expectEqual(0, owner.status(0).left_out);
    try std.testing.expectEqual(@as(usize, 1), docs_script.requests.load(.acquire));
}

test "re-list folds asks made during a list into one more list" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    const first = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"alpha\",\"inputSchema\":{\"type\":\"object\"}}]}}");
    const second = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"beta\",\"inputSchema\":{\"type\":\"object\"}}]}}");
    var script: Script = .{ .reply = first, .more = &.{second} };
    try script.start();
    defer script.stop();
    var url: [128]u8 = undefined;
    var server: server_mcp_settings.Server = .{ .background_after_ms = null };
    try server.label.set("docs");
    @memcpy(server.transport.http.token.bytes[0..6], "secret");
    server.transport.http.token.len = 6;
    try server.transport.http.url.set(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/mcp", .{script.port}));
    try server.attach(&mcp_client);
    var servers = [_]server_mcp_settings.Server{server};
    var owner = Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
    defer storage.close() catch unreachable;

    _ = owner.ask(0);
    _ = owner.ask(0);
    var failure: ?anyerror = null;
    _ = owner.service(&storage, 0, &failure);
    _ = owner.ask(0);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(std.testing.io, &storage, 0));
    try std.testing.expectEqual(@as(u64, 3), owner.slots[0].finished);
    try std.testing.expectEqual(@as(?anyerror, null), failure);
    try std.testing.expectEqual(@as(usize, 2), script.requests.load(.acquire));
    try std.testing.expect(storage.hostTools().host_tool_set.find("beta") != null);
    try std.testing.expect(storage.hostTools().host_tool_set.find("alpha") == null);
}

test "a list in flight keeps its generation: an ask made mid-list waits for the next list" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    const poll = @import("test_poll");
    const io = std.testing.io;
    const first = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"alpha\",\"inputSchema\":{\"type\":\"object\"}}]}}");
    const second = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"beta\",\"inputSchema\":{\"type\":\"object\"}}]}}");
    var script: Script = .{ .reply = first, .more = &.{second} };
    try script.start();
    defer script.stop();
    var url: [128]u8 = undefined;
    var server: server_mcp_settings.Server = .{ .background_after_ms = null };
    try server.label.set("docs");
    @memcpy(server.transport.http.token.bytes[0..6], "secret");
    server.transport.http.token.len = 6;
    try server.transport.http.url.set(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/mcp", .{script.port}));
    try server.attach(&mcp_client);
    var servers = [_]server_mcp_settings.Server{server};
    var owner = Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;

    const Reach = struct {
        owner: *Relist,
        storage: *store_module.Store,
        target: u64,
        failure: ?anyerror = null,

        fn reached(drive: *@This()) bool {
            _ = drive.owner.service(drive.storage, 0, &drive.failure);
            return drive.failure != null or drive.owner.status(0).finished >= drive.target;
        }
    };

    try std.testing.expectEqual(@as(u64, 1), owner.ask(0));
    var begin_failure: ?anyerror = null;
    _ = owner.service(&storage, 0, &begin_failure);
    try std.testing.expect(owner.listing());
    try std.testing.expectEqual(@as(u64, 2), owner.ask(0));

    var landing: Reach = .{ .owner = &owner, .storage = &storage, .target = 1 };
    try poll.waitUntil(io, poll.after(io, .fromSeconds(30)), &landing, Reach.reached);
    try std.testing.expectEqual(@as(?anyerror, null), landing.failure);
    try std.testing.expectEqual(@as(u64, 1), owner.status(0).finished);
    try std.testing.expect(owner.listing());

    var reaching: Reach = .{ .owner = &owner, .storage = &storage, .target = 2 };
    try poll.waitUntil(io, poll.after(io, .fromSeconds(30)), &reaching, Reach.reached);
    try std.testing.expectEqual(@as(?anyerror, null), reaching.failure);
    try std.testing.expectEqual(@as(u64, 2), owner.status(0).finished);
    try std.testing.expectEqual(@as(usize, 2), script.requests.load(.acquire));
    try std.testing.expect(storage.hostTools().host_tool_set.find("beta") != null);
}

test "published status follows each list and keeps its tool count through a failed list" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    const alpha = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"alpha\",\"inputSchema\":{\"type\":\"object\"}}]}}");
    const alpha_beta = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"alpha\",\"inputSchema\":{\"type\":\"object\"}},{\"name\":\"beta\",\"inputSchema\":{\"type\":\"object\"}}]}}");
    const partial = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"unpublished\",\"inputSchema\":{\"type\":\"object\"}}],\"nextCursor\":\"more\"}}");
    const down = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n";
    var script: Script = .{ .reply = alpha, .more = &.{ partial, down, alpha_beta } };
    try script.start();
    defer script.stop();
    var url: [128]u8 = undefined;
    var server: server_mcp_settings.Server = .{ .background_after_ms = null };
    try server.label.set("docs");
    @memcpy(server.transport.http.token.bytes[0..6], "secret");
    server.transport.http.token.len = 6;
    try server.transport.http.url.set(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/mcp", .{script.port}));
    try server.attach(&mcp_client);
    var servers = [_]server_mcp_settings.Server{server};
    var owner = Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
    defer storage.close() catch unreachable;

    try std.testing.expectEqual(relist.Status{ .state = .idle, .last = .never, .finished = 0, .tools = 0, .left_out = 0 }, owner.status(0));

    const first = owner.ask(0);
    try serviceUntilFinished(&owner, &storage, first);
    try std.testing.expectEqual(relist.Status{ .state = .idle, .last = .listed, .finished = 1, .tools = 1, .left_out = 0 }, owner.status(0));

    const second = owner.ask(0);
    try serviceUntilFinishedQuietly(&owner, &storage, second);
    try std.testing.expectEqual(relist.Status{ .state = .waiting, .last = .failed, .finished = 2, .tools = 1, .left_out = 0 }, owner.status(0));
    try std.testing.expect(storage.hostTools().host_tool_set.find("alpha") != null);
    try std.testing.expect(storage.hostTools().host_tool_set.find("unpublished") == null);

    const third = owner.ask(0);
    try serviceUntilFinished(&owner, &storage, third);
    try std.testing.expectEqual(relist.Status{ .state = .idle, .last = .listed, .finished = 3, .tools = 2, .left_out = 0 }, owner.status(0));
    try std.testing.expect(storage.hostTools().host_tool_set.find("beta") != null);
}

fn serviceUntilFinishedQuietly(owner: *Relist, storage: *store_module.Store, generation: u64) !void {
    var pipe: [2]c_int = undefined;
    if (std.c.pipe(&pipe) != 0) return error.SystemResources;
    const saved = std.c.dup(2);
    if (saved < 0 or std.c.dup2(pipe[1], 2) < 0) return error.TestUnexpectedResult;
    const result = serviceUntilFinished(owner, storage, generation);
    _ = std.c.dup2(saved, 2);
    _ = std.c.close(saved);
    _ = std.c.close(pipe[1]);
    defer _ = std.c.close(pipe[0]);
    try result;
    var buffer: [256]u8 = undefined;
    const read = std.c.read(pipe[0], &buffer, buffer.len);
    try std.testing.expect(read > 0);
    try std.testing.expect(std.mem.indexOf(u8, buffer[0..@intCast(read)], "did not list its tools") != null);
}

fn serviceUntilFinished(owner: *Relist, storage: *store_module.Store, generation: u64) !void {
    var failure: ?anyerror = null;
    var attempts: usize = 0;
    while (owner.status(0).finished < generation or owner.listing()) : (attempts += 1) {
        if (attempts == 1000) return error.ListDidNotFinish;
        if (owner.pending[0]) |pending| if (pending.httpClient()) |client| client.wait(100);
        _ = owner.service(storage, 0, &failure);
    }
    try std.testing.expectEqual(@as(?anyerror, null), failure);
}

fn oneServer(mcp_client: *Transport, name: []const u8, port: u16) !server_mcp_settings.Server {
    var server: server_mcp_settings.Server = .{ .background_after_ms = null };
    try server.label.set(name);
    @memcpy(server.transport.http.token.bytes[0..6], "secret");
    server.transport.http.token.len = 6;
    var url: [128]u8 = undefined;
    try server.transport.http.url.set(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/mcp", .{port}));
    try server.attach(mcp_client);
    return server;
}

test "EXR-70 a list with a ttlMs re-lists once the clock passes its deadline, not before" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    const io = std.testing.io;
    const timed = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ttlMs\":120000,\"tools\":[{\"name\":\"search\",\"inputSchema\":{\"type\":\"object\"}}]}}");
    var script: Script = .{ .reply = timed, .more = &.{timed} };
    try script.start();
    defer script.stop();
    var servers = [_]server_mcp_settings.Server{try oneServer(&mcp_client, "docs", script.port)};
    var owner = Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;

    _ = owner.ask(0);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expectEqual(@as(usize, 1), script.requests.load(.acquire));

    const deadline = owner.wakeAt().?;
    try std.testing.expect(deadline >= 120_000 and deadline <= 132_000);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, deadline - 1));
    try std.testing.expectEqual(@as(usize, 1), script.requests.load(.acquire));

    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, deadline));
    try std.testing.expectEqual(@as(usize, 2), script.requests.load(.acquire));
    try std.testing.expect(storage.hostTools().host_tool_set.find("search") != null);
}

test "EXR-70 a list without a ttlMs never re-lists by time" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    const io = std.testing.io;
    const untimed = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"keep\",\"inputSchema\":{\"type\":\"object\"}}]}}");
    var script: Script = .{ .reply = untimed };
    try script.start();
    defer script.stop();
    var servers = [_]server_mcp_settings.Server{try oneServer(&mcp_client, "notes", script.port)};
    var owner = Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;

    _ = owner.ask(0);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expectEqual(@as(?u64, null), owner.wakeAt());
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, std.math.maxInt(u64)));
    try std.testing.expectEqual(@as(usize, 1), script.requests.load(.acquire));
}

test "EXR-70 startup sets the deadline of a list that lands before the Host serves" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    const io = std.testing.io;
    const timed = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ttlMs\":120000,\"tools\":[{\"name\":\"search\",\"inputSchema\":{\"type\":\"object\"}}]}}");
    var script: Script = .{ .reply = timed };
    try script.start();
    defer script.stop();
    var servers = [_]server_mcp_settings.Server{try oneServer(&mcp_client, "docs", script.port)};
    var owner = Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;

    try owner.startup(io, &storage, null, null);
    try std.testing.expectEqual(@as(usize, 1), script.requests.load(.acquire));
    try std.testing.expect(owner.wakeAt() != null);
    try std.testing.expect(storage.hostTools().host_tool_set.find("search") != null);
}

test "EXR-70 each ttl cycle of one list draws its own jitter" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    const io = std.testing.io;
    const timed = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ttlMs\":120000,\"tools\":[{\"name\":\"search\",\"inputSchema\":{\"type\":\"object\"}}]}}");
    var script: Script = .{ .reply = timed, .more = &.{ timed, timed } };
    try script.start();
    defer script.stop();
    var servers = [_]server_mcp_settings.Server{try oneServer(&mcp_client, "docs", script.port)};
    var owner = Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;

    _ = owner.ask(0);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    const first_deadline = owner.wakeAt().?;
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, first_deadline));
    const second_deadline = owner.wakeAt().?;
    try std.testing.expectEqual(@as(usize, 2), script.requests.load(.acquire));
    try std.testing.expect(second_deadline - first_deadline >= 120_000);
    try std.testing.expect(second_deadline - first_deadline - 120_000 != first_deadline - 120_000);
}

test "EXR-70 a publish that fails leaves the retry to backoff" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    const io = std.testing.io;
    const timed = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ttlMs\":120000,\"tools\":[{\"name\":\"search\",\"inputSchema\":{\"type\":\"object\"}}]}}");
    var script: Script = .{ .reply = timed, .more = &.{timed} };
    try script.start();
    defer script.stop();
    var servers = [_]server_mcp_settings.Server{try oneServer(&mcp_client, "docs", script.port)};
    var owner = Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;

    _ = owner.ask(0);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expect(owner.slots[0].stale_at_ms != null);

    const deadline = owner.wakeAt().?;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var failure: ?anyerror = null;
    _ = owner.service(&storage, deadline, &failure);
    try std.testing.expect(owner.listing());
    owner.allocator = failing.allocator();
    var attempts: usize = 0;
    while (failure == null) : (attempts += 1) {
        if (attempts == 1000) return error.ListDidNotFinish;
        if (owner.pending[0]) |pending| if (pending.httpClient()) |client| client.wait(100);
        _ = owner.service(&storage, deadline, &failure);
    }
    owner.allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(?anyerror, error.OutOfMemory), failure);

    try std.testing.expectEqual(@as(?u64, null), owner.slots[0].stale_at_ms);
    try std.testing.expectEqual(relist.State.waiting, owner.slots[0].state);
    try std.testing.expectEqual(owner.slots[0].retry_at_ms, owner.wakeAt().?);
}

const ListenWant = struct {
    requests: usize,
    opens: ?u64 = null,
    state: ?listen_core.State = null,
    tool: ?[]const u8 = null,
};

fn listenUntil(owner: *Relist, storage: *store_module.Store, now_ms: u64, script: *const @import("mcp/test_server.zig"), listening: *const @import("mcp/test_server.zig").Listening, want: ListenWant) !void {
    const poll = @import("test_poll");
    const Drive = struct {
        owner: *Relist,
        storage: *store_module.Store,
        script: *const @import("mcp/test_server.zig"),
        listening: *const @import("mcp/test_server.zig").Listening,
        now_ms: u64,
        want: ListenWant,
        failure: ?anyerror = null,
        fn reached(drive: *@This()) bool {
            _ = drive.owner.service(drive.storage, drive.now_ms, &drive.failure);
            if (drive.failure != null) return true;
            if (drive.owner.listing()) return false;
            for (drive.owner.slots[0..drive.owner.servers.len]) |*slot| if (slot.due(drive.now_ms)) return false;
            if (drive.script.requests.load(.acquire) != drive.want.requests) return false;
            if (drive.want.opens) |opens| if (drive.listening.opens.load(.acquire) != opens) return false;
            if (drive.want.state) |state| if (drive.owner.listen.state(0) != state) return false;
            if (drive.want.tool) |tool| if (drive.storage.hostTools().host_tool_set.find(tool) == null) return false;
            return true;
        }
    };
    var drive: Drive = .{ .owner = owner, .storage = storage, .script = script, .listening = listening, .now_ms = now_ms, .want = want };
    try poll.waitUntil(std.testing.io, poll.after(std.testing.io, .fromSeconds(30)), &drive, Drive.reached);
    try std.testing.expectEqual(@as(?anyerror, null), drive.failure);
}

test "EXR-88 a pushed list_changed leads to exactly one re-list that lands" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    var listening: Script.Listening = .{};
    var script: Script = .{
        .reply = listReply(&.{"alpha"}),
        .more = &.{
            listReply(&.{"alpha"}),
            listReply(&.{ "alpha", "beta" }),
        },
        .listening = &listening,
    };
    try script.start();
    defer script.stop();
    var servers = [_]server_mcp_settings.Server{try oneServer(&mcp_client, "docs", script.port)};
    var owner = Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
    defer storage.close() catch unreachable;

    _ = owner.ask(0);
    try listenUntil(&owner, &storage, 0, &script, &listening, .{ .requests = 2, .opens = 1, .state = .open });

    listening.push("data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n\n");
    try listenUntil(&owner, &storage, 0, &script, &listening, .{ .requests = 3, .tool = "beta" });
    try std.testing.expectEqual(owner.asks[0].load(.acquire), owner.status(0).finished);
    listening.finish();
}

test "EXR-89 a dropped listen stream reopens after its backoff, and its new acknowledgment asks one re-list" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    var listening: Script.Listening = .{};
    var script: Script = .{ .reply = listReply(&.{"alpha"}), .more = &.{ listReply(&.{"alpha"}), listReply(&.{"alpha"}) }, .listening = &listening };
    try script.start();
    defer script.stop();
    var servers = [_]server_mcp_settings.Server{try oneServer(&mcp_client, "docs", script.port)};
    var owner = Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
    defer storage.close() catch unreachable;

    _ = owner.ask(0);
    try listenUntil(&owner, &storage, 0, &script, &listening, .{ .requests = 2, .opens = 1, .state = .open });
    try std.testing.expectEqual(@as(?u64, null), owner.wakeAt());

    listening.drop();
    try listenUntil(&owner, &storage, 0, &script, &listening, .{ .requests = 2, .state = .off });
    const reopen = owner.wakeAt().?;
    try std.testing.expect(reopen >= 1_000);

    var early_failure: ?anyerror = null;
    _ = owner.service(&storage, reopen - 1, &early_failure);
    try std.testing.expectEqual(@as(u64, 1), listening.opens.load(.acquire));
    try std.testing.expectEqual(reopen, owner.wakeAt().?);

    try listenUntil(&owner, &storage, reopen, &script, &listening, .{ .requests = 3, .opens = 2, .state = .open });
    listening.finish();
}

test "EXR-90 a refusing listen stream is not reopened by time, and a client reload probes it again" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    const cases = [_]Script.Listening.Opening{ .{ .status = 405 }, .{ .acknowledge = .{ .tools = false } } };
    for (cases) |opening| {
        var listening: Script.Listening = .{ .opening = opening };
        var script: Script = .{ .reply = listReply(&.{"alpha"}), .more = &.{listReply(&.{"alpha"})}, .listening = &listening };
        try script.start();
        defer script.stop();
        var servers = [_]server_mcp_settings.Server{try oneServer(&mcp_client, "docs", script.port)};
        var owner = Relist.init(std.testing.allocator, &servers, 1);
        defer owner.deinit();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store_module.Store = undefined;
        try store_module_testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
        defer storage.close() catch unreachable;

        _ = owner.ask(0);
        try listenUntil(&owner, &storage, 0, &script, &listening, .{ .requests = 1, .state = .unsupported });
        try std.testing.expectEqual(@as(?u64, null), owner.wakeAt());
        var failure: ?anyerror = null;
        _ = owner.service(&storage, std.math.maxInt(u64), &failure);
        try std.testing.expectEqual(@as(u64, 1), owner.listen.lines[0].opens);

        _ = owner.ask(0);
        try listenUntil(&owner, &storage, 0, &script, &listening, .{ .requests = 2, .state = .unsupported });
        try std.testing.expectEqual(@as(u64, 2), owner.listen.lines[0].opens);
    }
}

test "EXR-91 a held listen stream is not a list in flight, and a dropped one wakes the owner at its reopen time" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    var listening: Script.Listening = .{};
    var script: Script = .{ .reply = listReply(&.{"alpha"}), .more = &.{listReply(&.{"alpha"})}, .listening = &listening };
    try script.start();
    defer script.stop();
    var servers = [_]server_mcp_settings.Server{try oneServer(&mcp_client, "docs", script.port)};
    var owner = Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
    defer storage.close() catch unreachable;

    _ = owner.ask(0);
    try listenUntil(&owner, &storage, 0, &script, &listening, .{ .requests = 2, .opens = 1, .state = .open });
    try std.testing.expect(!owner.listing());

    listening.drop();
    try listenUntil(&owner, &storage, 0, &script, &listening, .{ .requests = 2, .state = .off });
    try std.testing.expectEqual(owner.listen.lines[0].retry_at_ms, owner.wakeAt().?);
    listening.finish();
}

test "EXR-94 a client ask after a stream-driven re-list lists the server again, and its generation finishes" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    var listening: Script.Listening = .{};
    var script: Script = .{ .reply = listReply(&.{"alpha"}), .more = &.{ listReply(&.{"alpha"}), listReply(&.{ "alpha", "beta" }) }, .listening = &listening };
    try script.start();
    defer script.stop();
    var servers = [_]server_mcp_settings.Server{try oneServer(&mcp_client, "docs", script.port)};
    var owner = Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
    defer storage.close() catch unreachable;

    _ = owner.ask(0);
    try listenUntil(&owner, &storage, 0, &script, &listening, .{ .requests = 2, .opens = 1, .state = .open });

    const generation = owner.ask(0);
    try listenUntil(&owner, &storage, 0, &script, &listening, .{ .requests = 3, .tool = "beta" });
    try std.testing.expectEqual(generation, owner.status(0).finished);
    listening.finish();
}

test "EXR-90 a list that recovers probes a refusing stream again, once" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    var listening: Script.Listening = .{ .opening = .{ .status = 405 } };
    const failing = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    var script: Script = .{ .reply = failing, .more = &.{ listReply(&.{"alpha"}), listReply(&.{"alpha"}) }, .listening = &listening };
    try script.start();
    defer script.stop();
    var servers = [_]server_mcp_settings.Server{try oneServer(&mcp_client, "docs", script.port)};
    var owner = Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
    defer storage.close() catch unreachable;

    _ = owner.ask(0);
    try listenUntil(&owner, &storage, 0, &script, &listening, .{ .requests = 1, .state = .unsupported });
    try std.testing.expect(owner.status(0).last == .failed);
    const opens_before = owner.listen.lines[0].opens;
    const retry_at = owner.slots[0].retry_at_ms;

    try listenUntil(&owner, &storage, retry_at, &script, &listening, .{ .requests = 2, .tool = "alpha", .state = .unsupported });
    try std.testing.expectEqual(opens_before + 1, owner.listen.lines[0].opens);
    try std.testing.expectEqual(@as(u64, 0), listening.opens.load(.acquire));
}

test "EXR-88 two notices that arrive while a list is in flight fold into one more list" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const store_module_testing = @import("store.zig").testing;
    var listening: Script.Listening = .{};
    var script: Script = .{
        .reply = listReply(&.{"alpha"}),
        .more = &.{
            listReply(&.{"alpha"}),
            listReply(&.{"alpha"}),
            listReply(&.{ "alpha", "beta", "gamma" }),
        },
        .listening = &listening,
        .gate_request = 3,
    };
    try script.start();
    defer script.stop();
    var servers = [_]server_mcp_settings.Server{try oneServer(&mcp_client, "docs", script.port)};
    var owner = Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
    defer storage.close() catch unreachable;

    _ = owner.ask(0);
    try listenUntil(&owner, &storage, 0, &script, &listening, .{ .requests = 2, .opens = 1, .state = .open });

    const generation = owner.ask(0);
    const Wait = struct {
        owner: *Relist,
        storage: *store_module.Store,
        script: *const Script,
        requests: usize,
        asks_at_least: u64,
        failure: ?anyerror = null,
        fn reached(wait: *@This()) bool {
            _ = wait.owner.service(wait.storage, 0, &wait.failure);
            if (wait.failure != null) return true;
            return wait.script.requests.load(.acquire) == wait.requests and wait.owner.asks[0].load(.acquire) >= wait.asks_at_least;
        }
    };
    const poll = @import("test_poll");
    var held: Wait = .{ .owner = &owner, .storage = &storage, .script = &script, .requests = 3, .asks_at_least = 0 };
    try poll.waitUntil(std.testing.io, poll.after(std.testing.io, .fromSeconds(30)), &held, Wait.reached);
    try std.testing.expectEqual(@as(?anyerror, null), held.failure);

    const notice = "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n\n";
    for (1..3) |count| {
        listening.push(notice);
        var noticed: Wait = .{ .owner = &owner, .storage = &storage, .script = &script, .requests = 3, .asks_at_least = generation + count };
        try poll.waitUntil(std.testing.io, poll.after(std.testing.io, .fromSeconds(30)), &noticed, Wait.reached);
        try std.testing.expectEqual(@as(?anyerror, null), noticed.failure);
    }
    try std.testing.expect(owner.listing());

    try std.testing.expect(script.releaseGated(listReply(&.{"alpha"})));
    try listenUntil(&owner, &storage, 0, &script, &listening, .{ .requests = 4, .tool = "gamma" });
    try std.testing.expectEqual(owner.asks[0].load(.acquire), owner.status(0).finished);
    listening.finish();
}

test "live MCP from empty startup keeps a working target on failed replacement and retires it after success" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Script = @import("mcp/test_server.zig");
    var first: Script = .{ .reply = listReply(&.{"before"}) };
    try first.start();
    defer first.stop();
    var denied: Script = .{ .reply = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n" };
    try denied.start();
    defer denied.stop();
    var next: Script = .{ .reply = listReply(&.{"after"}) };
    try next.start();
    defer next.stop();
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    const configured = &settings.tools.mcp;
    configured.len = 1;
    try configured.names[0].set("docs");
    const config = &configured.values[0];
    config.enabled.value = false;
    var connections = try Connections.init(gpa, io, settings, "/", null);
    defer connections.deinit(gpa);
    try std.testing.expectEqual(0, connections.servers.len);
    var owner = Relist.init(gpa, connections.servers, 1);
    owner.enableLive(io, &connections);
    var budget = @import("McpCapacity.zig").init(io, 160, &.{});
    var records: [26]@import("execution.zig").CustodyRecord = @splat(.{});
    var custody = @import("execution.zig").CustodyPool.initialize(&records);
    budget.custody = &custody;
    owner.capacity = &budget;
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module.testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;
    try owner.startup(io, &storage, null, null);
    config.enabled.value = true;
    var buffer: [128]u8 = undefined;
    var asked: [hs.max_mcp_servers]Relist.Asked = undefined;
    var original: *Server = undefined;
    for ([_]u16{ first.port, denied.port, next.port }, 0..) |port, i| {
        try config.url.text.set(try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}/mcp", .{port}));
        if (i == 0) {
            var tokens: [26]@import("execution.zig").CustodyToken = undefined;
            for (&tokens) |*token| token.* = custody.reserve().?;
            try std.testing.expectError(error.McpCapacityBusy, owner.reconcile(settings, "docs", false));
            try std.testing.expect(owner.inspectServer("docs") == null);
            for (tokens) |token| try custody.releaseUnused(token);
        }
        try owner.reconcile(settings, "docs", false);
        try std.testing.expect(custody.admissionLimit() < records.len);
        try std.testing.expectEqual(.connecting, owner.inspectServer("docs").?.status);
        try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
        const snapshot = owner.inspectServer("docs").?;
        const set = storage.hostTools().host_tool_set;
        try std.testing.expectEqual(1, snapshot.tools);
        try std.testing.expectEqual(i != 2, set.find("before") != null);
        try std.testing.expectEqual(i == 2, set.find("after") != null);
        if (i == 0) {
            original = connections.find("docs").?;
            try std.testing.expectEqual(1, owner.askAll(null, &asked));
        }
        try std.testing.expectEqual(i != 2, original == connections.find("docs").?);
        if (i == 1) {
            try std.testing.expectEqual(.authentication_required, snapshot.status);
        } else try std.testing.expectEqual(.connected, snapshot.status);
    }
    config.enabled.value = false;
    try owner.reconcile(settings, "docs", false);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expect(owner.inspectServer("docs") == null);
    try std.testing.expect(connections.find("docs") == null);
    try std.testing.expectEqual(records.len, custody.admissionLimit());
    try std.testing.expect(storage.hostTools().host_tool_set.find("after") == null);
    try std.testing.expectEqualStrings("docs", asked[0].server.slice());
}

test "live MCP stdio removal retires the child and preserves a second server's listing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var connections = try Connections.init(gpa, io, settings, "/", null);
    defer connections.deinit(gpa);
    var owner = Relist.init(gpa, connections.servers, 1);
    owner.enableLive(io, &connections);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module.testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;
    try owner.startup(io, &storage, null, null);
    const script =
        \\while IFS= read -r line; do
        \\  id=${line#*\"id\":}; id=${id%%,*}
        \\  case "$line" in
        \\    *server/discover*) result='"result":{"resultType":"complete","supportedVersions":["VERSION"],"capabilities":{}}' ;;
        \\    *tools/list*) result='"result":{"tools":[{"name":"local_tool","inputSchema":{"type":"object"}}]}' ;;
        \\    *) result='"error":{"code":-32601,"message":"unsupported"}' ;;
        \\  esac
        \\  printf '{"jsonrpc":"2.0","id":%s,%s}\n' "$id" "$result"
        \\done
    ;
    var failure: @import("start_report.zig").Failure = undefined;
    const checks: hs.Checks = .{ .preset = @import("host_settings_file.zig").checkPreset, .host_field = @import("host_headers.zig").reservedForConnection };
    try hs.assign(settings, gpa, "tools.mcp.local.stdio.command", "/bin/sh", checks, &failure);
    const child = settings.tools.mcp.values[0].stdio.?;
    const body = try std.mem.replaceOwned(u8, gpa, script, "VERSION", @import("mcp/message.zig").protocol_version);
    defer gpa.free(body);
    var args = [_][]u8{ @constCast("-c"), body };
    child.args.entries = &args;
    try owner.reconcile(settings, "local", false);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expect(storage.hostTools().host_tool_set.find("local_tool") != null);
    const Script = @import("mcp/test_server.zig");
    var web: Script = .{ .reply = listReply(&.{"web_tool"}), .more = &.{listReply(&.{"web_again"})} };
    try web.start();
    defer web.stop();
    var buffer: [128]u8 = undefined;
    try hs.assign(settings, gpa, "tools.mcp.web.url", try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}/mcp", .{web.port}), checks, &failure);
    try owner.reconcile(settings, "web", false);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expect(storage.hostTools().host_tool_set.find("web_tool") != null);
    var asked: [hs.max_mcp_servers]Relist.Asked = undefined;
    try std.testing.expectEqual(1, owner.askAll("web", &asked));
    settings.deinit();
    try owner.reconcile(settings, "local", false);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expect(storage.hostTools().host_tool_set.find("local_tool") == null);
    try std.testing.expect(storage.hostTools().host_tool_set.find("web_again") != null);
    const poll = @import("test_poll");
    try poll.waitUntil(io, poll.after(io, .fromSeconds(5)), &owner, struct {
        fn reaped(live: *Relist) bool {
            live.drain(server_mcp_settings.nowMs(std.testing.io), .serving);
            return live.servers.retired == null;
        }
    }.reaped);
}
