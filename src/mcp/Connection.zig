const std = @import("std");
const document = @import("../codecs/json_document.zig");
const message = @import("message.zig");
const reply = @import("reply.zig");
const stdio_answer = @import("stdio_answer.zig");
const process = @import("stdio_process.zig");
const Allocator = std.mem.Allocator;
const Connection = @This();
const AnswerCapture = @import("AnswerCapture.zig");
const ScratchBudget = @import("../ScratchBudget.zig");

pub const Options = struct {
    generation: u64,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd: ?[*:0]const u8 = null,
    client: message.Client,
};

pub const Ticket = struct { generation: u64, id: u64, index: ?usize = null };
pub const Call = struct { name: []const u8, arguments: []const u8, caller: message.Caller };
pub const TaskRequest = struct { method: message.Task.Method, task_id: []const u8 };
pub const Request = union(enum) { list: ?[]const u8, subscribe_tools, call: Call, task: TaskRequest };
pub const WriteProgress = enum { blocked, pending, sent, ended };
pub const Notice = union(enum) { acknowledged: bool, tools_changed };
pub const Failure = union(enum) {
    eof,
    read_error: std.posix.E,
    write_error: std.posix.E,
    invalid_frame,
    frame_too_large,
    buffer_full,
    probe_timeout,
    probe_rejected: i64,
    probe_malformed,
    unsupported_version,
    cancelled,
    server_cancelled,
    partial_cancel,
    shutdown,
};
pub const State = union(enum) { probing, ready, closed: Failure };
pub const Delivery = enum { unsent, possibly_sent };
pub const Loss = struct { delivery: Delivery, reason: Failure };
pub const Completion = union(enum) { reply: OwnedReply, lost: Loss };

pub const FrameExtent = enum { complete, truncated, oversized };

pub const OwnedReply = struct {
    allocator: Allocator,
    id: u64,
    bytes: []const u8,
    extent: FrameExtent,
    capture: ?AnswerCapture.Mapping = null,
    charge: ?ScratchBudget = null,

    pub fn answer(self: *const OwnedReply) reply.Answer {
        return .{ .bytes = self.bytes, .id = self.id, .extent = if (self.extent == .complete) .complete else .cut };
    }

    pub fn deinit(self: *OwnedReply) void {
        if (self.capture) |mapping| mapping.deinit() else self.allocator.free(self.bytes);
        if (self.charge) |budget| budget.release(self.bytes.len);
        self.* = undefined;
    }
};

pub const max_frame_bytes = 4 * 1024 * 1024;
const max_request_id = (1 << 53) - 1;
const max_owned_bytes = 2 * max_frame_bytes;
const io_chunk = 4096;
const io_budget = 16;
const probe_timeout_ms = 10_000;

const Kind = stdio_answer.Kind;
const Frame = struct {
    allocation: []u8,
    budget: ?ScratchBudget,
    len: usize,
    offset: usize = 0,
};
const Exchange = struct {
    id: u64,
    kind: Kind,
    wait: union(enum) { prepared: Frame, outgoing: Frame, awaiting, completed: Completion },
    notices: Notices = .{},
    storage: ?AnswerCapture.Storage = null,

    const Change = union(enum) { activate, sent, lost: Failure, answered: OwnedReply };

    fn transition(self: *Exchange, change: Change) ?Frame {
        const previous = self.wait;
        const delivery: Delivery = switch (previous) {
            .completed => return null,
            .prepared => .unsent,
            .awaiting => .possibly_sent,
            .outgoing => |frame| if (frame.offset == 0) .unsent else .possibly_sent,
        };
        self.wait = switch (change) {
            .activate => .{ .outgoing = previous.prepared },
            .sent => .awaiting,
            .lost => |why| .{ .completed = .{ .lost = .{ .delivery = delivery, .reason = why } } },
            .answered => |answer| .{ .completed = .{ .reply = answer } },
        };
        return switch (previous) {
            .prepared => |frame| if (change == .activate) null else frame,
            .outgoing => |frame| frame,
            else => null,
        };
    }
};

const Notices = struct {
    items: [8]Notice = undefined,
    len: usize = 0,

    fn push(self: *Notices, notice: Notice) bool {
        if (notice == .tools_changed and self.len > 0 and self.items[self.len - 1] == .tools_changed) return true;
        if (self.len == self.items.len) return false;
        self.items[self.len] = notice;
        self.len += 1;
        return true;
    }

    fn pop(self: *Notices) ?Notice {
        if (self.len == 0) return null;
        const first = self.items[0];
        self.len -= 1;
        @memmove(self.items[0..self.len], self.items[1..][0..self.len]);
        return first;
    }
};

const Cancels = struct {
    ids: std.ArrayList(u64) = .empty,
    head: usize = 0,
    offset: usize = 0,

    fn push(self: *Cancels, allocator: Allocator, id: u64, limit: usize) bool {
        if (self.ids.items.len - self.head >= limit) return false;
        if (self.ids.items.len == self.ids.capacity and self.head != 0) {
            const remaining = self.ids.items[self.head..];
            @memmove(self.ids.items[0..remaining.len], remaining);
            self.ids.items.len = remaining.len;
            self.head = 0;
        }
        self.ids.append(allocator, id) catch return false;
        return true;
    }

    fn pop(self: *Cancels) void {
        self.head += 1;
        self.offset = 0;
        if (self.head == self.ids.items.len) {
            self.ids.clearRetainingCapacity();
            self.head = 0;
        }
    }
};

gpa: Allocator,
child: process.Child,
generation: u64,
client: message.Client,
probe_due_ms: u64,
status: State,
next_id: u64,
exchanges: std.ArrayList(?Exchange),
cancels: Cancels,
owned_bytes: usize,
inbound: std.ArrayList(u8),
capture: ?AnswerCapture,
skipping: bool,
partial: ?struct {
    activity: Activity,
    owner: ?reply.FrameOwner = null,
},
diagnostic: [4096]u8 = undefined,
diagnostic_len: usize,

pub fn start(gpa: Allocator, options: Options, now_ms: u64) !*Connection {
    const self = try gpa.create(Connection);
    errdefer gpa.destroy(self);
    const name = try gpa.dupe(u8, options.client.name);
    errdefer gpa.free(name);
    const version = try gpa.dupe(u8, options.client.version);
    errdefer gpa.free(version);
    self.gpa = gpa;
    self.generation = options.generation;
    self.client = .{ .name = name, .version = version };
    self.probe_due_ms = now_ms +| probe_timeout_ms;
    self.status = .probing;
    self.next_id = 1;
    self.exchanges = .empty;
    try self.exchanges.append(gpa, null);
    errdefer self.exchanges.deinit(gpa);
    self.cancels = .{};
    self.owned_bytes = 0;
    self.inbound = .empty;
    self.partial = null;
    self.capture = null;
    self.skipping = false;
    self.diagnostic_len = 0;
    const probe: message.Discover = .{ .client = self.client, .id = self.next_id };
    const frame = try self.encode(null, probe);
    errdefer self.release(frame.allocation, frame.budget);
    self.child = try .start(.{ .argv = options.argv, .envp = options.envp, .cwd = options.cwd }, now_ms);
    self.activate(self.insert(0, .discover, frame));
    return self;
}

pub fn deinit(self: *Connection) void {
    self.child.deinit();
    for (self.exchanges.items) |*slot| {
        if (slot.*) |*exchange| switch (exchange.wait) {
            .prepared, .outgoing => |frame| self.release(frame.allocation, frame.budget),
            .completed => |*completion| switch (completion.*) {
                .reply => |*owned| owned.deinit(),
                .lost => {},
            },
            .awaiting => {},
        };
    }
    self.exchanges.deinit(self.gpa);
    self.cancels.ids.deinit(self.gpa);
    self.clearFrame();
    self.inbound.deinit(self.gpa);
    self.gpa.free(self.client.name);
    self.gpa.free(self.client.version);
    self.gpa.destroy(self);
}

pub fn state(self: *const Connection) State {
    return self.status;
}

pub const Activity = struct { started_ms: u64, updated_ms: u64 };

fn partialOwner(self: *Connection) reply.FrameOwner {
    const frame = &self.partial.?;
    if (frame.owner == null) frame.owner = reply.frameOwner(self.inbound.items);
    return frame.owner.?;
}

pub fn partialReply(self: *Connection, ticket: Ticket) ?Activity {
    const frame = if (self.partial) |*partial| partial else return null;
    const slot = self.fromTicket(ticket) orelse return null;
    if (slot.*.?.wait != .awaiting) return null;
    if (self.capture) |*capture| {
        if (slot.*.?.storage == null and capture.progress().received > max_frame_bytes) return null;
    }
    return switch (self.partialOwner()) {
        .request => |id| if (id == ticket.id) frame.activity else null,
        .other => null,
        .unknown => frame.activity,
    };
}

pub fn stderr(self: *const Connection) []const u8 {
    return self.diagnostic[0..self.diagnostic_len];
}

pub fn isReaped(self: *const Connection) bool {
    return self.status == .closed and self.child.wakeAt() == null;
}

pub fn hasTickets(self: *const Connection) bool {
    for (self.exchanges.items) |slot| if (slot) |exchange| {
        if (exchange.kind != .discover) return true;
    };
    return false;
}

pub fn wakeAt(self: *const Connection) ?u64 {
    const child_due = self.child.wakeAt();
    return if (self.status == .probing) @min(self.probe_due_ms, child_due.?) else child_due;
}

pub fn pollfds(self: *const Connection) [3]std.posix.pollfd {
    return self.child.pollfds(self.nextWrite() != null);
}

pub fn queue(self: *Connection, request: Request) !Ticket {
    return self.queueWithStorage(request, null);
}

pub fn queueWithStorage(self: *Connection, request: Request, storage: ?AnswerCapture.Storage) !Ticket {
    const ticket = try self.prepare(request, storage);
    self.activate(ticket);
    return ticket;
}

pub fn activate(self: *Connection, ticket: Ticket) void {
    const slot = self.fromTicket(ticket) orelse return;
    if (slot.*.?.wait == .prepared) _ = slot.*.?.transition(.activate);
}

pub fn prepare(self: *Connection, request: Request, storage: ?AnswerCapture.Storage) !Ticket {
    if (self.status != .ready or !self.child.acceptsWrites()) return error.ConnectionNotReady;
    if (self.next_id > max_request_id) return error.RequestIdsExhausted;
    const slot = for (self.exchanges.items, 0..) |entry, index| {
        if (entry == null) break index;
    } else grow: {
        try self.exchanges.append(self.gpa, null);
        break :grow self.exchanges.items.len - 1;
    };
    const id = self.next_id;
    const ticket = switch (request) {
        .list => |cursor| self.insert(slot, .list, try self.encode(storage, message.List{ .client = self.client, .id = id, .cursor = cursor })),
        .subscribe_tools => self.insert(slot, .subscribe_tools, try self.encode(storage, message.Listen{ .client = self.client, .id = id })),
        .task => |task| self.insert(slot, .task, try self.encode(storage, message.Task{ .client = self.client, .id = id, .method = task.method, .task_id = task.task_id })),
        .call => |call| call: {
            if (storage == null and call.arguments.len > max_frame_bytes) return error.FrameTooLarge;
            const args = std.mem.trim(u8, call.arguments, " \t\r\n");
            try document.check(args);
            if (document.kind(args) != .object) return error.InvalidArguments;
            break :call self.insert(slot, .call, try self.encode(storage, message.Call{
                .client = self.client,
                .id = id,
                .name = call.name,
                .arguments = args,
                .caller = call.caller,
            }));
        },
    };
    self.exchanges.items[slot].?.storage = storage;
    return ticket;
}

fn encode(self: *Connection, storage: ?AnswerCapture.Storage, body: anytype) !Frame {
    const len = body.length();
    if (storage == null and len > max_frame_bytes) return error.FrameTooLarge;
    const budget = if (storage) |owner| owner.budget else null;
    const allocated = try self.reserve(len + 1, budget);
    errdefer self.release(allocated, budget);
    var writer: std.Io.Writer = .fixed(allocated);
    try body.write(&writer);
    const count = compactLine(allocated[0..len]);
    if (std.mem.indexOfAny(u8, allocated[0..count], "\r\n") != null) return error.InvalidFrame;
    allocated[count] = '\n';
    return .{ .allocation = allocated, .budget = budget, .len = count + 1 };
}

fn compactLine(bytes: []u8) usize {
    if (std.mem.indexOfAny(u8, bytes, "\r\n") == null) return bytes.len;
    var in_string = false;
    var escaped = false;
    var out: usize = 0;
    for (bytes) |byte| {
        if (!in_string and (byte == '\r' or byte == '\n')) continue;
        bytes[out] = byte;
        out += 1;
        if (escaped) {
            escaped = false;
        } else switch (byte) {
            '"' => in_string = !in_string,
            '\\' => escaped = in_string,
            else => {},
        }
    }
    return out;
}

fn insert(self: *Connection, slot: usize, kind: Kind, frame: Frame) Ticket {
    const id = self.next_id;
    self.next_id += 1;
    self.exchanges.items[slot] = .{ .id = id, .kind = kind, .wait = .{ .prepared = frame } };
    return .{ .generation = self.generation, .id = id, .index = slot };
}

fn reserve(self: *Connection, count: usize, budget: ?ScratchBudget) ![]u8 {
    if (budget) |shared| {
        if (!shared.allocate(count)) return error.QueueFull;
        errdefer shared.release(count);
        return try self.gpa.alloc(u8, count);
    }
    if (count > max_owned_bytes - self.owned_bytes) return error.QueueFull;
    const bytes = try self.gpa.alloc(u8, count);
    self.owned_bytes += count;
    return bytes;
}

fn release(self: *Connection, bytes: []u8, budget: ?ScratchBudget) void {
    if (budget) |shared| shared.release(bytes.len) else self.owned_bytes -= bytes.len;
    self.gpa.free(bytes);
}

fn slotFor(self: *Connection, id: u64) ?*?Exchange {
    for (self.exchanges.items) |*slot| if (slot.*) |exchange| {
        if (exchange.id == id) return slot;
    };
    return null;
}

fn fromTicket(self: *Connection, ticket: Ticket) ?*?Exchange {
    if (ticket.generation != self.generation) return null;
    const index = ticket.index orelse return self.slotFor(ticket.id);
    if (index >= self.exchanges.items.len) return null;
    const slot = &self.exchanges.items[index];
    return if (slot.* != null and slot.*.?.id == ticket.id) slot else null;
}

const Output = union(enum) { cancel, exchange: usize };

fn nextWrite(self: *const Connection) ?Output {
    if (!self.child.acceptsWrites()) return null;
    var oldest: ?usize = null;
    for (self.exchanges.items, 0..) |*slot, index| if (slot.*) |*exchange| {
        if (exchange.wait != .outgoing) continue;
        if (exchange.wait.outgoing.offset > 0) return .{ .exchange = index };
        if (oldest == null or exchange.id < self.exchanges.items[oldest.?].?.id) oldest = index;
    };
    if (self.cancels.ids.items.len != 0) return .cancel;
    return .{ .exchange = oldest orelse return null };
}

pub fn mayAdvanceCall(self: *const Connection, ticket: Ticket) bool {
    if (ticket.generation != self.generation) return false;
    return switch (self.nextWrite() orelse return false) {
        .cancel => false,
        .exchange => |index| self.exchanges.items[index].?.kind == .call and self.exchanges.items[index].?.id == ticket.id,
    };
}

pub fn advanceCall(self: *Connection, ticket: Ticket, now_ms: u64) WriteProgress {
    const slot = self.fromTicket(ticket) orelse return .ended;
    const exchange = &slot.*.?;
    if (exchange.kind != .call) return .ended;
    switch (exchange.wait) {
        .prepared => return .blocked,
        .awaiting => return .sent,
        .completed => return .ended,
        .outgoing => {},
    }
    if (!self.mayAdvanceCall(ticket)) return .blocked;
    return self.writeExchange(exchange, now_ms);
}

fn writeExchange(self: *Connection, exchange: *Exchange, now_ms: u64) WriteProgress {
    const frame = &exchange.wait.outgoing;
    const remaining = frame.allocation[frame.offset..frame.len];
    switch (self.child.write(remaining[0..@min(io_chunk, remaining.len)])) {
        .bytes => |count| frame.offset += count,
        .idle => return .blocked,
        .failed => |code| {
            self.retire(.{ .write_error = code }, now_ms);
            return .ended;
        },
    }
    if (frame.offset != frame.len) return .pending;
    self.finishExchange(exchange, .sent);
    return .sent;
}

fn writeCancel(self: *Connection, now_ms: u64) void {
    var bytes: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    message.writeCancellation(&writer, self.cancels.ids.items[self.cancels.head]) catch unreachable;
    writer.writeByte('\n') catch unreachable;
    switch (self.child.write(writer.buffered()[self.cancels.offset..])) {
        .bytes => |count| self.cancels.offset += count,
        .idle => return,
        .failed => |code| return self.retire(.{ .write_error = code }, now_ms),
    }
    if (self.cancels.offset == writer.buffered().len) self.cancels.pop();
}

pub fn take(self: *Connection, ticket: Ticket) ?Completion {
    const slot = self.fromTicket(ticket) orelse return null;
    const exchange = &slot.*.?;
    if (exchange.wait != .completed) return null;
    const completion = exchange.wait.completed;
    if (completion == .reply and completion.reply.capture == null and completion.reply.charge == null) self.owned_bytes -= completion.reply.bytes.len;
    slot.* = null;
    if (self.partial != null and self.discardPartialAfter(ticket.id)) {
        self.clearFrame();
        self.skipping = true;
    }
    return completion;
}

pub fn takeNotice(self: *Connection, ticket: Ticket) ?Notice {
    const slot = self.fromTicket(ticket) orelse return null;
    return slot.*.?.notices.pop();
}

pub fn discard(self: *Connection, ticket: Ticket, now_ms: u64) void {
    self.cancel(ticket, now_ms);
    var completion = self.take(ticket) orelse return;
    if (completion == .reply) completion.reply.deinit();
}

pub fn cancel(self: *Connection, ticket: Ticket, now_ms: u64) void {
    const slot = self.fromTicket(ticket) orelse return;
    const exchange = &slot.*.?;
    switch (exchange.wait) {
        .completed => {},
        .prepared => self.lose(exchange, .cancelled),
        .outgoing => |frame| {
            if (frame.offset == 0) self.lose(exchange, .cancelled) else self.retire(.partial_cancel, now_ms);
        },
        .awaiting => {
            self.lose(exchange, .cancelled);
            if (!self.cancels.push(self.gpa, ticket.id, self.exchanges.items.len)) self.retire(.buffer_full, now_ms);
        },
    }
}

fn lose(self: *Connection, exchange: *Exchange, why: Failure) void {
    self.finishExchange(exchange, .{ .lost = why });
}

fn finishExchange(self: *Connection, exchange: *Exchange, change: Exchange.Change) void {
    if (exchange.transition(change)) |frame| self.release(frame.allocation, frame.budget);
}

pub fn shutdown(self: *Connection, now_ms: u64) void {
    self.retire(.shutdown, now_ms);
}

fn retire(self: *Connection, why: Failure, now_ms: u64) void {
    self.transition(.{ .closed = why }, now_ms);
}

fn transition(self: *Connection, next: State, now_ms: u64) void {
    if (self.status == .closed) return;
    self.status = next;
    if (next != .closed) return;
    self.child.service(.{ .retire = now_ms });
    self.cancels.ids.deinit(self.gpa);
    self.cancels = .{};
    self.clearFrame();
    self.inbound.clearAndFree(self.gpa);
    for (self.exchanges.items) |*slot| if (slot.*) |*exchange| {
        self.lose(exchange, next.closed);
        if (exchange.kind == .discover) slot.* = null;
    };
}

pub fn step(self: *Connection, now_ms: u64) void {
    self.child.service(.{ .poll = now_ms });
    if (self.status == .closed) return;
    self.readDiagnostics();
    self.readOutput(now_ms);
    if (self.status == .closed) return;
    if (self.status == .probing and now_ms >= self.probe_due_ms) return self.retire(.probe_timeout, now_ms);
    switch (self.nextWrite() orelse return) {
        .cancel => self.writeCancel(now_ms),
        .exchange => |index| {
            const exchange = &self.exchanges.items[index].?;
            if (exchange.kind != .call) _ = self.writeExchange(exchange, now_ms);
        },
    }
}

fn readDiagnostics(self: *Connection) void {
    var scratch: [io_chunk]u8 = undefined;
    for (0..io_budget) |_| switch (self.child.read(.diagnostic, &scratch)) {
        .bytes => |bytes| {
            const copy = bytes[0..@min(bytes.len, self.diagnostic.len - self.diagnostic_len)];
            @memcpy(self.diagnostic[self.diagnostic_len..][0..copy.len], copy);
            self.diagnostic_len += copy.len;
        },
        .idle => return,
        .interrupted => continue,
        .eof, .failed => return,
    };
}

fn readOutput(self: *Connection, now_ms: u64) void {
    var scratch: [io_chunk]u8 = undefined;
    for (0..io_budget) |_| switch (self.child.read(.output, &scratch)) {
        .bytes => |bytes| if (!self.readLines(bytes, now_ms)) return,
        .idle => return,
        .interrupted => continue,
        .eof => return self.endRead(.eof, now_ms),
        .failed => |code| return self.endRead(.{ .read_error = code }, now_ms),
    };
}

fn discardPartialAfter(self: *Connection, removed_id: u64) bool {
    const owner = self.partialOwner();
    if (owner == .request and owner.request == removed_id) return true;
    if (self.capture == null) return false;
    for (self.exchanges.items) |slot| if (slot) |exchange| {
        if (exchange.wait == .awaiting) return false;
    };
    return true;
}

fn frameStorage(self: *const Connection) ?AnswerCapture.Storage {
    for (self.exchanges.items) |slot| if (slot) |exchange| {
        if (exchange.storage) |storage| return storage;
    };
    return null;
}

fn clearFrame(self: *Connection) void {
    self.partial = null;
    if (self.capture) |*capture| capture.reset();
    self.capture = null;
    self.inbound.clearRetainingCapacity();
}

fn appendFrame(self: *Connection, part: []const u8) !void {
    const window = @import("http").read_buffer_bytes;
    const needed = self.inbound.items.len + part.len;
    if (self.capture == null and needed > window) {
        if (self.frameStorage()) |storage| {
            const capacity = @max(window, self.inbound.items.len);
            try self.inbound.ensureTotalCapacityPrecise(self.gpa, capacity);
            if (self.partial != null) _ = self.partialOwner();
            self.capture = .init(storage, self.inbound.allocatedSlice()[0..capacity], self.inbound.items.len);
        }
    }
    if (self.capture) |*capture| return capture.sink().writeAll(part);
    const kept = part[0..@min(part.len, max_frame_bytes - self.inbound.items.len)];
    if (needed > self.inbound.capacity) {
        const capacity = @min(max_frame_bytes, @max(needed, 2 * self.inbound.capacity));
        try self.inbound.ensureTotalCapacityPrecise(self.gpa, capacity);
    }
    self.inbound.appendSliceAssumeCapacity(kept);
    if (kept.len != part.len) return error.FrameTooLarge;
}

fn readLines(self: *Connection, bytes: []const u8, now_ms: u64) bool {
    var remaining = bytes;
    while (remaining.len > 0) {
        const lf = std.mem.indexOfScalar(u8, remaining, '\n');
        if (!self.skipping) self.appendFrame(remaining[0 .. lf orelse remaining.len]) catch |err| {
            self.endRead(if (err == error.FrameTooLarge or err == error.WriteFailed) .frame_too_large else .buffer_full, now_ms);
            return false;
        };
        const newline = lf orelse {
            if (self.skipping) return true;
            if (self.partial) |*frame| {
                frame.activity.updated_ms = now_ms;
                if (self.capture == null and frame.owner != null and frame.owner.? == .unknown) frame.owner = null;
            } else self.partial = .{ .activity = .{ .started_ms = now_ms, .updated_ms = now_ms }, .owner = if (self.capture == null) null else .unknown };
            return true;
        };
        if (!self.skipping) {
            const frame = if (self.capture) |*capture| capture.finish() catch {
                self.endRead(.frame_too_large, now_ms);
                return false;
            } else self.inbound.items;
            self.route(frame, now_ms);
            if (self.status == .closed) return false;
            self.clearFrame();
        }
        self.skipping = false;
        remaining = remaining[newline + 1 ..];
    }
    return true;
}

fn endRead(self: *Connection, why: Failure, now_ms: u64) void {
    const bytes = if (self.capture) |*capture| capture.finish() catch capture.progress().prefix else self.inbound.items;
    if (reply.stdioPrefixId(bytes)) |id| if (self.slotFor(id)) |slot| {
        const exchange = &slot.*.?;
        if (exchange.kind == .call and exchange.wait == .awaiting) _ = self.keepReply(exchange, bytes, if (why == .frame_too_large) .oversized else .truncated);
    };
    self.retire(why, now_ms);
}

fn route(self: *Connection, bytes: []const u8, now_ms: u64) void {
    const frame = reply.readStdio(bytes) catch return self.retire(.invalid_frame, now_ms);
    switch (frame) {
        .ignored, .progress => {},
        .response => |response| {
            const slot = self.slotFor(response.id) orelse return;
            const exchange = &slot.*.?;
            if (exchange.wait != .awaiting) return;
            if (exchange.storage == null and bytes.len > max_frame_bytes) return self.lose(exchange, .frame_too_large);
            switch (stdio_answer.of(exchange.kind, response.id, response.content)) {
                .ready => {
                    self.transition(.ready, now_ms);
                    slot.* = null;
                },
                .refused => |refusal| self.retire(switch (refusal) {
                    .unsupported_version => .unsupported_version,
                    .rejected => |code| .{ .probe_rejected = code },
                    .malformed => .probe_malformed,
                }, now_ms),
                .invalid => self.lose(exchange, .invalid_frame),
                .keep => if (!self.keepReply(exchange, bytes, .complete)) {
                    if (exchange.storage != null) self.lose(exchange, .buffer_full) else self.retire(.buffer_full, now_ms);
                },
            }
        },
        .acknowledged => |ack| self.keepNotice(ack.id, .{ .acknowledged = ack.tools }, now_ms),
        .tools_changed => |id| self.keepNotice(id, .tools_changed, now_ms),
        .cancelled => |id| {
            const exchange = self.subscriber(id) orelse return;
            self.lose(exchange, .server_cancelled);
        },
    }
}

fn keepNotice(self: *Connection, id: u64, notice: Notice, now_ms: u64) void {
    const exchange = self.subscriber(id) orelse return;
    if (!exchange.notices.push(notice)) self.retire(.buffer_full, now_ms);
}

fn subscriber(self: *Connection, id: u64) ?*Exchange {
    const slot = self.slotFor(id) orelse return null;
    const exchange = &slot.*.?;
    return if (exchange.kind == .subscribe_tools and exchange.wait == .awaiting) exchange else null;
}

fn keepReply(self: *Connection, exchange: *Exchange, bytes: []const u8, extent: FrameExtent) bool {
    if (exchange.storage != null) if (self.capture) |*frame| if (frame.takeMapped()) |capture| {
        self.finishExchange(exchange, .{ .answered = .{ .allocator = self.gpa, .id = exchange.id, .bytes = bytes, .extent = extent, .capture = capture } });
        return true;
    };
    const budget = if (exchange.storage) |storage| storage.budget else null;
    const copy = self.reserve(bytes.len, budget) catch return false;
    @memcpy(copy, bytes);
    self.finishExchange(exchange, .{ .answered = .{
        .allocator = self.gpa,
        .id = exchange.id,
        .bytes = copy,
        .charge = budget,
        .extent = extent,
    } });
    return true;
}
