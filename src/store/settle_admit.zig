const change_ring = @import("../change_ring.zig");
const store_core = @import("Store.zig");
const Store = store_core.Store;
const Faults = store_core.Faults;
const transition = @import("transition.zig");
const pages = @import("../os/pages.zig");
const action = @import("domain/action.zig");
const model_admission = @import("domain/model_admission.zig");
const content_parts = @import("domain/content_parts.zig");
const agents_md = @import("domain/agents_md.zig");

pub const SettledThenAdmitted = struct { settlement: action.ActionSettlement, admission: ?model_admission.AttemptAdmission };

pub fn settleActionAttemptAdmitting(self: *Store, binding: action.ActionAttemptBinding, code: action.ActionResolutionCode, result: Store.AttemptResult, faults: Faults) !SettledThenAdmitted {
    const saved = try self.queue().write(settleActionAttemptAdmittingHeld, .{ self, binding, code, result, faults });
    const session = saved.session orelse return .{ .settlement = saved.settlement, .admission = null };
    if (self.queue().defers()) try self.settle();
    const preparation = try pages.Mapped(model_admission.AdmissionPreparation).map();
    defer preparation.unmap();
    preparation.value.init();
    defer preparation.value.deinit();
    return .{ .settlement = saved.settlement, .admission = try self.admitContinuation(session, faults, preparation.value) };
}

const Saved = struct { settlement: action.ActionSettlement, session: ?change_ring.Id };

fn settleActionAttemptAdmittingHeld(self: *Store, binding: action.ActionAttemptBinding, code: action.ActionResolutionCode, result: Store.AttemptResult, faults: Faults) !Saved {
    const saving: *content_parts.Saving = @ptrCast(@alignCast(self.scratch(.action)));
    defer self.releaseScratch();
    try result.value.save(saving);
    const text = switch (result.value) {
        .text => |text| text,
        .parts => &.{},
    };
    const entry = try store_core.enter(self, .fromControl(faults.control_trace));
    defer entry.release();
    var captures: agents_md.Saving = .{ .candidates = result.agents_md };
    var settling: action.SettleAttempt = .{ .input = .{ .binding = binding, .code = code, .result = text, .saving = saving, .captures = &captures, .io = self.io, .claimant = result.claimant } };
    const settlement = try entry.finishTransaction(action.SettleAttempt.Ordinary, faults, transition.run(&entry, action.SettleAttempt, &settling, faults));
    return .{ .settlement = settlement, .session = settling.continuation() };
}
