const std = @import("std");
const store_core = @import("Store.zig");
const Store = store_core.Store;
const Faults = store_core.Faults;
const access = @import("access.zig");
const rsql = @import("rsql.zig");
const Admit = model_admission.AdmitModel;
const transition = @import("transition.zig");
const pages = @import("../os/pages.zig");
const action = @import("domain/action.zig");
const model_admission = @import("domain/model_admission.zig");
const content_parts = @import("domain/content_parts.zig");
const agents_md = @import("domain/agents_md.zig");

pub const SettledThenAdmitted = struct { settlement: action.ActionSettlement, admission: ?model_admission.AttemptAdmission };

pub fn settleActionAttemptAdmitting(self: *Store, binding: action.ActionAttemptBinding, code: action.ActionResolutionCode, result: Store.AttemptResult, faults: Faults) !SettledThenAdmitted {
    var settled = try self.queue().write(settleActionAttemptAdmittingHeld, .{ self, binding, code, result, faults });
    settled.admission = self.watchedFrom(settled.admission);
    return settled;
}

fn settleActionAttemptAdmittingHeld(self: *Store, binding: action.ActionAttemptBinding, code: action.ActionResolutionCode, result: Store.AttemptResult, faults: Faults) !SettledThenAdmitted {
    const saving: *content_parts.Saving = @ptrCast(@alignCast(self.scratch(.action)));
    defer self.releaseScratch();
    try result.value.save(saving);
    const text = switch (result.value) {
        .text => |text| text,
        .parts => &.{},
    };
    const preparation = try pages.Mapped(model_admission.AdmissionPreparation).map();
    defer preparation.unmap();
    preparation.value.init();
    defer preparation.value.deinit();
    const entry = try store_core.enter(self, .fromControl(faults.control_trace));
    defer entry.release();
    var captures: agents_md.Saving = .{ .candidates = result.agents_md };
    var settling: action.SettleAttempt = .{ .input = .{ .binding = binding, .code = code, .result = text, .saving = saving, .captures = &captures, .io = self.io, .claimant = result.claimant } };
    var read: Continuation = .{ .settling = &settling, .reader = .open(&entry) };
    defer read.reader.deinit();
    var carry: access.Carry = .{ .read = .{ .context = &read, .queue = Continuation.queue, .step = Continuation.step } };
    const settlement = try entry.finishTransaction(action.SettleAttempt.Ordinary, faults, transition.runCarrying(&entry, action.SettleAttempt, &settling, faults, if (self.engine.batches()) &carry else null));
    self.releaseScratch();
    const admission = entry.finish(error{FloorPreparationRequired}, read.admit(&entry, carry.carried, preparation.value, faults)) catch |err| switch (err) {
        error.FloorPreparationRequired => null,
        else => return err,
    };
    return .{ .settlement = settlement, .admission = admission };
}

const Continuation = struct {
    settling: *const action.SettleAttempt,
    reader: access.Access(.read, error{}),
    keys: Admit.Read.Args.Buffer = .{},
    heads: rsql.HeadsRead = .{},
    decoded: Admit.Read.Row = undefined,
    found: bool = false,
    result: anyerror!void = error.StatementFailed,

    fn queue(context: *anyopaque) bool {
        const read: *Continuation = @ptrCast(@alignCast(context));
        const session = read.settling.continuation() orelse return false;
        read.keys.add(.{ .id = 0, .session = session, .continuation = true });
        read.reader.readHeadsFor(.{ .heads_read = &read.heads });
        read.reader.readEach(Admit.Read, read.keys.args(), 1, read);
        return true;
    }

    pub fn visit(read: *Continuation, row: *Admit.Read.Row) bool {
        std.debug.assert(row == &read.decoded);
        read.found = true;
        return false;
    }

    fn step(context: *anyopaque) bool {
        const read: *Continuation = @ptrCast(@alignCast(context));
        read.result = read.reader.stepCarried();
        return if (read.result) |_| true else |_| false;
    }

    fn admit(read: *Continuation, entry: *const store_core.Entry, carried: bool, preparation: *model_admission.AdmissionPreparation, faults: Faults) !?model_admission.AttemptAdmission {
        const session = read.settling.continuation() orelse return null;
        if (carried) {
            try read.result;
            if (!read.found) return null;
            entry.store.headsRead().* = read.heads;
        }
        var one = [_]Admit.Input{Admit.input(entry.store, .tool_continuation, session, 0, preparation)};
        var out: [1]Admit.Result = undefined;
        return if (try Admit.admit(entry, &one, if (carried) &read.decoded else null, preparation, faults, &out) != 0) out[0] else null;
    }
};
