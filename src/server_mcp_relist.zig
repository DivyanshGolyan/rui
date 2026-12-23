const std = @import("std");
const hs = @import("host_settings.zig");
const relist = @import("mcp/relist.zig");
const offered = @import("mcp/offered.zig");
const Backing = @import("mcp/RelistBacking.zig");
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
const Requested = @import("server_mcp_auth.zig").Requested;

pub const Relist = struct {
    const Result = enum { listed, failed, authentication_required, sign_in_load };

    const View = struct {
        status: relist.Status = .{ .state = .idle, .last = .never, .finished = 0, .tools = 0, .left_out = 0 },
        listen: listen_core.State = .off,
        result: Result = .failed,
    };

    allocator: std.mem.Allocator,
    servers: server_mcp_settings.Registry = .{},
    seed: u64,
    rows: []Row = &.{},
    starting: bool = false,
    current: ?Backing = null,
    publication: ?Publication = null,
    names: Names = .{},

    catalog_storage: Listing.Backing = if (@import("builtin").is_test) Listing.testingBacking() else undefined,

    io: ?std.Io = null,
    live: server_mcp_settings.Live = undefined,
    mutex: std.Io.Mutex = .init,
    edits: std.ArrayList(Edit) = .empty,
    growth: Growth = .{},
    capacity: ?*@import("McpCapacity.zig") = null,
    requested: std.ArrayList(struct { url: @import("bounded.zig").Bounded(hs.Url.max_bytes), scopes: *Requested }) = .empty,

    const Names = struct {
        const Item = struct { server: []const u8, name: []const u8 };
        items: []const Item = &.{},
        arena: ?std.heap.ArenaAllocator = null,

        fn init(allocator: std.mem.Allocator, set: *const tools.HostToolSet) !Names {
            var arena = std.heap.ArenaAllocator.init(allocator);
            errdefer arena.deinit();
            const memory = arena.allocator();
            var items: std.ArrayList(Item) = .empty;
            for (set.records) |record| if (record.owner == .mcp) {
                try items.append(memory, .{ .server = try memory.dupe(u8, record.server), .name = try memory.dupe(u8, record.name) });
            };
            return .{ .arena = arena, .items = items.items };
        }
        fn deinit(names: *Names) void {
            if (names.arena) |*arena| arena.deinit();
        }
    };
    pub fn publishedNames(self: *Relist, allocator: std.mem.Allocator, server: []const u8) ![]const []const u8 {
        self.lock();
        defer self.unlock();
        var names: std.ArrayList([]const u8) = .empty;
        for (self.names.items) |item| if (std.mem.eql(u8, server, item.server)) {
            try names.append(allocator, try allocator.dupe(u8, item.name));
        };
        return names.items;
    }
    const Publication = struct {
        scratch: std.heap.ArenaAllocator,
        view: Backing.View,
        next: []Kept,
        backing: Backing,
        report: offered.Report,
        landed: ?usize,
        catalog: store_module.LaneUnit.Catalog,
        names: Names,
        fn discard(p: *Publication) void {
            p.backing.deinit();
            p.names.deinit();
            p.view.deinit();
            p.scratch.deinit();
        }
    };
    const Row = struct {
        slot: relist.Slot = .{},
        ask_generation: std.atomic.Value(u64) = .init(0),
        pending: ?*offered.Pending = null,
        view: View = .{},
        held: bool = false,
        kept: Kept = .{},
        reprobed: u64 = 0,
        listen: Listen = .{},
    };

    const Edit = struct { label: Name, target: ?*Server, force: bool };
    const Growth = struct {
        entries: []*Server = &.{},
        rows: []Row = &.{},

        fn deinit(self: *Growth, allocator: std.mem.Allocator) void {
            allocator.free(self.entries);
            allocator.free(self.rows);
            self.* = .{};
        }
    };

    pub const Snapshot = struct {
        status: enum { connected, connecting, disconnected, authentication_required },
        tools: u64 = 0,
        left_out: u64 = 0,
        failure: ?[]const u8 = null,
    };

    pub fn enableLive(self: *Relist, io: std.Io, connections: *Connections) !void {
        self.io = io;
        self.live = .init(self.allocator, io, connections, &self.servers);
        for (self.servers.slice()) |server| try self.shareRequested(server);
    }

    fn shareRequested(self: *Relist, server: *Server) !void {
        if (server.transport != .http) return;
        const signed = server.transport.http.sign_in orelse return;
        const url = &server.transport.http.url;
        signed.state.requested = self.requestedFor(url.slice()) orelse shared: {
            try self.requested.ensureUnusedCapacity(self.allocator, 1);
            const scopes = try self.allocator.create(Requested);
            scopes.* = .{ .io = self.io.? };
            self.requested.appendAssumeCapacity(.{ .url = url.*, .scopes = scopes });
            break :shared scopes;
        };
    }

    fn requestedFor(self: *const Relist, url: []const u8) ?*Requested {
        for (self.requested.items) |*entry| if (entry.url.eql(url)) return entry.scopes;
        return null;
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
        for (self.edits.items) |edit| {
            if (std.mem.eql(u8, name, edit.label.slice())) return if (edit.target != null) .{ .status = .connecting } else null;
        }
        const index = self.servers.indexOf(name) orelse return null;
        const view = self.status(index);
        const result = self.rows[index].view.result;
        return .{
            .status = switch (view.last) {
                .listed => .connected,
                .never => .connecting,
                .failed => if (result == .authentication_required) .authentication_required else .disconnected,
            },
            .tools = view.tools,
            .left_out = view.left_out,
            .failure = if (view.last != .failed) null else switch (result) {
                .listed, .failed => "Could not list MCP tools",
                .authentication_required => "Authentication required",
                .sign_in_load => "Could not load saved MCP sign-in",
            },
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
        if (edit.target) |server| try self.shareRequested(server);
        const exists = self.servers.indexOf(name) != null;
        const pending = for (self.edits.items, 0..) |*prior, i| {
            if (prior.label.eql(name)) break i;
        } else null;
        if (!exists and edit.target == null) {
            if (pending) |i| self.dispose(self.edits.swapRemove(i).target.?);
            return;
        }
        if (pending == null) try self.edits.ensureUnusedCapacity(self.allocator, 1);
        if (edit.target != null) try self.reserveTarget(name, exists);
        if (pending) |i| {
            const prior = &self.edits.items[i];
            if (prior.target) |server| self.dispose(server);
            edit.force = edit.force or prior.force or prior.target == null;
            prior.* = edit;
        } else self.edits.appendAssumeCapacity(edit);
    }

    fn dispose(self: *Relist, server: *Server) void {
        const use = @import("McpCapacity.zig").Use.of(server);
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
        for (self.edits.items) |edit| {
            if (edit.target) |server| self.dispose(server);
        }
        for (self.servers.slice()) |server| {
            if (server.fallback) |old| self.retire(old);
            self.retire(server);
        }
        while (self.servers.retired != null) {
            self.drain(server_mcp_settings.nowMs(io), .shutdown);
            if (self.servers.retired != null) io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn applyEdits(self: *Relist, store: ?*store_module.Store, now_ms: u64) !bool {
        if (self.io == null) return false;
        var changed = false;
        {
            self.lock();
            defer self.unlock();
            self.installGrowth();
            for (self.edits.items) |edit| {
                if (edit.target != null) continue;
                const index = self.servers.indexOf(edit.label.slice()).?;
                self.remove(index);
                changed = true;
            }
            for (self.edits.items) |edit| {
                const server = edit.target orelse continue;
                const index = self.servers.indexOf(server.name()) orelse self.servers.len;
                if (index == self.servers.len) {
                    self.rows[index] = .{};
                    self.servers.len += 1;
                } else {
                    self.cancelListing(index);
                    const previous = self.servers.entries[index];
                    const working = previous.fallback orelse previous;
                    if (previous != working) self.retire(previous);
                    if (edit.force) {
                        self.retire(working);
                        self.rows[index].kept = .{ .source = .empty };
                    } else server.fallback = working;
                }
                self.servers.entries[index] = server;
                const generation = self.ask(index);
                self.rows[index].slot = .{ .asked = generation };
                self.publishViewLocked(index);
                changed = true;
            }
            self.edits.clearRetainingCapacity();
        }
        if (changed) try self.publish(store, null, null);
        self.drain(now_ms, .serving);
        return changed;
    }

    fn reserveTarget(self: *Relist, name: []const u8, exists: bool) !void {
        var needed = self.servers.len + @as(usize, @intFromBool(!exists));
        if (needed + self.edits.items.len <= @max(self.rows.len, self.growth.rows.len)) return;
        for (self.edits.items) |edit| {
            if (edit.label.eql(name)) continue;
            if (edit.target == null) needed -= 1 else if (self.servers.indexOf(edit.label.slice()) == null) needed += 1;
        }
        try self.reserve(needed);
    }

    fn reserve(self: *Relist, needed: usize) !void {
        const available = @max(self.rows.len, self.growth.rows.len);
        if (needed <= available) return;
        const capacity = @max(needed, available + available / 2);
        const entries = try self.allocator.alloc(*Server, capacity);
        errdefer self.allocator.free(entries);
        const rows = try self.allocator.alloc(Row, capacity);
        self.growth.deinit(self.allocator);
        self.growth = .{ .entries = entries, .rows = rows };
    }

    fn installGrowth(self: *Relist) void {
        if (self.growth.rows.len == 0) return;
        const len = self.servers.len;
        @memcpy(self.growth.entries[0..len], self.servers.slice());
        @memcpy(self.growth.rows[0..len], self.rows[0..len]);
        self.allocator.free(self.servers.entries);
        self.allocator.free(self.rows);
        self.servers.entries = self.growth.entries;
        self.rows = self.growth.rows;
        self.growth = .{};
    }

    fn cancelListing(self: *Relist, index: usize) void {
        const row = &self.rows[index];
        row.listen.discard(self.allocator);
        if (row.pending) |pending| pending.finish();
        row.pending = null;
        row.held = false;
    }

    fn remove(self: *Relist, index: usize) void {
        const server = self.servers.entries[index];
        if (server.fallback) |old| self.retire(old);
        self.retire(server);
        self.servers.len -= 1;
        const last = self.servers.len;
        self.cancelListing(index);
        self.rows[index] = self.rows[last];
        self.servers.entries[index] = self.servers.entries[last];
    }

    const Kept = struct {
        source: union(enum) { saved, empty, listed: Backing.Range } = .saved,
        left_out: u64 = 0,

        fn entries(self: Kept, allocator: std.mem.Allocator, view: Backing.View) !?[]const Listing.Entry {
            return switch (self.source) {
                .saved => null,
                .empty => &.{},
                .listed => |range| try view.read(allocator, range),
            };
        }
    };

    pub fn init(allocator: std.mem.Allocator, servers: []server_mcp_settings.Server, seed: u64) !Relist {
        var owner: Relist = .{ .allocator = allocator, .seed = seed };
        try owner.reserve(servers.len);
        owner.installGrowth();
        for (servers, 0..) |*server, index| {
            owner.servers.entries[index] = server;
            owner.rows[index] = .{};
        }
        owner.servers.len = servers.len;
        return owner;
    }

    pub fn deinit(self: *Relist) void {
        if (self.publication) |*p| p.discard();
        self.names.deinit();
        for (0..self.servers.len) |index| self.cancelListing(index);
        if (self.current) |*publication| publication.deinit();
        self.current = null;
        self.closeLive();
        for (self.requested.items) |entry| self.allocator.destroy(entry.scopes);
        self.requested.deinit(self.allocator);
        self.edits.deinit(self.allocator);
        self.growth.deinit(self.allocator);
        self.allocator.free(self.rows);
        self.allocator.free(self.servers.entries);
    }

    pub fn ask(self: *Relist, index: usize) u64 {
        return self.rows[index].ask_generation.fetchAdd(1, .acq_rel) + 1;
    }

    pub const Asked = struct { server: Name, generation: u64 };

    pub fn requestedScope(self: *Relist, url: []const u8) @import("mcp/auth_machine.zig").Scope {
        self.lock();
        defer self.unlock();
        return if (self.requestedFor(url)) |requested| requested.read() else .{};
    }

    pub fn signInChanged(self: *Relist, url: []const u8, change: enum { signed_in, signed_out }) void {
        self.lock();
        defer self.unlock();
        if (self.requestedFor(url)) |requested| requested.clear();
        if (change == .signed_out) return;
        for (self.servers.slice(), 0..) |server, index| {
            if (server.transport != .http or server.transport.http.sign_in == null) continue;
            if (server.transport.http.url.eql(url)) _ = self.ask(index);
        }
    }

    pub fn askAll(self: *Relist, allocator: std.mem.Allocator, only: ?[]const u8) ![]Asked {
        self.lock();
        defer self.unlock();
        const first = if (only) |name| self.servers.indexOf(name) orelse return &.{} else 0;
        const out = try allocator.alloc(Asked, if (only != null) 1 else self.servers.len);
        for (out, first..) |*asked, index| {
            asked.* = .{ .server = self.servers.entries[index].label, .generation = self.ask(index) };
        }
        return out;
    }

    pub fn status(self: *const Relist, index: usize) relist.Status {
        return self.rows[index].view.status;
    }

    pub fn streamState(self: *const Relist, index: usize) listen_core.State {
        return self.rows[index].view.listen;
    }

    fn publishViewLocked(self: *Relist, index: usize) void {
        const slot = &self.rows[index].slot;
        const view = &self.rows[index].view;
        view.status.state = slot.state;
        view.status.last = slot.last;
        view.status.finished = slot.finished;
        view.listen = self.rows[index].listen.line.state;
    }

    fn publishViews(self: *Relist) void {
        self.lock();
        defer self.unlock();
        for (0..self.servers.len) |index| self.publishViewLocked(index);
    }

    pub fn listing(self: *const Relist) bool {
        for (self.rows[0..self.servers.len]) |*row| if (row.pending != null) return true;
        return false;
    }

    pub fn wakeAt(self: *const Relist) ?u64 {
        var earliest = self.servers.wakeAt();
        for (self.rows[0..self.servers.len], self.servers.slice()) |*row, server| {
            if (row.listen.wakeAt(server)) |at| earliest = if (earliest) |prior| @min(prior, at) else at;
            const slot = &row.slot;
            if (server.link() != .probing) {
                if (slot.wakeAt()) |at| earliest = if (earliest) |prior| @min(prior, at) else at;
            }
        }
        return earliest;
    }

    pub fn startup(self: *Relist, io: std.Io, store: *store_module.Store, saved: ?*const tools.HostToolSet, stop: ?*const std.atomic.Value(bool)) !void {
        self.starting = true;
        defer {
            self.starting = false;
            for (self.rows[0..self.servers.len]) |*row| row.held = false;
        }
        var fds: std.ArrayList(std.posix.pollfd) = .empty;
        defer fds.deinit(self.allocator);
        for (0..self.servers.len) |index| _ = self.ask(index);
        while (true) {
            if (stop) |cancel| if (cancel.load(.acquire)) return error.Stopped;
            var failure: ?anyerror = null;
            _ = self.service(store, server_mcp_settings.nowMs(io), &failure);
            if (failure) |err| return err;
            if (self.firstAttemptsEnded()) break;
            try fds.resize(self.allocator, self.servers.pollCapacity());
            const polled = self.servers.pollfds(fds.items);
            var http_client: ?*Transport = null;
            for (self.rows[0..self.servers.len]) |*row| if (row.pending) |pending| if (!row.held) {
                if (pending.httpClient()) |client| http_client = client;
            };
            if (polled.len == 0) {
                if (http_client) |client| client.wait(100) else _ = std.posix.poll(polled, 100) catch {};
            } else _ = std.posix.poll(polled, if (http_client != null) 5 else 100) catch {};
        }
        if (stop) |cancel| if (cancel.load(.acquire)) return error.Stopped;
        try self.publish(store, saved, null);
        const now_ms = server_mcp_settings.nowMs(io);
        for (0..self.servers.len) |index| if (self.rows[index].held) self.settle(index, .listed, now_ms);
        self.publishViews();
    }

    fn firstAttemptsEnded(self: *const Relist) bool {
        for (self.rows[0..self.servers.len]) |*row| if (row.slot.finished == 0 and !row.held) return false;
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
                for (drive.owner.rows[0..drive.owner.servers.len]) |*row| if (row.slot.due(drive.now_ms)) return false;
                for (drive.owner.rows[0..drive.owner.servers.len]) |*row| if (row.listen.line.state == .opening) return false;
                return true;
            }
        };
        var drive: Drive = .{ .owner = self, .store = store, .now_ms = now_ms };
        try poll.waitUntil(io, poll.after(io, .fromSeconds(30)), &drive, Drive.settled);
        return drive.failure;
    }

    pub fn service(self: *Relist, store: *store_module.Store, now_ms: u64, failure: *?anyerror) bool {
        return self.serviceListings(store, now_ms, failure);
    }

    pub fn serviceShared(self: *Relist, now_ms: u64) !bool {
        var failure: ?anyerror = null;
        const moved = self.serviceListings(null, now_ms, &failure);
        if (failure) |err| return err;
        return moved;
    }

    pub fn saveCatalog(self: *Relist, unit: *store_module.LaneUnit) !bool {
        const publication = if (self.publication) |*p| p else return false;
        return unit.submit(.{ .mcp_catalog = &publication.catalog });
    }

    pub fn catalogSaved(self: *Relist, done: bool, now_ms: u64) void {
        if (!done) return;
        const landed = self.publication.?.landed;
        self.install();
        if (landed) |index| self.settle(index, .listed, now_ms);
    }
    fn serviceListings(self: *Relist, store: ?*store_module.Store, now_ms: u64, failure: *?anyerror) bool {
        var progress = if (self.publication != null) false else self.applyEdits(store, now_ms) catch |err| {
            failure.* = err;
            return false;
        };
        for (self.servers.slice(), 0..) |server, index| {
            if (!self.servers.service(self.allocator, server, now_ms)) continue;
            if (!self.starting) _ = self.ask(index);
            self.rows[index].listen.reset(self.allocator, .{ .reconnect = now_ms });
            progress = true;
        }
        self.servers.serviceRetired(self.allocator, now_ms);
        if (self.publication != null) return progress;
        for (self.rows[0..self.servers.len]) |*row| {
            const want = row.ask_generation.load(.acquire);
            if (want != row.reprobed) {
                row.reprobed = want;
                row.listen.reset(self.allocator, .reprobe);
            }
        }
        if (!self.starting) {
            for (self.servers.slice(), self.rows[0..self.servers.len], 0..) |server, *row, index| {
                if (row.listen.service(self.allocator, self.seed, index, server, now_ms)) _ = self.ask(index);
            }
            self.publishViews();
        }
        for (self.rows[0..self.servers.len]) |*row| {
            const want = row.ask_generation.load(.acquire);
            while (row.slot.asked < want) {
                _ = row.slot.want();
                progress = true;
            }
        }
        for (self.rows[0..self.servers.len], 0..) |*row, index| {
            if (row.held) continue;
            const slot = &row.slot;
            if (row.pending) |pending| switch (pending.advance(now_ms)) {
                .waiting => if (pending.expired(now_ms)) {
                    self.diagnoseFailure(index);
                    self.settle(index, .failed, now_ms);
                    progress = true;
                },
                .listed => {
                    progress = true;
                    if (self.starting) {
                        row.held = true;
                        continue;
                    }
                    self.publish(store, null, index) catch |err| {
                        failure.* = err;
                        self.settle(index, .failed, now_ms);
                        return progress;
                    };
                    if (self.publication != null) return true;
                    self.settle(index, .listed, now_ms);
                },
                .failed => {
                    self.diagnoseFailure(index);
                    self.settle(index, .failed, now_ms);
                    progress = true;
                },
            };
            if (row.pending == null and self.servers.entries[index].link() != .probing and slot.due(now_ms)) {
                slot.begin();
                self.lock();
                self.publishViewLocked(index);
                self.unlock();
                progress = true;
                row.pending = self.startList(index, now_ms) catch |err| {
                    switch (err) {
                        error.AuthenticationRequired => {
                            self.diagnoseFailure(index);
                            self.settle(index, .authentication_required, now_ms);
                        },
                        error.SignInLoadFailed => self.settle(index, .sign_in_load, now_ms),
                    }
                    continue;
                };
                if (row.pending == null) {
                    self.diagnoseFailure(index);
                    self.settle(index, .failed, now_ms);
                }
            }
        }
        return progress;
    }

    fn startList(self: *Relist, index: usize, now_ms: u64) error{ AuthenticationRequired, SignInLoadFailed }!?*offered.Pending {
        const server = self.servers.entries[index];
        server.listing_auth = null;
        const target: Listing.Target = switch (server.link()) {
            .http => switch (server.httpTarget() orelse return null) {
                .ready => |ready| ready: {
                    server.listing_auth = ready.auth;
                    break :ready .{ .http = ready.server };
                },
                .hold => return null,
                .load_failed => |err| {
                    stderr.diagnostic("rui: MCP server {s} could not load its saved sign-in ({s}); keeping its saved tools\n", .{ server.name(), @errorName(err) });
                    return error.SignInLoadFailed;
                },
                .sign_in => return error.AuthenticationRequired,
            },
            .connected => |connection| .{ .stdio = connection },
            .probing, .unavailable => return null,
        };
        return offered.Pending.start(self.allocator, self.catalog_storage, target, server.name(), server_mcp_settings.client, now_ms);
    }

    fn settle(self: *Relist, index: usize, result: Result, now_ms: u64) void {
        const server = self.servers.entries[index];
        const pending = self.rows[index].pending;
        const refusal = if (pending) |list| list.authRefusal() else null;
        const outcome: relist.Outcome = switch (result) {
            .listed => listed: {
                if (self.rows[index].slot.last == .failed) self.rows[index].listen.reset(self.allocator, .reprobe);
                if (server.fallback) |old| self.retire(old);
                server.fallback = null;
                break :listed .{ .listed = .{
                    .ttl_ms = pending.?.ttlMs(),
                    .seed = relist.mix(self.seed, index, self.rows[index].slot.started, now_ms),
                } };
            },
            .failed, .authentication_required, .sign_in_load => .failed,
        };
        if (server.listing_auth) |auth| auth.report(refusal);
        if (pending) |list| list.finish();
        self.rows[index].pending = null;
        self.rows[index].slot.end(outcome, now_ms);
        self.lock();
        defer self.unlock();
        self.rows[index].view.result = if (refusal != null) .authentication_required else result;
        self.publishViewLocked(index);
    }

    fn diagnoseFailure(self: *const Relist, index: usize) void {
        stderr.diagnostic("rui: MCP server {s} did not list its tools; keeping its saved tools\n", .{self.servers.entries[index].name()});
    }

    noinline fn publish(self: *Relist, store: ?*store_module.Store, base: ?*const tools.HostToolSet, landed: ?usize) !void {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        errdefer scratch.deinit();
        const view: Backing.View = if (self.current) |old| try old.view() else .{};
        errdefer view.deinit();
        const sources = try scratch.allocator().alloc(offered.Source, self.servers.len);
        for (self.servers.slice(), sources, 0..) |server, *source, index| {
            const row = &self.rows[index];
            const pending = if (row.held or landed == index) row.pending else null;
            source.* = .{
                .server = server.name(),
                .listed = if (pending) |list| list.listed() else try row.kept.entries(scratch.allocator(), view),
                .listed_left_out = if (pending) |list| list.leftOut() else row.kept.left_out,
            };
        }
        var report: offered.Report = .{};
        const published = try offered.publish(scratch.allocator(), scratch.allocator(), base, sources, &report);
        for (report.drops) |drop| stderr.diagnostic("rui: MCP server {s}: tool {s} left out: {s}\n", .{ self.servers.entries[drop.source].name(), drop.name, drop.reason.text() });
        var window: [8192]u8 = undefined;
        var builder = Backing.Builder.init(self.catalog_storage, &window);
        defer builder.deinit();
        const next = try scratch.allocator().alloc(Kept, sources.len);
        for (sources, next) |source, *kept| {
            var restored: std.ArrayList(Listing.Entry) = .empty;
            if (source.listed == null and base != null) {
                for (published.records) |*record| {
                    if (record.owner != .mcp or !std.mem.eql(u8, record.server, source.server)) continue;
                    try restored.append(scratch.allocator(), .{ .name = record.remoteName(), .description = record.description, .input_schema = record.input_schema });
                }
            }
            const entries = source.listed orelse restored.items;
            kept.* = .{ .left_out = source.listed_left_out, .source = if (entries.len == 0) .empty else .{ .listed = try builder.append(entries) } };
        }
        const backing = try builder.finish();
        errdefer backing.deinit();
        var names = if (store == null or store.?.lanes().len > 1) try Names.init(self.allocator, &published) else Names{};
        errdefer names.deinit();
        const catalog = try store_module.LaneUnit.Catalog.init(published);
        if (store) |db| try store_module.opening.saveHostToolSet(db, &published);
        self.publication = .{ .scratch = scratch, .view = view, .next = next, .backing = backing, .report = report, .landed = landed, .catalog = catalog, .names = names };
        if (store != null) self.install();
    }

    fn install(self: *Relist) void {
        const p = &self.publication.?;
        const next = p.next;
        const report = p.report;
        const backing = p.backing;
        p.view.deinit();
        for (self.rows[0..self.servers.len], next) |*row, kept| row.kept = kept;
        self.lock();
        self.names.deinit();
        self.names = p.names;
        for (report.servers, 0..) |counts, index| {
            self.rows[index].view.status.tools = counts.tools;
            self.rows[index].view.status.left_out = counts.left_out;
            self.publishViewLocked(index);
        }
        self.unlock();
        if (self.current) |*previous| previous.deinit();
        self.current = backing;
        p.scratch.deinit();
        self.publication = null;
    }
};

const listReply = @import("mcp/test_server.zig").listReply;

test "MCP relist publishes names only after the lane saves the complete tool set" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var client: Transport = undefined;
    try client.init(gpa, io, .{});
    defer client.deinit();
    var server: @import("mcp/test_server.zig") = .{ .reply = listReply(&.{"read_docs"}) };
    try server.start();
    defer server.stop();
    var buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/mcp", .{server.port});
    var servers = [_]Server{try .testingHttp(&client, "docs", url, "secret", 10_000)};
    var owner = try Relist.init(gpa, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: store_module.Store = undefined;
    try store_module.testing.openLiveMysqlLanes(&db, &tmp);
    defer db.close() catch unreachable;
    var wake = try @import("DispatchWake.zig").init();
    defer wake.deinit();
    const unit = try gpa.create(store_module.LaneUnit);
    defer gpa.destroy(unit);
    unit.* = .{ .lane = db.bind() };
    unit.attach(wake.sender());
    defer {
        unit.stop();
        unit.detach();
    }
    _ = owner.ask(0);
    const Drive = struct {
        unit: *store_module.LaneUnit,
        owner: *Relist,
        steps: usize = 0,
        fn step(self: *@This()) !bool {
            _ = try self.owner.serviceShared(0);
            if (self.unit.idle()) _ = try self.owner.saveCatalog(self.unit);
            if (!self.unit.idle() and self.unit.advance()) {
                try std.testing.expectEqual(0, self.owner.status(0).tools);
                const done = try self.unit.completion().mcp_catalog;
                self.steps += 1;
                self.owner.catalogSaved(done, 0);
                return done;
            }
            return false;
        }
    };
    var drive: Drive = .{ .owner = &owner, .unit = unit };
    const poll = @import("test_poll");
    try poll.waitUntil(io, poll.after(io, .fromSeconds(20)), &drive, Drive.step);
    try std.testing.expect(drive.steps > 1);
    try std.testing.expectEqual(1, owner.status(0).tools);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const names = try owner.publishedNames(arena.allocator(), "docs");
    try std.testing.expectEqual(1, names.len);
    try std.testing.expectEqualStrings("read_docs", names[0]);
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
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;

    _ = owner.ask(0);
    _ = owner.ask(1);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    var observed = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer observed.deinit();
    const initial = (try storage.readHostToolSet(observed.allocator())).?.toolSet();
    try std.testing.expectEqualStrings("docs", initial.records[initial.find("search").?].server);

    _ = owner.ask(1);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    var set = (try storage.readHostToolSet(observed.allocator())).?.toolSet();
    try std.testing.expectEqual(@as(?usize, null), set.find("search"));
    try std.testing.expectEqualStrings("docs", set.records[set.find("docs__search").?].server);
    try std.testing.expectEqualStrings("notes", set.records[set.find("notes__search").?].server);
    try std.testing.expectEqual(1, owner.status(0).tools);
    try std.testing.expectEqual(0, owner.status(0).left_out);

    owner.rows[0].kept.left_out = std.math.maxInt(u32);
    _ = owner.ask(1);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    set = (try storage.readHostToolSet(observed.allocator())).?.toolSet();
    try std.testing.expectEqual(0, owner.status(0).tools);
    try std.testing.expectEqual(4_294_967_296, owner.status(0).left_out);
    try std.testing.expectEqual(4_294_967_296, owner.inspectServer("docs").?.left_out);
    try std.testing.expectEqualStrings("notes", set.records[set.find("docs__search").?].server);

    _ = owner.ask(1);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    set = (try storage.readHostToolSet(observed.allocator())).?.toolSet();
    try std.testing.expectEqualStrings("docs", set.records[set.find("search").?].server);
    try std.testing.expectEqual(@as(?usize, null), set.find("docs__search"));
    try std.testing.expectEqual(1, owner.status(0).tools);
    try std.testing.expectEqual(4_294_967_295, owner.status(0).left_out);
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
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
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
    try std.testing.expectEqual(@as(u64, 3), owner.rows[0].slot.finished);
    try std.testing.expectEqual(@as(?anyerror, null), failure);
    try std.testing.expectEqual(@as(usize, 2), script.requests.load(.acquire));
    try std.testing.expect((try store_module.testing.hasHostTool(&storage, "beta")));
    try std.testing.expect(!(try store_module.testing.hasHostTool(&storage, "alpha")));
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
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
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
    try std.testing.expect((try store_module.testing.hasHostTool(&storage, "beta")));
}

test "MCP threaded status reads keep wide counts paired across catalog publications" {
    const Reader = struct {
        const Pair = offered.Report.Counts;
        const Round = struct { ready: std.Io.Event = .unset, published: std.Io.Event = .unset };
        const initial: Pair = .{ .tools = 0x1_0000_0003, .left_out = 0x2_0000_0004 };

        owner: *Relist,
        rounds: [32]Round = @splat(.{}),
        coherent: bool = true,

        fn expected(index: usize) Pair {
            return if (index % 2 == 0)
                .{ .tools = 1, .left_out = 0x3_0000_0005 }
            else
                .{ .tools = 2, .left_out = 0x4_0000_0006 };
        }

        fn check(self: *@This(), before: Pair, after: Pair) void {
            const snapshot = self.owner.inspectServer("docs") orelse {
                self.coherent = false;
                return;
            };
            const pair: Pair = .{ .tools = snapshot.tools, .left_out = snapshot.left_out };
            if (!std.meta.eql(pair, before) and !std.meta.eql(pair, after)) self.coherent = false;
        }

        fn run(self: *@This()) void {
            var previous = initial;
            for (&self.rounds, 0..) |*round, index| {
                const next = expected(index);
                self.check(previous, previous);
                round.ready.set(std.testing.io);
                while (true) {
                    self.check(previous, next);
                    if (round.published.isSet()) break;
                    std.Thread.yield() catch {};
                }
                round.published.waitUncancelable(std.testing.io);
                self.check(next, next);
                previous = next;
            }
        }
    };

    var servers = [_]Server{.{ .background_after_ms = null }};
    try servers[0].label.set("docs");
    var connections: Connections = .{ .host_directory = "/" };
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
    try owner.enableLive(std.testing.io, &connections);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module.testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
    defer storage.close() catch unreachable;
    const entries = [_]Listing.Entry{
        .{ .name = "catalog_alpha", .description = null, .input_schema = "{}" },
        .{ .name = "catalog_beta", .description = null, .input_schema = "{}" },
    };
    owner.rows[0].view.status.tools = Reader.initial.tools;
    owner.rows[0].view.status.left_out = Reader.initial.left_out;
    var reader: Reader = .{ .owner = &owner };
    const thread = try std.Thread.spawn(.{}, Reader.run, .{&reader});
    {
        defer thread.join();
        errdefer for (&reader.rounds) |*round| round.published.set(std.testing.io);
        for (&reader.rounds, 0..) |*round, index| {
            const next = Reader.expected(index);
            var records: [entries.len]tools.Record = undefined;
            for (&records, entries) |*record, entry| record.* = .{ .name = entry.name, .owner = .mcp, .server = "docs", .input_schema = entry.input_schema };
            var digests: [entries.len][32]u8 = undefined;
            for (&records, &digests) |*record, *digest| digest.* = tools.recordDigest(record);
            const saved: tools.HostToolSet = .{ .records = records[0..@intCast(next.tools)], .digests = digests[0..@intCast(next.tools)] };
            owner.rows[0].kept = .{ .left_out = next.left_out };
            round.ready.waitUncancelable(std.testing.io);
            try owner.publish(&storage, &saved, null);
            round.published.set(std.testing.io);
        }
    }
    try std.testing.expect(reader.coherent);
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
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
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
    try std.testing.expect((try store_module.testing.hasHostTool(&storage, "alpha")));
    try std.testing.expect(!(try store_module.testing.hasHostTool(&storage, "unpublished")));

    const third = owner.ask(0);
    try serviceUntilFinished(&owner, &storage, third);
    try std.testing.expectEqual(relist.Status{ .state = .idle, .last = .listed, .finished = 3, .tools = 2, .left_out = 0 }, owner.status(0));
    try std.testing.expect((try store_module.testing.hasHostTool(&storage, "beta")));
}

test "a failed sign-in file read explains a disconnected relist until repair" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var transport: Transport = undefined;
    try transport.init(gpa, io, .{});
    defer transport.deinit();
    const Script = @import("mcp/test_server.zig");
    var script: Script = .{ .reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[]}}") };
    try script.start();
    defer script.stop();
    var servers = [_]Server{try oneServer(&transport, "docs", script.port)};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module.testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;
    var private = try tmp.dir.createDirPathOpen(io, "mcp", .{ .permissions = .fromMode(0o700) });
    defer private.close(io);
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try private.realPath(io, &directory);
    const scratch = try gpa.create(@import("mcp/auth_file.zig").Scratch);
    defer gpa.destroy(scratch);
    var signed: Server.SignedIn = .{ .state = undefined, .scratch = scratch, .io = io };
    try signed.state.init(directory[0..len], servers[0].transport.http.url.slice());
    defer signed.state.deinit();
    servers[0].transport.http.token.wipe();
    servers[0].transport.http.sign_in = &signed;
    var owner = try Relist.init(gpa, &servers, 1);
    defer owner.deinit();
    try @import("mcp/auth_file.zig").writeMalformedForTesting(signed.state.path.slice());
    try serviceUntilFinished(&owner, &storage, owner.ask(0));
    const failed = owner.inspectServer("docs").?;
    try std.testing.expectEqual(.disconnected, failed.status);
    try std.testing.expectEqualStrings("Could not load saved MCP sign-in", failed.failure.?);
    try std.testing.expect(!script.request_received.load(.acquire));
    try std.Io.Dir.deleteFileAbsolute(io, signed.state.path.slice());
    try serviceUntilFinished(&owner, &storage, owner.ask(0));
    const restored = owner.inspectServer("docs").?;
    try std.testing.expectEqual(.connected, restored.status);
    try std.testing.expect(restored.failure == null);
}

test "connections to one MCP address share the scopes its refusals ask for" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const auth_file = @import("mcp/auth_file.zig");
    var client: Transport = undefined;
    try client.init(gpa, io, .{});
    defer client.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "mcp", .{ .permissions = .fromMode(0o700) });
    defer private.close(io);
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try private.realPath(io, &directory);
    const scratch = try gpa.create(auth_file.Scratch);
    defer gpa.destroy(scratch);
    const ports = [_]u16{ 1, 1, 2, 1 };
    var servers: [ports.len]Server = undefined;
    var signed: [ports.len]Server.SignedIn = undefined;
    for (&servers, &signed, ports, [_][]const u8{ "docs", "alias", "other", "docs" }) |*server, *sign_in, port, name| {
        server.* = try oneServer(&client, name, port);
        server.transport.http.token.wipe();
        sign_in.* = .{ .state = undefined, .scratch = scratch, .io = io };
        try sign_in.state.init(directory[0..len], server.transport.http.url.slice());
        server.transport.http.sign_in = sign_in;
    }
    defer for (&signed) |*sign_in| sign_in.state.deinit();
    var connections: Connections = .{ .servers = servers[0..3] };
    var owner = try Relist.init(gpa, servers[0..3], 1);
    defer owner.deinit();
    defer for (&servers) |*server| {
        server.transport.http.sign_in = null;
    };
    try owner.enableLive(io, &connections);
    const url = servers[0].transport.http.url.slice();
    var record = try @import("mcp/auth_record.zig").testing("access", "", 0, url);
    _ = try auth_file.signIn(signed[0].state.path.slice(), scratch, &record);
    const generation = (try signed[0].state.load(scratch, 0)).token.generation;

    signed[1].refused(generation, .{ .insufficient_scope = "read" });
    try owner.shareRequested(&servers[3]);
    signed[3].refused(generation, .{ .insufficient_scope = "write" });
    signed[0].refused(generation, .{ .insufficient_scope = "admin" });
    try std.testing.expectEqualStrings("read write admin", owner.requestedScope(url).slice());
    try std.testing.expectEqual(0, owner.requestedScope(servers[2].transport.http.url.slice()).len);
    owner.signInChanged(url, .signed_out);
    try std.testing.expectEqual(0, owner.requestedScope(url).len);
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
        if (owner.rows[0].pending) |pending| if (pending.httpClient()) |client| client.wait(100);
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
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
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
    try std.testing.expect((try store_module.testing.hasHostTool(&storage, "search")));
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
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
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
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;

    try owner.startup(io, &storage, null, null);
    try std.testing.expectEqual(@as(usize, 1), script.requests.load(.acquire));
    try std.testing.expect(owner.wakeAt() != null);
    try std.testing.expect((try store_module.testing.hasHostTool(&storage, "search")));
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
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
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
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;

    _ = owner.ask(0);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expect(owner.rows[0].slot.stale_at_ms != null);

    const deadline = owner.wakeAt().?;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var failure: ?anyerror = null;
    _ = owner.service(&storage, deadline, &failure);
    try std.testing.expect(owner.listing());
    owner.allocator = failing.allocator();
    var attempts: usize = 0;
    while (failure == null) : (attempts += 1) {
        if (attempts == 1000) return error.ListDidNotFinish;
        if (owner.rows[0].pending) |pending| if (pending.httpClient()) |client| client.wait(100);
        _ = owner.service(&storage, deadline, &failure);
    }
    owner.allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(?anyerror, error.OutOfMemory), failure);

    try std.testing.expectEqual(@as(?u64, null), owner.rows[0].slot.stale_at_ms);
    try std.testing.expectEqual(relist.State.waiting, owner.rows[0].slot.state);
    try std.testing.expectEqual(owner.rows[0].slot.retry_at_ms, owner.wakeAt().?);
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
            for (drive.owner.rows[0..drive.owner.servers.len]) |*row| if (row.slot.due(drive.now_ms)) return false;
            if (drive.script.requests.load(.acquire) != drive.want.requests) return false;
            if (drive.want.opens) |opens| if (drive.listening.opens.load(.acquire) != opens) return false;
            if (drive.want.state) |state| if (drive.owner.rows[0].listen.line.state != state) return false;
            if (drive.want.tool) |tool| if (!(store_module.testing.hasHostTool(drive.storage, tool) catch unreachable)) return false;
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
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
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
    try std.testing.expectEqual(owner.rows[0].ask_generation.load(.acquire), owner.status(0).finished);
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
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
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
        var owner = try Relist.init(std.testing.allocator, &servers, 1);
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
        try std.testing.expectEqual(@as(u64, 1), owner.rows[0].listen.line.opens);

        _ = owner.ask(0);
        try listenUntil(&owner, &storage, 0, &script, &listening, .{ .requests = 2, .state = .unsupported });
        try std.testing.expectEqual(@as(u64, 2), owner.rows[0].listen.line.opens);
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
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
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
    try std.testing.expectEqual(owner.rows[0].listen.line.retry_at_ms, owner.wakeAt().?);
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
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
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
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module_testing.testingStoreToolSet(&storage, &tmp, std.testing.io, null);
    defer storage.close() catch unreachable;

    _ = owner.ask(0);
    try listenUntil(&owner, &storage, 0, &script, &listening, .{ .requests = 1, .state = .unsupported });
    try std.testing.expect(owner.status(0).last == .failed);
    const opens_before = owner.rows[0].listen.line.opens;
    const retry_at = owner.rows[0].slot.retry_at_ms;

    try listenUntil(&owner, &storage, retry_at, &script, &listening, .{ .requests = 2, .tool = "alpha", .state = .unsupported });
    try std.testing.expectEqual(opens_before + 1, owner.rows[0].listen.line.opens);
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
    var owner = try Relist.init(std.testing.allocator, &servers, 1);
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
            return wait.script.requests.load(.acquire) == wait.requests and wait.owner.rows[0].ask_generation.load(.acquire) >= wait.asks_at_least;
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
    try std.testing.expectEqual(owner.rows[0].ask_generation.load(.acquire), owner.status(0).finished);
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
    var failure: @import("start_report.zig").Failure = undefined;
    const checks: hs.Checks = .{ .preset = @import("host_settings_file.zig").checkPreset, .host_field = @import("host_headers.zig").reservedForConnection };
    try hs.assign(settings, gpa, "tools.mcp.docs.enabled", "false", checks, &failure);
    const config = &settings.tools.mcp.values[0];
    var connections = try Connections.init(gpa, io, settings, "/", null);
    defer connections.deinit(gpa);
    try std.testing.expectEqual(0, connections.servers.len);
    var owner = try Relist.init(gpa, connections.servers, 1);
    try owner.enableLive(io, &connections);
    var needs: @import("descriptor_capacity.zig").Needs = .{ .inherited = 3, .line_capacity = 32, .ordinary_exchanges = 100, .control_exchanges = 3, .transport = .{ .listings = 0 }, .authentication_configured = false, .os_tag = @import("os").tag };
    var records: [26]@import("execution.zig").CustodyRecord = @splat(.{});
    const limit = (try needs.requirement(records.len)).total;
    var budget = try @import("McpCapacity.zig").forHost(io, &needs, limit, null, false, .{});
    var custody = @import("execution.zig").CustodyPool.initialize(&records);
    var dispatch: @import("DispatchWake.zig") = .{};
    budget.bind(&custody, dispatch.sender());
    defer budget.unbind();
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
    var asked: []Relist.Asked = &.{};
    defer gpa.free(asked);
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
        var snapshot_tools = (try storage.readHostToolSet(std.testing.allocator)).?;
        defer snapshot_tools.deinit(std.testing.allocator);
        const set = snapshot_tools.toolSet();
        try std.testing.expectEqual(1, snapshot.tools);
        try std.testing.expectEqual(i != 2, set.find("before") != null);
        try std.testing.expectEqual(i == 2, set.find("after") != null);
        if (i == 0) {
            original = connections.find("docs").?;
            asked = try owner.askAll(gpa, null);
            try std.testing.expectEqual(1, asked.len);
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
    try std.testing.expect(!(try store_module.testing.hasHostTool(&storage, "after")));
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
    var owner = try Relist.init(gpa, connections.servers, 1);
    try owner.enableLive(io, &connections);
    var budget: @import("McpCapacity.zig") = .{ .io = io, .room = try @import("descriptor_capacity.zig").callDescriptors(27), .startup_wakes = 0 };
    var records: [27]@import("execution.zig").CustodyRecord = @splat(.{});
    var custody = @import("execution.zig").CustodyPool.initialize(&records);
    var dispatch: @import("DispatchWake.zig") = .{};
    budget.bind(&custody, dispatch.sender());
    defer budget.unbind();
    owner.capacity = &budget;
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
    try std.testing.expect((try store_module.testing.hasHostTool(&storage, "local_tool")));
    const Script = @import("mcp/test_server.zig");
    var web: Script = .{ .reply = listReply(&.{"web_tool"}), .more = &.{listReply(&.{"web_again"})} };
    try web.start();
    defer web.stop();
    var buffer: [128]u8 = undefined;
    try hs.assign(settings, gpa, "tools.mcp.web.url", try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}/mcp", .{web.port}), checks, &failure);
    try owner.reconcile(settings, "web", false);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expect((try store_module.testing.hasHostTool(&storage, "web_tool")));
    const asked = try owner.askAll(gpa, "web");
    defer gpa.free(asked);
    try std.testing.expectEqual(1, asked.len);
    const held = connections.find("local").?.pin();
    const held_limit = custody.admissionLimit();
    settings.deinit();
    try owner.reconcile(settings, "local", false);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expect(!(try store_module.testing.hasHostTool(&storage, "local_tool")));
    try std.testing.expect((try store_module.testing.hasHostTool(&storage, "web_again")));
    try std.testing.expectEqual(server_mcp_settings.pollfds_per_child, owner.servers.pollCapacity());
    try std.testing.expectEqual(held_limit, custody.admissionLimit());
    held.release();
    try std.testing.expectEqual(0, owner.servers.pollCapacity());
    try std.testing.expectEqual(held_limit, custody.admissionLimit());
    const poll = @import("test_poll");
    try poll.waitUntil(io, poll.after(io, .fromSeconds(5)), &owner, struct {
        fn reaped(live: *Relist) bool {
            live.drain(server_mcp_settings.nowMs(std.testing.io), .serving);
            return live.servers.retired == null;
        }
    }.reaped);
    const released_limit = custody.admissionLimit();
    try std.testing.expect(released_limit > held_limit);
    owner.drain(server_mcp_settings.nowMs(io), .serving);
    try std.testing.expectEqual(released_limit, custody.admissionLimit());
}

test "live MCP growth refuses an unreservable edit without losing a queued addition or a pinned target" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var servers = [_]Server{.{ .background_after_ms = null }};
    try servers[0].label.set("original");
    var connections: Connections = .{ .host_directory = "/" };
    var owner = try Relist.init(gpa, &servers, 1);
    try owner.enableLive(io, &connections);
    defer owner.deinit();
    const pinned = connections.find("original").?.pin();
    defer pinned.release();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module.testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var failure: @import("start_report.zig").Failure = undefined;
    const checks: hs.Checks = .{ .preset = @import("host_settings_file.zig").checkPreset, .host_field = @import("host_headers.zig").reservedForConnection };
    try hs.assign(settings, gpa, "tools.mcp.local.stdio.command", "/bin/sh", checks, &failure);
    try settings.tools.mcp.names[0].set("local0");
    try owner.reconcile(settings, "local0", false);
    try settings.tools.mcp.names[0].set("local1");
    for (0..2) |fail_index| {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        owner.allocator = failing.allocator();
        defer owner.allocator = gpa;
        try std.testing.expectError(error.OutOfMemory, owner.reconcile(settings, "local1", false));
        try std.testing.expect(owner.inspectServer("local1") == null);
        try std.testing.expectEqual(.connecting, owner.inspectServer("local0").?.status);
        try std.testing.expect(pinned == connections.find("original").?);
    }
    try std.testing.expect(try owner.applyEdits(&storage, 0));
    try std.testing.expect(connections.find("local0") != null);
    try std.testing.expect(connections.find("local1") == null);
    try owner.reconcile(settings, "local0", false);
    try owner.reconcile(settings, "local1", false);
    try settings.tools.mcp.names[0].set("local0");
    {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
        owner.allocator = failing.allocator();
        defer owner.allocator = gpa;
        try std.testing.expectError(error.OutOfMemory, owner.reconcile(settings, "local0", false));
        try std.testing.expect(owner.inspectServer("local0") == null);
        try std.testing.expectEqual(.connecting, owner.inspectServer("local1").?.status);
    }
    try owner.reconcile(settings, "local1", false);
    try std.testing.expect(owner.inspectServer("local1") == null);
    try owner.reconcile(settings, "local0", false);
    for (1..20) |i| {
        var buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "local{d}", .{i});
        try settings.tools.mcp.names[0].set(name);
        try owner.reconcile(settings, name, false);
    }
    try std.testing.expect(try owner.applyEdits(&storage, 0));
    try std.testing.expect(pinned == connections.find("original").?);
    try std.testing.expectEqual(20 * server_mcp_settings.pollfds_per_child, owner.servers.pollCapacity());
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, owner.askAll(failing.allocator(), null));
    const asked = try owner.askAll(gpa, null);
    defer gpa.free(asked);
    try std.testing.expectEqual(21, asked.len);
    try std.testing.expectEqual(1, asked[0].generation);
    try std.testing.expectEqualStrings("local19", asked[20].server.slice());
    try owner.reconcile(settings, "original", false);
    try std.testing.expect(try owner.applyEdits(&storage, 0));
    try std.testing.expect(connections.find("original") == null);
    try std.testing.expectEqualStrings("original", pinned.name());
    const moved = try owner.askAll(gpa, "local19");
    defer gpa.free(moved);
    try std.testing.expectEqual(1, moved.len);
    try std.testing.expectEqual(asked[20].generation + 1, moved[0].generation);
}

test "MCP cancelling a refresh between pages releases only staged data and keeps the durable catalog" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const Script = @import("mcp/test_server.zig");
    const poll = @import("test_poll");
    var transport: Transport = undefined;
    try transport.init(allocator, io, .{});
    defer transport.deinit();
    const staged = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"staged\",\"inputSchema\":{}}],\"nextCursor\":\"later\"}}");
    var script: Script = .{ .reply = listReply(&.{"prior"}), .more = &.{ staged, "" }, .gate_request = 3 };
    try script.start();
    defer script.stop();
    var servers = [_]Server{try oneServer(&transport, "docs", script.port)};
    var used: std.atomic.Value(u64) = .init(0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var owner = try Relist.init(allocator, &servers, 1);
        defer owner.deinit();
        owner.catalog_storage.budget.used = &used;
        var storage: store_module.Store = undefined;
        try store_module.testing.testingStoreToolSet(&storage, &tmp, io, null);
        defer storage.close() catch unreachable;
        try serviceUntilFinished(&owner, &storage, owner.ask(0));
        const held = used.load(.acquire);
        try std.testing.expect(held > 0);
        const Wait = struct {
            owner: *Relist,
            store: *store_module.Store,
            script: *Script,
            failure: ?anyerror = null,
            fn next(self: *@This()) bool {
                _ = self.owner.service(self.store, 0, &self.failure);
                return self.failure != null or self.script.requests.load(.acquire) == 3;
            }
        };
        _ = owner.ask(0);
        var wait: Wait = .{ .owner = &owner, .store = &storage, .script = &script };
        try poll.waitUntil(io, poll.after(io, .fromSeconds(30)), &wait, Wait.next);
        if (wait.failure) |err| return err;
        try std.testing.expect(used.load(.acquire) > held);
        owner.cancelListing(0);
        try std.testing.expectEqual(held, used.load(.acquire));
        var saved = (try storage.readHostToolSet(allocator)).?;
        defer saved.deinit(allocator);
        const durable = saved.toolSet();
        const current = durable;
        try std.testing.expect(current.valid());
        try std.testing.expect(current.find("prior") != null and current.find("staged") == null);
        try std.testing.expectEqual(1, owner.inspectServer("docs").?.tools);
    }
    try std.testing.expectEqual(0, used.load(.acquire));
}
