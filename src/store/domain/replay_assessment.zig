const rsql = @import("../rsql.zig");
const historical = @import("historical.zig");
const content = @import("content.zig");
const capability = @import("../../model_capability.zig");
const codecs = @import("../../codecs.zig");
const binding = @import("../../replay_binding.zig");
const Codec = @import("../../provider_name.zig").Codec;
const std = @import("std");

pub const Input = struct {
    session: []const u8,
    boundary: u64,
    floor: ?u64,
    binding: binding.Binding,
    codec: Codec,
    effort: ?capability.ReasoningEffort,
    purpose: enum { reply, provider_compaction, summary },
};
pub const Decision = codecs.ReplayPolicy.Decision;

pub fn needsSelection(input: Input) bool {
    return capability.requiresReplayAssessment(input.binding.wire.connection, input.codec, input.binding.model);
}

const candidate = @import("history_floor.zig").base_floor_read;
const evidence = rsql.Read(.{
    .sql = "SELECT session_position,extras_content_id FROM model_output_item WHERE operation_id=?1 AND item_kind=?2 ORDER BY item_ordinal LIMIT 2",
    .Args = struct { operation: u64, kind: u8 },
    .Row = struct { session_position: u64, extras_content_id: ?rsql.Positive },
    .cardinality = .{ .at_most = 2 },
});
const retained = rsql.Read(.{
    .sql = "SELECT digest," ++ content.Field.bytes("c") ++ " AS payload" ++ content.IdBatch(1).from ++ " AND private=1 AND form=0 AND byte_length<=?2",
    .Args = struct { id: u64, limit: u64 },
    .Row = struct { digest: [32]u8, payload: rsql.Blob(codecs.ReplayPolicy.limit) },
    .cardinality = .optional,
});
pub const Read = struct {
    input: Input = undefined,
    policy: codecs.ReplayPolicy = .{},
    stage: enum { base, evidence, payload } = .base,
    base: candidate.Result = undefined,
    item: evidence.Result = .{},
    bag: retained.Row = undefined,
    found: @import("../access.zig").Found = .pending,
    anchor: u64 = 0,

    selected_floor: ?u64 = null,

    pub fn start(self: *Read, r: anytype, input: Input) !?Decision {
        if (!needsSelection(input)) return .allowed;
        self.* = .{ .input = input, .selected_floor = input.floor };
        const predicate = codecs.ReplayPolicy.witness(input.effort, input.purpose == .provider_compaction);
        r.read(candidate, .{ .session = input.session, .boundary = input.boundary, .provider = self.input.binding.wire.connection.slice(), .model = input.binding.model, .codec = input.codec, .floor = input.floor, .target = codecs.ReplayPolicy.target, .matches = predicate.matches, .inspect_suffix = predicate.without_base }, &self.base);
        return null;
    }
    pub fn advance(self: *Read, r: anytype) !?Decision {
        const input = &self.input;
        switch (self.stage) {
            .base => {
                const base = &self.base;
                const recipe = try historical.selectRecipe(input.binding, base, input.floor orelse 0);
                if (recipe.floor != 0) self.selected_floor = recipe.floor;
                if (recipe.frontier != 0 and !base.base_host) {
                    self.anchor = (base.anchor_position orelse return .unverified_history).get();
                    self.stage = .evidence;
                    r.read(evidence, .{ .operation = base.operation_id.?.get(), .kind = @backingInt(codecs.ReplayPolicy.kind) }, &self.item);
                    return null;
                }
            },
            .evidence => {
                switch (self.item.len) {
                    0 => if (!self.policy.observe(self.base.base_effort, null)) return .unverified_history,
                    1 => {
                        const item = self.item.items[0];
                        if (item.session_position <= self.anchor or item.session_position >= input.boundary) return .unverified_history;
                        const id = item.extras_content_id orelse return .unverified_history;
                        self.stage = .payload;
                        r.readInto(retained, .{ .id = id.get(), .limit = codecs.ReplayPolicy.limit }, &self.bag, &self.found);
                        return null;
                    },
                    else => return .unverified_history,
                }
            },
            .payload => {
                if (!self.found.get()) return .unverified_history;
                const bag = &self.bag;
                const bytes = bag.payload.slice();
                if (!std.mem.eql(u8, &bag.digest, &@import("../../content_string.zig").digest(bytes))) return .unverified_history;
                if (!self.policy.observe(self.base.base_effort, bytes)) return .unverified_history;
            },
        }
        return self.policy.decide(self.base.changed, input.effort, input.purpose == .provider_compaction);
    }
};
