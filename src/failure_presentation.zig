const std = @import("std");
const Writer = std.Io.Writer;
const diagnostic = @import("diagnostic.zig");
const read = @import("diagnostic_read.zig");
const session_id = @import("session_id.zig");
const separator = @import("widgets/glyphs.zig").get(.unicode).separator;
const marks = @import("marks.zig");
const failure_class = @import("failure_class.zig");

pub const Context = struct {
    legacy_code: ?[]const u8 = null,
    timer_update: bool = false,
    chatgpt: bool = false,
};

pub const Audience = enum { cli, conversation, agent, copy };

pub fn legacy(context: Context) Explanation {
    const code = context.legacy_code orelse "";
    return .{
        .row = null,
        .fallback = if (context.legacy_code == null) "The exact cause wasn't recorded" else marks.cause(code, null).words,
        .auth_failure = std.mem.eql(u8, code, failure_class.authentication_backend_failed),
        .timer_update = context.timer_update,
        .chatgpt = context.chatgpt,
    };
}

pub fn describe(row: read.Row, context: Context) Explanation {
    var result = legacy(context);
    result.row = row;
    return result;
}

pub const Explanation = struct {
    row: ?read.Row,
    fallback: []const u8,
    auth_failure: bool,
    timer_update: bool,
    chatgpt: bool,

    pub fn write(self: Explanation, w: *Writer, audience: Audience) Writer.Error!void {
        if (self.timer_update) try w.writeAll("Timer update" ++ separator);
        const detail = audience == .cli or audience == .copy;
        if (self.row) |row| {
            if (row.evidence) |evidence| {
                try self.writeFact(w, evidence.primary, if (row.subject == .model) .model else .action, detail);
                if (evidence.renewal) |renewal| {
                    if (renewalOutcome(renewal)) |outcome| {
                        try w.writeAll(switch (outcome) {
                            .renewed => " The credentials were renewed.",
                            .skipped => " No renewal request was sent.",
                        });
                    } else {
                        try w.writeAll(" Credential renewal: ");
                        try self.writeFact(w, renewal, .renewal, detail);
                    }
                }
                if (detail) try writeDetails(w, evidence);
            } else {
                try w.print("{s}.", .{self.fallback});
            }
            if (row.claimed and (row.evidence == null or row.evidence.?.renewal == null)) try w.writeAll(" Rui reserved a credential renewal attempt. Its outcome is unknown.");
            if (!row.settled) try w.writeAll(" The final outcome wasn't recorded. Check the current status.") else if (row.retry_due_ms) |due| {
                try w.writeAll(" Rui scheduled a retry");
                if (detail) {
                    try w.writeAll(" for ");
                    try @import("entry_text.zig").writeInstant(w, due / 1000);
                }
                try w.writeByte('.');
            } else if (row.evidence) |evidence| {
                if (nextStep(evidence)) |step| try w.print(" {s}", .{step});
            }
            if (detail) {
                try w.writeByte('\n');
                try @import("entry_text.zig").writeInstant(w, row.observed_at);
                switch (row.subject) {
                    .model => |m| try w.print(separator ++ "Operation {d}, attempt {d}", .{ m.operation, m.attempt }),
                    .action => |a| try w.print(separator ++ "Action {d}, occurrence {d} ({s})", .{ a.id, a.occurrence, @tagName(a.edge) }),
                }
            }
        } else try w.print("{s}.", .{self.fallback});
        if (detail and self.auth_failure) try w.writeAll("\nCredential acquisition" ++ separator ++ failure_class.authentication_backend_failed);
    }

    pub fn writeCopy(self: Explanation, w: *Writer, session: ?[session_id.bytes]u8) Writer.Error!void {
        try self.write(w, .copy);
        const row = self.row orelse return;
        const id = session orelse return;
        if (!session_id.valid(&id) or !row.subject.valid()) return;
        try w.print("\nUse the same Store.\nrui diagnostics show --session {s}", .{id});
        switch (row.subject) {
            .model => |m| try w.print(" --operation {d} --attempt {d}", .{ m.operation, m.attempt }),
            .action => |a| try w.print(" --action {d} --occurrence {d} --edge {s}", .{ a.id, a.occurrence, @tagName(a.edge) }),
        }
    }

    fn writeFact(self: Explanation, w: *Writer, fact: diagnostic.Fact, target: Target, detail: bool) Writer.Error!void {
        if (fact.cause == .unknown and target != .renewal) {
            try w.print("{s}.", .{self.fallback});
        } else if (fact.cause == .credential and fact.cause.credential == .unknown and self.chatgpt and target == .model) {
            try w.writeAll("Rui couldn't authenticate with ChatGPT. The exact cause wasn't recorded.");
        } else try writeCause(w, fact.cause, if (target == .model) self.row.?.decoder_reason else null);
        if (fact.status) |status| try w.print(" HTTP {d}.", .{status});
        if (detail) if (fact.declaration) |index| try w.print(" Declaration index {d}.", .{index});
        try w.writeAll(switch (target) {
            .model => switch (fact.effect) {
                .unknown => "",
                .excluded => " No model request was sent.",
                .possible => " The model request may have been sent.",
                .answered => " The provider answered the model request.",
                .committed => " The model request took effect.",
            },
            .renewal => switch (fact.effect) {
                .unknown => "",
                .excluded => " No renewal request was sent.",
                .possible => " The renewal request may have been sent.",
                .answered => " The renewal service responded.",
                .committed => " The credentials were renewed.",
            },
            .action => switch (fact.effect) {
                .unknown => "",
                .excluded => " The action didn't run.",
                .possible => " The action may have run.",
                .answered => " The action returned a response.",
                .committed => " The action took effect.",
            },
        });
    }
};

const Target = enum { model, renewal, action };

pub const RenewalOutcome = enum { renewed, skipped };

pub fn renewalOutcome(fact: diagnostic.Fact) ?RenewalOutcome {
    if (fact.cause != .unknown) return null;
    return switch (fact.effect) {
        .committed => .renewed,
        .excluded => .skipped,
        else => null,
    };
}

fn nextStep(evidence: diagnostic.Evidence) ?[]const u8 {
    if (evidence.primary.effect == .possible or (evidence.renewal != null and evidence.renewal.?.effect == .possible)) return "Check the outcome before repeating this work.";
    if (evidence.primary.cause == .credential or (evidence.renewal != null and renewalOutcome(evidence.renewal.?) == null)) return "Check the provider connection.";
    return switch (evidence.primary.cause) {
        .transport => "Check the network connection.",
        .codec => |reason| switch (reason) {
            .incompatible_connection => "Restore the format in Host settings or change the chat's model or connection.",
            .model_not_allowed => "Allow the model in Host settings or change the chat's model.",
            else => "Check which inputs the provider supports.",
        },
        .storage => "Check Store availability.",
        .provider => |reason| if (reason == .quota) "Check provider usage." else null,
        else => null,
    };
}

fn writeCause(w: *Writer, cause: diagnostic.Cause, decoder_reason: ?read.DecoderReason) Writer.Error!void {
    try w.writeAll(switch (cause) {
        .unknown => "The exact cause wasn't recorded.",
        .interrupted => "The work was interrupted.",
        .http => |status| return w.print("The service returned HTTP {d}.", .{status}),
        .credential => |reason| switch (reason) {
            .unknown => "Rui couldn't get credentials for the provider. The exact cause wasn't recorded.",
            .read => "Rui couldn't read the credentials.",
            .lock => "Rui couldn't lock the credentials for an update.",
            .validation => "Rui couldn't validate the credentials.",
            .renewal => "Rui couldn't renew the credentials.",
            .publication => "Rui couldn't save the credential update.",
            .login_required => "The provider required sign-in.",
        },
        .codec => |reason| switch (reason) {
            .unknown => "Rui couldn't prepare the request.",
            .incompatible_connection => "The connection can't use this chat's saved request format.",
            .model_not_allowed => "The connection doesn't allow this chat's model.",
            .unsupported_feature => "The request uses an unsupported feature.",
            .unsupported_item => "The request includes an unsupported input.",
            .web_search => "This request doesn't support web search.",
        },
        .transport => |reason| switch (reason) {
            .unknown => "Communication failed.",
            .timeout => "The request timed out.",
            .trust => "Rui couldn't verify the secure connection.",
            .proxy => "The proxy connection failed.",
            .connection => "The connection failed.",
        },
        .tool => |reason| switch (reason) {
            .unknown => "The tool failed.",
            .prepare => "Rui couldn't prepare the tool.",
            .spawn => "Rui couldn't start the tool.",
            .denied => "Permission was denied.",
            .superseded => "The permission request was superseded.",
            .capture => "Rui couldn't collect the tool output.",
            .disconnected => "The tool disconnected.",
        },
        .storage => |reason| switch (reason) {
            .unknown => "Storage failed.",
            .capacity => "Storage ran out of space.",
            .unavailable => "Storage was unavailable.",
        },
        .provider => |reason| switch (reason) {
            .unknown => "The provider couldn't complete the request.",
            .quota => "The provider quota ran out.",
            .policy => "The provider refused the request under its policy.",
            .plan => "The plan didn't cover this request.",
            .unavailable => "The requested model was unavailable.",
            .malformed_output, .unsupported_output => {
                try w.writeAll(if (reason == .malformed_output) "Rui couldn't read the provider's reply" else "Rui doesn't support this reply format");
                if (decoder_reason) |known| try w.print(" ({s})", .{@tagName(known)});
                return w.writeByte('.');
            },
        },
    });
}

fn writeDetails(w: *Writer, evidence: diagnostic.Evidence) Writer.Error!void {
    if (evidence.cleanup) |cause| {
        try w.writeAll(" Cleanup: ");
        try writeCause(w, cause, null);
    }
    if (evidence.dropped != 0) try w.print(" Omitted observations: {d}.", .{evidence.dropped});
    try w.writeAll(switch (evidence.capture) {
        .unknown, .inapplicable => "",
        .disabled => " Response capture was disabled.",
        .empty => " The response body was empty.",
        .complete => " Rui captured the response at the time.",
        .partial => " Rui captured part of the response.",
        .omitted => " Rui omitted the response.",
        .failed => " Response capture failed.",
    });
}

const expect = std.testing.expect;
const model: read.Row = .{ .subject = .{ .model = .{ .operation = 9, .attempt = 1 } }, .observed_at = 86400, .evidence = null };

test "failure presentation distinguishes a removed format from a disallowed model" {
    const cases = [_]struct { cause: diagnostic.Cause, text: []const u8 }{
        .{ .cause = .{ .codec = .incompatible_connection }, .text = "The connection can't use this chat's saved request format. No model request was sent. Restore the format in Host settings or change the chat's model or connection." },
        .{ .cause = .{ .codec = .model_not_allowed }, .text = "The connection doesn't allow this chat's model. No model request was sent. Allow the model in Host settings or change the chat's model." },
    };
    var buf: [1024]u8 = undefined;
    for (cases) |case| for (std.enums.values(Audience)) |audience| {
        var row = model;
        row.evidence = .{ .primary = .{ .cause = case.cause, .effect = .excluded } };
        var w = Writer.fixed(&buf);
        try describe(row, .{}).write(&w, audience);
        try expect(std.mem.startsWith(u8, w.buffered(), case.text));
    };
}

test "failure presentation separates authentication from renewal" {
    var buf: [1024]u8 = undefined;
    var w = Writer.fixed(&buf);
    const context: Context = .{ .timer_update = true, .chatgpt = true, .legacy_code = failure_class.authentication_backend_failed };
    var row = model;
    row.evidence = .{ .primary = .{ .cause = .{ .credential = .unknown }, .effect = .excluded }, .renewal = .{ .cause = .{ .transport = .timeout }, .effect = .possible } };
    try describe(row, context).writeCopy(&w, "v948er".*);
    try expect(std.mem.containsAtLeast(u8, w.buffered(), 1, "Timer update · Rui couldn't authenticate with ChatGPT."));
    try expect(std.mem.containsAtLeast(u8, w.buffered(), 1, "No model request was sent."));
    try expect(std.mem.containsAtLeast(u8, w.buffered(), 1, "The renewal request may have been sent."));
    try expect(std.mem.containsAtLeast(u8, w.buffered(), 1, "1970-01-02T00:00:00Z"));
    try expect(std.mem.endsWith(u8, w.buffered(), "rui diagnostics show --session v948er --operation 9 --attempt 1"));
    w = Writer.fixed(&buf);
    row.claimed = true;
    row.evidence = .{ .primary = .{ .cause = .{ .http = 401 }, .effect = .answered }, .renewal = .{ .cause = .{ .http = 503 }, .effect = .answered } };
    try describe(row, context).write(&w, .agent);
    try expect(std.mem.containsAtLeast(u8, w.buffered(), 1, "HTTP 401."));
    try expect(std.mem.containsAtLeast(u8, w.buffered(), 1, "HTTP 503."));
    try expect(std.mem.indexOf(u8, w.buffered(), "No model request") == null);
    w = Writer.fixed(&buf);
    try legacy(context).write(&w, .conversation);
    try std.testing.expectEqualStrings("Timer update · Rui couldn't get credentials for the provider.", w.buffered());
}

test "failure presentation never copies private codes or an unsupported lookup" {
    const private = "provider_http_500\nSECRET /private/token";
    const context: Context = .{ .legacy_code = private };
    var recorded = model;
    recorded.evidence = .{ .primary = .{ .cause = .{ .provider = .malformed_output }, .status = 200, .effect = .answered }, .capture = .partial };
    var buf: [1024]u8 = undefined;
    for ([_]Explanation{ legacy(context), describe(model, context), describe(recorded, context) }) |item| {
        for (std.enums.values(Audience)) |audience| {
            var w = Writer.fixed(&buf);
            try item.write(&w, audience);
            try expect(std.mem.indexOf(u8, w.buffered(), "SECRET") == null);
            try expect(std.mem.indexOf(u8, w.buffered(), "provider_http_") == null);
            try expect(std.mem.indexOf(u8, w.buffered(), "rui diagnostics") == null);
        }
        var w = Writer.fixed(&buf);
        try item.writeCopy(&w, "bad;id".*);
        try expect(std.mem.indexOf(u8, w.buffered(), "rui diagnostics") == null);
    }
    var w = Writer.fixed(&buf);
    try legacy(context).writeCopy(&w, "v948er".*);
    try std.testing.expectEqualStrings("Provider refused the request.", w.buffered());
}

test "failure presentation distinguishes missing renewal completion and historical retry" {
    var row = model;
    row.claimed = true;
    row.settled = false;
    var buf: [1024]u8 = undefined;
    var w = Writer.fixed(&buf);
    try describe(row, .{}).write(&w, .conversation);
    try expect(std.mem.indexOf(u8, w.buffered(), "outcome is unknown") != null);
    try expect(std.mem.indexOf(u8, w.buffered(), "401") == null);
    row.settled = true;
    row.retry_due_ms = 86402999;
    row.evidence = .{ .primary = .{ .cause = .{ .http = 401 }, .effect = .answered }, .renewal = .{ .cause = .{ .credential = .publication }, .effect = .answered, .status = 200 }, .cleanup = .{ .storage = .unavailable }, .dropped = 2 };
    w = Writer.fixed(&buf);
    try describe(row, .{}).write(&w, .cli);
    try expect(std.mem.indexOf(u8, w.buffered(), "save the credential update. HTTP 200. The renewal service responded.") != null);
    try expect(std.mem.indexOf(u8, w.buffered(), "Cleanup: Storage was unavailable. Omitted observations: 2.") != null);
    try expect(std.mem.indexOf(u8, w.buffered(), "scheduled a retry for 1970-01-02T00:00:02Z.") != null);
}

test "failure presentation distinguishes refused actions and a lost tool reply" {
    var row: read.Row = .{ .subject = .{ .action = .{ .id = 17, .occurrence = 0, .edge = .unattempted } }, .observed_at = 5, .evidence = .{ .primary = .{ .cause = .{ .tool = .denied }, .effect = .excluded } } };
    var buf: [1024]u8 = undefined;
    var w = Writer.fixed(&buf);
    try describe(row, .{}).writeCopy(&w, "v948er".*);
    try expect(std.mem.startsWith(u8, w.buffered(), "Permission was denied. The action didn't run."));
    try expect(std.mem.endsWith(u8, w.buffered(), "--action 17 --occurrence 0 --edge unattempted"));
    row.subject.action.occurrence = 1;
    row.subject.action.edge = .attempted;
    row.evidence = .{ .primary = .{ .cause = .{ .tool = .disconnected }, .effect = .possible } };
    w = Writer.fixed(&buf);
    try describe(row, .{}).write(&w, .agent);
    try std.testing.expectEqualStrings("The tool disconnected. The action may have run. Check the outcome before repeating this work.", w.buffered());
}

test "failure presentation keeps quota advice when renewal succeeded or was skipped" {
    var row = model;
    for ([_]struct { diagnostic.Effect, []const u8 }{
        .{ .committed, "The credentials were renewed." },
        .{ .excluded, "No renewal request was sent." },
    }) |case| {
        row.evidence = .{
            .primary = .{ .cause = .{ .provider = .quota }, .effect = .answered, .status = 429 },
            .renewal = .{ .effect = case[0] },
        };
        for (std.enums.values(Audience)) |audience| {
            var buf: [1024]u8 = undefined;
            var w = Writer.fixed(&buf);
            try describe(row, .{}).write(&w, audience);
            var lines = std.mem.splitScalar(u8, w.buffered(), '\n');
            var expected: [256]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "The provider quota ran out. HTTP 429. The provider answered the model request. {s} Check provider usage.", .{case[1]}), lines.first());
        }
    }
}

test "failure presentation can report publication failure before any exchange" {
    var row = model;
    row.evidence = .{
        .primary = .{ .cause = .{ .credential = .read }, .effect = .excluded },
        .renewal = .{ .cause = .{ .credential = .publication }, .effect = .excluded },
    };
    var buf: [1024]u8 = undefined;
    var w = Writer.fixed(&buf);
    try describe(row, .{}).write(&w, .conversation);
    try std.testing.expectEqualStrings("Rui couldn't read the credentials. No model request was sent. Credential renewal: Rui couldn't save the credential update. No renewal request was sent. Check the provider connection.", w.buffered());
}
