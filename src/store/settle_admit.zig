const std = @import("std");
const store_core = @import("Store.zig");
const Store = store_core.Store;
const Faults = store_core.Faults;
const Ordinary = store_core.Ordinary;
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
    const Admit = model_admission.AdmitModel;
    const preparation = try pages.Mapped(model_admission.AdmissionPreparation).map();
    defer preparation.unmap();
    preparation.value.init();
    defer preparation.value.deinit();
    const admission_scratch = try pages.Mapped(Admit.Scratch).map();
    defer admission_scratch.unmap();
    const entry = try store_core.enter(self, .fromControl(faults.control_trace));
    defer entry.release();
    var captures: agents_md.Saving = .{ .candidates = result.agents_md };
    var settling: action.SettleAttempt = .{ .input = .{ .binding = binding, .code = code, .result = text, .saving = saving, .captures = &captures, .io = self.io, .claimant = result.claimant } };
    var admit: Admit = .{ .input = .{
        .entry = &entry,
        .kind = .tool_continuation,
        .pressure = .weighed,
        .preparation = preparation.value,
        .faults = faults,
        .start = null,
        .scratch = admission_scratch.value,
    } };
    const chained = try entry.finishTransaction(action.SettleAttempt.Ordinary, faults, transition.runChained(&entry, action.SettleAttempt, &settling, Admit, &admit, faults));
    const then = chained.then orelse return .{ .settlement = chained.settled, .admission = null };
    const admission = entry.finishTransaction(Ordinary.none || error{ CompactionDue, FloorPreparationRequired }, faults, then) catch |err| switch (err) {
        error.CompactionDue, error.FloorPreparationRequired => null,
        else => return err,
    };
    if (preparation.value.phase == .weighing) return .{ .settlement = chained.settled, .admission = null };
    return .{ .settlement = chained.settled, .admission = admission };
}
