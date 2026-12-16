const std = @import("std");
const change_ring = @import("../../change_ring.zig");
const attempt = @import("../../attempt.zig");
const action_domain = @import("action.zig");
const model_settlement = @import("model_settlement.zig");

const SupersedingControl = action_domain.SupersedingControl;
const width = action_domain.superseded_keys;

pub const named_sessions = 64;

pub const Model = struct {
    binding: attempt.AttemptBinding,
    session: ?change_ring.Id,
    control: ?SupersedingControl = null,
};

pub const Bash = struct {
    binding: attempt.ActionAttemptBinding,
    session: ?change_ring.Id,
    control: ?SupersedingControl = null,
};

pub fn reached(controls: *const change_ring.Controls, models: []const Model, bashes: []const Bash) bool {
    for (models) |*model| if (reaches(controls, model)) return true;
    for (bashes) |*bash| if (reaches(controls, bash)) return true;
    return false;
}

fn reaches(controls: *const change_ring.Controls, candidate: anytype) bool {
    return controls.reaches(if (candidate.session) |*session| session else null);
}

pub fn scan(a: anytype, controls: *const change_ring.Controls, models: []Model, bashes: []Bash) !void {
    var model_next: usize = 0;
    var bash_next: usize = 0;
    while (model_next < models.len or bash_next < bashes.len) {
        var model_keys: model_settlement.SupersedingControls.Args.Buffer = .{};
        var model_found: Found(model_settlement.SupersedingControls.Row, Model) = .{ .candidates = models };
        model_next = gather(controls, models, model_next, &model_keys, struct {
            fn key(id: usize, model: *const Model) model_settlement.SupersedingControls.Args.Row {
                return .{ .id = id, .operation_id = model.binding.operation_id };
            }
        }.key);
        var bash_keys: action_domain.SupersedingStops.Args.Buffer = .{};
        var bash_found: Found(action_domain.SupersedingStops.Row, Bash) = .{ .candidates = bashes };
        bash_next = gather(controls, bashes, bash_next, &bash_keys, struct {
            fn key(id: usize, bash: *const Bash) action_domain.SupersedingStops.Args.Row {
                return .{ .id = id, .action_id = bash.binding.action_id, .parent_operation_id = bash.binding.parent_operation_id };
            }
        }.key);
        if (model_keys.count != 0) a.readEach(model_settlement.SupersedingControls, model_keys.args(), model_keys.count, &model_found);
        if (bash_keys.count != 0) a.readEach(action_domain.SupersedingStops, bash_keys.args(), bash_keys.count, &bash_found);
        if (model_keys.count == 0 and bash_keys.count == 0) return;
        try a.run();
        if (model_found.corrupt or bash_found.corrupt) return error.CorruptStore;
    }
}

fn gather(controls: *const change_ring.Controls, candidates: anytype, from: usize, keys: anytype, comptime key: anytype) usize {
    var next = from;
    while (next < candidates.len and keys.count < width) : (next += 1) {
        if (reaches(controls, &candidates[next])) keys.add(key(next, &candidates[next]));
    }
    return next;
}

fn Found(comptime Row: type, comptime Candidate: type) type {
    return struct {
        candidates: []Candidate,
        corrupt: bool = false,

        pub fn visit(found: *@This(), row: *const Row) bool {
            if (row.id >= found.candidates.len) {
                found.corrupt = true;
                return false;
            }
            const candidate = &found.candidates[row.id];
            candidate.control = if (Candidate == Model) model_settlement.supersededAttempt(row, candidate.binding) else .{ .command_key = row.command_key };
            return true;
        }
    };
}
