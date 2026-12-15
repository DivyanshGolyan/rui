const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const change_ring = @import("../../change_ring.zig");
const connection = @import("../../connection.zig");
const content_custody = @import("../../content_custody.zig");
const message_admission = @import("../../message_admission.zig");
const provider_route = @import("../../provider_route.zig");
const SourceKind = @import("../../source_kind.zig").SourceKind;
const max_key_bytes = @import("../../idempotency_key.zig").max_bytes;
const max_model_bytes = @import("../../model_capability.zig").max_model_bytes;
const command_replay = @import("../command_replay.zig");
const rsql = @import("../rsql.zig");
const store_access = @import("../access.zig");
const store_core = @import("../Store.zig");
const transition = @import("../transition.zig");
const content_domain = @import("content.zig");
const content_parts = @import("content_parts.zig");
const history_import_domain = @import("history_import.zig");
const session_obligation = @import("session_obligation.zig");

const Head = store_access.HeadChange;
const Key = Bounded(max_key_bytes);

pub const SubmitPlain = struct {
    pub const Read = rsql.Read(.{
        .sql = "SELECT k.id,EXISTS(SELECT 1 FROM command c WHERE c.command_key=k.command_key AND c.target=k.session) AS saved,s.provider,s.model,@served(s.provider) AS served,s.archive_seq IS NOT NULL AS archived," ++ history_import_domain.importingSql("s.session_ref") ++ " AS importing," ++ rsql.session_head_columns ++
            " FROM @rows(?1) k JOIN session s ON s.session_ref=k.session JOIN session_state s_state ON s_state.session_ref=s.session_ref",
        .Args = rsql.RowList(struct { id: u64, session: change_ring.Id, command_key: Key }),
        .Row = struct { id: u64, saved: bool, provider: connection.Name, model: Bounded(max_model_bytes), served: bool, archived: bool, importing: bool, head: rsql.SessionHead },
        .cardinality = .each,
    });
    pub const lookups = .{content_domain.PlanLookup};

    const Command = struct { command_key: Key, session: change_ring.Id, digest: [32]u8, content_id: u64, command_seq: u64 };
    const Admitted = struct { admission_id: u64, session: change_ring.Id, command_key: Key, content_id: u64, position: u64 };
    pub const writes = .{
        rsql.Write(.{
            .sql = std.fmt.comptimePrint("INSERT INTO command(command_key,kind,target,input_digest,primary_content_id,accepted,code,revision,created,command_seq) " ++
                "SELECT r.command_key,{d},r.session,r.digest,r.content_id,1,'',0,0,r.command_seq FROM @rows(?1) r", .{command_replay.codeOf(.message)}),
            .Args = rsql.RowList(Command),
            .expect = .{ .counted = .{ .otherwise = error.SetCountMiss } },
        }),
        rsql.Write(.{
            .sql = std.fmt.comptimePrint("INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,source_kind) " ++
                "SELECT r.admission_id,r.session,r.command_key,r.content_id,r.position,@now,{d} FROM @rows(?1) r", .{@backingInt(SourceKind.person)}),
            .Args = rsql.RowList(Admitted),
            .expect = .{ .counted = .{ .otherwise = error.SetCountMiss } },
        }),
        Head.AdmissionStatement,
    };

    pub const Reconcile = struct {
        pub fn run(writer: anytype, unknown: []const change_ring.Id, comptime _: type) !void {
            var rest = unknown;
            while (rest.len != 0) {
                const chains = @min(rest.len, @import("../../obligation_rule.zig").max_chains);
                try session_obligation.reconcileRefs(writer, rest[0..chains]);
                rest = rest[chains..];
            }
        }
    };

    pub const Input = struct {
        id: u64,
        session: change_ring.Id,
        command_key: Key,
        io: std.Io,
        served: *const provider_route.Served,
        command: *const content_custody.MessageCommand,
        faults: store_core.Faults,
    };
    pub const Deferred = enum { saved, archived, refused };
    pub const Failure = error{ CorruptStore, SessionPositionExhausted };
    pub const Identities = struct { command_seq: u64, admission_id: u64 };
    pub const Result = u64;
    pub const Effect = void;
    pub const Values = struct {
        input: Input,
        head: rsql.SessionHead,
        position: u64,
        at: u64 = 0,
        contents: Text,
    };

    const Text = struct {
        import: content_domain.Import,
        field: *const content_custody.ContentField,
        io: std.Io,
        faults: store_core.Faults,
        id: u64 = 0,

        fn of(input: *const Input) Text {
            const field = &input.command.text;
            return .{ .import = .{ .digest = field.digest, .length = field.length, .private = false }, .field = field, .io = input.io, .faults = input.faults };
        }

        pub fn found(self: *Text, rows: anytype) error{CorruptStore}!void {
            var matching = rows;
            while (matching.next()) |row| {
                if (row.slot != 0 or self.import.found != null) return error.CorruptStore;
                self.import.found = .{ .content_id = row.content_id };
            }
        }

        pub fn save(self: *Text, writer: anytype) !void {
            self.id = try content_parts.Saving.saveSealed(writer, self.io, &self.import, self.field, self.faults);
        }
    };

    pub fn lookupCounts(_: *const Input) [1]usize {
        return .{1};
    }

    pub fn lookupKeys(input: *const Input, keys: *transition.Plan(@This()).LookupKeys) void {
        const field = &input.command.text;
        keys[0].add(.{ .id = input.id, .slot = 0, .digest = field.digest, .length = field.length, .private = 0 });
    }

    pub fn decide(row: *const Read.Row, input: Input, found: ?rsql.HeadsRead.Found, matches: transition.Plan(@This()).Matches) transition.Plan(@This()).Decision {
        if (row.saved) return .{ .deferred = .saved };
        if (row.archived) return .{ .deferred = .archived };
        const command = input.command;
        const target: message_admission.Target = .{
            .archive = .active,
            .served = row.served,
            .model_allowed = input.served.allowsModel(row.provider.slice(), row.model.slice()),
        };
        switch (message_admission.gate(.{
            .session = command.session.slice(),
            .require_model = command.require_model,
            .import = history_import_domain.Step.hold(null, command.key.slice(), row.importing, false),
            .into = .{ .existing = .{ .target = target, .skill = null } },
        })) {
            .admit => {},
            .restore_and_admit, .importing_unsaved, .refuse, .create => return .{ .deferred = .refused },
        }
        var positions = store_access.Positions.of(row.head, found);
        const position = positions.take(1) catch |err| return .{ .failed = err };
        var values: Values = .{ .input = input, .head = row.head, .position = position, .contents = .of(&input) };
        values.contents.found(matches[0]) catch |err| return .{ .failed = err };
        return .{ .proceed = values };
    }

    pub fn stamp(values: *Values, writer: anytype) !void {
        values.at = try writer.second();
        const store = writer.store;
        store.touchedSessions().mark(&values.head.ref, .{ .messaged = true });
        if (writer.transactionOpen()) try store.registerCorpusPublication(&values.head.ref, values.position, .user);
    }

    pub fn collect(values: *const Values, issued: Identities, found: ?rsql.HeadsRead.Found) Failure!Batch {
        var positions = store_access.Positions.of(values.head, found);
        _ = try positions.take(1);
        const sized = values.contents.import.sized();
        positions.event(.{ .input_admitted = .{ .admission = issued.admission_id, .at = values.at, .weight = .{ .bytes = sized.bytes, .parts = @intFromBool(sized.part) } } });
        const session = values.head.ref;
        const content_id = values.contents.id;
        return .{
            .rows = .{
                .{ .command_key = values.input.command_key, .session = session, .digest = values.input.command.semanticDigest(), .content_id = content_id, .command_seq = issued.command_seq },
                .{ .admission_id = issued.admission_id, .session = session, .command_key = values.input.command_key, .content_id = content_id, .position = values.position },
                try Head.of(&positions),
            },
            .counts = @splat(1),
            .result = issued.admission_id,
            .effect = {},
        };
    }

    const Batch = struct {
        rows: transition.Plan(SubmitPlain).Writes,
        counts: [writes.len]u64,
        result: Result,
        effect: Effect,
    };
};
