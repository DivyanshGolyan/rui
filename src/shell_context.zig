const std = @import("std");
const builtin = @import("builtin");
const agents_md = @import("agents_md.zig");
const bash = @import("bash.zig");
const environment = @import("environment.zig");
const repository = @import("repository.zig");
const Binding = @import("attempt.zig").ActionAttemptBinding;
const Session = @import("change_ring.zig").Id;
const Allocator = std.mem.Allocator;
const DispatchWake = @import("DispatchWake.zig");
const signal_stack = @import("signal_stack.zig");
const max_setups = @import("store.zig").cohort_max;

pub const Id = [16]u8;
pub const max_contexts = 8192;
pub const max_pending = 32;
pub const guidance_bytes = 256 * 1024;

pub const Operation = union(enum) {
    open: []const u8,
    configure: struct { id: Id, directory: []const u8 },
    run: Id,
    close: Id,
};

pub const Ticket = struct { id: Id, binding: Binding };
pub const Setup = struct {
    id: Id,
    directory: []const u8,
    guidance: []const u8,
    reply: []const u8,

    fn prepare(id: Id, path: []const u8, io: std.Io, arena: Allocator, output: Allocator) !Setup {
        const directory = try repository.canonical(arena, io, path);
        var opened = try std.Io.Dir.openDirAbsolute(io, directory, .{});
        defer opened.close(io);
        try opened.access(io, ".", .{ .execute = true });
        const guidance = try agents_md.guidance(arena, io, directory, guidance_bytes);
        const hex = std.fmt.bytesToHex(id, .lower);
        const reply = try std.json.Stringify.valueAlloc(output, .{ .id = @as([]const u8, &hex), .directory = directory, .guidance = guidance }, .{});
        return .{ .id = id, .directory = directory, .guidance = guidance, .reply = reply };
    }
};

const Worker = struct {
    path: []const u8,
    memory: std.heap.ArenaAllocator,
    io: std.Io,
    wake: ?DispatchWake.Sender,
    thread: std.Thread = undefined,
    cancelled: bool = false,
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!Setup = undefined,

    fn start(owner: *Owner, id: Id, path: []const u8) !*Worker {
        const worker = try owner.allocator.create(Worker);
        errdefer owner.allocator.destroy(worker);
        worker.* = .{ .memory = .init(owner.allocator), .io = owner.io, .wake = owner.wake, .path = path };
        const output = if (builtin.is_test and owner.fail_reply) std.testing.failing_allocator else worker.memory.allocator();
        worker.thread = try signal_stack.spawn(.{}, read, .{ worker, id, output });
        return worker;
    }

    fn read(self: *Worker, id: Id, output: Allocator) void {
        self.result = Setup.prepare(id, self.path, self.io, self.memory.allocator(), output);
        self.done.store(true, .release);
        if (self.wake) |wake| wake.signal();
    }

    fn finish(self: *Worker) Completion {
        self.thread.join();
        const completed: Completion = .{ .memory = self.memory, .result = self.result };
        const allocator = self.memory.child_allocator;
        allocator.free(self.path);
        allocator.destroy(self);
        return completed;
    }
};

pub const Completion = struct {
    memory: std.heap.ArenaAllocator,
    result: anyerror!Setup,

    pub fn deinit(self: Completion) void {
        self.memory.deinit();
    }
};

pub const Stop = union(enum) { cancelled, running: bash.Execution.TerminationAttempt };

const Entry = struct {
    binding: Binding,
    work: union(enum) { setup: []const u8, preparing: usize, run, running: *bash.Execution, close },

    fn deinit(self: Entry, allocator: Allocator) void {
        if (self.work == .setup) allocator.free(self.work.setup);
    }
};

const Context = struct {
    session: Session,
    directory: ?[]const u8 = null,
    queue: std.ArrayList(Entry) = .empty,

    fn deinit(self: *Context, allocator: Allocator) void {
        if (self.directory) |directory| allocator.free(directory);
        for (self.queue.items) |entry| entry.deinit(allocator);
        self.queue.deinit(allocator);
    }

    fn index(self: *Context, binding: Binding) ?usize {
        for (self.queue.items, 0..) |entry, i| if (std.meta.eql(entry.binding, binding)) return i;
        return null;
    }
};

pub const Owner = struct {
    allocator: Allocator,
    io: std.Io,
    facts: environment.HostFacts,
    runtime_dir: ?[]const u8 = null,
    contexts: std.AutoHashMapUnmanaged(Id, Context) = .empty,
    workers: [max_setups]?*Worker = @splat(null),
    wake: ?DispatchWake.Sender = null,
    fail_reply: if (builtin.is_test) bool else void = if (builtin.is_test) false else {},

    pub fn deinit(self: *Owner) void {
        var contexts = self.contexts.valueIterator();
        while (contexts.next()) |context| {
            if (context.queue.items.len != 0 and context.queue.items[0].work == .running) {
                context.queue.items[0].work.running.requestInfrastructureShutdown(.now(self.io, .awake));
            }
            context.deinit(self.allocator);
        }
        self.contexts.deinit(self.allocator);
        for (self.workers) |slot| if (slot) |worker| worker.finish().deinit();
        self.* = undefined;
    }

    pub fn accept(self: *Owner, binding: Binding, operation: Operation) !Ticket {
        const id = switch (operation) {
            .open => id: {
                if (self.contexts.count() == max_contexts) return error.ShellLimit;
                var fresh: Id = undefined;
                self.io.random(&fresh);
                if (self.contexts.contains(fresh)) return error.ShellIdCollision;
                break :id fresh;
            },
            .configure => |change| change.id,
            .run, .close => |id| id,
        };
        const ticket: Ticket = .{ .id = id, .binding = binding };
        var opening: Context = .{ .session = binding.session };
        const context = if (operation == .open) &opening else try self.lookup(ticket);
        if (operation != .open and context.directory == null) return error.ShellLost;
        if (context.queue.getLastOrNull()) |last| if (last.work == .close) return error.ShellClosing;
        if (context.queue.items.len == max_pending) return error.ShellQueueFull;
        if (context.index(binding) != null) return error.AlreadyAccepted;
        const entry: Entry = .{ .binding = binding, .work = switch (operation) {
            .open => |directory| .{ .setup = try self.copyDirectory(directory) },
            .configure => |change| .{ .setup = try self.copyDirectory(change.directory) },
            .run => .run,
            .close => .close,
        } };
        context.queue.append(self.allocator, entry) catch |err| {
            entry.deinit(self.allocator);
            return err;
        };
        if (operation == .open) {
            errdefer opening.deinit(self.allocator);
            try self.contexts.putNoClobber(self.allocator, id, opening);
        }
        return ticket;
    }

    fn copyDirectory(self: *Owner, directory: []const u8) ![]const u8 {
        if (directory.len > std.fs.max_path_bytes or !std.fs.path.isAbsolute(directory) or
            std.mem.indexOfScalar(u8, directory, 0) != null or !std.unicode.utf8ValidateSlice(directory)) return error.InvalidDirectory;
        return self.allocator.dupe(u8, directory);
    }

    fn lookup(self: *Owner, ticket: Ticket) !*Context {
        const context = self.contexts.getPtr(ticket.id) orelse return error.ShellLost;
        if (!std.mem.eql(u8, &context.session, &ticket.binding.session)) return error.ShellLost;
        return context;
    }

    fn head(self: *Owner, ticket: Ticket) !*Context {
        const context = try self.lookup(ticket);
        const index = context.index(ticket.binding) orelse return error.UnknownTicket;
        if (index != 0) return error.ShellQueued;
        return context;
    }

    pub fn ready(self: *Owner, ticket: Ticket) !bool {
        const context = self.head(ticket) catch |err| switch (err) {
            error.ShellQueued => return false,
            else => return err,
        };
        return switch (context.queue.items[0].work) {
            .running => false,
            .run, .close => true,
            .setup => self.freeSlot() != null,
            .preparing => |i| self.workers[i].?.done.load(.acquire),
        };
    }

    fn freeSlot(self: *Owner) ?usize {
        for (self.workers, 0..) |slot, i| if (slot == null) return i;
        return null;
    }

    pub fn reap(self: *Owner) void {
        for (&self.workers) |*slot| {
            const worker = slot.* orelse continue;
            if (!worker.cancelled or !worker.done.load(.acquire)) continue;
            worker.finish().deinit();
            slot.* = null;
        }
    }

    fn forget(self: *Owner, id: Id, context: *Context) void {
        context.deinit(self.allocator);
        const removed = self.contexts.remove(id);
        std.debug.assert(removed);
        if (self.contexts.count() == 0) self.contexts.clearAndFree(self.allocator);
    }

    fn remove(self: *Owner, id: Id, context: *Context, index: usize) void {
        context.queue.orderedRemove(index).deinit(self.allocator);
        if (context.directory == null) return self.forget(id, context);
        if (context.queue.items.len == 0) context.queue.clearAndFree(self.allocator);
    }

    fn publish(self: *Owner, id: Id, context: *Context, result: anyerror!Setup) !Setup {
        defer self.remove(id, context, 0);
        const state = try result;
        const saved = try self.allocator.dupe(u8, state.directory);
        if (context.directory) |old| self.allocator.free(old);
        context.directory = saved;
        return state;
    }

    pub fn setup(self: *Owner, ticket: Ticket) !?Completion {
        const context = try self.head(ticket);
        const entry = &context.queue.items[0];
        switch (entry.work) {
            .setup => |path| {
                const i = self.freeSlot() orelse return null;
                self.workers[i] = try Worker.start(self, ticket.id, path);
                entry.work = .{ .preparing = i };
                return null;
            },
            .preparing => |i| {
                const worker = self.workers[i].?;
                if (!worker.done.load(.acquire)) return null;
                var completed = worker.finish();
                self.workers[i] = null;
                completed.result = self.publish(ticket.id, context, completed.result);
                return completed;
            },
            else => return error.WrongOperation,
        }
    }

    pub fn run(self: *Owner, ticket: Ticket, prepared: *bash.Prepared, execution: *bash.Execution, refused: *bash.ArgumentSizes, pad: *const bash.LaunchPad) !void {
        const context = try self.head(ticket);
        const entry = &context.queue.items[0];
        if (entry.work != .run) return error.WrongOperation;
        const binding = prepared.binding orelse return error.WrongAction;
        if (!std.meta.eql(binding, ticket.binding) or !std.mem.eql(u8, prepared.session.slice(), &binding.session)) return error.WrongAction;
        errdefer self.remove(ticket.id, context, 0);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var plan = try prepared.planShell(arena.allocator(), .{ .directory = context.directory.?, .facts = self.facts, .runtime_dir = self.runtime_dir });
        defer plan.deinit();
        execution.* = try plan.spawn(refused, pad);
        entry.work = .{ .running = execution };
    }

    pub fn retire(self: *Owner, ticket: Ticket) !void {
        const context = try self.head(ticket);
        const work = context.queue.items[0].work;
        if (work != .running) return error.WrongOperation;
        try work.running.checkRetired();
        self.remove(ticket.id, context, 0);
    }

    pub fn stop(self: *Owner, ticket: Ticket) !Stop {
        const context = try self.lookup(ticket);
        const index = context.index(ticket.binding) orelse return error.UnknownTicket;
        const work = context.queue.items[index].work;
        if (work == .running) return .{ .running = work.running.requestStop(.now(self.io, .awake)) };
        if (work == .preparing) self.workers[work.preparing].?.cancelled = true;
        self.remove(ticket.id, context, index);
        return .cancelled;
    }

    pub fn close(self: *Owner, ticket: Ticket) !void {
        const context = try self.head(ticket);
        if (context.queue.items[0].work != .close) return error.WrongOperation;
        self.forget(ticket.id, context);
    }
};

const Resolution = @import("store.zig").ActionResolutionCode;
const test_poll = @import("test_poll");

const ShellFixture = struct {
    owner: Owner = .{ .io = std.testing.io, .allocator = std.testing.allocator, .facts = bash.default_facts },
    memory: std.heap.ArenaAllocator = .init(std.testing.allocator),
    used: std.atomic.Value(u64) = .init(0),
    tmp: std.testing.TmpDir,
    setup_wake: DispatchWake,
    next: u64 = 1,
    pad: bash.LaunchPad,
    root: []const u8 = undefined,

    fn init(self: *ShellFixture) !void {
        self.* = .{ .setup_wake = try DispatchWake.init(), .tmp = std.testing.tmpDir(.{}), .pad = bash.LaunchPad.init() };
        errdefer self.deinit();
        self.root = try self.tmp.dir.realPathFileAlloc(std.testing.io, ".", self.memory.allocator());
        for ([_][]const u8{ ".git", "alpha/inner", "beta", "next" }) |name| try self.tmp.dir.createDirPath(std.testing.io, name);
    }

    fn deinit(self: *ShellFixture) void {
        self.owner.deinit();
        self.setup_wake.deinit();
        self.memory.deinit();
        self.pad.deinit();
        self.tmp.cleanup();
    }

    fn scratch(self: *ShellFixture) bash.Scratch {
        return .{ .io = std.testing.io, .path = self.root, .budget = .{ .used = &self.used, .limit = 1 << 20 } };
    }

    fn path(self: *ShellFixture, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.memory.allocator(), &.{ self.root, name });
    }

    fn accept(self: *ShellFixture, operation: Operation) !Ticket {
        defer self.next += 1;
        return self.owner.accept(.{ .session = "k7m2qx".*, .turn_id = 1, .parent_operation_id = 2, .action_id = self.next }, operation);
    }

    fn setup(self: *ShellFixture, ticket: Ticket, arena: Allocator) !Setup {
        self.setup_wake.reset();
        const previous = self.owner.wake;
        self.owner.wake = self.setup_wake.sender();
        defer self.owner.wake = previous;
        try std.testing.expect(try self.owner.setup(ticket) == null);
        var wait = self.setup_wake.waitUntil(DispatchWake.afterMs(10_000));
        if (!try wait.poll()) return error.Timeout;
        const completed = (try self.owner.setup(ticket)) orelse return error.MissingCompletion;
        defer completed.deinit();
        const state = try completed.result;
        return .{
            .id = state.id,
            .directory = try arena.dupe(u8, state.directory),
            .guidance = try arena.dupe(u8, state.guidance),
            .reply = try arena.dupe(u8, state.reply),
        };
    }

    fn open(self: *ShellFixture, name: []const u8) !Setup {
        return self.setup(try self.accept(.{ .open = try self.path(name) }), self.memory.allocator());
    }

    fn start(self: *ShellFixture, ticket: Ticket, command: []const u8, execution: *bash.Execution) !void {
        var prepared = try bash.testing.prepare(self.scratch(), ticket.binding.action_id, command);
        defer prepared.cleanup() catch unreachable;
        prepared.binding = ticket.binding;
        try prepared.session.set(&ticket.binding.session);
        prepared.base = try std.testing.allocator.dupe(u8, "PATH=/client/bin\x00SENDER_ONLY=private-value\x00");
        var refused: bash.ArgumentSizes = .{};
        try self.owner.run(ticket, &prepared, execution, &refused, &self.pad);
    }

    fn finish(self: *ShellFixture, ticket: ?Ticket, execution: *bash.Execution) !bash.testing.Outcome {
        const result = try bash.testing.finish(execution, self.scratch());
        if (ticket) |active| try self.owner.retire(active);
        return result;
    }

    fn run(self: *ShellFixture, id: Id, command: []const u8, expected: []const u8) !void {
        const ticket = try self.accept(.{ .run = id });
        try std.testing.expect(try self.owner.ready(ticket));
        var execution: bash.Execution = undefined;
        try self.start(ticket, command, &execution);
        const out = try self.finish(ticket, &execution);
        try std.testing.expectEqual(Resolution.succeeded, out.code);
        const text = try std.mem.concat(self.memory.allocator(), u8, &.{ "Bash succeeded. Exit code: 0.\nstdout:\n", expected });
        try std.testing.expectEqualStrings(text, out.text());
    }
};

test "explicit shell starts twenty short commands without idle children" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const shells = [_]Setup{ try fixture.open("alpha"), try fixture.open("beta") };
    for (0..20) |i| {
        const shell = shells[i % 2];
        try fixture.run(shell.id, "printf '%s' \"$PWD\"", shell.directory);
    }
    for (shells) |shell| try fixture.owner.close(try fixture.accept(.{ .close = shell.id }));
}

const ShellPipe = struct {
    dir: std.Io.Dir,
    writer: std.Io.File = undefined,

    fn connect(self: *ShellPipe) !bool {
        const fd = std.posix.openat(self.dir.handle, "alpha/hold", .{ .ACCMODE = .WRONLY, .CLOEXEC = true, .NONBLOCK = true }, 0) catch |err| switch (err) {
            error.NoDevice => return false,
            else => return err,
        };
        self.writer = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        return true;
    }

    fn hold(fixture: *ShellFixture, ticket: Ticket, execution: *bash.Execution) !std.Io.File {
        try fixture.start(ticket, "read -r value < hold; printf '%s' \"$PWD\"", execution);
        var pipe: ShellPipe = .{ .dir = fixture.tmp.dir };
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &pipe, connect);
        return pipe.writer;
    }
};

test "explicit shell FIFO keeps another ID runnable across exit and owner restart" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = std.testing.io;
    const arena = fixture.memory.allocator();
    try std.testing.expectEqual(@as(c_int, 0), @import("posix").mkfifoat(fixture.tmp.dir.handle, "alpha/hold", 0o600));
    var a = try fixture.open("alpha");
    var b = try fixture.open("beta");
    for (0..3) |round| {
        switch (round) {
            0 => {},
            1 => {
                const reset = try fixture.accept(.{ .configure = .{ .id = a.id, .directory = try fixture.path("alpha") } });
                a = try fixture.setup(reset, arena);
                const exit = try fixture.accept(.{ .run = a.id });
                var exiting: bash.Execution = undefined;
                try fixture.start(exit, "exit 7", &exiting);
                try std.testing.expectEqual(Resolution.failed, (try fixture.finish(exit, &exiting)).code);
            },
            else => {
                const outstanding = try fixture.accept(.{ .run = a.id });
                fixture.owner.deinit();
                fixture.owner = .{ .io = io, .allocator = std.testing.allocator, .facts = bash.default_facts };
                const old = a.id;
                a = try fixture.open("alpha");
                b = try fixture.open("beta");
                try std.testing.expectError(error.ShellLost, fixture.accept(.{ .run = old }));
                var lost: bash.Execution = undefined;
                try std.testing.expectError(error.ShellLost, fixture.start(outstanding, "touch stale", &lost));
                try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "alpha/stale", .{}));
            },
        }
        const held = try fixture.accept(.{ .run = a.id });
        var first: bash.Execution = undefined;
        const change = change: {
            const pipe = try ShellPipe.hold(&fixture, held, &first);
            defer pipe.close(io);
            const change = try fixture.accept(.{ .configure = .{ .id = a.id, .directory = try fixture.path("next") } });
            try std.testing.expect(!try fixture.owner.ready(change));
            try std.testing.expectError(error.ShellQueued, fixture.setup(change, arena));
            try fixture.run(b.id, "printf '%s' \"$PWD\"", b.directory);
            try std.testing.expectError(error.BashNotRetired, fixture.owner.retire(held));
            break :change change;
        };
        const done = try fixture.finish(held, &first);
        try std.testing.expectEqual(Resolution.succeeded, done.code);
        try std.testing.expect(std.mem.endsWith(u8, done.text(), a.directory));
        try std.testing.expect(try fixture.owner.ready(change));
        const configured = try fixture.setup(change, arena);
        try std.testing.expectEqualStrings(try fixture.path("next"), configured.directory);
        try fixture.run(a.id, "printf '%s' \"$PWD\"", configured.directory);
    }
}

test "explicit shell cancellation removes queued work and active Stop bypasses the queue" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = std.testing.io;
    const arena = fixture.memory.allocator();
    try std.testing.expectEqual(@as(c_int, 0), @import("posix").mkfifoat(fixture.tmp.dir.handle, "alpha/hold", 0o600));
    for ([_]Resolution{ .cancelled, .timed_out }) |code| {
        const shell = try fixture.open("alpha");
        const held = try fixture.accept(.{ .run = shell.id });
        var first: bash.Execution = undefined;
        const pipe = try ShellPipe.hold(&fixture, held, &first);
        defer pipe.close(io);
        const cancelled = try fixture.accept(.{ .configure = .{ .id = shell.id, .directory = try fixture.path("next") } });
        const follow = try fixture.accept(.{ .run = shell.id });
        const skipped = try fixture.accept(.{ .run = shell.id });
        const close = try fixture.accept(.{ .close = shell.id });
        try std.testing.expect((try fixture.owner.stop(skipped)) == .cancelled);
        var stale: bash.Execution = undefined;
        try std.testing.expectError(error.UnknownTicket, fixture.start(skipped, "exit 1", &stale));
        try std.testing.expectError(error.ShellClosing, fixture.accept(.{ .run = shell.id }));
        try std.testing.expect((try fixture.owner.stop(cancelled)) == .cancelled);
        try std.testing.expectError(error.UnknownTicket, fixture.setup(cancelled, arena));
        if (code == .cancelled) {
            try std.testing.expect((try fixture.owner.stop(held)).running.attempted);
        } else {
            try std.testing.expect(first.applyDueDeadline(@import("deadline.zig").after(first.started, first.timeout_ms)) != null);
        }
        try std.testing.expectError(error.ShellQueued, fixture.owner.close(close));
        const done = try fixture.finish(held, &first);
        try std.testing.expectEqual(code, done.code);
        try std.testing.expect(std.mem.indexOf(u8, done.text(), "private-value") == null);
        try std.testing.expectError(error.ShellQueued, fixture.owner.close(close));
        var next: bash.Execution = undefined;
        try fixture.start(follow, "printf '%s' \"$PWD\"", &next);
        const after = try fixture.finish(follow, &next);
        try std.testing.expect(std.mem.endsWith(u8, after.text(), shell.directory));
        try fixture.owner.close(close);
        try std.testing.expectError(error.ShellLost, fixture.accept(.{ .run = shell.id }));
    }
}

test "explicit shell gets bounded guidance only at setup and ignores command state and the sender" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    const io = std.testing.io;
    const arena = fixture.memory.allocator();
    try dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "root-guidance" });
    try dir.writeFile(io, .{ .sub_path = "alpha/AGENTS.md", .data = "alpha-guidance" });
    try dir.writeFile(io, .{ .sub_path = "alpha/inner/AGENTS.md", .data = "inner-guidance" });
    const shell = try fixture.open("alpha");
    try std.testing.expect(std.mem.indexOf(u8, shell.guidance, "root-guidance") != null);
    try std.testing.expect(std.mem.indexOf(u8, shell.guidance, "alpha-guidance") != null);
    try std.testing.expect(std.mem.indexOf(u8, shell.guidance, "inner-guidance") == null);
    const command = "cd ./inner && export LOCAL=set && printf '%s' \"${PWD##*/}\"";
    const paths = @import("bash_paths.zig");
    const legacy = try arena.create(paths.Places);
    legacy.scan(command, shell.directory, null);
    var named: [paths.max_paths][]const u8 = undefined;
    const places = legacy.list(&named);
    try std.testing.expectEqual(1, places.len);
    try std.testing.expectEqualStrings(try fixture.path("alpha/inner"), places[0]);
    const run = try fixture.accept(.{ .run = shell.id });
    var execution: bash.Execution = undefined;
    try fixture.start(run, command, &execution);
    try std.testing.expectEqual(0, execution.named.list(&named).len);
    const done = try fixture.finish(run, &execution);
    try std.testing.expectEqualStrings("Bash succeeded. Exit code: 0.\nstdout:\ninner", done.text());
    try fixture.run(shell.id, "printf '%s' \"${PWD##*/} ${LOCAL-none} ${SENDER_ONLY-none} $PATH\"", "alpha none none " ++ bash.default_facts.system_path);
    try dir.writeFile(io, .{ .sub_path = "alpha/AGENTS.md", .data = "new-guidance" });
    const repeat = try fixture.accept(.{ .configure = .{ .id = shell.id, .directory = shell.directory } });
    const refreshed = try fixture.setup(repeat, arena);
    try std.testing.expect(std.mem.indexOf(u8, refreshed.guidance, "new-guidance") != null);
    const large = try arena.alloc(u8, agents_md.max_file_bytes + 1);
    @memset(large, 'x');
    try dir.writeFile(io, .{ .sub_path = "next/AGENTS.md", .data = large });
    const oversized = try fixture.open("next");
    try std.testing.expect(oversized.guidance.len <= guidance_bytes);
    try std.testing.expect(std.mem.indexOf(u8, oversized.guidance, "byte limit") != null);
    try std.testing.expect(std.mem.indexOf(u8, oversized.guidance, "xxxxxxxx") == null);
}

test "explicit shell rejects foreign and stale tickets and leaves its directory intact on failure" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.memory.allocator();
    try std.testing.expectError(error.InvalidDirectory, fixture.accept(.{ .open = "relative" }));
    try std.testing.expectError(error.InvalidDirectory, fixture.accept(.{ .open = "/\x00" }));
    const shell = try fixture.open("alpha");
    const change = try fixture.accept(.{ .configure = .{ .id = shell.id, .directory = try fixture.path("missing") } });
    var wrong = change;
    wrong.binding.session = "n3w5es".*;
    try std.testing.expectError(error.ShellLost, fixture.owner.accept(wrong.binding, .{ .run = shell.id }));
    try std.testing.expectError(error.ShellLost, fixture.owner.stop(wrong));
    wrong = change;
    wrong.binding.parent_operation_id += 1;
    try std.testing.expectError(error.UnknownTicket, fixture.setup(wrong, arena));
    try std.testing.expectError(error.AlreadyAccepted, fixture.owner.accept(change.binding, .{ .run = shell.id }));
    try std.testing.expectError(error.FileNotFound, fixture.setup(change, arena));
    try std.testing.expectError(error.UnknownTicket, fixture.setup(change, arena));
    const run = try fixture.accept(.{ .run = shell.id });
    var other = try bash.testing.prepare(fixture.scratch(), run.binding.action_id + 100, "exit 1");
    defer other.cleanup() catch unreachable;
    try other.session.set(&run.binding.session);
    var execution: bash.Execution = undefined;
    var refused: bash.ArgumentSizes = .{};
    try std.testing.expectError(error.WrongAction, fixture.owner.run(run, &other, &execution, &refused, &fixture.pad));
    other.binding = run.binding;
    other.binding.?.turn_id += 1;
    try std.testing.expectError(error.WrongAction, fixture.owner.run(run, &other, &execution, &refused, &fixture.pad));
    other.binding = run.binding;
    other.faults.spawn = true;
    try std.testing.expectError(error.BashSpawnFailed, fixture.owner.run(run, &other, &execution, &refused, &fixture.pad));
    try fixture.run(shell.id, "printf '%s' \"$PWD\"", shell.directory);
}

test "explicit shell keeps 225 independent IDs in one Session through run and close" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var shells: [225]Setup = undefined;
    for (&shells, 0..) |*shell, i| {
        const name = try std.fmt.allocPrint(fixture.memory.allocator(), "dir-{d}", .{i});
        try fixture.tmp.dir.createDirPath(std.testing.io, name);
        shell.* = try fixture.open(name);
        try std.testing.expectEqualStrings(try fixture.path(name), shell.directory);
    }
    for (shells) |shell| {
        try fixture.run(shell.id, "printf '%s' \"$PWD\"", shell.directory);
        try fixture.owner.close(try fixture.accept(.{ .close = shell.id }));
        try std.testing.expectError(error.ShellLost, fixture.accept(.{ .run = shell.id }));
    }
}

test "explicit shell frees setup requests when allocation fails during admission" {
    const Probe = struct {
        fn exercise(allocator: Allocator) !void {
            var fixture: ShellFixture = undefined;
            try fixture.init();
            defer fixture.deinit();
            fixture.owner.allocator = allocator;
            const shell = try fixture.open("alpha");
            _ = try fixture.accept(.{ .configure = .{ .id = shell.id, .directory = shell.directory } });
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.exercise, .{});
}

test "explicit shell releases drained queues and rejects invalid setups without retaining storage" {
    var usage = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.owner.allocator = usage.allocator();
    try std.testing.expectError(error.InvalidDirectory, fixture.accept(.{ .open = "relative" }));
    try std.testing.expectEqual(0, usage.allocated_bytes);
    const shell = try fixture.open("alpha");
    const idle = usage.allocated_bytes - usage.freed_bytes;
    var queue: [max_pending]Ticket = undefined;
    for (&queue) |*ticket| ticket.* = try fixture.accept(.{ .configure = .{ .id = shell.id, .directory = shell.directory } });
    for (queue) |ticket| try std.testing.expect((try fixture.owner.stop(ticket)) == .cancelled);
    try std.testing.expectEqual(idle, usage.allocated_bytes - usage.freed_bytes);
    try fixture.run(shell.id, "printf '%s' \"$PWD\"", shell.directory);
    try std.testing.expectEqual(idle, usage.allocated_bytes - usage.freed_bytes);
    try fixture.owner.close(try fixture.accept(.{ .close = shell.id }));
    try std.testing.expectEqual(usage.allocated_bytes, usage.freed_bytes);
}

test "explicit shell serves five thousand independent Sessions and releases idle storage on close" {
    var usage = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const owner = &fixture.owner;
    owner.allocator = usage.allocator();
    const directory = try fixture.path("alpha");
    const tickets = try fixture.memory.allocator().alloc(Ticket, 5000);
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    for (tickets, 1..) |*ticket, i| {
        var binding: Binding = .{ .session = undefined, .turn_id = 1, .parent_operation_id = 2, .action_id = i };
        _ = try std.fmt.bufPrint(&binding.session, "{d:0>6}", .{i});
        ticket.* = try owner.accept(binding, .{ .open = directory });
        const opened = try fixture.setup(ticket.*, scratch.allocator());
        try std.testing.expectEqual(ticket.id, opened.id);
        _ = scratch.reset(.retain_capacity);
    }
    try std.testing.expect(usage.allocated_bytes - usage.freed_bytes <= tickets.len * (directory.len + 160));
    for (tickets) |ticket| {
        var binding = ticket.binding;
        binding.action_id += tickets.len;
        const idle = usage.allocated_bytes - usage.freed_bytes;
        try std.testing.expectError(error.InvalidDirectory, owner.accept(binding, .{ .configure = .{ .id = ticket.id, .directory = "relative" } }));
        try std.testing.expectEqual(idle, usage.allocated_bytes - usage.freed_bytes);
        binding.action_id += tickets.len;
        try owner.close(try owner.accept(binding, .{ .close = ticket.id }));
    }
    try std.testing.expectEqual(usage.allocated_bytes, usage.freed_bytes);
}

test "explicit shell capacity is returned on cancellation, failed open and close" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.memory.allocator();
    const a = try fixture.open("alpha");
    var queue: [max_pending]Ticket = undefined;
    for (&queue) |*ticket| ticket.* = try fixture.accept(.{ .run = a.id });
    try std.testing.expectError(error.ShellQueueFull, fixture.accept(.{ .close = a.id }));
    try std.testing.expect((try fixture.owner.stop(queue[0])) == .cancelled);
    const close = try fixture.accept(.{ .close = a.id });
    try std.testing.expectError(error.UnknownTicket, fixture.owner.stop(queue[0]));
    for (queue[1..]) |ticket| try std.testing.expect((try fixture.owner.stop(ticket)) == .cancelled);
    const missing: Operation = .{ .open = try fixture.path("missing") };
    const failing = try fixture.accept(missing);
    const cancelled = try fixture.accept(missing);
    for (3..max_contexts) |_| _ = try fixture.accept(missing);
    try std.testing.expectError(error.ShellLimit, fixture.open("beta"));
    try std.testing.expectError(error.FileNotFound, fixture.setup(failing, arena));
    _ = try fixture.open("beta");
    try fixture.owner.close(close);
    _ = try fixture.open("next");
    try std.testing.expect((try fixture.owner.stop(cancelled)) == .cancelled);
    try std.testing.expectError(error.ShellLost, fixture.setup(cancelled, arena));
    _ = try fixture.open("alpha");
}

test "explicit shell teardown stops the active child and invalidates its queued successor" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = std.testing.io;
    try std.testing.expectEqual(@as(c_int, 0), @import("posix").mkfifoat(fixture.tmp.dir.handle, "alpha/hold", 0o600));
    const shell = try fixture.open("alpha");
    const held = try fixture.accept(.{ .run = shell.id });
    var execution: bash.Execution = undefined;
    const pipe = try ShellPipe.hold(&fixture, held, &execution);
    defer pipe.close(io);
    const pending = try fixture.accept(.{ .run = shell.id });
    fixture.owner.deinit();
    fixture.owner = .{ .io = io, .allocator = std.testing.allocator, .facts = bash.default_facts };
    const done = try fixture.finish(null, &execution);
    try std.testing.expectEqual(Resolution.infrastructure_shutdown, done.code);
    try std.testing.expectError(error.ShellLost, fixture.owner.ready(pending));
}

test "explicit shell keeps its directory on a dangling guidance link and accepts a missing entry" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = std.testing.io;
    const shell = try fixture.open("alpha");
    const next = try fixture.path("next");
    const configure: Operation = .{ .configure = .{ .id = shell.id, .directory = next } };
    const arena = fixture.memory.allocator();
    try fixture.tmp.dir.symLink(io, "deleted", "next/AGENTS.md", .{});
    try std.testing.expectError(error.FileNotFound, fixture.setup(try fixture.accept(configure), arena));
    try fixture.run(shell.id, "printf '%s' \"$PWD\"", shell.directory);
    try std.testing.expectError(error.FileNotFound, fixture.open("next"));
    try fixture.tmp.dir.deleteFile(io, "next/AGENTS.md");
    const moved = try fixture.setup(try fixture.accept(configure), arena);
    try std.testing.expectEqualStrings("", moved.guidance);
    try fixture.run(shell.id, "printf '%s' \"$PWD\"", next);
}

test "explicit shell distinguishes absent guidance from an unreadable or changing file before publication" {
    const Fault = struct {
        fn denied(_: ?*anyopaque, _: std.Io.File, _: []const []u8, _: u64) std.Io.File.ReadPositionalError!usize {
            return error.AccessDenied;
        }

        fn truncated(_: ?*anyopaque, _: std.Io.File, _: []const []u8, _: u64) std.Io.File.ReadPositionalError!usize {
            return 0;
        }
    };
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const shell = try fixture.open("alpha");
    try std.testing.expectEqualStrings("", shell.guidance);
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "next/AGENTS.md", .data = "required" });
    const next = try fixture.path("next");
    const configure: Operation = .{ .configure = .{ .id = shell.id, .directory = next } };
    for ([_]anyerror{ error.AccessDenied, error.FileChanged }) |err| {
        var table = std.testing.io.vtable.*;
        table.fileReadPositional = if (err == error.AccessDenied) Fault.denied else Fault.truncated;
        {
            fixture.owner.io.vtable = &table;
            defer fixture.owner.io = std.testing.io;
            try std.testing.expectError(err, fixture.open("next"));
            try std.testing.expectError(err, fixture.setup(try fixture.accept(configure), fixture.memory.allocator()));
        }
        try fixture.run(shell.id, "printf '%s' \"$PWD\"", shell.directory);
    }
    const result = try fixture.setup(try fixture.accept(configure), fixture.memory.allocator());
    try std.testing.expect(std.mem.indexOf(u8, result.guidance, "required") != null);
    try fixture.run(shell.id, "printf '%s' \"$PWD\"", next);
}

test "explicit shell limits the guidance reply but still checks the destination before changing directory" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = std.testing.io;
    const arena = fixture.memory.allocator();
    const shell = try fixture.open("alpha");
    const body = try arena.alloc(u8, agents_md.max_file_bytes);
    @memset(body, 'x');
    try fixture.tmp.dir.createDirPath(io, "a/b/c/d");
    for ([_][]const u8{ "", "a/", "a/b/", "a/b/c/" }) |prefix| {
        const name = try std.mem.concat(arena, u8, &.{ prefix, "AGENTS.md" });
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = name, .data = body });
    }
    const destination = try fixture.path("a/b/c/d");
    const configure: Operation = .{ .configure = .{ .id = shell.id, .directory = destination } };
    const leaf = "a/b/c/d/AGENTS.md";
    try fixture.tmp.dir.symLink(io, "missing", leaf, .{});
    try std.testing.expectError(error.FileNotFound, fixture.setup(try fixture.accept(configure), arena));
    try fixture.run(shell.id, "printf '%s' \"$PWD\"", shell.directory);

    try fixture.tmp.dir.deleteFile(io, leaf);
    const moved = try fixture.setup(try fixture.accept(configure), arena);
    try std.testing.expect(moved.guidance.len > 3 * body.len);
    try std.testing.expect(moved.guidance.len <= guidance_bytes);
    try fixture.run(shell.id, "printf '%s' \"$PWD\"", destination);

    try fixture.tmp.dir.writeFile(io, .{ .sub_path = leaf, .data = "shorter than the space left" });
    try std.testing.expectEqualStrings(moved.guidance, (try fixture.open("a/b/c/d")).guidance);
}

const SetupGate = struct {
    table: std.Io.VTable,
    owner: std.Thread.Id,
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,

    fn init() SetupGate {
        var table = std.testing.io.vtable.*;
        table.dirRealPathFile = realPath;
        return .{ .owner = std.Thread.getCurrentId(), .table = table };
    }

    fn start(self: *SetupGate, contexts: *Owner, ticket: Ticket) !void {
        const io = contexts.io;
        contexts.io = .{ .vtable = &self.table, .userdata = self };
        defer contexts.io = io;
        try std.testing.expect(try contexts.setup(ticket) == null);
    }

    fn realPath(raw: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: []u8) std.Io.Dir.RealPathFileError!usize {
        const gate: *@This() = @ptrCast(@alignCast(raw.?));
        if (std.Thread.getCurrentId() == gate.owner) return error.AccessDenied;
        gate.entered.set(std.testing.io);
        gate.release.waitUncancelable(std.testing.io);
        return error.FileNotFound;
    }
};

test "explicit shell setup holds only its ticket while other commands run and time out" {
    const io = std.testing.io;
    var gate = SetupGate.init();
    var wake: DispatchWake = .{};
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    defer gate.release.set(io);
    fixture.owner.wake = wake.sender();
    try std.testing.expectEqual(@as(c_int, 0), @import("posix").mkfifoat(fixture.tmp.dir.handle, "alpha/hold", 0o600));
    const running = try fixture.open("alpha");
    const changing = try fixture.open("beta");
    const other = try fixture.open("next");
    const held = try fixture.accept(.{ .run = running.id });
    var first: bash.Execution = undefined;
    const pipe = try ShellPipe.hold(&fixture, held, &first);
    defer pipe.close(io);
    const change = try fixture.accept(.{ .configure = .{ .id = changing.id, .directory = other.directory } });
    const follow = try fixture.accept(.{ .run = changing.id });
    try gate.start(&fixture.owner, change);
    try gate.entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
    try std.testing.expect(!try fixture.owner.ready(change));
    try std.testing.expect(!try fixture.owner.ready(follow));
    try fixture.run(other.id, "printf '%s' \"$PWD\"", other.directory);
    try std.testing.expect(first.applyDueDeadline(@import("deadline.zig").after(first.started, first.timeout_ms)) != null);
    try std.testing.expectEqual(Resolution.timed_out, (try fixture.finish(held, &first)).code);
    try std.testing.expect(!wake.isSet());
    gate.release.set(io);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(10)), &wake, DispatchWake.isSet);
    const completion = (try fixture.owner.setup(change)).?;
    defer completion.deinit();
    try std.testing.expectError(error.FileNotFound, completion.result);
    try std.testing.expect(try fixture.owner.ready(follow));
    try std.testing.expect((try fixture.owner.stop(follow)) == .cancelled);
    try fixture.run(changing.id, "printf '%s' \"$PWD\"", changing.directory);
}

test "explicit shell setup retains a stoppable ticket on start failure and publishes only a complete reply" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const owner = &fixture.owner;
    const io = std.testing.io;
    const arena = fixture.memory.allocator();
    const shell = try fixture.open("alpha");
    const next = try fixture.path("next");
    const operation: Operation = .{ .configure = .{ .id = shell.id, .directory = next } };
    for ([_]Operation{ .{ .open = next }, operation }) |op| {
        const failed = try fixture.accept(op);
        {
            owner.allocator = std.testing.failing_allocator;
            defer owner.allocator = std.testing.allocator;
            try std.testing.expectError(error.OutOfMemory, owner.setup(failed));
        }
        try std.testing.expect((try owner.stop(failed)) == .cancelled);
        const ticket = try fixture.accept(op);
        {
            owner.fail_reply = true;
            defer owner.fail_reply = false;
            try std.testing.expectError(error.OutOfMemory, fixture.setup(ticket, arena));
        }
        try std.testing.expectError(if (op == .open) error.ShellLost else error.UnknownTicket, owner.ready(ticket));
        try fixture.run(shell.id, "printf '%s' \"$PWD\"", shell.directory);
    }
    var wake: DispatchWake = .{};
    owner.wake = wake.sender();
    const cancelled = try fixture.accept(operation);
    try std.testing.expect(try owner.setup(cancelled) == null);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(10)), &wake, DispatchWake.isSet);
    try std.testing.expect(try owner.ready(cancelled));
    try std.testing.expect((try owner.stop(cancelled)) == .cancelled);
    owner.reap();
    try std.testing.expectError(error.UnknownTicket, owner.setup(cancelled));
    try fixture.run(shell.id, "printf '%s' \"$PWD\"", shell.directory);
    wake.reset();
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "next/AGENTS.md", .data = "quoted \"rules\"\n雪" });
    const accepted = try fixture.accept(operation);
    try std.testing.expect(try owner.setup(accepted) == null);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(10)), &wake, DispatchWake.isSet);
    const completed = (try owner.setup(accepted)).?;
    defer completed.deinit();
    const state = try completed.result;
    const Reply = struct { id: []const u8, directory: []const u8, guidance: []const u8 };
    const reply = try std.json.parseFromSliceLeaky(Reply, arena, state.reply, .{});
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(shell.id, .lower), reply.id);
    try std.testing.expectEqualStrings(next, reply.directory);
    try std.testing.expectEqualStrings(state.guidance, reply.guidance);
    try std.testing.expect(std.mem.indexOf(u8, reply.guidance, "quoted \"rules\"\n雪") != null);
    try fixture.run(shell.id, "printf '%s' \"$PWD\"", next);
}

test "explicit shell close can pass a cancelled setup while its worker still counts against capacity" {
    const io = std.testing.io;
    var gate = SetupGate.init();
    var wake: DispatchWake = .{};
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    defer gate.release.set(io);
    const owner = &fixture.owner;
    owner.wake = wake.sender();
    const shell = try fixture.open("alpha");
    const change = try fixture.accept(.{ .configure = .{ .id = shell.id, .directory = try fixture.path("next") } });
    const close = try fixture.accept(.{ .close = shell.id });
    const waiting = try fixture.accept(.{ .open = fixture.root });
    try gate.start(owner, change);
    try gate.entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
    try std.testing.expectError(error.ShellQueued, owner.close(close));
    try std.testing.expect((try owner.stop(change)) == .cancelled);
    try owner.close(close);
    for (1..max_setups) |_| {
        const ticket = try fixture.accept(.{ .open = fixture.root });
        try std.testing.expect(try owner.ready(ticket));
        try gate.start(owner, ticket);
        try std.testing.expect((try owner.stop(ticket)) == .cancelled);
        try std.testing.expectError(error.ShellLost, owner.ready(ticket));
    }
    owner.reap();
    try std.testing.expect(!try owner.ready(waiting));
    try std.testing.expect(try owner.setup(waiting) == null);
    gate.release.set(io);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(10)), &wake, DispatchWake.isSet);
    owner.reap();
    try std.testing.expect(try owner.ready(waiting));
    try std.testing.expectError(error.ShellLost, owner.setup(change));
    try std.testing.expect(try owner.setup(waiting) == null);
    try std.testing.expect((try owner.stop(waiting)) == .cancelled);
}
