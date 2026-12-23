const std = @import("std");
const action = @import("action.zig");
const command = @import("command.zig");
const content = @import("content.zig");
const reads = @import("reads.zig");
const report = @import("report.zig");
const Self = @This();

pub const Source = union(enum) {
    result: []const u8,
    action: struct { session: []const u8, id: u64, field: @import("../../tool_proposal.zig").Field },
};

source: Source,
capture: *report.SessionReportCapture,
buffer: []u8,
result: command.message_result.Result = null,
position: action.action_call_position.Result = null,
metadata: @import("../../activity_read.zig").ProposalMetadata = undefined,
proposal: reads.ProposalRead = undefined,
reference: content.ContentReference = undefined,
lookup: content.Lookup = .{},
windows: content.Windows = undefined,
stage: enum { start, result, position, proposal, lookup, window } = .start,
failure: ?report.SessionReportCapture.AppendError = null,

pub fn advance(self: *Self, r: anytype, resumed: bool) !enum { facts, result, window, done } {
    if (!resumed and self.stage != .window) self.stage = .start;
    switch (self.stage) {
        .start => switch (self.source) {
            .result => |key| {
                r.read(command.message_result, .{ .key = key }, &self.result);
                self.stage = .result;
                return .result;
            },
            .action => |target| {
                if (target.id == 0 or target.id > std.math.maxInt(i64)) return error.ActionNotFound;
                r.read(action.action_call_position, .{ .action_id = target.id, .session = target.session }, &self.position);
                self.stage = .position;
                return .facts;
            },
        },
        .position => {
            self.proposal = .{ .position = (self.position orelse return error.ActionNotFound).position.get(), .metadata = &self.metadata };
            reads.readProposal(r, self.source.action.session, &self.proposal);
            self.stage = .proposal;
            return .facts;
        },
        .result, .proposal => {
            self.reference = switch (self.source) {
                .result => try command.savedResult(self.result),
                .action => |target| blk: {
                    try self.proposal.found();
                    break :blk try action.proposalContent(self.metadata, target.field);
                },
            };
            self.lookup.queue(r, self.reference, false);
            self.stage = .lookup;
            return .facts;
        },
        .lookup => {
            const id = self.lookup.id() catch return error.CorruptStore;
            self.windows = .{ .content_id = id, .reference = self.reference, .buffer = self.buffer };
            self.stage = .window;
        },
        .window => if (resumed) {
            self.capture.append(try self.windows.window()) catch |err| {
                self.failure = err;
                return .done;
            };
        } else {
            try self.windows.repeat(r);
            return .window;
        },
    }
    return if (try self.windows.next(r)) .window else .done;
}
