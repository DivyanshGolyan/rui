const std = @import("std");

const Store = @import("bounded.zig").Bounded(@import("store_path.zig").max_bytes);
const Choice = @import("chat_choice.zig").Choice;
const TerminalText = @import("TerminalText.zig");
pub const EffortEdit = @import("preference_document.zig").EffortEdit;

pub const Intent = struct {
    text: []const u8,
    remember: ?Remember = null,

    pub const unlabelled = "configuration (see the saved request)";

    pub fn words(buffer: []u8, head: []const u8, value: []const u8) []const u8 {
        var out = std.Io.Writer.fixed(buffer);
        out.writeAll(head) catch return unlabelled;
        var safe: TerminalText = .{ .mode = .line };
        safe.feed(&out, value) catch return unlabelled;
        safe.finish(&out) catch return unlabelled;
        return out.buffered();
    }
};

pub const Original = struct {
    key: [36]u8,
    store: Store,
};

pub const Accepted = struct { store: Store, choice: Choice };
pub const Resolved = struct { original: Original, accepted: bool, choice: ?Choice = null };

pub const Remember = struct {
    revision: ?u64,
    connection: @import("connection.zig").Name,

    pub fn confirmed(self: Remember, accepted: Accepted, default_effort: EffortEdit) ?Confirmed {
        if (!self.connection.eql(accepted.choice.connection)) return null;
        return .{ .revision = self.revision, .accepted = accepted, .default_effort = default_effort };
    }
};

pub const Confirmed = struct {
    revision: ?u64,
    accepted: Accepted,
    default_effort: EffortEdit = .keep,

    pub fn lastChat(self: Confirmed) @import("preference_document.zig").LastChat {
        const choice = self.accepted.choice;
        return .{ .store = self.accepted.store, .connection = choice.connection, .model = choice.model, .effort = choice.effort };
    }
};

pub const Settled = enum { saved, failed, unconfirmed };

pub const Completion = struct {
    outcome: Outcome = .not_sent,
    default_effort: EffortEdit = .keep,

    pub fn settled(self: Completion) Settled {
        return switch (self.outcome) {
            .accepted => .saved,
            .rejected, .not_sent => .failed,
            .unconfirmed => .unconfirmed,
        };
    }

    pub fn accepted(self: Completion) bool {
        return self.outcome == .accepted;
    }
};

pub const Outcome = union(enum) {
    accepted: ?Accepted,
    rejected,
    not_sent,
    unconfirmed: Original,
};

pub fn failed(original: Original, may_have_reached_host: bool) Outcome {
    return if (may_have_reached_host) .{ .unconfirmed = original } else .not_sent;
}

const mutation_answer = @import("mutation_answer.zig");
pub const Answer = mutation_answer.Error!mutation_answer.Answer;

pub fn of(original: Original, answer: Answer) Outcome {
    const settled = answer catch return .{ .unconfirmed = original };
    return switch (settled.result) {
        .accepted => |admission| .{ .accepted = if (admission.configure.choice) |choice| .{ .store = original.store, .choice = choice } else null },
        .rejected => .rejected,
        .conflict => .{ .unconfirmed = original },
    };
}

pub fn verdict(admission: ?bool) []const u8 {
    const accepted = admission orelse return "not confirmed; do not replace uncertain work";
    return if (accepted) "accepted; do not resubmit it" else "rejected";
}

pub const Telling = union(enum) {
    json,
    person: ?bool,

    pub fn of(generated: bool, interactive: bool) Telling {
        return if (generated and interactive) .{ .person = null } else .json;
    }

    pub fn toPerson(self: Telling) bool {
        return self == .person;
    }

    pub fn heard(self: *Telling, answer: Answer) void {
        switch (self.*) {
            .json => {},
            .person => self.* = .{ .person = mutation_answer.admitted(answer) },
        }
    }

    pub fn failure(self: Telling, err: anyerror, key: []const u8) ?FailureReport {
        return switch (self) {
            .json => null,
            .person => |admitted| if (err == error.CallerFailure) null else .{ .admitted = admitted, .code = @tagName(@import("caller_error.zig").of(err)), .key = key },
        };
    }

    pub fn stopped(self: Telling, stop_requested: bool) ?[]const u8 {
        return switch (self) {
            .json => null,
            .person => |admitted| if (stop_requested) verdict(admitted) else null,
        };
    }
};

test "an interactive configure the person generated hears what the Host admitted and tells them its failure, unless the caller already spoke, and the verdict when stopped" {
    const key = "01234567-89ab-4cde-8012-0123456789ab";
    const accepted: Answer = .{ .result = .{ .accepted = .model_interruption }, .replayed = false };
    const rejected: Answer = .{ .result = .{ .rejected = .{} }, .replayed = false };
    const unsettled: Answer = error.InvalidResponse;
    const Row = struct { generated: bool, interactive: bool, answer: ?Answer, told: Telling, err: anyerror, stop: bool, report: ?FailureReport, stopped: ?[]const u8 };
    for ([_]Row{
        .{ .generated = false, .interactive = false, .answer = accepted, .told = .json, .err = error.IncompatibleHost, .stop = true, .report = null, .stopped = null },
        .{ .generated = true, .interactive = false, .answer = accepted, .told = .json, .err = error.IncompatibleHost, .stop = true, .report = null, .stopped = null },
        .{ .generated = false, .interactive = true, .answer = accepted, .told = .json, .err = error.IncompatibleHost, .stop = true, .report = null, .stopped = null },
        .{ .generated = true, .interactive = true, .answer = null, .told = .{ .person = null }, .err = error.IncompatibleHost, .stop = false, .report = .{ .admitted = null, .code = "host_incompatible", .key = key }, .stopped = null },
        .{ .generated = true, .interactive = true, .answer = null, .told = .{ .person = null }, .err = error.CallerFailure, .stop = true, .report = null, .stopped = "not confirmed; do not replace uncertain work" },
        .{ .generated = true, .interactive = true, .answer = accepted, .told = .{ .person = true }, .err = error.IncompatibleHost, .stop = true, .report = .{ .admitted = true, .code = "host_incompatible", .key = key }, .stopped = "accepted; do not resubmit it" },
        .{ .generated = true, .interactive = true, .answer = accepted, .told = .{ .person = true }, .err = error.CallerFailure, .stop = false, .report = null, .stopped = null },
        .{ .generated = true, .interactive = true, .answer = rejected, .told = .{ .person = false }, .err = error.StoreAccessFailed, .stop = true, .report = .{ .admitted = false, .code = "store_unavailable", .key = key }, .stopped = "rejected" },
        .{ .generated = true, .interactive = true, .answer = unsettled, .told = .{ .person = null }, .err = error.IncompatibleHost, .stop = true, .report = .{ .admitted = null, .code = "host_incompatible", .key = key }, .stopped = "not confirmed; do not replace uncertain work" },
    }) |row| {
        var telling: Telling = .of(row.generated, row.interactive);
        if (row.answer) |answer| telling.heard(answer);
        try std.testing.expectEqual(row.told, telling);
        try std.testing.expectEqual(row.told == .person, telling.toPerson());
        try std.testing.expectEqualDeep(row.report, telling.failure(row.err, key));
        try std.testing.expectEqualDeep(row.stopped, telling.stopped(row.stop));
    }
}

pub const FailureReport = struct {
    admitted: ?bool,
    code: []const u8,
    key: []const u8,

    pub fn unconfirmed(self: FailureReport) bool {
        return self.admitted == null;
    }

    pub fn format(self: FailureReport, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("rui: Configuration {s} ({s}). ", .{ verdict(self.admitted), self.code });
        if (self.admitted == null) return writer.print("Inspect with rui request inspect {s}; if still unconfirmed, rui request recover {s} retransmits the same saved request.\n", .{ self.key, self.key });
        try writer.print("Use rui request inspect {s} to inspect the same saved request.\n", .{self.key});
    }
};

test "a configure intent reads as its head and its value made safe on one line, or as the saved request when it does not fit" {
    const Row = struct { size: usize, head: []const u8, value: []const u8, want: []const u8 };
    for ([_]Row{
        .{ .size = 64, .head = "", .value = "/model gpt-5.5", .want = "/model gpt-5.5" },
        .{ .size = 64, .head = "model: ", .value = "gpt-5.5", .want = "model: gpt-5.5" },
        .{ .size = 64, .head = "label: ", .value = "Fix \x1b[31m\"tests\"\n", .want = "label: Fix \\x1b[31m\\\"tests\\\"\\n" },
        .{ .size = 64, .head = "", .value = "", .want = "" },
        .{ .size = 6, .head = "", .value = "abcdef", .want = "abcdef" },
        .{ .size = 6, .head = "", .value = "abcdefg", .want = Intent.unlabelled },
        .{ .size = 6, .head = "model: ", .value = "", .want = Intent.unlabelled },
        .{ .size = 6, .head = "", .value = "abcd\x1b", .want = Intent.unlabelled },
        .{ .size = 6, .head = "", .value = "abcde\xc3", .want = Intent.unlabelled },
        .{ .size = 9, .head = "", .value = "abcde\xc3", .want = "abcde\\xc3" },
    }) |row| {
        var buffer: [64]u8 = undefined;
        try std.testing.expectEqualStrings(row.want, Intent.words(buffer[0..row.size], row.head, row.value));
    }
}

test "SUI-135 configure failure retains the original key exactly when the outcome is uncertain" {
    const key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    const original: Original = .{ .key = key, .store = try .from("/store-a") };
    for ([_]bool{ false, true }) |may_have_reached_host| {
        const actual = failed(original, may_have_reached_host);
        if (may_have_reached_host) {
            try std.testing.expectEqual(key, actual.unconfirmed.key);
            try std.testing.expect(actual.unconfirmed.store.eql("/store-a"));
        } else try std.testing.expect(actual == .not_sent);
    }
}

test "a configure saves when accepted, fails when refused or never sent, and stays unconfirmed when the Host may have it" {
    const original: Original = .{ .key = "01234567-89ab-4cde-8012-0123456789ab".*, .store = try .from("/store-a") };
    const cases = [_]struct { outcome: Outcome, settled: Settled }{
        .{ .outcome = .{ .accepted = null }, .settled = .saved },
        .{ .outcome = .rejected, .settled = .failed },
        .{ .outcome = .not_sent, .settled = .failed },
        .{ .outcome = .{ .unconfirmed = original }, .settled = .unconfirmed },
    };
    for (cases) |case| {
        const completion: Completion = .{ .outcome = case.outcome };
        try std.testing.expectEqual(case.settled, completion.settled());
        try std.testing.expectEqual(case.settled == .saved, completion.accepted());
    }
}

test "a configure reply settles its outcome" {
    const key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    const original: Original = .{ .key = key, .store = try .from("/store-a") };
    const choice: Choice = .{ .connection = @import("connection.zig").Name.parse("codex").?, .model = try .from("gpt-5.5"), .effort = .high };
    const configured = struct {
        fn answer(result: @FieldType(mutation_answer.Answer, "result")) Answer {
            return .{ .result = result, .replayed = false };
        }
        fn accepted(with: ?Choice) Answer {
            return answer(.{ .accepted = .{ .configure = .{ .revision = 4, .created = false, .choice = with } } });
        }
    };
    const Expected = union(enum) { accepted_choice, accepted_plain, rejected, unconfirmed };
    const cases = [_]struct { answer: Answer, outcome: Expected }{
        .{ .answer = configured.accepted(choice), .outcome = .accepted_choice },
        .{ .answer = configured.accepted(null), .outcome = .accepted_plain },
        .{ .answer = configured.answer(.{ .rejected = try .from("model_unavailable") }), .outcome = .rejected },
        .{ .answer = configured.answer(.conflict), .outcome = .unconfirmed },
        .{ .answer = error.CanonicalStoreFailure, .outcome = .unconfirmed },
        .{ .answer = error.HostInvocationFailed, .outcome = .unconfirmed },
        .{ .answer = error.InvalidResponse, .outcome = .unconfirmed },
        .{ .answer = error.RequestBindingMismatch, .outcome = .unconfirmed },
    };
    for (cases) |case| {
        const outcome = of(original, case.answer);
        switch (case.outcome) {
            .accepted_choice => {
                try std.testing.expect(outcome.accepted.?.store.eql("/store-a"));
                try std.testing.expect(outcome.accepted.?.choice.connection.eql(choice.connection));
                try std.testing.expectEqualStrings("gpt-5.5", outcome.accepted.?.choice.model.slice());
                try std.testing.expectEqual(choice.effort, outcome.accepted.?.choice.effort);
            },
            .accepted_plain => try std.testing.expectEqual(null, outcome.accepted),
            .rejected => try std.testing.expect(outcome == .rejected),
            .unconfirmed => {
                try std.testing.expectEqual(key, outcome.unconfirmed.key);
                try std.testing.expect(outcome.unconfirmed.store.eql("/store-a"));
            },
        }
    }
}

test "a configure failure report says what the Host admitted and how to inspect or recover it" {
    const key = "01234567-89ab-4cde-8012-0123456789ab";
    const cases = [_]struct { admitted: ?bool, verdict: []const u8, line: []const u8 }{
        .{ .admitted = true, .verdict = "accepted; do not resubmit it", .line = "rui: Configuration accepted; do not resubmit it (reply_unconfirmed). Use rui request inspect " ++ key ++ " to inspect the same saved request.\n" },
        .{ .admitted = false, .verdict = "rejected", .line = "rui: Configuration rejected (reply_unconfirmed). Use rui request inspect " ++ key ++ " to inspect the same saved request.\n" },
        .{ .admitted = null, .verdict = "not confirmed; do not replace uncertain work", .line = "rui: Configuration not confirmed; do not replace uncertain work (reply_unconfirmed). Inspect with rui request inspect " ++ key ++ "; if still unconfirmed, rui request recover " ++ key ++ " retransmits the same saved request.\n" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.verdict, verdict(case.admitted));
        var buffer: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try writer.print("{f}", .{FailureReport{ .admitted = case.admitted, .code = "reply_unconfirmed", .key = key }});
        try std.testing.expectEqualStrings(case.line, writer.buffered());
    }
}
