const std = @import("std");
const agents_md = @import("agents_md.zig");
const bash = @import("bash.zig");
const environment = @import("environment.zig");
const repository = @import("repository.zig");
const Binding = @import("attempt.zig").ActionAttemptBinding;
const Session = @import("change_ring.zig").Id;
const Allocator = std.mem.Allocator;

pub const Id = [16]u8;
pub const max_contexts = 128;
pub const max_pending = 32;
pub const guidance_bytes = 256 * 1024;

pub const Operation = union(enum) {
    open: []const u8,
    configure: struct { id: Id, directory: []const u8 },
    run: Id,
    close: Id,
};

pub const Ticket = struct { id: Id, binding: Binding };
pub const Setup = struct { id: Id, directory: []const u8, guidance: []const u8 };
pub const Stop = union(enum) { cancelled, running: bash.Execution.TerminationAttempt };

const Entry = struct {
    binding: Binding,
    work: union(enum) { setup: []const u8, run, running: *bash.Execution, close },
};

const Context = struct {
    session: Session,
    directory: ?[]const u8 = null,
    queue: std.ArrayList(Entry) = .empty,

    fn deinit(self: *Context, allocator: Allocator) void {
        if (self.directory) |directory| allocator.free(directory);
        for (self.queue.items) |entry| if (entry.work == .setup) allocator.free(entry.work.setup);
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

    pub fn deinit(self: *Owner) void {
        var contexts = self.contexts.valueIterator();
        while (contexts.next()) |context| {
            if (context.queue.items.len != 0 and context.queue.items[0].work == .running) {
                context.queue.items[0].work.running.requestInfrastructureShutdown(.now(self.io, .awake));
            }
            context.deinit(self.allocator);
        }
        self.contexts.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn accept(self: *Owner, binding: Binding, operation: Operation) !Ticket {
        const id = switch (operation) {
            .open => id: {
                if (self.contexts.count() == max_contexts) return error.ShellLimit;
                var fresh: Id = undefined;
                self.io.random(&fresh);
                if (self.contexts.contains(fresh)) return error.ShellIdCollision;
                try self.contexts.putNoClobber(self.allocator, fresh, .{ .session = binding.session });
                break :id fresh;
            },
            .configure => |change| change.id,
            .run, .close => |id| id,
        };
        const ticket: Ticket = .{ .id = id, .binding = binding };
        const context = try self.lookup(ticket);
        errdefer if (operation == .open) self.forget(id, context);
        if (operation != .open and context.directory == null) return error.ShellLost;
        if (context.queue.getLastOrNull()) |last| if (last.work == .close) return error.ShellClosing;
        if (context.queue.items.len == max_pending) return error.ShellQueueFull;
        if (context.index(binding) != null) return error.AlreadyAccepted;
        try context.queue.ensureUnusedCapacity(self.allocator, 1);
        context.queue.appendAssumeCapacity(.{ .binding = binding, .work = switch (operation) {
            .open => |directory| .{ .setup = try self.copyDirectory(directory) },
            .configure => |change| .{ .setup = try self.copyDirectory(change.directory) },
            .run => .run,
            .close => .close,
        } });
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
        return context.queue.items[0].work != .running;
    }

    fn forget(self: *Owner, id: Id, context: *Context) void {
        context.deinit(self.allocator);
        const removed = self.contexts.remove(id);
        std.debug.assert(removed);
    }

    fn remove(self: *Owner, id: Id, context: *Context, index: usize) void {
        const entry = context.queue.orderedRemove(index);
        if (entry.work == .setup) self.allocator.free(entry.work.setup);
        if (context.directory == null) self.forget(id, context);
    }

    pub fn setup(self: *Owner, ticket: Ticket, arena: Allocator) !Setup {
        const context = try self.head(ticket);
        const work = context.queue.items[0].work;
        if (work != .setup) return error.WrongOperation;
        defer self.remove(ticket.id, context, 0);
        const directory = try repository.canonical(arena, self.io, work.setup);
        var opened = try std.Io.Dir.openDirAbsolute(self.io, directory, .{});
        defer opened.close(self.io);
        try opened.access(self.io, ".", .{ .execute = true });
        const files = try agents_md.candidates(arena, self.io, &.{directory}, .{ .bytes = guidance_bytes });
        var guidance: std.ArrayList(u8) = .empty;
        for (files) |file| {
            if (file.text.len + 1 > guidance_bytes - guidance.items.len) break;
            try guidance.appendSlice(arena, file.text);
            try guidance.append(arena, '\n');
        }
        const saved = try self.allocator.dupe(u8, directory);
        if (context.directory) |old| self.allocator.free(old);
        context.directory = saved;
        return .{ .id = ticket.id, .directory = directory, .guidance = guidance.items };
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
        self.remove(ticket.id, context, index);
        return .cancelled;
    }

    pub fn close(self: *Owner, ticket: Ticket) !void {
        const context = try self.head(ticket);
        if (context.queue.items[0].work != .close) return error.WrongOperation;
        self.forget(ticket.id, context);
    }
};
