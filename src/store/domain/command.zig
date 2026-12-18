const peer = @import("peer.zig");
const creation_domain = @import("creation.zig");
const Sized = @import("../../history_totals.zig").Sized;
const connection = @import("../../connection.zig");
const session_state = @import("../../session_state.zig");
const std = @import("std");
const required_settings = @import("../../required_settings.zig");
const model_attempt = @import("model_attempt.zig");
const command_reply = @import("../../command_reply.zig");
const skills_domain = @import("skills.zig");
const sourced_input = @import("sourced_input.zig");
const turn_ending = @import("../../turn_ending.zig");
const message_admission = @import("../../message_admission.zig");
const workspace_path = @import("../../workspace_path.zig");
const outcome_code = @import("../../outcome_code.zig");
const content_string = @import("../../content_string.zig");
const content_value = @import("../../content_value.zig");
const input_parts = @import("../../input_parts.zig");
const tool_defs = @import("../../tool_record.zig");
const tool_presentation = @import("../../tool_presentation.zig");
const tool_proposal = @import("../../tool_proposal.zig");
const idempotency_key = @import("../../idempotency_key.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const cli_value = @import("../../cli_value.zig");
const command_replay = @import("../command_replay.zig");
const configure_gate = @import("../../configure_gate.zig");
const mutation_answer = @import("../../mutation_answer.zig");
const configuration_admission = @import("../../configuration_admission.zig");
const provider_name = @import("../../provider_name.zig");
const provider_route = @import("../../provider_route.zig");
const session_pin = @import("../../session_pin.zig");
const session_archive = @import("../../session_archive.zig");
const archive_membership = @import("archive_membership.zig");
const session_id = @import("../../session_id.zig");
const content_custody = @import("../../content_custody.zig");
const command_input = @import("../../command_input.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const action_domain = @import("action.zig");
const app_call_domain = @import("app_call.zig");
const rules = @import("../rules/rule.zig");
const configuration_domain = @import("configuration.zig");
const content_domain = @import("content.zig");
const content_parts = @import("content_parts.zig");
const reads_domain = @import("reads.zig");
const report_domain = @import("report.zig");
const store_schema = @import("../schema.zig");
const rsql = @import("../rsql.zig");
const action_read = @import("action_read.zig");
const tool_fulfillment = @import("tool_fulfillment.zig");
const store_access = @import("../access.zig");
const sqlite = @import("../sqlite.zig");
const tool_set = @import("tool_set.zig");
const transition = @import("../transition.zig");
const turn_domain = @import("turn.zig");
const history_import_domain = @import("history_import.zig");
const AcceptedMessageQueue = reads_domain.AcceptedMessageQueue;
const AttemptBinding = store_core.AttemptBinding;
const ContentReference = content_domain.ContentReference;
const Faults = store_core.Faults;
const MessageCommitted = Store.MessageCommitted;
const MessageObservation = reads_domain.MessageObservation;
const session_work = @import("../../session_work.zig");
const TurnOutcome = turn_domain.TurnOutcome;
const failure_report = @import("../../failure_report.zig");

pub fn newestStopCutoff(comptime session: rules.Expr) rules.Expr {
    return rules.of("(SELECT admission_cutoff FROM command WHERE session_ref={session} ORDER BY admission_cutoff DESC LIMIT 1)", .{ .session = session });
}
const newest_stop_cutoff_rendered = rules.render(newestStopCutoff(rules.of("?1", .{})));
pub const session_stop_cutoff_sql = newest_stop_cutoff_rendered[1 .. newest_stop_cutoff_rendered.len - 1];
pub fn pendingMessageCountSql(comptime session: []const u8, comptime cutoff: []const u8) []const u8 {
    return "SELECT count(*) AS pending FROM admission @index(admission_session_order) WHERE session_ref=" ++ session ++
        " AND turn_id IS NULL AND admission_id>" ++ cutoff ++ " AND retry_turn_id IS NULL";
}
pub const pending_message_count_sql = pendingMessageCountSql("?1", "?2");

pub const AcceptedMessage = command_reply.AcceptedMessage;

pub const RejectedMessage = command_reply.RejectedMessage;

pub const MessageReply = command_reply.MessageReply;

pub const StoredAnswer = struct {
    accepted: bool,
    code: Bounded(outcome_code.max_bytes) = .{},
    revision: u64 = 0,
    created: bool = false,
    missing: ?required_settings.Missing = null,
};

pub const Detail = struct {
    turn_id: ?u64 = null,
    operation_id: ?u64 = null,
    action_id: ?u64 = null,
    decision: ?mutation_answer.PermissionDecision = null,
    archived: ?bool = null,
    pinned: ?bool = null,
    selection: ?@FieldType(@import("../../action_control.zig").Selection, "kind") = null,
    selection_position: ?u64 = null,
    resolution_position: ?u64 = null,
};

pub fn storedId(id: ?u64) ?i64 {
    return if (id) |value| @bitCast(value) else null;
}

pub fn requestId(stored: ?i64) error{CorruptStore}!u64 {
    return @bitCast(stored orelse return error.CorruptStore);
}

pub const CommandObservation = command_reply.CommandObservation;

pub const SessionStopSelection = command_reply.SessionStopSelection;

pub const SessionStopObservation = command_reply.SessionStopObservation;

pub const ModelInterruptionTarget = command_reply.ModelInterruptionTarget;

pub const SessionStopReply = command_reply.SessionStopReply;

pub const ModelInterruptionReply = command_reply.ModelInterruptionReply;

pub const SessionArchiveReply = command_reply.SessionArchiveReply;
pub const SessionPinReply = command_reply.SessionPinReply;

pub const PermissionDecisionReply = command_reply.PermissionDecisionReply;
pub const max_permission_decision_bytes = sqlite.maxEnumTagBytes(mutation_answer.PermissionDecision);

const MessageProjection = struct {
    admission_id: u64,
    command_key: Bounded(128),
    content_id: i64,
    state: union(enum) {
        pending,
        excluded: Bounded(128),
        applied: struct {
            binding: AttemptBinding,
            outcome_code: ?Bounded(outcome_code.max_bytes),
            outcome_content_id: ?i64,
        },
    },
};

const message_replay = rsql.Read(.{
    .sql = "SELECT m.admission_id,m.session_ref," ++ content_domain.Field.columns("input", "m.content_id") ++ " FROM admission m " ++
        content_domain.Field.join("input", "m.content_id") ++ "WHERE m.command_key=?1 AND m.source_kind IS NOT NULL",
    .Args = struct { key: []const u8 },
    .Row = struct {
        admission_id: rsql.Positive,
        session_ref: Bounded(session_id.max_reference_bytes),
        input_ref: rsql.Positive,
        input_length: ?u64,
        input_digest: ?[32]u8,
        input_private: ?bool,
        input_form: ?u8,
    },
    .cardinality = .one,
});

const choice_read = rsql.Read(.{
    .sql = "SELECT provider AS connection,model,reasoning_effort AS effort FROM session_revision WHERE session_ref=?1 AND revision=?2",
    .Args = struct { session: []const u8, revision: u64 },
    .Row = @import("../../chat_choice.zig").Choice,
    .cardinality = .optional,
});

const creation_receipt_read = rsql.Read(.{
    .sql = "SELECT r.provider,r.model,r.reasoning_effort,r.workspace," ++
        "coalesce(" ++ configuration_domain.receiptNamesSql("r.tool_set_id") ++ ",'') AS tools," ++
        "coalesce(" ++ configuration_domain.receiptNamesSql(tool_set.offeredSetSql("r")) ++ ",'') AS loaded_tools," ++
        "r.permission_mode,r.compaction_trigger,configured.member_count AS tools_count,loaded.member_count AS loaded_count," ++
        configuration_domain.receiptRowsSql("r.tool_set_id") ++ " AS tools_rows," ++ configuration_domain.receiptRowsSql(tool_set.offeredSetSql("r")) ++ " AS loaded_rows," ++
        configuration_domain.receiptInvalidOrdinalSql("r.tool_set_id") ++ " AS tools_invalid," ++ configuration_domain.receiptInvalidOrdinalSql(tool_set.offeredSetSql("r")) ++ " AS loaded_invalid " ++
        "FROM session_revision r JOIN tool_set configured ON configured.tool_set_id=r.tool_set_id " ++
        "JOIN tool_set loaded ON loaded.tool_set_id=" ++ tool_set.offeredSetSql("r") ++
        " WHERE r.session_ref=?1 AND r.revision=1 AND r.command_key=?2",
    .Args = struct { session: []const u8, key: []const u8 },
    .Row = struct {
        provider: connection.Name,
        model: *Bounded(@import("../../model_capability.zig").max_model_bytes),
        reasoning_effort: ?@import("../../model_capability.zig").ReasoningEffort,
        workspace: *Bounded(workspace_path.max_bytes),
        tools: *Bounded(tool_set.max_names_bytes),
        loaded_tools: *Bounded(tool_set.max_names_bytes),
        permission_mode: u8,
        compaction_trigger: ?u64,
        tools_count: u64,
        loaded_count: u64,
        tools_rows: u64,
        loaded_rows: u64,
        tools_invalid: bool,
        loaded_invalid: bool,
    },
    .cardinality = .optional,
});

fn prepareReceipt(row: *creation_receipt_read.Row, out: *command_reply.CreationConfiguration) void {
    row.* = .{
        .provider = undefined,
        .model = &out.model,
        .reasoning_effort = undefined,
        .workspace = &out.workspace,
        .tools = &out.tools,
        .loaded_tools = &out.loaded_tools,
        .permission_mode = undefined,
        .compaction_trigger = undefined,
        .tools_count = undefined,
        .loaded_count = undefined,
        .tools_rows = undefined,
        .loaded_rows = undefined,
        .tools_invalid = undefined,
        .loaded_invalid = undefined,
    };
}

fn replayedReceipt(row: *const creation_receipt_read.Row, out: *command_reply.CreationConfiguration) !void {
    if (row.tools_invalid or row.loaded_invalid or row.tools_count != row.tools_rows or row.loaded_count != row.loaded_rows) return error.CorruptStore;
    out.connection = row.provider;
    out.reasoning_effort = row.reasoning_effort;
    try configuration_domain.receiptNames(row.tools, row.tools_count, &out.tools);
    try configuration_domain.receiptNames(row.loaded_tools, row.loaded_count, &out.loaded_tools);
    out.permission_mode = try configuration_domain.permissionMode(row.permission_mode);
    out.compaction_trigger = row.compaction_trigger orelse 115200;
}

fn admitPerson(
    a: anytype,
    target: *const rsql.SessionHead,
    key: []const u8,
    content_id: u64,
    digest: *const [32]u8,
    configured: ?*const configuration_domain.Applied,
    answer: *StoredAnswer,
    skills: sourced_input.Skills,
    sized: Sized,
) !u64 {
    try queueMessageCommand(a, target, key, content_id, digest, configured, answer);
    return sourced_input.queue(a, target, .{ .person = .{ .key = key, .skills = skills } }, content_id, sized);
}

fn admitFromSession(
    a: anytype,
    sender: []const u8,
    target: *const rsql.SessionHead,
    key: []const u8,
    content_id: u64,
    digest: *const [32]u8,
    configured: ?*const configuration_domain.Applied,
    answer: *const StoredAnswer,
    skills: sourced_input.Skills,
    sized: Sized,
) !u64 {
    try queueMessageCommand(a, target, key, content_id, digest, configured, answer);
    if (!std.mem.eql(u8, sender, &target.ref)) a.write(name_first_sender_creator, .{ .target = target.*, .sender = sender });
    return sourced_input.queue(a, target, .{ .peer = .{ .key = key, .sender = sender, .skills = skills } }, content_id, sized);
}

const name_first_sender_creator = rsql.Write(.{
    .loop_debt = true,
    .sql = "UPDATE session SET creator_ref=?2 WHERE session_ref=@session(?1) AND creator_ref IS NULL " ++
        "AND NOT EXISTS(SELECT 1 FROM admission prior WHERE prior.session_ref=session.session_ref AND prior.source_kind IS NOT NULL)",
    .Args = struct { target: rsql.SessionHead, sender: []const u8 },
    .expect = .{ .at_most = 1 },
});

fn queueMessageCommand(a: anytype, target: *const rsql.SessionHead, key: []const u8, content_id: u64, digest: *const [32]u8, configured: ?*const configuration_domain.Applied, answer: *const StoredAnswer) !void {
    if (configured) |applied| {
        try configuration_domain.queueConfiguredCommand(a, applied, key, .message, digest, content_id, null, answer);
    } else {
        try queueCommand(a, key, .message, &target.ref, digest, content_id, null, answer, .{});
    }
}

fn sentDigest(comptime domain: []const u8, content_digest: *const [32]u8) [32]u8 {
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    digest.update(domain);
    digest.update(content_digest);
    return digest.finalResult();
}

pub const MessageReads = struct {
    digest: [32]u8,
    saved: saved_command.Result = undefined,
    text: content_domain.Import,
};

const birth_claim = @import("birth_claim.zig");
const protocol = @import("../session_mail.zig");
const transport = @import("mail.zig");

pub const CreatePlan = struct {
    selected: @FieldType(birth_claim.Selection, "fresh"),
    offer: ?tool_set.AppOffer = null,
    frozen: ?*const configuration_domain.Creation = null,
    task_id: ?u64 = null,
    payload: union {
        importing: skills_domain.ImportingBound,
        posting: struct { value: content_domain.Import, bytes: []const u8 },
    } = undefined,
    posted: ?protocol.Address = null,

    fn prepare(plan: *CreatePlan, configuration: *const content_custody.Configuration) !void {
        if (configuration.parent.state != .value or !configuration.parent.value.eql(&plan.selected.sender.ref)) return error.CorruptStore;
        plan.* = .{ .selected = plan.selected, .offer = plan.offer };
    }

    fn publish(plan: *CreatePlan, r: anytype, reads: *const configuration_domain.ConfigurationReads, key: []const u8, digest: [32]u8, source: creation_domain.Source, action: ?creation_domain.Action) !void {
        const arena = r.declarationArena();
        const frozen = plan.frozen orelse return error.CorruptStore;
        const sender = plan.selected.sender;
        const address = try transport.Posts.issue(r, .{ .from = sender, .to = .{ .ref = frozen.birth.ref, .id = frozen.birth.seq } });
        const request = try frozen.reservation(arena, .{
            .sender = .{ .ref = sender.ref, .seq = sender.id },
            .outbox_id = address.id,
            .source = source,
            .command_key = key,
            .input_digest = digest,
            .task_content_id = plan.task_id,
            .action = action,
            .captures = if (source == .configure) &.{} else plan.payload.importing.captures.items,
        });
        const bytes = try @import("frozen_creation.zig").encode(arena, request);
        plan.payload = .{ .posting = .{ .bytes = bytes, .value = .ofBytes(bytes, true) } };
        birth_claim.claim(r, request);
        try reads.registerBirth(r, request.key.sender, &request.key.target, request.parent() != null);
        plan.posted = address;
    }

    fn post(plan: *CreatePlan, r: anytype) !bool {
        const posting = &plan.payload.posting;
        const id = try content_domain.ContentCopy.saveBytes(r, &posting.value, posting.bytes) orelse return false;
        const posts = try r.declarationArena().create(transport.Posts);
        posts.* = .{};
        try posts.append(plan.posted.?, .create, .{ .content = id });
        posts.post(r);
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return true;
    }
};

pub const Configuring = struct {
    reads: configuration_domain.ConfigurationReads,
    command: union { configure: ConfigureState, message: MessageReads },
};

const ConfigureState = struct {
    saved: saved_command.Result,
    digest: [32]u8,
    answer: StoredAnswer,
};

pub const SubmitMessage = struct {
    pub const pass: transition.Pass = .wide;
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{
        .facts = .{.always},
        .replay = .{.branch},
        .lane = .{.branch},
        .declaration_host = .{.branch},
        .model = .{.branch},
        .saved_tools = .{.branch},
        .saved_loaded = .{.branch},
        .loaded_source = .{.branch},
        .loaded = .{.branch},
        .payload = .{.paged},
        .app_set = .{.branch},
        .app_texts = .{.paged},
        .app_records = .{.branch},
        .creation = .{.paged},
        .catalog = .{.paged},
        .publication = .{.branch},
        .text = .{.branch},
        .failure = .{.paged},
        .input = .{.paged},
        .skill = .{.paged},
        .post = .{.paged},
    });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn needsWidePass(t: *const SubmitMessage) bool {
        return t.input.command.configuration != null;
    }
    pub fn owner(t: *const SubmitMessage) transition.Owner {
        if (t.input.plan) |plan| return transition.ownerOf(&plan.selected.sender.ref);
        return transition.ownerOf(t.input.command.session.slice());
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct {
        plan: ?*CreatePlan = null,
        io: std.Io,
        served: *const provider_route.Served,
        tools: *const store_core.HostTools,
        command: *const content_custody.MessageCommand,
        committed: ?MessageCommitted,
        initial_skills: ?*const skills_domain.Initial,
        captured: ?*const skills_domain.MessageCapture,
        parts_saving: ?*content_parts.Saving = null,
        reply: *MessageReply,
        receipt: ?*command_reply.CreationConfiguration,
        import_step: ?*const history_import_domain.Step = null,
    };
    pub const Result = void;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{SessionUpdateFailed};
    pub const Declined = error{};

    input: Input,
    scratch: union { plain: MessageReads, receipt: creation_receipt_read.Row } = undefined,
    target: target_session.Result = null,
    import_next: history_import_domain.Step.Next = .{ .fits = false },
    model_selection: *selected_model.Row = undefined,
    selected_found: store_access.Found = .missing,
    creation: *configuration_domain.ConfigurationReads = undefined,
    creation_message: *MessageReads = undefined,
    applied: ?*const configuration_domain.Applied = null,
    rejection: message_admission.Rejection = undefined,
    missing: ?required_settings.Missing = null,
    answer: StoredAnswer = undefined,
    head: rsql.SessionHead = undefined,
    later: union {
        replay: message_replay.Result,
        saved: tool_set.SavedSelection,
        failure: skills_domain.ImportingFailure,
        skills: skills_domain.SavingBound,
    } = undefined,
    admission_id: u64 = 0,
    receipt_found: store_access.Found = .missing,
    pending: enum { accepted, rejected } = .accepted,
    refusal_diagnostic: u64 = 0,

    fn post(t: *SubmitMessage, r: *transition.Round(SubmitMessage)) !transition.Next(SubmitMessage) {
        const plan = t.input.plan.?;
        if (!try plan.post(r)) return .{ .round = .post };
        return .commit;
    }

    pub fn step(t: *SubmitMessage, r: *transition.Round(SubmitMessage), ran: ?rounds.At) !transition.Next(SubmitMessage) {
        const at = ran orelse return t.start(r);
        switch (at) {
            .facts => return t.decide(r),
            .replay => return t.replayed(),
            .lane, .declaration_host, .model, .saved_tools, .saved_loaded, .loaded_source, .loaded => {
                return t.validate(r, switch (at) {
                    inline .lane, .declaration_host, .model, .saved_tools, .saved_loaded, .loaded_source, .loaded => |tag| @field(configuration_domain.ValidationRound, @tagName(tag)),
                    else => unreachable,
                });
            },
            .payload => return t.apply(r, .payload),
            .app_set => return t.apply(r, .app_set),
            .app_texts => return t.apply(r, .app_texts),
            .app_records => return t.apply(r, .app_records),
            .creation => return t.apply(r, .creation),
            .catalog => return t.apply(r, .catalog),
            .publication => return t.apply(r, .publication),
            .text => {
                return t.admit(r);
            },
            .failure => return t.rejectDiagnosed(r),
            .input => return t.continueInput(r),
            .skill => return t.saveSkill(r),
            .post => return t.post(r),
        }
    }

    noinline fn rejectDiagnosed(t: *SubmitMessage, r: *transition.Round(SubmitMessage)) !transition.Next(SubmitMessage) {
        return t.reject(r, try t.later.failure.import(r, r.faults()) orelse return .{ .round = .failure });
    }

    noinline fn saveSkill(t: *SubmitMessage, r: *transition.Round(SubmitMessage)) !transition.Next(SubmitMessage) {
        const saved = if (t.input.plan) |plan| try plan.payload.importing.save(r, r.faults()) else try t.later.skills.save(r, r.faults());
        if (!saved) return .{ .round = .skill };
        return t.saveSkills(r);
    }

    fn reads(t: *SubmitMessage) *MessageReads {
        return if (t.input.command.configuration != null) t.creation_message else &t.scratch.plain;
    }

    noinline fn start(t: *SubmitMessage, r: *transition.Round(SubmitMessage)) !transition.Next(SubmitMessage) {
        r.resetDeclarations();
        const command = t.input.command;
        if (command.configuration != null) {
            const scratch = r.configuring();
            scratch.command = .{ .message = undefined };
            t.creation = &scratch.reads;
            t.creation_message = &scratch.command.message;
        }
        if (command.configuration == null) t.scratch = .{ .plain = undefined };
        const message = t.reads();
        if (t.input.parts_saving) |saving| saving.restart();
        const submitted = t.submittedInput().identity();
        message.* = .{ .digest = if (t.input.parts_saving) |saving| command.semanticDigestForInput(saving.reference) else command.semanticDigest(), .text = .{ .digest = submitted.digest, .length = submitted.length, .private = false } };
        if (t.input.parts_saving) |saving| {
            if (try saving.step(r, t.input.io, r.faults()) != .round) return error.ContentChanged;
        }
        if (t.input.plan) |plan| {
            try plan.prepare(&command.configuration.?);
            message.saved = null;
        } else try lookupMutation(r, command.key.slice(), &message.saved);
        if (command.configuration) |*configuration| {
            try configuration_domain.prepareConfiguration(r, "", configuration, t.creation, t.input.tools, t.input.plan != null);
        } else {
            readTarget(r, command.session.slice(), &t.target);
            if (t.input.import_step) |own| own.queueNext(r, command.session.slice(), &t.import_next);
            if (session_id.valid(command.session.slice())) {
                t.model_selection = try r.declarationArena().create(selected_model.Row);
                r.readInto(selected_model, .{ .session = command.session.slice() }, t.model_selection, &t.selected_found);
            }
            if (t.input.parts_saving == null) content_domain.lookup(r, &message.text);
        }
        return .{ .round = .facts };
    }

    noinline fn decide(t: *SubmitMessage, r: *transition.Round(SubmitMessage)) !transition.Next(SubmitMessage) {
        const command = t.input.command;
        const message = t.reads();
        if (command.configuration != null) try t.creation.checkHost();
        switch (try classify(message_admission.Rejection, &message.saved, .message, command.session.slice(), &message.digest)) {
            .fresh => {},
            .conflict => return t.done(.conflict),
            .rejected => |code| {
                t.missing = try savedMissing(&message.saved);
                return t.done(t.rejectedReply(code, true));
            },
            .accepted => |existing| {
                _ = existing.primary_content_id orelse return error.CorruptStore;
                t.later = .{ .replay = undefined };
                r.read(message_replay, .{ .key = command.key.slice() }, &t.later.replay);
                if (t.creationReceipt()) |receipt| {
                    t.scratch = .{ .receipt = undefined };
                    prepareReceipt(&t.scratch.receipt, receipt);
                    r.readInto(creation_receipt_read, .{ .session = message.saved.?.target.slice(), .key = command.key.slice() }, &t.scratch.receipt, &t.receipt_found);
                }
                return .{ .round = .replay };
            },
        }
        const session = command.session.slice();
        const target: ?message_admission.Target = if (t.target) |*found| target: {
            if (!t.selected_found.get()) return error.CorruptStore;
            t.head = found.session;
            break :target .{
                .archive = found.archive_state,
                .served = found.served,
                .model_allowed = t.input.served.allowsModel(t.model_selection.provider.slice(), t.model_selection.model.slice()),
            };
        } else null;
        const into: message_admission.Into, const importing = if (command.configuration) |*configuration| .{
            .{ .creation = .{ .serves_provider = t.creation.servesProvider(t.input.served, configuration) } },
            false,
        } else .{
            .{ .existing = .{ .target = target, .skill = skillRefusal(t.input.captured) } },
            if (t.target) |found| found.importing else false,
        };
        const import = history_import_domain.Step.hold(t.input.import_step, command.key.slice(), importing, t.import_next.fits);
        switch (message_admission.gate(.{ .session = session, .require_model = command.require_model, .import = import, .into = into })) {
            .importing_unsaved => return t.done(t.rejectedReply(.session_importing, false)),
            .refuse => |refusal| return t.refuse(r, refusal.code, refusal.diagnostic),
            .create => {
                t.later = .{ .saved = undefined };
                return t.validate(r, null);
            },
            .restore_and_admit => {
                archive_membership.restore(r, t.head);
                return t.admit(r);
            },
            .admit => return t.admit(r),
        }
    }

    noinline fn replayed(t: *SubmitMessage) !transition.Next(SubmitMessage) {
        const command = t.input.command;
        const message = t.reads();
        const existing = switch (try classify(message_admission.Rejection, &message.saved, .message, command.session.slice(), &message.digest)) {
            .accepted => |existing| existing,
            else => unreachable,
        };
        const receipt = t.creationReceipt();
        if (receipt) |out| {
            if (!t.receipt_found.get()) return error.CorruptStore;
            try replayedReceipt(&t.scratch.receipt, out);
        }
        const row = &t.later.replay;
        if (row.input_ref.get() != existing.primary_content_id.? or !existing.target.eql(row.session_ref.slice())) return error.CorruptStore;
        const admission_id = row.admission_id.get();
        const submitted = t.submittedInput();
        const content = switch (try content_domain.Field.of(row, "input")) {
            .unavailable => inputValue(submitted, admission_id),
            .present => |found| content: {
                if (!submitted.storedAs(found.metadata.form, found.metadata.byte_length, &found.metadata.digest)) return error.CorruptStore;
                break :content try content_parts.publicValue(&found.metadata, .{ .message = admission_id });
            },
        };
        return t.done(.{ .accepted = .{
            .replayed = true,
            .admission_id = admission_id,
            .configuration = receipt,
            .content = content,
            .session = existing.target,
        } });
    }

    fn creationReceipt(t: *const SubmitMessage) ?*command_reply.CreationConfiguration {
        return if (t.input.command.configuration != null) t.input.receipt else null;
    }

    fn submittedInput(t: *const SubmitMessage) input_parts.Reference {
        if (t.input.parts_saving) |saving| return saving.reference;
        const text = &t.input.command.text;
        return .{ .bytes = .{ .length = text.length, .digest = text.digest } };
    }

    fn acceptedInput(t: *const SubmitMessage) content_value.Value {
        return inputValue(t.submittedInput(), t.admission_id);
    }

    fn inputValue(submitted: input_parts.Reference, admission_id: u64) content_value.Value {
        return switch (submitted) {
            .bytes => |identity| .{ .text = identity },
            .parts => |identity| .{ .parts = .{ .identity = identity, .owner = .{ .message = admission_id } } },
        };
    }

    fn rejectedReply(t: *const SubmitMessage, code: message_admission.Rejection, is_replay: bool) MessageReply {
        const input = t.submittedInput();
        return .{ .rejected = .{ .form = std.meta.activeTag(input), .replayed = is_replay, .code = code, .message = if (t.input.command.configuration) |*config| t.creation.hostMissingTool(code, &config.tools) else null, .missing = t.missing, .content = input.identity() } };
    }

    fn done(t: *SubmitMessage, reply: MessageReply) transition.Next(SubmitMessage) {
        t.input.reply.* = reply;
        return .{ .done = {} };
    }

    fn request(t: *SubmitMessage, r: *transition.Round(SubmitMessage)) configuration_domain.Request {
        return .{
            .declarations = r.declarationArena(),
            .io = t.input.io,
            .tools = t.input.tools,
            .served = t.input.served,
            .session = "",
            .configuration = &t.input.command.configuration.?,
            .initial_skills = t.input.initial_skills,
            .saved = &t.later.saved,
            .reserved_ref = if (t.input.plan) |plan| plan.selected.candidate else null,
            .app_offer = if (t.input.plan) |plan| plan.offer else null,
            .receipt = t.input.receipt,
        };
    }

    noinline fn validate(t: *SubmitMessage, r: *transition.Round(SubmitMessage), ran: ?configuration_domain.ValidationRound) !transition.Next(SubmitMessage) {
        return switch (try configuration_domain.validateStep(r, &t.request(r), t.creation, ran)) {
            .round => |round| .{ .round = switch (round) {
                inline else => |tag| @field(rounds.At, @tagName(tag)),
            } },
            .rejected => |code| rejected: {
                if (code == .missing_settings) t.missing = t.creation.missing.?;
                break :rejected try t.refuse(r, std.meta.stringToEnum(message_admission.Rejection, @tagName(code)).?, null);
            },
            .ready => t.applyValidated(r),
        };
    }

    noinline fn applyValidated(t: *SubmitMessage, r: *transition.Round(SubmitMessage)) !transition.Next(SubmitMessage) {
        if (skillRefusal(t.input.captured)) |refusal| return t.refuse(r, refusal.code, refusal.diagnostic);
        return t.apply(r, null);
    }

    noinline fn apply(t: *SubmitMessage, r: *transition.Round(SubmitMessage), ran: ?configuration_domain.ApplyRound) !transition.Next(SubmitMessage) {
        switch (try configuration_domain.applyStep(r, &t.request(r), r.faults(), t.creation, ran)) {
            .round => |round| return .{ .round = switch (round) {
                inline else => |tag| @field(rounds.At, @tagName(tag)),
            } },
            .accepted => |value| {
                t.applied = value;
                t.head = value.head;
            },
            .frozen => |value| t.input.plan.?.frozen = value,
        }
        if (t.input.parts_saving != null) return t.admit(r);
        content_domain.lookup(r, &t.reads().text);
        return .{ .round = .text };
    }

    fn refuse(t: *SubmitMessage, r: *transition.Round(SubmitMessage), code: message_admission.Rejection, diagnostic: ?[]const u8) !transition.Next(SubmitMessage) {
        t.rejection = code;
        const bytes = diagnostic orelse return t.reject(r, null);
        t.later = .{ .failure = .{ .bytes = bytes } };
        t.later.failure.lookup(r);
        return .{ .round = .failure };
    }

    fn reject(t: *SubmitMessage, r: *transition.Round(SubmitMessage), outcome_id: ?u64) !transition.Next(SubmitMessage) {
        t.refusal_diagnostic = outcome_id orelse 0;
        t.pending = .rejected;
        if (t.input.parts_saving == null and t.input.command.configuration != null) {
            content_domain.lookup(r, &t.reads().text);
            return .{ .round = .input };
        }
        return t.continueInput(r);
    }

    fn continueInput(t: *SubmitMessage, r: *transition.Round(SubmitMessage)) !transition.Next(SubmitMessage) {
        if (t.input.parts_saving) |saving| {
            return switch (try saving.step(r, t.input.io, r.faults())) {
                .round => .{ .round = .input },
                .saved => |saved| if (t.pending == .rejected) try t.finishRefusal(r, saved.content_id) else try t.admitSaved(r, saved.content_id, saved.sized()),
            };
        }
        const text = &t.reads().text;
        const id = try content_parts.Saving.saveSealed(r, t.input.io, text, &t.input.command.text, r.faults()) orelse return .{ .round = .input };
        return if (t.pending == .rejected) t.finishRefusal(r, id) else t.admitSaved(r, id, text.sized());
    }

    fn finishRefusal(t: *SubmitMessage, r: *transition.Round(SubmitMessage), content_id: u64) !transition.Next(SubmitMessage) {
        const command = t.input.command;
        const message = t.reads();
        t.answer = .{ .accepted = false, .missing = if (t.rejection == .missing_settings) t.missing.? else null };
        try t.answer.code.set(@tagName(t.rejection));
        try queueCommand(r, command.key.slice(), .message, command.session.slice(), &message.digest, content_id, if (t.refusal_diagnostic == 0) null else t.refusal_diagnostic, &t.answer, .{});
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    noinline fn admit(t: *SubmitMessage, r: *transition.Round(SubmitMessage)) !transition.Next(SubmitMessage) {
        t.pending = .accepted;
        return t.continueInput(r);
    }

    noinline fn admitSaved(t: *SubmitMessage, r: *transition.Round(SubmitMessage), text_id: u64, sized: Sized) !transition.Next(SubmitMessage) {
        const command = t.input.command;
        const message = t.reads();
        if (t.input.plan) |plan| {
            plan.task_id = text_id;
            plan.payload = .{ .importing = try .init(r.declarationArena(), boundOf(t.input.captured)) };
            return t.saveSkills(r);
        }
        const configured: ?*const configuration_domain.Applied = if (command.configuration != null) t.applied.? else null;
        t.answer = .{ .accepted = true };
        const admission_id = try admitPerson(r, &t.head, command.key.slice(), text_id, &message.digest, configured, &t.answer, skillTotals(t.input.captured), sized);
        if (t.input.import_step) |own| own.queueAdvance(r, t.head, .{ .operation = null });
        t.later = .{ .skills = .of(admission_id, &t.head, boundOf(t.input.captured)) };
        t.admission_id = admission_id;
        return t.saveSkills(r);
    }

    fn saveSkills(t: *SubmitMessage, r: *transition.Round(SubmitMessage)) !transition.Next(SubmitMessage) {
        if (t.input.plan) |plan| {
            if (plan.payload.importing.lookupNext(r)) return .{ .round = .skill };
            try plan.publish(r, t.creation, t.input.command.key.slice(), t.reads().digest, .message, null);
            return t.post(r);
        }
        if (t.later.skills.lookupNext(r)) return .{ .round = .skill };
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    pub fn announced(t: *const SubmitMessage) ?store_core.Announcement {
        if (t.admission_id == 0) return null;
        const callback = t.input.committed orelse return null;
        return .{ .message = .{ .callback = callback, .admission = .{
            .session = &t.head.ref,
            .admission_id = t.admission_id,
            .from_peer = false,
        } } };
    }

    pub fn committed(t: *SubmitMessage) Result {
        if (t.input.plan) |plan| if (plan.posted != null) return;
        const command = t.input.command;
        if (t.admission_id == 0) {
            t.input.reply.* = t.rejectedReply(t.rejection, false);
            return;
        }
        t.input.reply.* = .{
            .accepted = .{
                .replayed = false,
                .admission_id = t.admission_id,
                .configuration = t.creationReceipt(),
                .content = t.acceptedInput(),
                .session = if (command.configuration != null) t.applied.?.session else command.session,
            },
        };
    }
};

const nothing_bound: skills_domain.Bound = .{};

fn skillTotals(captured: ?*const skills_domain.MessageCapture) sourced_input.Skills {
    const skills = boundOf(captured).skills;
    var bytes: u64 = 0;
    for (skills) |skill| bytes += skill.bytes.len;
    return .{ .count = skills.len, .bytes = bytes };
}

fn boundOf(captured: ?*const skills_domain.MessageCapture) *const skills_domain.Bound {
    const value = captured orelse return &nothing_bound;
    return switch (value.*) {
        .bound => |*bound| bound,
        .failed => |*failed| &failed.bound,
    };
}

fn failedSkill(captured: ?*const skills_domain.MessageCapture) ?skills_domain.MessageFailure {
    const value = captured orelse return null;
    return switch (value.*) {
        .failed => |failed| failed.skill,
        .bound => null,
    };
}

fn skillRefusal(captured: ?*const skills_domain.MessageCapture) ?message_admission.Refusal {
    const failure = failedSkill(captured) orelse return null;
    return .{ .code = failure.rejection(), .diagnostic = failure.bytes };
}

fn reachTarget(target: []const u8, key: []const u8, receiver: ?*const target_session.Row) message_admission.Reach {
    const found: ?message_admission.Target = if (receiver) |row| .{ .archive = row.archive_state, .served = row.served } else null;
    const hold = history_import_domain.Step.hold(null, key, if (receiver) |row| row.importing else false, false);
    return message_admission.reach(target, hold == .refused, found);
}

pub const Reply = struct {
    accepted: bool,
    present: bool,
    reply_code: ?Bounded(32) = null,
    diagnostic: ?rsql.Blob(120) = null,

    fn code(reply: *const Reply) ?[]const u8 {
        return if (reply.reply_code) |*value| value.slice() else null;
    }
};

pub const SendResult = union(enum) { stopped, failed, queued: peer.Address };

const session_birth = rsql.Read(.{
    .sql = "SELECT birth_id FROM session WHERE session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { birth_id: u64 },
    .cardinality = .optional,
});

pub fn targetBirth(a: anytype, target: []const u8) !?u64 {
    if (!session_id.valid(target)) return null;
    var found: session_birth.Result = null;
    a.read(session_birth, .{ .session = target }, &found);
    try a.run();
    return if (found) |row| row.birth_id else null;
}

fn unknownSession(buffer: []u8, target: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "No Session {s} in this Store; nothing was sent.", .{target});
}

pub const SendAgentMessage = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .unknown = .{.branch}, .payload = .{.paged} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const SendAgentMessage) transition.Owner {
        return .{ .session = t.input.binding.session };
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { binding: action_domain.ActionAttemptBinding, target: []const u8, birth: ?u64, message: ?[]const u8 = null };
    pub const Result = SendResult;
    pub const Ordinary = store_core.Ordinary.action_attempt;
    pub const Guards = Ordinary;
    pub const Declined = error{};

    input: Input,
    facts: action_domain.sending_facts.Result = null,
    address: peer.Address = undefined,
    buffer: [session_id.max_reference_bytes + 64]u8 = undefined,
    text: []const u8 = &.{},
    outcome: content_domain.Import = undefined,

    pub fn step(t: *SendAgentMessage, r: *transition.Round(SendAgentMessage), ran: ?rounds.At) !transition.Next(SendAgentMessage) {
        const binding = t.input.binding;
        const at = ran orelse {
            if (r.usesSessionMail()) {
                t.outcome = .ofBytes(t.input.message orelse return error.CorruptStore, false);
                content_domain.lookup(r, &t.outcome);
            }
            const names: action_domain.CoreNames = .of();
            r.read(action_domain.sending_facts, names.call(&t.input.binding), &t.facts);
            return .{ .round = .facts };
        };
        const caller = t.facts orelse return error.StaleActionAttemptBinding;
        if (caller.tool != .message_agent) return error.StaleActionAttemptBinding;
        if (caller.stopped) return .{ .done = .stopped };
        if (at != .unknown) {
            const birth = t.input.birth orelse return t.lookupRefusal(r);
            const message_id = if (r.usesSessionMail()) id: {
                if (r.faults().content_import) return error.InjectedContentImportFailure;
                break :id try content_domain.ContentCopy.saveBytes(r, &t.outcome, t.input.message.?) orelse return .{ .round = .payload };
            } else null;
            t.address = .{ .sender = try .from(&caller.session.ref), .sender_seq = caller.birth_id, .target = try .from(t.input.target), .target_seq = birth, .id = try r.identity(.outbox_id) };
            try action_domain.claimPeerAction(r, binding, caller.session, t.address.id);
            if (message_id) |id| {
                r.resetDeclarations();
                const arena = r.declarationArena();
                const posts = try arena.create(transport.Posts);
                posts.* = .{};
                const request: MessagePost = .{
                    .binding = .{ .turn_id = binding.turn_id, .parent_operation_id = binding.parent_operation_id, .action_id = binding.action_id },
                    .content_id = id,
                    .digest = t.outcome.digest,
                    .length = t.outcome.length,
                };
                const pair: protocol.Pair = .{ .from = .{ .ref = caller.session.ref, .id = caller.birth_id }, .to = .{ .ref = t.address.target.bytes, .id = birth } };
                try posts.append(.{ .pair = pair, .id = t.address.id }, .message, .{ .small = .{ .bytes = try codec.encode(arena, &request) } });
                posts.post(r);
            } else peer.queueMessage(r, t.address, binding.action_id);
        } else {
            const id = try content_parts.Saving.saveBytes(r, &t.outcome, t.text, r.faults());
            try action_domain.queueLocalResolution(r, binding, caller.session, .refused(id, t.outcome.sized()), caller.background, null);
        }
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    fn lookupRefusal(t: *SendAgentMessage, r: *transition.Round(SendAgentMessage)) !transition.Next(SendAgentMessage) {
        t.text = try unknownSession(&t.buffer, t.input.target);
        t.outcome = .ofBytes(t.text, false);
        content_domain.lookup(r, &t.outcome);
        return .{ .round = .unknown };
    }

    pub fn committed(t: *const SendAgentMessage) Result {
        return if (t.input.birth != null) .{ .queued = t.address } else .failed;
    }
};

pub const MessageRefusal = enum {
    unknown_session,
    session_archiving,
    session_importing,
    command_key_taken,
    skill_file_unavailable,
    skill_file_too_large,
    skill_text_invalid,

    fn needsDiagnostic(code: MessageRefusal) bool {
        return switch (code) {
            .skill_file_unavailable, .skill_file_too_large, .skill_text_invalid => true,
            else => false,
        };
    }
};

const message_receipt = rsql.Read(.{
    .sql = "SELECT command_key=?1 AS is_local,kind,target,input_digest,accepted,code,primary_content_id,secondary_content_id," ++
        content_domain.Field.boundedBytes("command.secondary_content_id", 120, "private=0 AND form=0") ++ " AS diagnostic FROM command WHERE command_key IN (?1,?2)",
    .Args = struct { local: []const u8, fallback: []const u8 },
    .Row = struct {
        is_local: bool,
        kind: u8,
        target: Bounded(session_id.max_reference_bytes),
        input_digest: [32]u8,
        accepted: bool,
        code: Bounded(outcome_code.max_bytes),
        primary_content_id: ?rsql.Positive,
        secondary_content_id: ?rsql.Positive,
        diagnostic: ?rsql.Blob(120),
    },
    .cardinality = .each,
});

const MessageReceipts = struct {
    local: ?message_receipt.Row = null,
    fallback: ?message_receipt.Row = null,

    fn read(facts: *MessageReceipts, a: anytype, mail: *const peer.Envelope) void {
        a.readEach(message_receipt, .{ .local = mail.local_key.slice(), .fallback = mail.key.slice() }, 2, facts);
    }

    pub fn visit(facts: *MessageReceipts, row: *const message_receipt.Row) bool {
        if (row.is_local) facts.local = row.* else facts.fallback = row.*;
        return true;
    }

    fn replay(row: *const message_receipt.Row, mail: *const peer.Envelope) !command_replay.Replay(MessageRefusal) {
        return command_replay.classify(MessageRefusal, .{
            .kind = command_replay.kindOf(row.kind) orelse return error.CorruptStore,
            .target = row.target.slice(),
            .digest = row.input_digest,
            .accepted = row.accepted,
            .code = row.code.slice(),
        }, .message, mail.target(), &mailDigest(mail));
    }

    fn reply(facts: *const MessageReceipts, mail: *const peer.Envelope) !?Reply {
        if (facts.fallback) |*fallback| {
            const local = if (facts.local) |*row| row else return error.CorruptStore;
            if (try replay(local, mail) != .conflict) return error.CorruptStore;
            return switch (try replay(fallback, mail)) {
                .rejected => |code| try refusal(fallback, code),
                else => error.CorruptStore,
            };
        }
        const row = if (facts.local) |*row| row else return null;
        return switch (try replay(row, mail)) {
            .fresh, .conflict => null,
            .accepted => if (row.primary_content_id == null or row.secondary_content_id != null or row.code.len != 0)
                error.CorruptStore
            else
                .{ .accepted = true, .present = true, .reply_code = try Bounded(32).from("delivered") },
            .rejected => |code| try refusal(row, code),
        };
    }

    fn refusal(row: *const message_receipt.Row, code: MessageRefusal) !Reply {
        if (row.primary_content_id != null or (row.secondary_content_id != null) != code.needsDiagnostic() or
            (row.diagnostic != null) != code.needsDiagnostic()) return error.CorruptStore;
        return .{ .accepted = false, .present = code != .unknown_session, .reply_code = try Bounded(32).from(@tagName(code)), .diagnostic = row.diagnostic };
    }
};

fn messageOutcome(buffer: []u8, target: []const u8, reply: *const Reply) ![]const u8 {
    const code = if (reply.reply_code) |*value| value.slice() else return error.CorruptStore;
    if (reply.accepted) {
        if (!std.mem.eql(u8, code, "delivered") or reply.diagnostic != null or !reply.present) return error.CorruptStore;
        return std.fmt.bufPrint(buffer, "Delivered to {s}.", .{target});
    }
    const failure = std.meta.stringToEnum(MessageRefusal, code) orelse return error.CorruptStore;
    if (failure.needsDiagnostic() != (reply.diagnostic != null) or reply.present == (failure == .unknown_session)) return error.CorruptStore;
    return switch (failure) {
        .unknown_session => unknownSession(buffer, target),
        .session_archiving => "Rui could not send this Message: the Session is archiving. Nothing was sent.",
        .session_importing => "Rui could not send this Message: the Session is importing an earlier conversation. Nothing was sent.",
        .command_key_taken => "Rui could not send this Message: its command key is already taken. Nothing was sent.",
        .skill_file_unavailable, .skill_file_too_large, .skill_text_invalid => std.fmt.bufPrint(buffer, "{s} Nothing was sent.", .{reply.diagnostic.?.slice()}),
    };
}

pub const ReceiveAgentMessage = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .payload = .{.paged}, .skill = .{.paged} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const ReceiveAgentMessage) transition.Owner {
        return transition.ownerOf(t.input.mail.target());
    }
    pub const begin: ?rounds.At = .facts;
    pub const Scratch = struct { receipts: MessageReceipts = .{}, skills: skills_domain.SavingBound = .{} };
    pub const Input = struct { mail: *const peer.Envelope, text: []const u8, captured: ?*const skills_domain.MessageCapture, scratch: *Scratch };
    pub const Result = peer.Receipt;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    receiver: target_session.Result = null,
    refusal: StoredAnswer = .{ .accepted = false },
    content: content_domain.Import = undefined,
    bytes: []const u8 = &.{},

    pub fn step(t: *ReceiveAgentMessage, r: *transition.Round(ReceiveAgentMessage), ran: ?rounds.At) !transition.Next(ReceiveAgentMessage) {
        const mail = t.input.mail;
        const scratch = t.input.scratch;
        const at = ran orelse {
            scratch.receipts.read(r, mail);
            r.read(target_session, .{ .session = mail.target(), .birth = mail.row.target_seq }, &t.receiver);
            t.bytes = if (failedSkill(t.input.captured)) |failure| @import("../../excerpt.zig").bytePrefix(failure.bytes, 120) else t.input.text;
            t.content = .ofBytes(t.bytes, false);
            content_domain.lookup(r, &t.content);
            return .{ .round = .facts };
        };
        switch (at) {
            .facts, .payload => {
                if (try scratch.receipts.reply(mail) != null) return .{ .done = .replayed };
                if (!try t.decide(r)) return .{ .round = .payload };
                r.peerChanged();
            },
            .skill => if (!try scratch.skills.save(r, r.faults())) return .{ .round = .skill },
        }
        if (scratch.skills.lookupNext(r)) return .{ .round = .skill };
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    fn decide(t: *ReceiveAgentMessage, r: *transition.Round(ReceiveAgentMessage)) !bool {
        const mail = t.input.mail;
        const key = mail.local_key.slice();
        const reach = reachTarget(mail.target(), key, if (t.receiver) |*row| row else null);
        if (messageRejection(reach, t.input.scratch.receipts.local != null, t.input.captured)) |reason| return t.refuse(r, reason);
        if (r.faults().content_import) return error.InjectedContentImportFailure;
        const text_id = try content_domain.ContentCopy.saveBytes(r, &t.content, t.bytes) orelse return false;
        const receiver = &t.receiver.?.session;
        if (reach == .restore_and_admit) archive_membership.restore(r, receiver.*);
        t.input.scratch.skills = try admitAgentMessage(r, mail.row.origin_ref.slice(), receiver, key, text_id, &mailDigest(mail), t.input.captured, t.content.sized());
        return true;
    }

    fn refuse(t: *ReceiveAgentMessage, r: *transition.Round(ReceiveAgentMessage), code: MessageRefusal) !bool {
        const mail = t.input.mail;
        const key = if (t.input.scratch.receipts.local != null) mail.key.slice() else mail.local_key.slice();
        const diagnostic = if (code.needsDiagnostic()) try content_parts.Saving.saveBytes(r, &t.content, t.bytes, r.faults()) else null;
        try t.refusal.code.set(@tagName(code));
        try queueCommand(r, key, .message, mail.target(), &mailDigest(mail), null, diagnostic, &t.refusal, .{});
        return true;
    }

    pub fn committed(_: *const ReceiveAgentMessage) Result {
        return .applied;
    }
};

const codec = @import("frozen_creation.zig");

const MessageAction = struct {
    turn_id: u64,
    parent_operation_id: u64,
    action_id: u64,

    fn valid(self: MessageAction) bool {
        return validId(self.action_id) and validId(self.parent_operation_id) and validId(self.turn_id);
    }

    fn bind(self: MessageAction, session: [session_id.bytes]u8) action_domain.ActionAttemptBinding {
        return .{ .session = session, .turn_id = self.turn_id, .parent_operation_id = self.parent_operation_id, .action_id = self.action_id };
    }
};

pub const MessagePost = struct {
    binding: MessageAction,
    content_id: u64,
    length: u64,
    digest: [32]u8,

    pub fn validate(self: MessagePost) !void {
        if (!self.binding.valid() or !validId(self.content_id)) return error.CorruptStore;
    }
};

const MessageAnswer = struct {
    pub const wire_tag = 2;
    request_id: u64,
    binding: MessageAction,
    refusal: ?MessageRefusal,
    diagnostic: ?[]const u8,

    pub fn validate(self: MessageAnswer) !void {
        if (!validId(self.request_id) or !self.binding.valid()) return error.CorruptStore;
        const needs = if (self.refusal) |reason| reason.needsDiagnostic() else false;
        if ((self.diagnostic != null) != needs) return error.CorruptStore;
        if (self.diagnostic) |bytes| if (bytes.len > 120) return error.CorruptStore;
    }

    fn result(self: MessageAnswer) !Reply {
        var reply: Reply = .{ .accepted = self.refusal == null, .present = self.refusal != .unknown_session, .reply_code = try .from(if (self.refusal) |code| @tagName(code) else "delivered") };
        if (self.diagnostic) |bytes| {
            reply.diagnostic = .{ .len = @intCast(bytes.len) };
            @memcpy(reply.diagnostic.?.bytes[0..bytes.len], bytes);
        }
        return reply;
    }
};

fn admitAgentMessage(
    r: anytype,
    sender: []const u8,
    receiver: *const rsql.SessionHead,
    key: []const u8,
    text_id: u64,
    digest: *const [32]u8,
    captured: ?*const skills_domain.MessageCapture,
    sized: Sized,
) !skills_domain.SavingBound {
    const admission_id = try admitFromSession(r, sender, receiver, key, text_id, digest, null, &.{ .accepted = true }, skillTotals(captured), sized);
    return .of(admission_id, receiver, boundOf(captured));
}

fn messageRejection(reach: message_admission.Reach, occupied: bool, captured: ?*const skills_domain.MessageCapture) ?MessageRefusal {
    switch (reach) {
        .refuse => |code| return switch (code) {
            .invalid_session_reference, .unknown_session => .unknown_session,
            .session_archiving => .session_archiving,
            .session_importing => .session_importing,
        },
        .admit, .restore_and_admit => {},
    }
    if (occupied) return .command_key_taken;
    if (failedSkill(captured)) |failure| return switch (failure.code) {
        inline else => |code| @field(MessageRefusal, @tagName(code)),
    };
    return null;
}

const occupied_key = rsql.Read(.{
    .sql = "SELECT EXISTS(SELECT 1 FROM command WHERE command_key=?1) AS occupied",
    .Args = struct { key: []const u8 },
    .Row = struct { occupied: bool },
    .cardinality = .one,
});

pub const MessageDelivery = struct {
    request: MessagePost = undefined,
    parent: target_session.Result = null,
    existing: occupied_key.Result = undefined,
    key_buf: [idempotency_key.max_bytes]u8 = undefined,
    key: []const u8 = undefined,
    content: content_domain.Import = undefined,
    skills: skills_domain.SavingBound = .{},
    answer: MessageAnswer = undefined,
    claim: action_domain.claimed_action.Result = null,
    stopped: turn_domain.stopped_turn.Result = null,
    text: []const u8 = undefined,
    buffer: [160]u8 = undefined,

    pub fn isReply(bytes: []const u8) bool {
        return bytes.len > 0 and bytes[0] == MessageAnswer.wire_tag;
    }

    pub fn stage(self: *MessageDelivery, r: anytype, batch: transport.Batch, ran: ?transport.Stage, captured: ?*const skills_domain.MessageCapture) !transport.Stage {
        const head = &batch.items()[0];
        if (head.value != .small or head.value.small != .bytes) return error.CorruptStore;
        const bytes = head.value.small.bytes;
        const address = &head.address;
        if (head.kind == .reply) return self.finish(r, address, bytes, ran);
        const target = &address.pair.to;
        if (ran == null) {
            self.request = try codec.decode(r.declarationArena(), bytes, MessagePost);
            if (head.gone) return self.reply(r, batch, address.id, .unknown_session, null);
            self.key = try std.fmt.bufPrint(&self.key_buf, idempotency_key.reserved_prefix ++ "message_agent/{d}", .{self.request.binding.action_id});
            r.read(occupied_key, .{ .key = self.key }, &self.existing);
            r.read(target_session, .{ .session = &target.ref, .birth = target.id }, &self.parent);
            self.content = .{ .length = self.request.length, .digest = self.request.digest, .private = false };
            content_domain.lookup(r, &self.content);
            return .metadata;
        }
        if (ran == .metadata) {
            const reach = reachTarget(&target.ref, self.key, if (self.parent) |*row| row else null);
            if (messageRejection(reach, self.existing.occupied, captured)) |failure| return self.reply(r, batch, address.id, failure, captured);
            const session = &self.parent.?.session;
            if (reach == .restore_and_admit) archive_membership.restore(r, session.*);
            const id = try content_parts.Saving.saveRetained(&self.content, self.request.content_id, r.faults());
            self.skills = try admitAgentMessage(r, &address.pair.from.ref, session, self.key, id, &content_string.digest(self.key), captured, self.content.sized());
        } else if (!try self.skills.save(r, r.faults())) return .effects;
        if (self.skills.lookupNext(r)) return .effects;
        return self.reply(r, batch, address.id, null, null);
    }

    fn reply(self: *MessageDelivery, r: anytype, batch: transport.Batch, id: u64, refusal: ?MessageRefusal, captured: ?*const skills_domain.MessageCapture) !transport.Stage {
        const value: MessageAnswer = .{ .binding = self.request.binding, .request_id = id, .refusal = refusal, .diagnostic = if (refusal != null and refusal.?.needsDiagnostic()) @import("../../excerpt.zig").bytePrefix(failedSkill(captured).?.bytes, 120) else null };
        try batch.reply(r, 0, .{ .small = .{ .bytes = try codec.encode(r.declarationArena(), &value) } });
        return .done;
    }

    fn finish(self: *MessageDelivery, r: anytype, address: *const protocol.Address, bytes: []const u8, ran: ?transport.Stage) !transport.Stage {
        const issuer = &address.pair.to;
        const target = &address.pair.from.ref;
        if (ran == null) {
            self.answer = try codec.decode(r.declarationArena(), bytes, MessageAnswer);
            const binding = self.answer.binding;
            r.read(action_domain.claimed_action, .{ .action_id = binding.action_id, .sender = &issuer.ref, .birth = issuer.id, .outbox_id = self.answer.request_id, .name_digest = content_string.digest("message_agent") }, &self.claim);
            self.text = try messageOutcome(&self.buffer, target, &try self.answer.result());
            self.content = .ofBytes(self.text, false);
            content_domain.lookup(r, &self.content);
            return .metadata;
        }
        const claim = self.claim orelse return error.CorruptStore;
        const binding = self.answer.binding;
        if (binding.turn_id != claim.turn_id.get() or binding.parent_operation_id != claim.parent_operation_id.get()) return error.CorruptStore;
        if (ran == .metadata) {
            r.read(turn_domain.stopped_turn, .{ .turn_id = claim.turn_id.get(), .resolving_action_id = binding.action_id }, &self.stopped);
            return .effects;
        }
        try action_domain.queueLocalResolution(r, binding.bind(issuer.ref), claim.session, .{
            .code = if (self.answer.refusal == null) .succeeded else .failed,
            .content_id = try content_parts.Saving.saveBytes(r, &self.content, self.text, r.faults()),
            .sized = self.content.sized(),
            .shown = if (self.answer.refusal == .unknown_session) .call_line else .{ .outcome = .sent("Messaged ", target) },
        }, claim.background, .{ .outbox_id = self.answer.request_id, .stopped = self.stopped });
        return .done;
    }
};

const OutcomeFacts = struct {
    outcome_code: Bounded(outcome_code.max_bytes),
    outcome_content_id: ?u64,
    digest: ?[32]u8,
    byte_length: ?u64,
    outcome_report_code: ?Bounded(failure_report.max_part_bytes),
    outcome_report_message: ?Bounded(failure_report.max_stored_bytes),
    outcome_report_code_cut: bool,
    outcome_report_message_cut: bool,
    stopped: bool,
    confirmation: bool,
};

const outcome_columns = "t.outcome_code,t.outcome_content_id,c.digest,c.byte_length," ++ turn_domain.report_columns;
const ending_columns = outcome_columns ++ "," ++
    "EXISTS(SELECT 1 FROM command st WHERE st.selected_turn_id=t.turn_id) AS stopped," ++
    TurnOutcome.confirmsParentSql("t") ++ " AS confirmation ";

const ending_facts = rsql.Read(.{
    .sql = "SELECT " ++ ending_columns ++
        "FROM turn t JOIN session child ON child.session_ref=t.session_ref JOIN session_state child_state ON child_state.session_ref=child.session_ref " ++ content_domain.Field.join("c", "t.outcome_content_id") ++
        "WHERE t.turn_id=?1 AND child.session_ref=?2 AND child.birth_id=?3 AND t.outcome_code IS NOT NULL",
    .Args = struct { turn_id: u64, origin: Bounded(session_id.bytes), birth: u64 },
    .Row = OutcomeFacts,
    .cardinality = .optional,
});

const closing = rsql.Read(.{
    .sql = "SELECT s.birth_id,s.parent_ref,s.parent_seq,t.operation_id,t.outcome_at,m.admitted_at," ++ outcome_columns ++
        " FROM @rows(?1) k JOIN turn t ON t.turn_id=k.turn AND t.session_ref=k.session JOIN session s ON s.session_ref=k.session JOIN admission m ON m.session_ref=t.session_ref AND m.admission_id=t.first_admission_id " ++ content_domain.Field.join("c", "t.outcome_content_id") ++
        "WHERE t.outcome_code IS NOT NULL",
    .Args = rsql.RowListOf(struct { turn: u64, session: [session_id.bytes]u8 }, 1),
    .Row = struct {
        birth_id: rsql.Positive,
        parent_ref: ?Bounded(session_id.bytes),
        parent_seq: ?rsql.Positive,
        operation_id: rsql.Positive,
        outcome_at: rsql.Positive,
        admitted_at: rsql.Positive,
        outcome_code: Bounded(outcome_code.max_bytes),
        outcome_content_id: ?u64,
        digest: ?[32]u8,
        byte_length: ?u64,
        outcome_report_code: ?Bounded(failure_report.max_part_bytes),
        outcome_report_message: ?Bounded(failure_report.max_stored_bytes),
        outcome_report_code_cut: bool,
        outcome_report_message_cut: bool,
    },
    .cardinality = .one,
});

pub const FrozenResult = struct {
    origin: protocol.Birth,
    operation: u64,
    turn: u64,
    at: u64,
    since: u64,
    facts: OutcomeFacts,

    pub fn validate(self: *const FrozenResult) !void {
        if (!session_id.valid(&self.origin.ref) or !validId(self.origin.id) or !validId(self.turn) or !validId(self.operation) or !validId(self.at) or !validId(self.since)) return error.CorruptStore;
        const f = &self.facts;
        if (f.outcome_content_id) |id| if (!validId(id)) return error.CorruptStore;
        if ((f.digest == null) != (f.byte_length == null) or (f.digest != null and f.outcome_content_id == null)) return error.CorruptStore;
        const outcome = try TurnOutcome.decode(f.outcome_code.slice(), if (f.outcome_content_id) |id| @intCast(id) else null);
        if (f.confirmation and (!f.stopped or outcome != .cancelled)) return error.CorruptStore;
        _ = try outcome.decodeReport(&.{ .code = f.outcome_report_code, .message = f.outcome_report_message, .code_cut = f.outcome_report_code_cut, .message_cut = f.outcome_report_message_cut });
    }
};

pub const Publication = struct {
    pub const Read = closing;
    pub const Stop = rsql.Read(.{
        .sql = "SELECT max(parent_caused) AS parent FROM command @index(command_stop_turn) WHERE selected_turn_id=?1",
        .Args = struct { turn: u64 },
        .Row = struct { parent: ?bool },
        .cardinality = .one,
    });
    pair: protocol.Pair = undefined,
    buf: [2048]u8 = undefined,
    bytes: []const u8 = undefined,
    held: content_domain.Import = undefined,

    pub fn freeze(self: *Publication, sender: [session_id.bytes]u8, turn: u64, row: *const Read.Row, stop: Publication.Stop.Row) !bool {
        const parent = row.parent_ref orelse return false;
        var value: FrozenResult = .{ .origin = .{ .ref = sender, .id = row.birth_id.get() }, .turn = turn, .operation = row.operation_id.get(), .at = row.outcome_at.get(), .since = row.admitted_at.get(), .facts = undefined };
        inline for (comptime std.meta.fieldNames(OutcomeFacts)) |name| {
            if (@hasField(Read.Row, name)) @field(value.facts, name) = @field(row, name);
        }
        value.facts.stopped = stop.parent != null;
        value.facts.confirmation = (stop.parent orelse false) and (try TurnOutcome.decode(row.outcome_code.slice(), if (row.outcome_content_id) |id| @intCast(id) else null)) == .cancelled;
        try value.validate();
        var arena: std.heap.FixedBufferAllocator = .init(&self.buf);
        self.bytes = @import("frozen_creation.zig").encode(arena.allocator(), &value) catch return error.CorruptStore;
        self.held = .ofBytes(self.bytes, true);
        self.pair = .{ .from = value.origin, .to = .{ .ref = parent.bytes, .id = rsql.Positive.optional(row.parent_seq) orelse return error.CorruptStore } };
        return true;
    }
};

const record_ending = rsql.Write(.{
    .sql = "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,message_delivered,applied_at,outcome) VALUES(?1,?2,?3,'ending',?4,?5,1,@now,'applied')",
    .Args = struct { id: u64, target: []const u8, source: []const u8, turn: u64, position: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const input_update = "UPDATE session_inbox @index(session_inbox_source) SET message_delivered=1 WHERE target_ref=?1 AND kind='ending' AND source_id=?2 AND message_delivered=0";
const complete_ending = rsql.Write(.{
    .sql = input_update,
    .Args = struct { target: []const u8, turn: u64 },
    .expect = .{ .at_most = 1 },
});

const unavailable_answer_text = "[Rui: this agent's answer is unavailable.]";

const model_refusal_guidance = "\nRefresh model availability with list_models. Ask before changing the selected connection.";

fn endingText(buffer: []u8, ending: turn_ending.TurnEnding, report: ?[]const u8, model_unavailable: bool) []const u8 {
    return std.fmt.bufPrint(buffer, "[Rui: this agent's Turn ended without an answer: {s}.]{s}{s}{s}", .{
        @tagName(ending),
        if (report != null) "\n" else "",
        report orelse "",
        if (model_unavailable) model_refusal_guidance else "",
    }) catch unreachable;
}

pub fn nextDelivery(a: anytype, discovery: *peer.Discovery, address: ?peer.Address) !?peer.Envelope {
    return if (address) |pair| try discovery.nextOnPair(a, pair) else try discovery.next(a);
}

pub fn loadPayload(a: anytype, mail: *peer.Envelope) !void {
    switch (mail.row.kind) {
        .message => {
            const row = &mail.row;
            if (!row.origin_ref.eql(row.sender_ref.slice()) or row.origin_seq != row.sender_seq) return error.CorruptStore;
            mail.arguments = try action_domain.claimedArguments(a, .{ .action = row.cause_position.get(), .sender = row.origin_ref.slice(), .birth = row.origin_seq, .claim = row.outbox_id.get() });
            return;
        },
        .stop, .event, .owed, .create, .approval => return,
        .ending, .input => {},
    }
    var row: ending_facts.Row = undefined;
    var found: store_access.Found = .pending;
    a.readInto(ending_facts, .{ .turn_id = mail.row.cause_position.get(), .origin = mail.row.origin_ref, .birth = mail.row.origin_seq }, &row, &found);
    try a.run();
    if (found.get()) mail.ending = try endingPayload(&row);
}

pub fn endingPayload(row: *const ending_facts.Row) !peer.Ending {
    const outcome = try TurnOutcome.decode(row.outcome_code.slice(), if (row.outcome_content_id) |id| @intCast(id) else null);
    const information = message_admission.Information.fromCommand(row.confirmation);
    var payload: peer.Ending = .{ .wakes = information.wakes() };
    if (!payload.wakes) return payload;
    switch (try outcome.answer(row.byte_length, row.digest)) {
        .present => |answer| {
            payload.answer = .{ .length = answer.length, .digest = answer.digest };
            payload.content_id = answer.id;
        },
        .unavailable => try payload.text.set(unavailable_answer_text),
        .none => {
            const report = try outcome.decodeReport(&.{ .code = row.outcome_report_code, .message = row.outcome_report_message, .code_cut = row.outcome_report_code_cut, .message_cut = row.outcome_report_message_cut });
            var line: [outcome_code.max_report_bytes]u8 = undefined;
            var text: [96 + outcome_code.max_report_bytes + model_refusal_guidance.len]u8 = undefined;
            try payload.text.set(endingText(&text, outcome.ending(row.stopped), if (report.isEmpty()) null else report.joined(&line), @import("../../failure_class.zig").of(row.outcome_code.slice()) == .model));
        },
    }
    return payload;
}

const ResultAdmission = struct {
    message: content_domain.Import = undefined,
    skills: skills_domain.SavingBound = .{},

    fn prepare(self: *ResultAdmission, r: anytype, payload: *const peer.Ending) void {
        self.message = if (payload.answer) |answer| .{ .length = answer.length, .digest = answer.digest, .private = false } else .ofBytes(payload.text.slice(), false);
        content_domain.lookup(r, &self.message);
    }

    fn admit(t: *ResultAdmission, r: anytype, payload: *const peer.Ending, parent: *const target_session.Row, sender: []const u8, key: []const u8, captured: ?*const skills_domain.MessageCapture) !void {
        if (r.faults().content_import) return error.InjectedContentImportFailure;
        const content_id = if (payload.content_id) |id| try content_parts.Saving.saveRetained(&t.message, id, r.faults()) else try content_parts.Saving.saveBytes(r, &t.message, payload.text.slice(), r.faults());
        const digest = sentDigest("rui/core/child_ending/v1", &t.message.digest);
        const admission_id = try admitFromSession(r, sender, &parent.session, key, content_id, &digest, null, &.{ .accepted = true }, skillTotals(captured), t.message.sized());
        t.skills = .of(admission_id, &parent.session, boundOf(captured));
    }
};

const finish_input = rsql.Write(.{
    .sql = input_update ++ " AND position IS NOT NULL AND source_ref=?3",
    .Args = struct { target: []const u8, turn: u64, source: []const u8 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const dependency = rsql.Read(.{
    .sql = "SELECT EXISTS(SELECT 1 FROM action_operation a @index(action_operation_open) WHERE a.session_ref=?1 AND a.resolved_at=0 AND a.peer_outbox_id IS NOT NULL) AS claimed," ++
        "EXISTS(SELECT 1 FROM pending_child_result p WHERE p.delivered IS NULL AND p.target_ref=?1 AND p.target_birth=?2 AND p.source_ref=?3 AND p.source_birth=?4) AS earlier",
    .Args = struct { target: []const u8, birth: u64, source: []const u8, child: u64 },
    .Row = struct { claimed: bool, earlier: bool },
    .cardinality = .one,
});

const retain_result = rsql.Write(.{
    .sql = "INSERT INTO pending_child_result(target_ref,target_birth,source_ref,source_birth,turn_id,order_id,kind,frame_content_id,since) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)",
    .Args = struct { target: []const u8, birth: u64, source: []const u8, child: u64, turn: u64, id: u64, kind: protocol.Kind, content: u64, since: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const ReceiveResult = struct {
    draining: ?struct { turn: u64, since: u64 } = null,
    blocked_by: dependency.Row = .{ .claimed = false, .earlier = false },
    bytes: [2048]u8 = undefined,
    saved: FrozenResult = undefined,
    payload: peer.Ending = undefined,
    receiver: target_session.Result = null,
    admission: ResultAdmission = .{},
    key_buf: [idempotency_key.max_bytes]u8 = undefined,
    key: []const u8 = undefined,
    admitting: bool = false,

    pub fn stage(self: *ReceiveResult, r: anytype, address: *const protocol.Address, kind: protocol.Kind, handle: content_domain.Field.Present, ran: ?transport.Stage, captured: ?*const skills_domain.MessageCapture) !transport.Stage {
        const meta = handle.metadata;
        if (!meta.private or meta.form != 0 or meta.byte_length == 0 or meta.byte_length > self.bytes.len) return error.CorruptStore;
        const bytes = self.bytes[0..meta.byte_length];
        const target = &address.pair.to;
        if (ran == null) {
            try r.readRaw(handle.content_id, 0, bytes);
            return .payload;
        }
        if (ran == .payload) {
            if (!std.mem.eql(u8, &content_string.digest(bytes), &meta.digest)) return error.CorruptStore;
            self.saved = try @import("frozen_creation.zig").decode(r.declarationArena(), bytes, FrozenResult);
            if (kind != .event and !address.pair.from.eql(self.saved.origin)) return error.CorruptStore;
            self.payload = try endingPayload(&self.saved.facts);
            if (self.draining) |held| {
                if (!self.payload.wakes or held.turn != self.saved.turn or held.since != self.saved.since) return error.CorruptStore;
            } else if (self.payload.wakes and kind != .event) {
                r.read(dependency, .{ .target = &target.ref, .birth = target.id, .source = &self.saved.origin.ref, .child = self.saved.origin.id }, &self.blocked_by);
            }
            r.read(target_session, .{ .session = &target.ref, .birth = target.id }, &self.receiver);
            if (self.payload.wakes and kind != .event) {
                self.key = try std.fmt.bufPrint(&self.key_buf, idempotency_key.reserved_prefix ++ "result/{d}/{d}", .{ target.id, address.id });
                self.admission.prepare(r, &self.payload);
            }
            return .effects;
        }
        if (self.admitting) {
            if (!try self.admission.skills.save(r, r.faults())) return .effects;
        } else {
            const parent = if (self.receiver) |*row| row else return error.CorruptStore;
            const wakes = self.payload.wakes and kind != .event;
            if (wakes and self.payload.answer != null and self.admission.message.found == null) {
                self.payload = .{ .wakes = true };
                try self.payload.text.set(unavailable_answer_text);
                self.admission.prepare(r, &self.payload);
                return .effects;
            }
            if (wakes and (self.blocked_by.earlier or (parent.archive_state == .archiving and self.blocked_by.claimed))) {
                r.write(retain_result, .{ .target = &target.ref, .birth = target.id, .source = &self.saved.origin.ref, .child = self.saved.origin.id, .turn = self.saved.turn, .id = address.id, .kind = kind, .content = handle.content_id, .since = self.saved.since });
                r.obligationsChanged(parent.session);
                return .done;
            }
            if (wakes) switch (reachTarget(&target.ref, self.key, parent)) {
                .refuse => |code| return switch (code) {
                    .session_archiving, .session_importing => .blocked,
                    .invalid_session_reference, .unknown_session => error.CorruptStore,
                },
                .restore_and_admit => archive_membership.restore(r, parent.session),
                .admit => {},
            };
            const origin = &self.saved.origin.ref;
            if (kind == .input) {
                r.write(finish_input, .{ .target = &target.ref, .turn = self.saved.turn, .source = origin });
            } else {
                const position = try (try r.positions(parent.session)).take(1);
                try @import("mail_activity.zig").positionMail(r, &target.ref, position, .ending, origin, self.saved.turn, handle.content_id);
            }
            if (wakes) {
                try self.admission.admit(r, &self.payload, parent, origin, self.key, captured);
                self.admitting = true;
            }
        }
        return if (self.admission.skills.lookupNext(r)) .effects else .done;
    }
};

pub const DeliverChildEnding = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .skill = .{.paged} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const DeliverChildEnding) transition.Owner {
        return transition.ownerOf(t.input.mail.target());
    }
    pub const begin: ?rounds.At = .skill;
    pub const Input = struct { mail: *const peer.Envelope, captured: ?*const skills_domain.MessageCapture };
    pub const Result = peer.Receipt;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{SetCountMiss};
    pub const Declined = error{};

    input: Input,
    receipt: DeliveryFacts = .{},
    receiver: target_session.Result = null,
    admission: ResultAdmission = .{},

    pub fn step(t: *DeliverChildEnding, r: *transition.Round(DeliverChildEnding), ran: ?rounds.At) !transition.Next(DeliverChildEnding) {
        const mail = t.input.mail;
        const at = ran orelse {
            t.receipt.read(r, mail);
            if (mail.row.kind == .owed) return .{ .round = .facts };
            readTarget(r, mail.target(), &t.receiver);
            if (mail.wakingEnding()) |payload| {
                t.admission.prepare(r, payload);
            }
            return .{ .round = .facts };
        };
        switch (at) {
            .facts => {
                if (try t.receipt.verdict(mail)) |reply| return .{ .done = reply };
                if (mail.row.kind == .owed) {
                    try t.receipt.target.applyOwed(r, &mail.row);
                    if (r.faults().before_commit) return error.InjectedCommitFailure;
                    return .commit;
                }
                const parent = if (t.receiver) |*row| row else return .{ .done = .gone };
                if (mail.wakingEnding() != null) switch (reachTarget(mail.target(), mail.local_key.slice(), parent)) {
                    .refuse => |code| switch (code) {
                        .session_archiving, .session_importing => return .{ .done = .deferred },
                        .invalid_session_reference, .unknown_session => return .{ .done = .gone },
                    },
                    .restore_and_admit => archive_membership.restore(r, parent.session),
                    .admit => {},
                };
                const turn = mail.row.cause_position.get();
                try DeliveryFacts.queueReceipt(r, mail);
                r.obligationsChanged(parent.session);
                if (mail.row.kind == .input) {
                    r.write(complete_ending, .{ .target = mail.target(), .turn = turn });
                } else {
                    const position = try (try r.positions(parent.session)).take(1);
                    r.write(record_ending, .{ .id = try r.identity(.inbox_id), .target = mail.target(), .source = mail.row.origin_ref.slice(), .turn = turn, .position = position });
                    try peer.publish(r, mail.target(), turn, mail);
                }
                if (mail.wakingEnding()) |payload| try t.admission.admit(r, payload, parent, mail.row.origin_ref.slice(), mail.local_key.slice(), t.input.captured);
            },
            .skill => if (!try t.admission.skills.save(r, r.faults())) return .{ .round = .skill },
        }
        if (t.admission.skills.lookupNext(r)) return .{ .round = .skill };
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    pub fn committed(_: *const DeliverChildEnding) Result {
        return .applied;
    }
};

pub const AgentStart = enum {
    started,
    failed,
    stopped,
};

pub const model_connection_choice = rsql.Read(.{
    .sql = "SELECT provider FROM session_model_choice WHERE session_ref=?1 AND model=?2",
    .Args = struct { session: []const u8, model: []const u8 },
    .Row = struct { provider: connection.Name },
    .cardinality = .optional,
});
const current_model_connection_matches = rsql.Read(.{
    .sql = "SELECT provider=?3 AS matches FROM session_model_choice WHERE session_ref=?1 AND model=?2",
    .Args = struct { session: []const u8, model: []const u8, provider: []const u8 },
    .Row = struct { matches: bool },
    .cardinality = .optional,
});
const update_model_connection_choice = rsql.Write(.{
    .sql = "UPDATE session_model_choice SET provider=?3 WHERE session_ref=@session(?1) AND model=?2",
    .Args = struct { session: rsql.SessionHead, model: []const u8, provider: []const u8 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});
const insert_model_connection_choice = rsql.Write(.{
    .sql = "INSERT INTO session_model_choice(session_ref,model,provider) VALUES(@session(?1),?2,?3)",
    .Args = struct { session: rsql.SessionHead, model: []const u8, provider: []const u8 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const ModelConnectionChoice = struct {
    model: []const u8,
    connection: []const u8,

    pub const Previous = current_model_connection_matches.Result;

    pub fn read(choice: ModelConnectionChoice, r: anytype, session: []const u8, previous: *Previous) void {
        r.read(current_model_connection_matches, .{ .session = session, .model = choice.model, .provider = choice.connection }, previous);
    }

    pub fn apply(choice: ModelConnectionChoice, r: anytype, session: rsql.SessionHead, previous: Previous) void {
        if (previous) |saved| {
            if (!saved.matches) r.write(update_model_connection_choice, .{ .session = session, .model = choice.model, .provider = choice.connection });
        } else {
            r.write(insert_model_connection_choice, .{ .session = session, .model = choice.model, .provider = choice.connection });
        }
    }
};

pub fn startedText(buffer: []u8, child: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "Started {s}.", .{child}) catch unreachable;
}

const start_agent_format = "rui.core/start_agent/{d}";
const start_agent_key_size = std.fmt.count(start_agent_format, .{@as(u64, std.math.maxInt(u64))});

pub fn startAgentKey(buffer: []u8, action_id: u64) []const u8 {
    return std.fmt.bufPrint(buffer, start_agent_format, .{action_id}) catch unreachable;
}

pub fn startAgentDigest(digest: *const [32]u8) [32]u8 {
    return sentDigest("rui/core/start_agent/v1", digest);
}

fn admitAgentTask(
    a: anytype,
    sender: []const u8,
    applied: *const configuration_domain.Applied,
    key: []const u8,
    content_id: u64,
    digest: *const [32]u8,
    answer: *StoredAnswer,
    skills: sourced_input.Skills,
    sized: Sized,
) !u64 {
    answer.* = .{ .accepted = true, .revision = applied.revision, .created = true };
    return try admitFromSession(a, sender, &applied.head, key, content_id, digest, applied, answer, skills, sized);
}

pub const CreateDiscovery = struct {
    pending: ?creation_domain.Pending,
    receipt: saved_command.Result,
    candidate: [session_id.bytes]u8,

    pub fn read(a: anytype, io: std.Io, inquiry: creation_domain.Inquiry) !CreateDiscovery {
        var result: CreateDiscovery = undefined;
        lookupCommand(a, inquiry.command_key, &result.receipt);
        result.pending = try creation_domain.discover(a, io, inquiry, &result.candidate);
        return result;
    }
};

const CreateResult = enum { applied, replayed, aborted, infrastructure_failure };

pub const CreateIdentity = struct {
    key: creation_domain.Key,
    command: creation_domain.Command,

    fn kind(id: *const CreateIdentity) cli_value.CommandKind {
        return if (id.command.source == .configure) .configure else .message;
    }

    pub fn mailKey(mail: *const peer.Envelope) !creation_domain.Key {
        const address = mail.address();
        if (mail.row.kind != .create or !session_id.valid(address.sender.slice()) or !session_id.valid(address.target.slice()) or
            !mail.row.origin_ref.eql(address.sender.slice()) or mail.row.origin_seq != address.sender_seq or
            mail.row.since != null) return error.CorruptStore;
        return .{
            .sender = .{ .ref = address.sender.bytes, .seq = address.sender_seq },
            .target = .{ .ref = address.target.bytes, .seq = address.target_seq },
            .outbox_id = address.id,
        };
    }

    pub fn checkCause(id: *const CreateIdentity, cause: u64) !void {
        const c = &id.command;
        try creation_domain.checkBinding(c);
        if (cause != (c.action_id orelse id.key.target.seq)) return error.CorruptStore;
        if (c.action_id) |action| {
            var buffer: [idempotency_key.max_bytes]u8 = undefined;
            if (!c.command_key.eql(startAgentKey(&buffer, action))) return error.CorruptStore;
        }
    }

    fn probe(id: *const CreateIdentity, a: anytype) !?CreateResult {
        var proof: CreateProof = .{};
        var collision: creation_domain.sequence_collision.Row = undefined;
        lookupCommand(a, id.command.command_key.slice(), &proof.saved);
        creation_domain.readOccupied(a, &id.key, &id.command, &proof.child);
        a.read(creation_domain.sequence_collision, .{ .seq = id.key.target.seq, .target = id.key.child() }, &collision);
        try a.run();
        if (collision.taken) return error.CorruptStore;
        return proof.receipt(id);
    }

    pub fn hasReceipt(id: *const CreateIdentity, a: anytype) !bool {
        return try id.probe(a) != null;
    }
};

const CreateProof = struct {
    saved: saved_command.Result = null,
    child: creation_domain.Occupied = undefined,

    fn receipt(proof: *const CreateProof, id: *const CreateIdentity) !?CreateResult {
        const c = &id.command;
        switch (try classify(enum { aborted }, &proof.saved, id.kind(), id.key.child(), &c.input_digest)) {
            .accepted => |saved| {
                if (!saved.created or saved.revision != 1 or saved.code.len != 0 or !proof.child.installed or
                    proof.child.task != c.task_content_id) return error.CorruptStore;
                if (id.kind() == .message and (c.task_content_id == null or
                    rsql.Positive.optional(proof.saved.?.primary_content_id) != c.task_content_id)) return error.CorruptStore;
                return .replayed;
            },
            .rejected => {
                const saved = &proof.saved.?;
                if (proof.child.taken or saved.created or saved.revision != 0 or saved.primary_content_id != null) return error.CorruptStore;
                return .aborted;
            },
            .conflict => return error.CorruptStore,
            .fresh => return if (proof.child.taken) error.CorruptStore else null,
        }
    }
};

pub const ReceiveCreate = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .receipt = .{.always}, .publication = .{.branch}, .install = .{.paged} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .receipt;
    pub const Input = struct {
        identity: *const CreateIdentity,
        operation: union(enum) { abort, replay, install: creation_domain.Frozen },
    };
    pub const Result = CreateResult;
    pub const Ordinary = store_core.Ordinary.none;

    pub fn owner(t: *const ReceiveCreate) transition.Owner {
        return .{ .session = t.input.identity.key.child().* };
    }
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    work: union { proof: CreateProof, install: FrozenInstall, abort: StoredAnswer } = .{ .proof = .{} },
    publication: configuration_domain.Publication = undefined,

    pub fn step(t: *ReceiveCreate, r: *transition.Round(ReceiveCreate), ran: ?rounds.At) !transition.Next(ReceiveCreate) {
        const id = t.input.identity;
        const command_key = id.command.command_key.slice();
        if (ran == null) {
            r.resetDeclarations();
            r.read(target_command, .{ .key = command_key, .target = id.key.child() }, &t.work.proof.saved);
            creation_domain.readOccupied(r, &id.key, &id.command, &t.work.proof.child);
            return .{ .round = .receipt };
        }
        if (ran == .receipt) {
            if (try t.work.proof.receipt(id)) |result| return .{ .done = result };
        }
        switch (t.input.operation) {
            .replay => return error.CorruptStore,
            .abort => {
                t.work = .{ .abort = .{ .accepted = false, .code = try .from("aborted") } };
                try queueCommand(r, command_key, id.kind(), id.key.child(), &id.command.input_digest, null, null, &t.work.abort, .{});
            },
            .install => |*payload| {
                if (ran == .receipt) {
                    try t.publication.allocate(r, 1);
                    return .{ .round = .publication };
                }
                if (ran == .publication) {
                    t.work = .{ .install = try .start(r, payload.request, try t.publication.at(0)) };
                    if (payload.task != null) return .{ .round = .install };
                }
                if (try t.work.install.next(r, payload.request, payload.task)) return .{ .round = .install };
            },
        }
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    pub fn committed(t: *const ReceiveCreate) Result {
        return if (t.input.operation == .abort) .aborted else .applied;
    }
};

pub const FrozenInstall = struct {
    applied: *const configuration_domain.Applied,
    admission: ?u64 = null,
    answer: StoredAnswer = undefined,
    cursor: usize = 0,
    position: u64 = 0,

    pub fn start(r: anytype, request: *const creation_domain.Request, sequence: configuration_domain.CreatedSeq) !FrozenInstall {
        const arena = r.declarationArena();
        const frozen = configuration_domain.Creation.of(request);
        const applied = try arena.create(configuration_domain.Applied);
        applied.* = .{
            .head = try frozen.install(r, sequence),
            .session = try .from(&frozen.birth.ref),
            .revision = request.settings.revision,
            .codec = request.settings.codec,
            .instructions_id = if (request.supplied_instructions) @intCast(request.settings.instructions_id.?) else null,
            .output_schema_id = if (request.settings.output_schema_id) |id| @intCast(id) else null,
            .instructions_updated = true,
            .beside = &request.settings,
        };
        return .{ .applied = applied };
    }

    pub fn next(self: *FrozenInstall, r: anytype, request: *const creation_domain.Request, saved: ?content_parts.Saved) !bool {
        const admission = self.admission orelse {
            self.admission = try self.admit(r, request, saved);
            return self.admission != null;
        };
        if (self.cursor == request.captures.len) return false;
        const end = @min(request.captures.len, self.cursor + @import("../pass_plan.zig").capacity(.write));
        for (request.captures[self.cursor..end]) |capture| switch (capture.kind) {
            .skill => {
                self.position += 1;
                skills_domain.insertBound(r, self.applied.head, admission, self.position, capture.name_or_directory, capture.content_id);
            },
            .agents_md => try @import("agents_md.zig").insert(r, self.applied.head, capture.name_or_directory, capture.content_id, capture.bytes),
        };
        self.cursor = end;
        return true;
    }

    fn admit(self: *FrozenInstall, r: anytype, request: *const creation_domain.Request, saved: ?content_parts.Saved) !?u64 {
        const applied = self.applied;
        const answer = &self.answer;
        const key = request.command_key.slice();
        const digest = &request.input_digest;
        answer.* = .{ .accepted = true, .created = true, .revision = applied.revision };
        const task = saved orelse {
            try configuration_domain.queueConfiguredCommand(r, applied, key, .configure, digest, applied.instructions_id, applied.output_schema_id, answer);
            return null;
        };
        var totals: sourced_input.Skills = .{ .count = 0, .bytes = 0 };
        for (request.captures) |capture| if (capture.kind == .skill) {
            totals.count += 1;
            totals.bytes += capture.bytes;
        };
        return if (request.action) |action| agent: {
            var buffer: [idempotency_key.max_bytes]u8 = undefined;
            if (!request.command_key.eql(startAgentKey(&buffer, action.action_id)) or task.reference != .bytes or
                !std.mem.eql(u8, digest, &startAgentDigest(&task.reference.bytes.digest))) return error.CorruptStore;
            break :agent try admitAgentTask(r, &request.key.sender.ref, applied, key, task.content_id, digest, answer, totals, task.sized());
        } else try admitPerson(r, &applied.head, key, task.content_id, digest, applied, answer, totals, task.sized());
    }
};

pub const StartAgent = struct {
    pub const pass: transition.Pass = .wide;
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{
        .facts = .{.always},
        .lane = .{.branch},
        .declaration_host = .{.branch},
        .model = .{.branch},
        .saved_tools = .{.branch},
        .saved_loaded = .{.branch},
        .loaded_source = .{.branch},
        .loaded = .{.branch},
        .payload = .{.paged},
        .app_set = .{.branch},
        .app_texts = .{.paged},
        .app_records = .{.branch},
        .creation = .{.paged},
        .catalog = .{.paged},
        .publication = .{.branch},
        .outcome = .{.always},
        .task = .{.paged},
        .skill = .{.paged},
        .result = .{.paged},
        .post = .{.paged},
    });
    pub const round_budget = 3;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const StartAgent) transition.Owner {
        return .{ .session = t.input.binding.session };
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct {
        plan: ?*CreatePlan = null,
        io: std.Io,
        served: *const provider_route.Served,
        tools: *const store_core.HostTools,
        binding: action_domain.ActionAttemptBinding,
        caller: []const u8,
        task: []const u8,
        attached: bool,
        configuration: *content_custody.Configuration,
        committed: ?MessageCommitted,
        initial_skills: ?*const skills_domain.Initial,
        captured: ?*const skills_domain.MessageCapture,
        choice: ?ModelConnectionChoice,
        result_buffer: *[tool_defs.HostToolSet.max_refusal_message_bytes]u8,
    };
    pub const Result = ?AgentStart;
    pub const Ordinary = store_core.Ordinary.agent_start;
    pub const Guards = store_core.Ordinary.agent_start;
    pub const Declined = error{};

    input: Input,
    key_buffer: [start_agent_key_size]u8 = undefined,
    key: []const u8 = &.{},
    facts: action_domain.core_facts.Result = undefined,
    previous_choice: ModelConnectionChoice.Previous = null,
    creation: *configuration_domain.ConfigurationReads = undefined,
    result: []const u8 = &.{},
    applied: ?*const configuration_domain.Applied = null,
    message: content_domain.Import = undefined,
    outcome: content_domain.Import = undefined,
    rows: content_domain.Pair = .{ .first = null, .second = null },
    answer: StoredAnswer = undefined,
    later: union {
        taken: saved_command.Result,
        saved: tool_set.SavedSelection,
        skills: skills_domain.SavingBound,
    } = undefined,
    admission_id: u64 = 0,

    fn post(t: *StartAgent, r: *transition.Round(StartAgent)) !transition.Next(StartAgent) {
        const plan = t.input.plan.?;
        if (!try plan.post(r)) return .{ .round = .post };
        try action_domain.claimPeerAction(r, t.input.binding, t.facts.?.session, plan.posted.?.id);
        return .commit;
    }

    pub fn step(t: *StartAgent, r: *transition.Round(StartAgent), ran: ?rounds.At) !transition.Next(StartAgent) {
        const at = ran orelse return t.start(r);
        switch (at) {
            .facts => return t.decide(r),
            .lane, .declaration_host, .model, .saved_tools, .saved_loaded, .loaded_source, .loaded => return t.validate(r, switch (at) {
                inline .lane, .declaration_host, .model, .saved_tools, .saved_loaded, .loaded_source, .loaded => |tag| @field(configuration_domain.ValidationRound, @tagName(tag)),
                else => unreachable,
            }),
            .payload => return t.apply(r, .payload),
            .app_set => return t.apply(r, .app_set),
            .app_texts => return t.apply(r, .app_texts),
            .app_records => return t.apply(r, .app_records),
            .creation => return t.apply(r, .creation),
            .catalog => return t.apply(r, .catalog),
            .publication => return t.apply(r, .publication),
            .outcome, .task => return t.settle(r),
            .result => return t.resolve(r),
            .skill => return t.saveSkill(r),
            .post => return t.post(r),
        }
    }

    noinline fn start(t: *StartAgent, r: *transition.Round(StartAgent)) !transition.Next(StartAgent) {
        r.resetDeclarations();
        const binding = &t.input.binding;
        const configuration = t.input.configuration;
        t.key = startAgentKey(&t.key_buffer, binding.action_id);
        const names: action_domain.CoreNames = .of();
        r.read(action_domain.core_facts, names.call(binding), &t.facts);
        if (t.input.choice) |choice| if (t.input.plan == null) choice.read(r, t.input.caller, &t.previous_choice);
        t.later = .{ .taken = undefined };

        configuration.parent.state = .value;
        try configuration.parent.value.set(t.input.caller);
        if (t.input.plan) |plan| {
            try plan.prepare(configuration);
            t.later.taken = null;
        } else lookupCommand(r, t.key, &t.later.taken);
        t.creation = &r.configuring().reads;
        try configuration_domain.prepareConfiguration(r, "", configuration, t.creation, t.input.tools, t.input.plan != null);
        return .{ .round = .facts };
    }

    noinline fn decide(t: *StartAgent, r: *transition.Round(StartAgent)) !transition.Next(StartAgent) {
        const found = if (t.facts) |*row| row else return error.StaleActionAttemptBinding;
        if (!std.mem.eql(u8, &found.session.ref, t.input.caller)) return error.CorruptStore;
        if (t.input.plan != null and found.tool != .start_agent) return error.StaleActionAttemptBinding;
        if (found.stopped) return .{ .done = .stopped };
        const creation = t.creation;
        if (!creation.parent_found.get()) return error.CorruptStore;
        const configuration = t.input.configuration;
        const buffer = t.input.result_buffer;
        if (t.later.taken != null) return t.fail(r, "Rui could not start the agent: its command key is already taken. Nothing was started.");
        if (try configuration_domain.inheritParent(t.parentCreation(), configuration, creation)) |code| return t.fail(r, try t.refusalText(code));
        if (creation.connectionRefusal(t.input.served, configuration)) |refusal| {
            const diagnostic = switch (refusal) {
                .unknown => |name| try std.fmt.bufPrint(buffer, "Rui could not start the agent: connection '{s}' is not configured on this Host. Nothing was started.", .{name.slice()}),
                .unavailable => |name| try std.fmt.bufPrint(buffer, "Rui could not start the agent: connection '{s}' is configured but unavailable on this Host. Nothing was started.", .{name.slice()}),
            };
            return t.fail(r, diagnostic);
        }
        if (t.input.captured) |value| if (value.* == .failed)
            return t.fail(r, std.fmt.bufPrint(buffer, "{s} Nothing was started.", .{@import("../../excerpt.zig").bytePrefix(value.failed.skill.bytes, 150)}) catch unreachable);
        t.later = .{ .saved = undefined };
        return t.validate(r, null);
    }

    fn refusalText(t: *StartAgent, code: anytype) ![]const u8 {
        const buffer = t.input.result_buffer;
        var writer = std.Io.Writer.fixed(buffer);
        if (t.creation.missingTool(code)) |detail| {
            try detail.write(&writer);
        } else if (t.creation.parent_failure) |failure| {
            return failure.text(buffer, "started");
        } else {
            try writer.writeAll("Rui could not start the agent");
            if (t.creation.missing) |missing| {
                try writer.writeAll(": its spec is missing ");
                try missing.writeJson(&writer);
            }
        }
        try writer.print(" ({s}). Nothing was started.", .{@tagName(code)});
        return writer.buffered();
    }

    fn parentCreation(t: *const StartAgent) configuration_domain.ParentCreation {
        return if (t.input.attached) .attached_agent else .standalone_agent;
    }

    fn request(t: *StartAgent, r: *transition.Round(StartAgent)) configuration_domain.Request {
        return .{
            .declarations = r.declarationArena(),
            .io = t.input.io,
            .tools = t.input.tools,
            .served = t.input.served,
            .session = "",
            .configuration = t.input.configuration,
            .initial_skills = t.input.initial_skills,
            .saved = &t.later.saved,
            .reserved_ref = if (t.input.plan) |plan| plan.selected.candidate else null,
            .app_offer = if (t.input.plan) |plan| plan.offer else null,
            .parent_creation = t.parentCreation(),
        };
    }

    noinline fn validate(t: *StartAgent, r: *transition.Round(StartAgent), ran: ?configuration_domain.ValidationRound) !transition.Next(StartAgent) {
        return switch (try configuration_domain.validateStep(r, &t.request(r), t.creation, ran)) {
            .round => |round| .{ .round = switch (round) {
                inline else => |tag| @field(rounds.At, @tagName(tag)),
            } },
            .rejected => |code| t.fail(r, try t.refusalText(code)),
            .ready => t.apply(r, null),
        };
    }

    noinline fn apply(t: *StartAgent, r: *transition.Round(StartAgent), ran: ?configuration_domain.ApplyRound) !transition.Next(StartAgent) {
        const applied = switch (try configuration_domain.applyStep(r, &t.request(r), r.faults(), t.creation, ran)) {
            .round => |round| return .{ .round = switch (round) {
                inline else => |tag| @field(rounds.At, @tagName(tag)),
            } },
            .accepted => |value| value,
            .frozen => |value| {
                t.input.plan.?.frozen = value;
                t.message = .ofBytes(t.input.task, false);
                content_domain.lookup(r, &t.message);
                return .{ .round = .outcome };
            },
        };
        t.applied = applied;
        if (t.input.choice) |choice| choice.apply(r, t.facts.?.session, t.previous_choice);
        t.result = startedText(t.input.result_buffer, applied.session.slice());
        t.message = .ofBytes(t.input.task, false);
        t.outcome = .ofBytes(t.result, false);
        content_domain.lookupPair(r, &t.message, &t.outcome, &t.rows);
        return .{ .round = .outcome };
    }

    fn fail(t: *StartAgent, r: *transition.Round(StartAgent), result: []const u8) transition.Next(StartAgent) {
        t.result = result;
        t.outcome = .ofBytes(result, false);
        content_domain.lookup(r, &t.outcome);
        return .{ .round = .outcome };
    }

    noinline fn settle(t: *StartAgent, r: *transition.Round(StartAgent)) !transition.Next(StartAgent) {
        if (t.input.plan) |plan| if (plan.frozen != null) {
            if (r.faults().content_import) return error.InjectedContentImportFailure;
            plan.task_id = try content_domain.ContentCopy.saveBytes(r, &t.message, t.input.task) orelse return .{ .round = .task };
            plan.payload = .{ .importing = try .init(r.declarationArena(), boundOf(t.input.captured)) };
            return t.saveSkills(r);
        };
        const applied = t.applied orelse {
            if (r.faults().content_import) return error.InjectedContentImportFailure;
            return t.resolve(r);
        };
        if (t.message.found == null) content_domain.foundPair(&t.rows, &t.message, &t.outcome);
        if (r.faults().content_import) return error.InjectedContentImportFailure;
        const task = t.input.task;
        const text_id = try content_domain.ContentCopy.saveBytes(r, &t.message, task) orelse return .{ .round = .task };
        const digest = startAgentDigest(&content_string.digest(task));
        t.admission_id = try admitAgentTask(r, &t.facts.?.session.ref, applied, t.key, text_id, &digest, &t.answer, skillTotals(t.input.captured), t.message.sized());
        t.later = .{ .skills = .of(t.admission_id, &applied.head, boundOf(t.input.captured)) };
        return t.saveSkills(r);
    }

    noinline fn saveSkill(t: *StartAgent, r: *transition.Round(StartAgent)) !transition.Next(StartAgent) {
        const saved = if (t.input.plan) |plan| try plan.payload.importing.save(r, r.faults()) else try t.later.skills.save(r, r.faults());
        if (!saved) return .{ .round = .skill };
        return t.saveSkills(r);
    }

    fn saveSkills(t: *StartAgent, r: *transition.Round(StartAgent)) !transition.Next(StartAgent) {
        if (t.input.plan) |plan| {
            if (plan.payload.importing.lookupNext(r)) return .{ .round = .skill };
            const binding = t.input.binding;
            try plan.publish(r, t.creation, t.key, startAgentDigest(&t.message.digest), if (t.input.attached) .attached_agent else .standalone_agent, .{
                .action_id = binding.action_id,
                .parent_operation_id = binding.parent_operation_id,
                .turn_id = binding.turn_id,
                .choice = if (t.input.choice) |choice| .{ .model = try .from(choice.model), .connection = connection.Name.parse(choice.connection) orelse return error.CorruptStore } else null,
            });
            return t.post(r);
        }
        if (t.later.skills.lookupNext(r)) return .{ .round = .skill };
        return t.resolve(r);
    }

    fn resolve(t: *StartAgent, r: *transition.Round(StartAgent)) !transition.Next(StartAgent) {
        const outcome_id = try content_domain.ContentCopy.saveBytes(r, &t.outcome, t.result) orelse return .{ .round = .result };
        const result: action_domain.LocalResult = if (t.applied != null) .{
            .code = .succeeded,
            .content_id = outcome_id,
            .sized = t.outcome.sized(),
            .shown = t.shown(),
        } else .refused(outcome_id, t.outcome.sized());
        try action_domain.queueLocalResolution(r, t.input.binding, t.facts.?.session, result, t.facts.?.background, null);
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    fn shown(t: *const StartAgent) action_domain.Shown {
        const applied = t.applied orelse return .call_line;
        return .{ .outcome = .sent("Started ", applied.session.slice()) };
    }

    pub fn announced(t: *const StartAgent) ?store_core.Announcement {
        if (t.admission_id == 0) return null;
        const callback = t.input.committed orelse return null;
        return .{ .message = .{ .callback = callback, .admission = .{
            .session = &t.applied.?.head.ref,
            .admission_id = t.admission_id,
            .from_peer = true,
        } } };
    }

    pub fn committed(t: *const StartAgent) Result {
        if (t.input.plan) |plan| if (plan.posted != null) return null;
        return if (t.applied != null) .started else .failed;
    }
};

pub const Configure = struct {
    pub const path: transition.Path = .edge;
    pub const pass: transition.Pass = .wide;
    pub const rounds = transition.rounds(.{
        .facts = .{.always},
        .lane = .{.branch},
        .declaration_host = .{.branch},
        .model = .{.branch},
        .saved_tools = .{.branch},
        .saved_loaded = .{.branch},
        .loaded_source = .{.branch},
        .loaded = .{.branch},
        .payload = .{.paged},
        .app_set = .{.branch},
        .app_texts = .{.paged},
        .app_records = .{.branch},
        .creation = .{.paged},
        .catalog = .{.paged},
        .publication = .{.branch},
        .skills = .{.branch},
        .skills_window = .{.raw},
        .skills_append = .{.paged},
        .capture = .{.paged},
        .outcome = .{.paged},
        .failure = .{.paged},
        .post = .{.paged},
        .receipt = .{.branch},
    });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const Configure) transition.Owner {
        if (t.input.plan) |plan| return transition.ownerOf(&plan.selected.sender.ref);
        return transition.ownerOf(t.input.command.session.slice());
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct {
        plan: ?*CreatePlan = null,
        io: std.Io,
        served: *const provider_route.Served,
        tools: *const store_core.HostTools,
        command: *const content_custody.ConfigureCommand,
        preset: ?*const configuration_domain.PresetDecision,
        initial_skills: ?*const skills_domain.Initial,
        reload_capture: ?*const skills_domain.Capture,
        allocator: std.mem.Allocator,
        committed: ?Store.CreationCommitted,
        reply: *configuration_domain.ConfigureReply,
        receipt: ?*command_reply.CreationConfiguration,
        import_step: ?*const history_import_domain.Step = null,
    };
    pub const Result = void;
    pub const Ordinary = error{OutOfMemory};
    pub const Guards = error{SessionUpdateFailed};
    pub const Declined = error{};

    input: Input,
    reads: *configuration_domain.ConfigurationReads = undefined,
    state: *ConfigureState = undefined,
    target: target_session.Result = null,
    import_next: history_import_domain.Step.Next = .{ .fits = false },
    applied: ?*const configuration_domain.Applied = null,
    receipt_found: store_access.Found = .missing,
    rejection: ?configuration_admission.Rejection = null,
    reloaded: ?skills_domain.Result = null,
    outcome: content_domain.Import = undefined,
    memory: ?std.heap.ArenaAllocator = null,
    parent_text: [256]u8 = undefined,
    later: union {
        replay: creation_receipt_read.Row,
        saved: tool_set.SavedSelection,
        failure: skills_domain.ImportingFailure,
        reload: skills_domain.Reloading,
    } = undefined,

    fn post(t: *Configure, r: *transition.Round(Configure)) !transition.Next(Configure) {
        const plan = t.input.plan.?;
        if (!try plan.post(r)) return .{ .round = .post };
        return .commit;
    }

    pub fn step(t: *Configure, r: *transition.Round(Configure), ran: ?rounds.At) !transition.Next(Configure) {
        const at = ran orelse return t.start(r);
        switch (at) {
            .facts => return t.decide(r),
            .receipt => {
                if (t.state.saved.?.created and !t.receipt_found.get()) return error.CorruptStore;
                return t.finishReplay();
            },
            .lane, .declaration_host, .model, .saved_tools, .saved_loaded, .loaded_source, .loaded => return t.validate(r, switch (at) {
                inline .lane, .declaration_host, .model, .saved_tools, .saved_loaded, .loaded_source, .loaded => |tag| @field(configuration_domain.ValidationRound, @tagName(tag)),
                else => unreachable,
            }),
            .payload => return t.apply(r, .payload),
            .app_set => return t.apply(r, .app_set),
            .app_texts => return t.apply(r, .app_texts),
            .app_records => return t.apply(r, .app_records),
            .creation => return t.apply(r, .creation),
            .catalog => return t.apply(r, .catalog),
            .publication => return t.apply(r, .publication),
            .skills => return t.reload(r, .latest),
            .skills_window => return t.reload(r, .window),
            .skills_append => return t.reload(r, .append),
            .capture => return t.reload(r, .capture),
            .outcome => return t.settleReload(r),
            .post => return t.post(r),
            .failure => return t.rejectDiagnosed(r),
        }
    }

    noinline fn start(t: *Configure, r: *transition.Round(Configure)) !transition.Next(Configure) {
        r.resetDeclarations();
        const command = t.input.command;
        const scratch = r.configuring();
        scratch.command = .{ .configure = undefined };
        t.reads = &scratch.reads;
        t.state = &scratch.command.configure;
        if (t.input.plan) |plan| {
            try plan.prepare(&command.configuration);
            t.state.saved = null;
        } else try lookupMutation(r, command.key.slice(), &t.state.saved);
        try configuration_domain.prepareConfiguration(r, command.session.slice(), &command.configuration, t.reads, t.input.tools, t.input.plan != null);
        if (command.session.len != 0) {
            readTarget(r, command.session.slice(), &t.target);
            if (t.input.import_step) |own| own.queueNext(r, command.session.slice(), &t.import_next);
        }
        return .{ .round = .facts };
    }

    noinline fn decide(t: *Configure, r: *transition.Round(Configure)) !transition.Next(Configure) {
        const command = t.input.command;
        const reads = t.reads;
        try reads.checkHost();
        const saved = &t.state.saved;
        configuration_domain.configureDigest(command, t.input.preset, saved, &t.state.digest);
        switch (try classify(configuration_admission.Rejection, saved, .configure, command.session.slice(), &t.state.digest)) {
            .fresh => {},
            .conflict => return t.done(.conflict),
            .accepted => |existing| {
                if (existing.created and t.input.receipt != null) {
                    t.later = .{ .replay = undefined };
                    prepareReceipt(&t.later.replay, t.input.receipt.?);
                    r.readInto(creation_receipt_read, .{ .session = t.state.saved.?.target.slice(), .key = command.key.slice() }, &t.later.replay, &t.receipt_found);
                    return .{ .round = .receipt };
                }
                if (command_replay.owesChoice(existing.created, command.reload_skills)) {
                    t.input.reply.* = .{ .accepted = .{ .replayed = true } };
                    r.read(choice_read, .{ .session = t.state.saved.?.target.slice(), .revision = existing.revision }, &t.input.reply.accepted.choice);
                    return .{ .round = .receipt };
                }
                return t.finishReplay();
            },
            .rejected => |code| return t.done(.{ .rejected = .{ .replayed = true, .code = code, .message = reads.hostMissingTool(code, &command.configuration.tools), .missing = try savedMissing(saved) } }),
        }
        const importing = if (t.target) |target| target.importing else false;
        switch (configure_gate.of(.{
            .import = history_import_domain.Step.hold(t.input.import_step, command.key.slice(), importing, t.import_next.fits),
            .preset = if (t.input.preset) |decision| decision.rejection else null,
            .require_model = command.require_model,
            .serves_provider = reads.servesProvider(t.input.served, &command.configuration),
            .reload_skills = command.reload_skills,
        })) {
            .importing_unsaved => return t.done(.{ .rejected = .{ .replayed = false, .code = .session_importing } }),
            .refuse => |code| return t.refuse(r, code, null),
            .reload => return t.startReload(r),
            .validate => {
                t.later = .{ .saved = undefined };
                return t.validate(r, null);
            },
        }
    }

    fn finishReplay(t: *Configure) !transition.Next(Configure) {
        const command = t.input.command;
        const existing = switch (try classify(configuration_admission.Rejection, &t.state.saved, .configure, command.session.slice(), &t.state.digest)) {
            .accepted => |value| value,
            else => unreachable,
        };
        if (existing.created and t.input.receipt != null) try replayedReceipt(&t.later.replay, t.input.receipt orelse return error.CorruptStore);
        return t.done(.{ .accepted = .{
            .replayed = true,
            .revision = existing.revision,
            .created = existing.created,
            .configuration = if (existing.created) t.input.receipt else null,
            .choice = if (command_replay.owesChoice(existing.created, command.reload_skills)) t.input.reply.accepted.choice orelse return error.CorruptStore else null,
            .skills = if (command.reload_skills) command_replay.skillsOf(existing.code.slice()) orelse return error.CorruptStore else null,
            .session = existing.target,
        } });
    }

    fn done(t: *Configure, reply: configuration_domain.ConfigureReply) transition.Next(Configure) {
        t.input.reply.* = reply;
        return .{ .done = {} };
    }

    fn request(t: *Configure, r: *transition.Round(Configure)) configuration_domain.Request {
        return .{
            .declarations = r.declarationArena(),
            .io = t.input.io,
            .tools = t.input.tools,
            .served = t.input.served,
            .session = t.input.command.session.slice(),
            .configuration = &t.input.command.configuration,
            .initial_skills = t.input.initial_skills,
            .saved = &t.later.saved,
            .reserved_ref = if (t.input.plan) |plan| plan.selected.candidate else null,
            .app_offer = if (t.input.plan) |plan| plan.offer else null,
            .receipt = t.input.receipt,
        };
    }

    noinline fn validate(t: *Configure, r: *transition.Round(Configure), ran: ?configuration_domain.ValidationRound) !transition.Next(Configure) {
        return switch (try configuration_domain.validateStep(r, &t.request(r), t.reads, ran)) {
            .round => |round| .{ .round = switch (round) {
                inline else => |tag| @field(rounds.At, @tagName(tag)),
            } },
            .rejected => |code| t.refuse(r, code, null),
            .ready => t.apply(r, null),
        };
    }

    noinline fn apply(t: *Configure, r: *transition.Round(Configure), ran: ?configuration_domain.ApplyRound) !transition.Next(Configure) {
        const applied = switch (try configuration_domain.applyStep(r, &t.request(r), r.faults(), t.reads, ran)) {
            .round => |round| return .{ .round = switch (round) {
                inline else => |tag| @field(rounds.At, @tagName(tag)),
            } },
            .accepted => |value| value,
            .frozen => |value| {
                const plan = t.input.plan.?;
                plan.frozen = value;
                try plan.publish(r, t.reads, t.input.command.key.slice(), t.state.digest, .configure, null);
                return t.post(r);
            },
        };
        t.applied = applied;
        const command = t.input.command;
        t.state.answer = .{ .accepted = true, .revision = applied.revision, .created = command.session.len == 0 };
        try configuration_domain.queueConfiguredCommand(r, applied, command.key.slice(), .configure, &t.state.digest, applied.instructions_id, applied.output_schema_id, &t.state.answer);
        if (t.input.import_step) |own| own.queueAdvance(r, applied.head, .{ .operation = null });
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    noinline fn startReload(t: *Configure, r: *transition.Round(Configure)) !transition.Next(Configure) {
        const command = t.input.command;
        const reads = t.reads;
        if (configuration_domain.targetRejection(command.session.slice())) |code| return t.refuse(r, code, null);
        if (command.session.len == 0 or !reads.found.get()) return t.refuse(r, .unknown_session, null);
        var settings = command.preset != null or command.require_model or command.configuration.preferences != null;
        inline for (@import("../../session_settings.zig").spec_entries) |entry| {
            if (@field(command.configuration, entry.field).state != .omitted) settings = true;
        }
        if (settings) return t.refuse(r, .settings_on_reload, null);
        const captured = t.input.reload_capture orelse return t.refuse(r, .skills_unavailable, null);
        switch (captured.*) {
            .failed => |failure| return t.refuse(r, failure.configurationRejection(), failure.bytes),
            .invocation => return t.refuse(r, .skills_unavailable, null),
            .reload => |candidate| {
                t.memory = .init(t.input.allocator);
                const head: rsql.SessionHead = .{ .ref = command.session.slice()[0..session_id.bytes].*, .workspace_key = .of(reads.next.workspace_key), .next_position = .of(reads.next.next_position) };
                t.later = .{ .reload = .init(head, candidate, t.memory.?.allocator()) };
                return t.reload(r, null);
            },
        }
    }

    noinline fn reload(t: *Configure, r: *transition.Round(Configure), ran: ?skills_domain.ReloadRound) !transition.Next(Configure) {
        const result = switch (try t.later.reload.step(r, r.faults(), ran)) {
            .round => |round| return .{ .round = switch (round) {
                .latest => .skills,
                .window => .skills_window,
                .append => .skills_append,
                .capture => .capture,
            } },
            .reloaded => |value| value,
        };
        t.reloaded = result;
        t.outcome = .ofBytes(result.bytes, false);
        content_domain.lookup(r, &t.outcome);
        return .{ .round = .outcome };
    }

    noinline fn settleReload(t: *Configure, r: *transition.Round(Configure)) !transition.Next(Configure) {
        const command = t.input.command;
        const reads = t.reads;
        const result = t.reloaded.?;
        const outcome_id = try content_domain.ContentCopy.saveBytes(r, &t.outcome, result.bytes) orelse return .{ .round = .outcome };
        const status = result.reload_status orelse return error.CorruptStore;
        t.state.answer = .{ .accepted = true, .revision = reads.next.revision };
        try t.state.answer.code.set(command_replay.skillsCode(status));
        try queueCommand(r, command.key.slice(), .configure, command.session.slice(), &t.state.digest, outcome_id, null, &t.state.answer, .{});
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    fn refuse(t: *Configure, r: *transition.Round(Configure), code: configuration_admission.Rejection, diagnostic: ?[]const u8) !transition.Next(Configure) {
        t.rejection = code;
        const bytes = diagnostic orelse if (t.reads.parent_failure) |parent| parent.text(&t.parent_text, "created") else return t.reject(r, null);
        t.later = .{ .failure = .{ .bytes = bytes } };
        t.later.failure.lookup(r);
        return .{ .round = .failure };
    }

    noinline fn rejectDiagnosed(t: *Configure, r: *transition.Round(Configure)) !transition.Next(Configure) {
        return t.reject(r, try t.later.failure.import(r, r.faults()) orelse return .{ .round = .failure });
    }

    fn reject(t: *Configure, r: *transition.Round(Configure), outcome_id: ?u64) !transition.Next(Configure) {
        const command = t.input.command;
        const reads = t.reads;
        t.state.answer = .{ .accepted = false, .missing = if (t.rejection.? == .missing_settings) reads.missing.? else null };
        try t.state.answer.code.set(@tagName(t.rejection.?));
        try queueCommand(r, command.key.slice(), .configure, command.session.slice(), &t.state.digest, outcome_id, null, &t.state.answer, .{});
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    pub fn announced(t: *const Configure) ?store_core.Announcement {
        if (t.input.plan != null) return null;
        if (t.rejection != null or t.reloaded != null or t.input.command.session.len != 0) return null;
        const callback = t.input.committed orelse return null;
        return .{ .creation = .{ .callback = callback, .session = t.applied.?.session.slice() } };
    }

    pub fn committed(t: *const Configure) Result {
        if (t.input.plan) |plan| if (plan.posted != null) return;
        const command = t.input.command;
        t.input.reply.* = if (t.rejection) |code|
            .{ .rejected = .{ .replayed = false, .code = code, .message = t.reads.missingTool(code), .missing = if (code == .missing_settings) t.reads.missing.? else null } }
        else if (t.reloaded) |result|
            .{ .accepted = .{ .replayed = false, .revision = t.reads.next.revision, .created = false, .session = command.session, .skills = result.reload_status } }
        else
            .{ .accepted = .{ .replayed = false, .revision = t.applied.?.revision, .created = command.session.len == 0, .configuration = if (command.session.len == 0) t.input.receipt else null, .choice = if (command.session.len != 0) .{ .connection = t.reads.next.provider, .model = t.reads.next.model, .effort = t.reads.next.reasoning_effort } else null, .session = t.applied.?.session } };
    }

    pub fn deinit(t: *Configure) void {
        const memory = if (t.memory) |*value| value else return;
        t.later.reload.deinit();
        memory.deinit();
    }
};

pub const ResolveCoreCall = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .payload = .{.paged} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const ResolveCoreCall) transition.Owner {
        return .{ .session = t.input.binding.session };
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { binding: action_domain.ActionAttemptBinding, code: action_domain.ActionResolutionCode, result: []const u8 };
    pub const Result = bool;
    pub const Ordinary = store_core.Ordinary.action_attempt;
    pub const Guards = store_core.Ordinary.action_attempt;
    pub const Declined = error{};

    input: Input,
    facts: action_domain.core_facts.Result = undefined,
    outcome: content_domain.Import = undefined,

    pub fn step(t: *ResolveCoreCall, r: *transition.Round(ResolveCoreCall), ran: ?rounds.At) !transition.Next(ResolveCoreCall) {
        const binding = t.input.binding;
        if (ran == null) {
            const names: action_domain.CoreNames = .of();
            r.read(action_domain.core_facts, names.call(&t.input.binding), &t.facts);
            t.outcome = .ofBytes(t.input.result, false);
            content_domain.lookup(r, &t.outcome);
            return .{ .round = .facts };
        }
        const found = t.facts orelse return error.StaleActionAttemptBinding;
        if (found.stopped) return .{ .done = false };
        if (r.faults().content_import) return error.InjectedContentImportFailure;
        const outcome_id = try content_domain.ContentCopy.saveBytes(r, &t.outcome, t.input.result) orelse return .{ .round = .payload };
        try action_domain.queueResolution(r, binding, found.session, t.input.code, outcome_id, t.outcome.sized(), .call_line, found.background);
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    pub fn committed(_: *const ResolveCoreCall) Result {
        return true;
    }
};

const stop_target = rsql.Read(.{
    .sql = "SELECT " ++ rsql.sessionHeadColumnsOf("session") ++ ",(SELECT coalesce(max(admission_id),0) FROM admission WHERE session_ref=?1) AS admission_cutoff," ++
        "(SELECT coalesce(max(action_id),0) FROM action_operation WHERE session_ref=?1) AS action_cutoff," ++
        "(SELECT count(*) FROM action_operation WHERE resolved_at=0 AND session_ref=?1 AND " ++ action_read.unstarted("") ++ ") AS cancellable," ++
        "EXISTS(SELECT 1 FROM action_operation WHERE resolved_at=0 AND session_ref=?1 AND " ++ action_read.inFlight("") ++ ") AS in_flight," ++
        "session.birth_id," ++ peer.Children.countSql("session.session_ref", "session.birth_id") ++ " AS child_count " ++
        "FROM session JOIN session_state session_state ON session_state.session_ref=session.session_ref WHERE session.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct {
        session: rsql.SessionHead,
        admission_cutoff: u64,
        action_cutoff: u64,
        cancellable: u32,
        in_flight: bool,
        birth_id: rsql.Positive,
        child_count: u64,
    },
    .cardinality = .optional,
});

const stop_turn = rsql.Read(.{
    .sql = "SELECT t.turn_id,t.operation_id,o.resolution_code IS NULL AS running," ++
        "(SELECT count(*) FROM action_operation a WHERE a.parent_operation_id=t.operation_id AND a.resolution_code IS NULL AND " ++ action_read.unstarted("a") ++ ") AS cancellable," ++
        "EXISTS(SELECT 1 FROM action_operation a WHERE a.parent_operation_id=t.operation_id AND a.resolution_code IS NULL AND " ++ action_read.inFlight("a") ++ ") AS in_flight " ++
        "FROM turn t JOIN model_call o ON o.operation_id=t.operation_id WHERE t.session_ref=?1 AND t.outcome_at=0 LIMIT 1",
    .Args = struct { session: []const u8 },
    .Row = struct { turn_id: rsql.Positive, operation_id: rsql.Positive, running: bool, cancellable: u64, in_flight: bool },
    .cardinality = .optional,
});

const cancellable_actions = rsql.Read(.{
    .plan_debt = .mysql,
    .sql = "SELECT action_id,parent_operation_id,background_position IS NOT NULL AS background FROM action_operation WHERE resolved_at=0 AND session_ref=?1 AND " ++ action_read.unstarted("") ++
        " AND action_id>=?2 AND action_id<=?3 ORDER BY action_id",
    .Args = struct { session: []const u8, after: u64, cutoff: u64 },
    .Row = struct { action_id: rsql.Positive, parent_operation_id: rsql.Positive, background: bool },
    .cardinality = .each,
});

const cancel_chunk = 13;
pub const CancellationBatch = rsql.RowListOf(action_domain.cancelled_facts.Args.Row, cancel_chunk).Buffer;

const cancel_actions = blk: {
    // Zig: the comptime branch quota counts every backward branch in the block, across every call it makes.
    @setEvalBranchQuota(cancel_chunk * 200_000);
    var writes: [cancel_chunk]type = undefined;
    for (&writes, 1..) |*write, n| write.* = rsql.Write(.{
        .sql = cancelSql(n),
        .Args = CancelArgs(n),
        .expect = .{ .exact = .{ .rows = n, .otherwise = error.StopSelectionChanged } },
    });
    break :blk writes;
};

fn cancelSql(comptime n: usize) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var offsets: []const u8 = "";
        var ids: []const u8 = "";
        for (0..n) |k| {
            offsets = offsets ++ std.fmt.comptimePrint(" WHEN ?{d} THEN {d}", .{ k + 4, k });
            ids = ids ++ (if (k == 0) "" else ",") ++ std.fmt.comptimePrint("?{d}", .{k + 4});
        }
        return "UPDATE action_operation SET resolution_code='cancelled',resolution_content_id=?1,acceptance_position=?2+CASE action_id" ++ offsets ++
            " END,resolved_at=@now WHERE action_id IN (" ++ ids ++ ") AND session_ref=@session(?3) AND resolution_code IS NULL AND " ++ action_read.unstarted("");
    }
}

fn cancelField(comptime k: usize) []const u8 {
    @setEvalBranchQuota(10_000);
    return std.fmt.comptimePrint("action_{d}", .{k + 1});
}

fn CancelArgs(comptime n: usize) type {
    @setEvalBranchQuota(100_000);
    var names: [3 + n][]const u8 = undefined;
    var types: [3 + n]type = undefined;
    names[0..3].* = .{ "content_id", "first_position", "session" };
    types[0..3].* = .{ u64, u64, rsql.SessionHead };
    for (0..n) |k| {
        names[3 + k] = cancelField(k);
        types[3 + k] = u64;
    }
    return @Struct(.auto, null, &names, &types, &@splat(.{}));
}

const CancelChunk = struct {
    action_ids: [cancel_chunk]u64 = undefined,
    answered: Answered = .{},
    len: usize = 0,
    next: u64 = 0,

    const Answered = struct {
        newest: u64 = 0,
        counts: [2]u8 = .{ 0, 0 },
        older: u8 = 0,
        last_foreground: u8 = 0,
        foreground: u8 = 0,

        fn add(answered: *Answered, operation: u64, background: bool, offset: u8) void {
            answered.foreground += @intFromBool(!background);
            if (operation > answered.newest) {
                answered.older += answered.counts[0] + answered.counts[1];
                answered.newest = operation;
                answered.counts = .{ 0, 0 };
            }
            if (operation == answered.newest) answered.counts[@intFromBool(background)] += 1 else answered.older += 1;
            if (operation == answered.newest and !background) answered.last_foreground = offset;
        }

        fn events(answered: *const Answered) [3]session_state.Event {
            return .{
                .{ .call_answered = .{ .operation = answered.newest, .background = false, .attempted = false, .count = answered.counts[0] } },
                .{ .call_answered = .{ .operation = answered.newest, .background = true, .attempted = false, .count = answered.counts[1] } },
                .{ .call_answered = .{ .operation = 0, .background = true, .attempted = false, .count = answered.older } },
            };
        }
    };

    pub fn visit(chunk: *CancelChunk, row: *const cancellable_actions.Row) bool {
        if (chunk.len == 0) chunk.answered = .{};
        chunk.action_ids[chunk.len] = row.action_id.get();
        chunk.answered.add(row.parent_operation_id.get(), row.background, @intCast(chunk.len));
        chunk.len += 1;
        chunk.next = row.action_id.get() + 1;
        return chunk.len < cancel_chunk;
    }
};

const stop_selection = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT stop.selected_turn_id,stop.admission_cutoff,stop.action_cutoff," ++
        rules.render(action_domain.stopCompleted("stop", "t", rules.of("NULL", .{}))) ++ " AS completed FROM command stop " ++
        "LEFT JOIN turn t ON t.turn_id=stop.selected_turn_id WHERE stop.command_key=?1 AND stop.session_ref IS NOT NULL",
    .Args = struct { key: []const u8 },
    .Row = struct { selected_turn_id: ?rsql.Positive, admission_cutoff: u64, action_cutoff: u64, completed: bool },
    .cardinality = .one,
});

const stop_interrupted = rsql.Read(.{
    .plan_debt = .sqlite,
    .sql = "SELECT operation_id FROM model_call WHERE interrupted_by_command_key=?1",
    .Args = struct { key: []const u8 },
    .Row = struct { operation_id: rsql.Positive },
    .cardinality = .optional,
});

fn stopObservation(row: *const stop_selection.Row) SessionStopObservation {
    return .{
        .selection = .{ .selected_turn_id = if (row.selected_turn_id) |turn| turn.get() else null, .admission_cutoff = row.admission_cutoff },
        .completion = if (row.completed) .completed else .pending,
    };
}

pub const StopSession = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .replay = .{.branch}, .cancel = .{.branch}, .page = .{.paged} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const StopSession) transition.Owner {
        return transition.ownerOf(t.input.session);
    }
    pub const begin: ?rounds.At = .facts;
    pub const Result = union(enum) { reply: SessionStopReply, receipt_replayed };
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ InterruptionTargetChanged, StopSelectionChanged };
    pub const Declined = error{};

    pub const Input = struct {
        key: []const u8,
        session: []const u8,
        digest: [32]u8,
        scratch: *CancellationBatch,
        incoming: ?*const peer.Envelope = null,
        archive: bool = false,

        pub fn ofStop(command: *const command_input.SessionStopCommand, scratch: *CancellationBatch) Input {
            return .{ .scratch = scratch, .key = command.key.slice(), .session = command.session.slice(), .digest = command.semanticDigest() };
        }

        pub fn ofArchive(command: *const command_input.SessionArchiveCommand, scratch: *CancellationBatch) Input {
            return .{ .scratch = scratch, .key = command.key.slice(), .session = command.session.slice(), .digest = command.semanticDigest(), .archive = true };
        }

        fn kind(input: *const Input) cli_value.CommandKind {
            return if (input.archive) .session_archive else .session_stop;
        }
    };

    input: Input,
    saved: saved_command.Result = undefined,
    target: stop_target.Result = null,
    recipient: peer.Target(false) = .{},
    turn: stop_turn.Result = null,
    selection: stop_selection.Result = undefined,
    interrupted: stop_interrupted.Result = undefined,
    answer: StoredAnswer = undefined,
    cancellation: content_domain.Import = unattempted_stop_content,
    cancellations: CancelChunk = .{},
    reply: SessionStopReply = undefined,
    trace: ?store_core.ControlTrace = null,

    pub fn step(t: *StopSession, r: *transition.Round(StopSession), ran: ?rounds.At) !transition.Next(StopSession) {
        return t.select(r, ran, null);
    }

    pub fn select(t: *StopSession, r: anytype, ran: ?rounds.At, relay: ?@import("../mail_value.zig").StopCause) !transition.Next(StopSession) {
        const at = ran orelse {
            const session = t.input.session;
            if (relay != null or t.input.incoming != null) {
                lookupCommand(r, t.input.key, &t.saved);
            } else {
                r.resetDeclarations();
                try lookupMutation(r, t.input.key, &t.saved);
            }
            if (t.input.incoming) |mail| t.recipient.read(r, mail);
            if (session_id.valid(session)) {
                r.read(stop_target, .{ .session = session }, &t.target);
                r.read(stop_turn, .{ .session = session }, &t.turn);
            }
            return .{ .round = .facts };
        };
        switch (at) {
            .facts => return t.decide(r, relay),
            .replay => {
                const observed = stopObservation(&t.selection);
                return .{ .done = .{ .reply = .{ .accepted = .{
                    .replayed = true,
                    .selection = observed.selection,
                    .completion = observed.completion,
                    .interrupted_operation_id = if (t.interrupted) |row| row.operation_id.get() else null,
                } } } };
            },
            .cancel => {
                if (r.faults().content_import) return error.InjectedContentImportFailure;
                _ = try content_domain.singleChunk(r, &t.cancellation, unattempted_stop_text);
                return t.cancelPage(r);
            },
            .page => return t.cancelPage(r),
        }
    }

    fn decide(t: *StopSession, r: anytype, relay: ?@import("../mail_value.zig").StopCause) !transition.Next(StopSession) {
        const key = t.input.key;
        const session = t.input.session;
        const kind = t.input.kind();
        if (relay != null and t.saved != null) return error.CorruptStore;
        switch (try classify(mutation_answer.SessionStopRejection, &t.saved, kind, session, &t.input.digest)) {
            .fresh => {},
            .conflict => return .{ .done = .{ .reply = .conflict } },
            .accepted => {
                if (t.input.incoming != null) return .{ .done = .receipt_replayed };
                r.read(stop_selection, .{ .key = key }, &t.selection);
                r.read(stop_interrupted, .{ .key = key }, &t.interrupted);
                return .{ .round = .replay };
            },
            .rejected => |code| return .{ .done = .{ .reply = .{ .rejected = .{ .replayed = true, .code = code } } } },
        }

        if (t.input.incoming != null) {
            if (!t.recipient.canApply(t.input.incoming.?))
                return .{ .done = .{ .reply = .{ .rejected = .{ .replayed = false, .code = .unknown_session } } } };
        }
        const rejection: ?mutation_answer.SessionStopRejection = if (!session_id.valid(session)) .invalid_session_reference else if (t.target == null) .unknown_session else null;
        if (rejection) |code| {
            t.answer = .{ .accepted = false };
            try t.answer.code.set(@tagName(code));
            try queueCommand(r, key, kind, session, &t.input.digest, null, null, &t.answer, .{});
            if (r.faults().before_commit) return error.InjectedCommitFailure;
            t.reply = .{ .rejected = .{ .replayed = false, .code = code } };
            return .commit;
        }

        const found = &t.target.?;
        const head = &found.session;
        const positions = try r.positions(head.*);
        t.answer = .{ .accepted = true };
        const selection = SessionStopSelection{ .selected_turn_id = if (t.turn) |open| open.turn_id.get() else null, .admission_cutoff = found.admission_cutoff };
        const stop_position = try positions.take(1);
        const local_key = if (t.input.incoming) |mail| local: {
            try DeliveryFacts.queueReceipt(r, mail);
            break :local mail.local_key.slice();
        } else key;
        const seq = try queueStop(r, local_key, kind, session, &t.input.digest, &t.answer, .{ .archived = if (t.input.archive) true else null }, .{ .session = head.*, .selected_turn_id = selection.selected_turn_id, .admission_cutoff = selection.admission_cutoff, .position = stop_position, .parent_caused = relay != null or t.input.incoming != null, .action_cutoff = found.action_cutoff });
        if (selection.selected_turn_id) |turn| positions.event(.{ .turn_selected = .{ .turn = turn } });
        positions.event(.{ .inputs_taken = .{ .through = selection.admission_cutoff, .next = null } });
        if (t.input.archive) {
            r.write(clear_pin, .{ .session = head.* });
            archive_membership.archive(r, head.*, seq);
        }
        std.debug.assert(stop_position == positions.firstTaken());
        t.trace = r.faults().control_trace;
        t.reply = .{ .accepted = .{ .replayed = false, .selection = selection, .completion = .completed, .interrupted_operation_id = null } };
        if (t.turn) |open| {
            if (open.running) {
                try interrupt_operation.queue(r, .{ .operation_id = open.operation_id.get(), .command_key = local_key, .session = head.* });
                t.reply.accepted.interrupted_operation_id = open.operation_id.get();
            }
        }
        try peer.propagate(r, &head.ref, found.birth_id.get(), stop_position, found.child_count, t.input.incoming, relay);
        if (found.cancellable != 0) {
            content_domain.lookup(r, &t.cancellation);
            r.readEach(cancellable_actions, .{ .session = t.input.session, .after = 0, .cutoff = found.action_cutoff }, cancel_chunk, &t.cancellations);
            return .{ .round = .cancel };
        }
        return t.finish(r);
    }

    fn cancelPage(t: *StopSession, r: anytype) !transition.Next(StopSession) {
        const target = &t.target.?;
        const chunk = &t.cancellations;
        if (chunk.len != 0) {
            switch (chunk.len) {
                inline 1...cancel_chunk => |n| {
                    @setEvalBranchQuota(100_000);
                    var args: CancelArgs(n) = undefined;
                    args.content_id = (t.cancellation.found orelse return error.CorruptStore).content_id.get();
                    args.first_position = try (try r.positions(t.target.?.session)).take(n);
                    args.session = t.target.?.session;
                    inline for (0..n) |k| @field(args, cancelField(k)) = chunk.action_ids[k];
                    r.write(cancel_actions[n - 1], args);
                    action_domain.queueCancellations(r, t.input.scratch, args.session, chunk.action_ids[0..n]);
                    const positions = try r.positions(t.target.?.session);
                    const cancellation = t.cancellation.sized();
                    for (0..chunk.answered.foreground) |_| positions.added(.{ .result = cancellation });
                    for (chunk.answered.events()) |answered| positions.event(answered);
                    if (chunk.answered.counts[0] > 0) tool_fulfillment.placeGroup(r, positions, chunk.answered.newest, args.first_position + chunk.answered.last_foreground);
                },
                else => unreachable,
            }
            if (chunk.len > target.cancellable) return error.StopSelectionChanged;
            target.cancellable -= @intCast(chunk.len);
            if (target.cancellable != 0 and chunk.len == cancel_chunk) {
                chunk.len = 0;
                r.readEach(cancellable_actions, .{ .session = t.input.session, .after = chunk.next, .cutoff = target.action_cutoff }, cancel_chunk, chunk);
                return .{ .round = .page };
            }
        }
        if (target.cancellable != 0) return error.StopSelectionChanged;
        return t.finish(r);
    }

    fn finish(t: *StopSession, r: anytype) !transition.Next(StopSession) {
        if (t.turn) |open| {
            if (open.in_flight) t.reply.accepted.completion = .pending else try turn_domain.queueClose(r, try r.positions(t.target.?.session), open.turn_id.get(), .cancelled);
        }
        if (t.target.?.in_flight) t.reply.accepted.completion = .pending;
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    pub fn committed(t: *const StopSession) Result {
        if (t.reply == .accepted) if (t.trace) |trace| trace.mark(.durable_acceptance);
        return .{ .reply = t.reply };
    }
};

const DeliveryFacts = struct {
    receipt: saved_command.Result = null,
    target: peer.Target(true) = .{},

    fn read(facts: *DeliveryFacts, a: anytype, mail: *const peer.Envelope) void {
        if (mail.row.kind != .owed) lookupCommand(a, mail.key.slice(), &facts.receipt);
        facts.target.read(a, mail);
    }

    fn kind(mail: *const peer.Envelope) cli_value.CommandKind {
        return switch (mail.row.kind) {
            .stop => .session_stop,
            .ending, .event, .input, .owed => .message,
            .message, .create, .approval => unreachable,
        };
    }

    fn queueReceipt(r: anytype, mail: *const peer.Envelope) !void {
        try queueCommand(r, mail.key.slice(), kind(mail), mail.target(), &mailDigest(mail), null, null, &.{ .accepted = true }, .{});
        r.peerChanged();
    }

    fn verdict(facts: *const DeliveryFacts, mail: *const peer.Envelope) !?peer.Receipt {
        if (mail.row.kind == .owed) {
            if (!facts.target.present()) return .gone;
            return if (facts.target.applied()) .replayed else null;
        }
        return switch (try classify(mutation_answer.SessionStopRejection, &facts.receipt, kind(mail), mail.target(), &mailDigest(mail))) {
            .accepted => .replayed,
            .fresh => if (facts.target.canApply(mail)) null else .gone,
            .conflict, .rejected => .conflict,
        };
    }

    fn reply(a: anytype, mail: *const peer.Envelope, creation: ?*const CreateIdentity) !?Reply {
        switch (mail.row.kind) {
            .approval => unreachable,
            .create => {
                const id = creation orelse return error.CorruptStore;
                const result = try id.probe(a) orelse return null;
                const accepted = result == .replayed;
                return .{ .accepted = accepted, .present = accepted, .reply_code = try Bounded(32).from(if (accepted) "created" else "aborted") };
            },
            .message => {
                var receipts: MessageReceipts = .{};
                receipts.read(a, mail);
                try a.run();
                return receipts.reply(mail);
            },
            .stop, .ending, .input, .event, .owed => {},
        }
        var facts: DeliveryFacts = .{};
        facts.read(a, mail);
        try a.run();
        const accepted = switch (try facts.verdict(mail) orelse return null) {
            .replayed => true,
            .gone => false,
            else => return error.CorruptStore,
        };
        return .{ .accepted = accepted, .present = facts.target.present() };
    }
};

pub fn mailDigest(mail: *const peer.Envelope) [32]u8 {
    var bytes: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(if (mail.row.kind == .stop) "" else mail.key.slice(), &bytes, .{});
    return bytes;
}

fn matchesRequest(mail: *const peer.Envelope, saved: *const peer.pending_completion.Row) bool {
    const row = &mail.row;
    return saved.kind == row.kind and saved.cause_position == row.cause_position and
        saved.origin_ref.eql(row.sender_ref.slice()) and saved.origin_seq == row.sender_seq and
        saved.origin_ref.eql(row.origin_ref.slice()) and saved.origin_seq == row.origin_seq;
}

pub const CreationResult = union(enum) {
    configure: command_reply.AcceptedConfiguration,
    message: command_reply.AcceptedMessage,
    agent: AgentStart,
    aborted,
};

pub const CreateProjection = struct {
    configuration: ?*command_reply.CreationConfiguration,
    result: CreationResult = .aborted,

    fn read(projection: *CreateProjection, a: anytype, id: *const CreateIdentity) !void {
        const key = id.command.command_key.slice();
        const session = id.key.child();
        var receipt: creation_receipt_read.Row = undefined;
        var found: store_access.Found = .pending;
        var message: message_replay.Row = undefined;
        if (projection.configuration) |out| {
            prepareReceipt(&receipt, out);
            a.readInto(creation_receipt_read, .{ .session = session, .key = key }, &receipt, &found);
        }
        if (id.command.source == .message) a.read(message_replay, .{ .key = key }, &message);
        if (projection.configuration != null or id.command.source == .message) try a.run();
        if (projection.configuration) |out| {
            if (!found.get()) return error.CorruptStore;
            try replayedReceipt(&receipt, out);
        }
        if (id.command.source == .configure) {
            projection.result = .{ .configure = .{
                .session = try .from(session),
                .created = true,
                .revision = 1,
                .configuration = projection.configuration,
                .replayed = false,
            } };
            return;
        }
        if (!message.session_ref.eql(session) or message.input_ref.get() != id.command.task_content_id) return error.CorruptStore;
        const admission = message.admission_id.get();
        projection.result = .{ .message = .{
            .session = message.session_ref,
            .admission_id = admission,
            .configuration = projection.configuration,
            .replayed = false,
            .content = switch (try content_parts.publicAvailable(try content_domain.Field.of(&message, "input"), .{ .message = admission })) {
                .value => |value| value,
                .unavailable => return error.CorruptStore,
            },
        } };
    }
};

pub const AcknowledgeDelivery = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.branch}, .completion = .{.branch} });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const AcknowledgeDelivery) transition.Owner {
        return transition.ownerOf(t.input.mail.row.sender_ref.slice());
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct {
        mail: *const peer.Envelope,
        reply: Reply,
        creation: ?CreateIdentity = null,
    };
    pub const Result = enum { recorded, verify_create, deferred };
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = Declined || error{SetCountMiss};
    pub const Declined = error{DeliveryAlreadyAnswered};

    input: Input,
    buffer: [160]u8 = undefined,
    text: []const u8 = &.{},
    pending: peer.pending_completion.Result = null,
    retirement: *peer.Children = undefined,
    create: *struct {
        header: creation_domain.Command = undefined,
        edge: peer.Children = .{},
        saved: creation_domain.Choice = .{ .model = null, .provider = null },
        choice: ?ModelConnectionChoice = null,
        previous: ModelConnectionChoice.Previous = null,
    } = undefined,
    claim: action_domain.claimed_action.Result = null,
    stopped: turn_domain.stopped_turn.Result = null,
    result: content_domain.Import = undefined,

    pub fn readReceipt(a: anytype, mail: *const peer.Envelope, projection: ?*CreateProjection) !?Input {
        var input: Input = .{ .mail = mail, .reply = undefined };
        if (mail.row.kind == .create) {
            input.creation = .{ .key = try CreateIdentity.mailKey(mail), .command = undefined };
            const id = &input.creation.?;
            try creation_domain.readCommand(a, id.key, &id.command, null);
            try a.run();
            try id.checkCause(mail.row.cause_position.get());
        }
        input.reply = try DeliveryFacts.reply(a, mail, if (input.creation) |*id| id else null) orelse return null;
        if (projection) |out| {
            const id = if (input.creation) |*id| id else return error.CorruptStore;
            if (id.command.source.agent()) {
                out.result = .{ .agent = if (input.reply.accepted) .started else .failed };
            } else if (input.reply.accepted) try out.read(a, id);
        }
        return input;
    }

    pub fn verifyCreate(a: anytype, input: *const Input) !void {
        var answer: peer.answered_create.Result = null;
        a.read(peer.answered_create, input.mail.address(), &answer);
        try a.run();
        const row = answer orelse return error.CorruptStore;
        const code = row.reply_code orelse return error.CorruptStore;
        if (row.cause_position != input.mail.row.cause_position or row.answer != input.reply.accepted or !code.eql((input.reply.reply_code orelse return error.CorruptStore).slice())) return error.CorruptStore;
    }

    pub fn step(t: *AcknowledgeDelivery, r: *transition.Round(AcknowledgeDelivery), ran: ?rounds.At) !transition.Next(AcknowledgeDelivery) {
        const input = &t.input;
        switch (input.mail.row.kind) {
            .stop => if (!input.reply.accepted or !input.reply.present) {
                if (ran == null) {
                    t.retirement = try peer.Children.checkStop(r, input.mail, input.reply.present);
                    return .{ .round = .facts };
                }
                if (t.retirement.order.blocked) return .{ .done = .deferred };
                try t.retirement.apply(r);
            },
            .ending, .input, .event, .owed, .approval => {},
            .message, .create => if (try t.prepareRequest(r, ran)) |next| return next,
        }
        try peer.record(r, input.mail, input.reply.accepted, input.reply.present, input.reply.code());
        if (ran == .completion) try t.resolveClaim(r);
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    fn prepareRequest(t: *AcknowledgeDelivery, r: *transition.Round(AcknowledgeDelivery), ran: ?rounds.At) !?transition.Next(AcknowledgeDelivery) {
        const mail = t.input.mail;
        const row = &mail.row;
        const at = ran orelse {
            r.read(peer.pending_completion, mail.address(), &t.pending);
            if (row.kind == .create) {
                const id = if (t.input.creation) |*value| value else return error.CorruptStore;
                if (!std.meta.eql(id.key, try CreateIdentity.mailKey(mail))) return error.CorruptStore;
                try id.checkCause(mail.row.cause_position.get());
                r.resetDeclarations();
                t.create = try r.declarationArena().create(@TypeOf(t.create.*));
                t.create.* = .{};
                const with_choice = id.command.source.agent() and t.input.reply.accepted;
                try creation_domain.readCommand(r, id.key, &t.create.header, if (with_choice) &t.create.saved else null);
                t.create.edge.checkCreate(r, mail);
            }
            if (t.claimTool()) |tool| r.read(action_domain.claimed_action, .{
                .action_id = row.cause_position.get(),
                .sender = row.sender_ref.slice(),
                .birth = row.sender_seq,
                .outbox_id = row.outbox_id.get(),
                .name_digest = content_string.digest(@tagName(tool)),
            }, &t.claim);
            return .{ .round = .facts };
        };
        if (at == .facts) {
            if (row.kind == .create and !creation_domain.matchesCommand(&t.input.creation.?.command, &t.create.header)) return error.CorruptStore;
            const pending = t.pending orelse return .{ .done = t.declined(error.DeliveryAlreadyAnswered) };
            if (!matchesRequest(mail, &pending)) return error.CorruptStore;
            if (row.kind == .create) {
                const attached = t.create.header.source != .standalone_agent;
                if (!pending.live or t.create.edge.matches.count != @intFromBool(attached)) return error.CorruptStore;
            }
            if (pending.live and t.claimTool() != null) {
                const claim = if (t.claim) |*value| value else return error.CorruptStore;
                t.text = if (row.kind == .create)
                    try t.agentOutcome(r, claim)
                else
                    try messageOutcome(&t.buffer, mail.target(), &t.input.reply);
                r.read(turn_domain.stopped_turn, .{ .turn_id = claim.turn_id.get(), .resolving_action_id = row.cause_position.get() }, &t.stopped);
                t.result = .ofBytes(t.text, false);
                content_domain.lookup(r, &t.result);
                return .{ .round = .completion };
            }
        }
        if (row.kind == .create and !t.input.reply.accepted) try t.create.edge.apply(r);
        return null;
    }

    fn claimTool(t: *const AcknowledgeDelivery) ?action_domain.CoreTool {
        if (t.input.mail.row.kind == .message) return .message_agent;
        return if (t.input.creation.?.command.source.agent()) .start_agent else null;
    }

    fn agentOutcome(t: *AcknowledgeDelivery, r: *transition.Round(AcknowledgeDelivery), claim: *const action_domain.claimed_action.Row) ![]const u8 {
        const header = &t.create.header;
        if (header.parent_operation_id != claim.parent_operation_id.get() or header.turn_id != claim.turn_id.get()) return error.CorruptStore;
        if (!t.input.reply.accepted) return "Agent creation aborted.";
        const saved = &t.create.saved;
        if ((saved.model == null) != (saved.provider == null)) return error.CorruptStore;
        if (saved.model) |*model| {
            if (model.len == 0) return error.CorruptStore;
            t.create.choice = .{ .model = model.slice(), .connection = saved.provider.?.slice() };
            t.create.choice.?.read(r, t.input.mail.row.sender_ref.slice(), &t.create.previous);
        }
        return startedText(&t.buffer, t.input.mail.target());
    }

    fn resolveClaim(t: *AcknowledgeDelivery, r: *transition.Round(AcknowledgeDelivery)) !void {
        const row = &t.input.mail.row;
        const claim = t.claim.?;
        if (row.kind == .create) {
            if (t.create.choice) |choice| choice.apply(r, claim.session, t.create.previous);
        }
        if (r.faults().content_import) return error.InjectedContentImportFailure;
        const id = try content_domain.singleChunk(r, &t.result, t.text);
        try action_domain.queueLocalResolution(r, .{
            .session = claim.session.ref,
            .action_id = row.cause_position.get(),
            .parent_operation_id = claim.parent_operation_id.get(),
            .turn_id = claim.turn_id.get(),
        }, claim.session, .{
            .code = if (t.input.reply.accepted) .succeeded else .failed,
            .content_id = id,
            .sized = t.result.sized(),
            .shown = if (t.input.reply.present) .{ .outcome = .sent(if (row.kind == .create) "Started " else "Messaged ", t.input.mail.target()) } else .call_line,
        }, claim.background, .{ .outbox_id = row.outbox_id.get(), .stopped = t.stopped });
    }

    pub fn declined(t: *const AcknowledgeDelivery, _: Declined) Result {
        return if (t.input.mail.row.kind == .create) .verify_create else .recorded;
    }

    pub fn committed(_: *const AcknowledgeDelivery) Result {
        return .recorded;
    }
};

const unattempted_stop_text = blk: {
    const runners = @import("../../tool_record.zig").Runner;
    const text = runners.bash.beforeAdmissionStopText();
    for (.{ runners.bash, runners.mcp, runners.core }) |runner| {
        if (!std.mem.eql(u8, text, runner.beforeAdmissionStopText()))
            @compileError("unattempted cancellation batch requires one runner text");
    }
    break :blk text;
};

const unattempted_stop_content: content_domain.Import = blk: {
    @setEvalBranchQuota(1_000_000);
    break :blk .ofBytes(unattempted_stop_text, false);
};

const archive_request = rsql.Read(.{
    .sql = "SELECT archived FROM command WHERE command_key=?1",
    .Args = struct { key: []const u8 },
    .Row = struct { archived: ?bool },
    .cardinality = .one,
});

pub const ArchiveSession = struct {
    pub const path = StopSession.path;
    pub const rounds = StopSession.rounds;
    pub const round_budget = StopSession.round_budget;
    pub const commit = StopSession.commit;
    pub fn owner(t: *const ArchiveSession) transition.Owner {
        return transition.ownerOf(t.input.command.session.slice());
    }
    pub const begin = StopSession.begin;
    pub const Input = struct { command: *const command_input.SessionArchiveCommand, scratch: *CancellationBatch };
    pub const Result = SessionArchiveReply;
    pub const Ordinary = StopSession.Ordinary;
    pub const Guards = StopSession.Guards;
    pub const Declined = error{};

    input: Input,
    way: union(enum) { stop: StopSession, restore: Restore } = undefined,

    pub fn step(t: *ArchiveSession, r: *transition.Round(ArchiveSession), ran: ?rounds.At) !transition.Next(ArchiveSession) {
        const command = t.input.command;
        if (ran == null) t.way = if (command.archived) .{ .stop = .{ .input = .ofArchive(command, t.input.scratch) } } else .{ .restore = .{ .command = command } };
        switch (t.way) {
            .stop => |*stop| return switch (try stop.step(r, ran)) {
                .round => |at| .{ .round = at },
                .commit => .commit,
                .done => |reply| .{ .done = archiveReply(reply.reply) },
            },
            .restore => |*restore| return restore.step(r, ran),
        }
    }

    pub fn committed(t: *const ArchiveSession) Result {
        return switch (t.way) {
            .stop => |*stop| archiveReply(stop.committed().reply),
            .restore => |*restore| restore.committed(),
        };
    }

    fn archiveReply(reply: SessionStopReply) SessionArchiveReply {
        return switch (reply) {
            .accepted => |accepted| .{ .accepted = .{
                .replayed = accepted.replayed,
                .archived = true,
                .completion = accepted.completion,
                .interrupted_operation_id = accepted.interrupted_operation_id,
            } },
            .rejected => |rejected| .{ .rejected = .{ .replayed = rejected.replayed, .code = switch (rejected.code) {
                .invalid_session_reference => .invalid_session_reference,
                .unknown_session => .unknown_session,
            } } },
            .conflict => .conflict,
            .infrastructure_failure => .infrastructure_failure,
        };
    }

    const Restore = struct {
        command: *const command_input.SessionArchiveCommand,
        digest: [32]u8 = undefined,
        saved: saved_command.Result = undefined,
        target: target_session.Result = null,
        answer: StoredAnswer = undefined,
        rejection: ?mutation_answer.SessionArchiveRejection = null,

        fn step(t: *Restore, r: *transition.Round(ArchiveSession), ran: ?rounds.At) !transition.Next(ArchiveSession) {
            const key = t.command.key.slice();
            const session = t.command.session.slice();
            if (ran == null) {
                t.digest = t.command.semanticDigest();
                r.resetDeclarations();
                try lookupMutation(r, key, &t.saved);
                readTarget(r, session, &t.target);
                return .{ .round = .facts };
            }
            switch (try classify(mutation_answer.SessionArchiveRejection, &t.saved, .session_archive, session, &t.digest)) {
                .fresh => {},
                .conflict => return .{ .done = .conflict },
                .accepted => return .{ .done = .{ .accepted = .{ .replayed = true, .archived = false, .completion = .completed } } },
                .rejected => |code| return .{ .done = .{ .rejected = .{ .replayed = true, .code = code } } },
            }
            t.rejection = if (!session_id.valid(session)) .invalid_session_reference else if (t.target == null) .unknown_session else if (t.target.?.archive_state == .archiving) .archive_pending else null;
            t.answer = .{ .accepted = t.rejection == null };
            if (t.rejection) |code| try t.answer.code.set(@tagName(code));
            try queueCommand(r, key, .session_archive, session, &t.digest, null, null, &t.answer, .{ .archived = if (t.rejection == null) false else null });
            if (t.rejection == null) {
                const head = t.target.?.session;
                archive_membership.restore(r, head);
                _ = try (try r.positions(head)).take(1);
            }
            if (r.faults().before_commit) return error.InjectedCommitFailure;
            return .commit;
        }

        fn committed(t: *const Restore) SessionArchiveReply {
            return if (t.rejection) |code| .{ .rejected = .{ .replayed = false, .code = code } } else .{ .accepted = .{ .replayed = false, .archived = false, .completion = .completed } };
        }
    };
};

const pin_record = rsql.Read(.{
    .sql = "SELECT command.command_seq FROM session JOIN command ON command.command_key=session.pin_command_key WHERE session.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { command_seq: ?rsql.Positive },
    .cardinality = .optional,
});

const update_pin = rsql.Write(.{
    .sql = "UPDATE session SET pin_command_key=?2 WHERE session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, key: []const u8 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const clear_pin = rsql.Write(.{
    .sql = "UPDATE session SET pin_command_key=NULL WHERE session_ref=@session(?1) AND pin_command_key IS NOT NULL",
    .Args = struct { session: rsql.SessionHead },
    .expect = .{ .at_most = 1 },
});

const pin_request = rsql.Read(.{
    .sql = "SELECT pinned FROM command WHERE command_key=?1",
    .Args = struct { key: []const u8 },
    .Row = struct { pinned: ?bool },
    .cardinality = .one,
});

pub fn latestTurnFromSql(comptime session: []const u8) []const u8 {
    return "FROM turn t @index(turn_session_latest) JOIN model_call o ON o.operation_id=t.operation_id " ++
        "WHERE t.session_ref=" ++ session ++ " ORDER BY t.turn_id DESC LIMIT 1";
}

pub fn retryOfferSql(comptime turn: []const u8, comptime operation: []const u8) []const u8 {
    const t = turn ++ ".";
    const o = operation ++ ".";
    const session = t ++ "session_ref";
    return "CASE WHEN " ++ t ++ "outcome_code IS NULL THEN NULL WHEN " ++
        t ++ "outcome_code NOT IN ('completed','cancelled','" ++ @import("../../failure_class.zig").ordered_input_limit ++ "') AND (" ++
        o ++ "resolution_code=" ++ t ++ "outcome_code OR (" ++ o ++ "resolution_code='context_overflow' AND " ++ t ++ "outcome_code='ResourceExceeded')) " ++
        "AND EXISTS(SELECT 1 FROM session target WHERE target.session_ref=" ++ session ++ " AND target.archive_seq IS NULL AND target.obligation_since IS NULL AND @served(target.provider)) " ++
        "AND EXISTS(SELECT 1 FROM conversation_entry entry @index(conversation_entry_activity_user) WHERE entry.session_ref=" ++ session ++ " AND entry.entry_kind=1) " ++
        "AND NOT " ++ rules.render(action_domain.sessionStopped(rules.of(session, .{}), rules.of("source_stop.admission_cutoff>=" ++ t ++ "first_admission_id", .{}))) ++
        " AND NOT " ++ @import("session_obligation.zig").backgroundSql(session) ++
        " AND NOT EXISTS(SELECT 1 FROM admission retried WHERE retried.retry_turn_id=" ++ t ++ "turn_id) THEN " ++ t ++ "turn_id END";
}

const retry_target = rsql.Read(.{
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",(SELECT " ++ retryOfferSql("t", "o") ++ " " ++ latestTurnFromSql("s.session_ref") ++ ") AS retry_offer FROM session s JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE s.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { session: rsql.SessionHead, retry_offer: ?rsql.Positive },
    .cardinality = .optional,
});

const retry_receipt = rsql.Read(.{
    .sql = "SELECT retry_turn_id FROM admission WHERE command_key=?1",
    .Args = struct { key: []const u8 },
    .Row = struct { retry_turn_id: rsql.Positive },
    .cardinality = .one,
});

fn readRetryReceipt(a: anytype, key: []const u8) !mutation_answer.SessionRetryObservation {
    var row: retry_receipt.Row = undefined;
    a.read(retry_receipt, .{ .key = key }, &row);
    try a.run();
    return .{ .retry_offer = row.retry_turn_id.get() };
}

pub fn SaveSessionControl(comptime kind: cli_value.CommandKind) type {
    const spec = switch (kind) {
        .session_pin => .{ .Request = command_input.SessionPinCommand, .Reply = SessionPinReply, .Rejection = mutation_answer.SessionPinRejection, .Target = target_session },
        .session_retry => .{ .Request = command_input.SessionRetryCommand, .Reply = command_reply.SessionRetryReply, .Rejection = mutation_answer.SessionRetryRejection, .Target = retry_target },
        else => @compileError("expected a pin or retry command"),
    };
    const Request = spec.Request;
    const Rejection = spec.Rejection;
    const Target = spec.Target;
    const Change = if (kind == .session_pin) session_pin.Change else void;
    const Decision = union(enum) { accept: Change, reject: Rejection };
    return struct {
        const Self = @This();
        pub const path: transition.Path = .edge;
        pub const rounds = transition.rounds(.{ .saved = .{.always}, .facts = .{.branch} });
        pub const round_budget = 2;
        pub const commit: transition.Commit = .transaction;
        pub fn owner(t: *const Self) transition.Owner {
            return transition.ownerOf(t.input.command.session.slice());
        }
        pub const begin: ?rounds.At = .saved;
        pub const Input = struct { command: *const Request };
        pub const Result = spec.Reply;
        pub const Ordinary = store_core.Ordinary.none;
        pub const Guards = error{};
        pub const Declined = error{};

        input: Input,
        saved: saved_command.Result = null,
        target: Target.Result = null,
        pin: if (kind == .session_pin) pin_record.Result else void = if (kind == .session_pin) null else {},
        digest: [32]u8 = undefined,
        answer: StoredAnswer = undefined,
        reply: Result = undefined,

        fn accepted(request: *const Request, replayed: bool) Result {
            return .{ .accepted = if (kind == .session_pin) .{ .replayed = replayed, .pinned = request.pinned } else .{ .replayed = replayed, .retry_offer = request.retry_offer } };
        }

        fn decide(t: *const Self, request: *const Request) Decision {
            if (!session_id.valid(request.session.slice())) return .{ .reject = .invalid_session_reference };
            const target = t.target orelse return .{ .reject = .unknown_session };
            switch (kind) {
                .session_pin => {
                    const rank = if (t.pin) |row| row.command_seq else null;
                    const change = session_pin.decide(target.archive_state, if (rank) |p| p.get() else null, request.pinned) catch |err| return .{ .reject = switch (err) {
                        error.SessionArchiving => .session_archiving,
                        error.SessionArchived => .session_archived,
                    } };
                    return .{ .accept = change };
                },
                .session_retry => {
                    if (target.retry_offer) |offer| if (offer.get() == request.retry_offer) return .{ .accept = {} };
                    return .{ .reject = .retry_unavailable };
                },
                else => unreachable,
            }
        }

        fn applyChange(t: *const Self, r: *transition.Round(Self), request: *const Request, change: Change) !void {
            const key = request.key.slice();
            const session = t.target.?.session;
            switch (kind) {
                .session_pin => {
                    switch (change) {
                        .keep => {},
                        .pin => r.write(update_pin, .{ .session = session, .key = key }),
                        .unpin => r.write(clear_pin, .{ .session = session }),
                    }
                },
                .session_retry => {
                    const admission_id = try r.identity(.admission_id);
                    r.write(sourced_input.admit_retry, .{ .admission_id = admission_id, .session = session, .key = key, .retry_turn_id = request.retry_offer });
                    (try r.positions(session)).event(.{ .input_admitted = .{ .admission = admission_id, .at = try r.second() } });
                },
                else => unreachable,
            }
        }

        pub fn step(t: *Self, r: *transition.Round(Self), ran: ?rounds.At) !transition.Next(Self) {
            const request = t.input.command;
            const key = request.key.slice();
            const session = request.session.slice();
            const at = ran orelse {
                t.digest = request.semanticDigest();
                r.resetDeclarations();
                try lookupMutation(r, key, &t.saved);
                return .{ .round = .saved };
            };
            if (at == .saved) {
                switch (try classify(Rejection, &t.saved, kind, session, &t.digest)) {
                    .fresh => {},
                    .conflict => return .{ .done = .conflict },
                    .accepted => return .{ .done = accepted(request, true) },
                    .rejected => |code| return .{ .done = .{ .rejected = .{ .replayed = true, .code = code } } },
                }
                if (session_id.valid(session)) {
                    r.read(Target, .{ .session = session }, &t.target);
                    if (kind == .session_pin) r.read(pin_record, .{ .session = session }, &t.pin);
                }
                return .{ .round = .facts };
            }
            const decision = t.decide(request);
            t.answer = .{ .accepted = decision == .accept };
            if (decision == .reject) try t.answer.code.set(@tagName(decision.reject));
            const detail: Detail = if (kind == .session_pin and decision == .accept) .{ .pinned = request.pinned } else .{};
            try queueCommand(r, key, kind, session, &t.digest, null, null, &t.answer, detail);
            t.reply = switch (decision) {
                .accept => |change| reply: {
                    try t.applyChange(r, request, change);
                    break :reply accepted(request, false);
                },
                .reject => |code| .{ .rejected = .{ .replayed = false, .code = code } },
            };
            if (r.faults().before_commit) return error.InjectedCommitFailure;
            return .commit;
        }

        pub fn committed(t: *const Self) Result {
            return t.reply;
        }
    };
}

const selected_model = rsql.Read(.{
    .sql = "SELECT provider,model FROM session WHERE session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { provider: connection.Name, model: Bounded(@import("../../model_capability.zig").max_model_bytes) },
    .cardinality = .optional,
});

const target_session = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.sessionHeadColumnsOf("session") ++ ",@served(provider) AS served," ++ archive_membership.stateSql("session") ++ " AS archive_state," ++
        history_import_domain.importingSql("session.session_ref") ++ " AS importing FROM session JOIN session_state session_state ON session_state.session_ref=session.session_ref WHERE session.session_ref=?1 AND (?2 IS NULL OR session.birth_id=?2)",
    .Args = struct { session: []const u8, birth: ?u64 = null },
    .Row = struct { session: rsql.SessionHead, served: bool, archive_state: session_archive.State, importing: bool },
    .cardinality = .optional,
});

fn readTarget(a: anytype, session: []const u8, destination: *target_session.Result) void {
    destination.* = null;
    if (session_id.valid(session)) a.read(target_session, .{ .session = session }, destination);
}

fn validId(id: u64) bool {
    return id != 0 and id <= std.math.maxInt(i64);
}

pub fn unresolvedModelOperationSql(comptime operation: []const u8) []const u8 {
    return operation ++ ".resolution_code IS NULL";
}

pub fn currentModelOperationSql(comptime operation: []const u8, comptime turn: []const u8) []const u8 {
    return turn ++ ".turn_id=" ++ operation ++ ".turn_id AND " ++ turn ++ ".session_ref=" ++ operation ++ ".session_ref AND " ++ turn ++ ".operation_id=" ++ operation ++ ".operation_id AND " ++ turn ++ ".outcome_code IS NULL";
}

const interruption_operation = rsql.Read(.{
    .sql = "SELECT o.turn_id,o.session_ref," ++ unresolvedModelOperationSql("o") ++ " AS unresolved,EXISTS(SELECT 1 FROM turn t WHERE " ++
        currentModelOperationSql("o", "t") ++ ") AS current FROM model_call o WHERE o.operation_id=?1",
    .Args = struct { operation_id: u64 },
    .Row = struct { turn_id: rsql.Positive, session_ref: Bounded(session_id.max_reference_bytes), unresolved: bool, current: bool },
    .cardinality = .optional,
});

pub fn pendingAdmissionAfterStop(comptime session: rules.Expr) rules.Expr {
    return rules.of("EXISTS(SELECT 1 FROM admission WHERE session_ref={session} AND turn_id IS NULL AND admission_id>coalesce({cutoff},0))", .{ .session = session, .cutoff = newestStopCutoff(session) });
}

test "stop cutoff and pending-after-stop rules render the text the stop statements were built from" {
    try std.testing.expectEqualStrings("SELECT admission_cutoff FROM command WHERE session_ref=?1 ORDER BY admission_cutoff DESC LIMIT 1", session_stop_cutoff_sql);
    try std.testing.expectEqualStrings("(SELECT admission_cutoff FROM command WHERE session_ref=work_session.session_ref ORDER BY admission_cutoff DESC LIMIT 1)", comptime rules.render(newestStopCutoff(rules.of("work_session.session_ref", .{}))));
    try std.testing.expectEqualStrings("EXISTS(SELECT 1 FROM admission WHERE session_ref=?1 AND turn_id IS NULL AND admission_id>coalesce((SELECT admission_cutoff FROM command WHERE session_ref=?1 ORDER BY admission_cutoff DESC LIMIT 1),0))", comptime rules.render(pendingAdmissionAfterStop(rules.of("?1", .{}))));
    try std.testing.expectEqualStrings("EXISTS(SELECT 1 FROM admission WHERE session_ref=work_session.session_ref AND turn_id IS NULL AND admission_id>coalesce((SELECT admission_cutoff FROM command WHERE session_ref=work_session.session_ref ORDER BY admission_cutoff DESC LIMIT 1),0))", comptime rules.render(pendingAdmissionAfterStop(rules.of("work_session.session_ref", .{}))));
}

const applicable_pending = rsql.Read(.{
    .sql = "SELECT " ++ rules.render(pendingAdmissionAfterStop(rules.of("?1", .{}))) ++ " AS pending",
    .Args = struct { session: []const u8 },
    .Row = struct { pending: bool },
    .cardinality = .one,
});

const interruption_target = rsql.Read(.{
    .sql = "SELECT target,turn_id,operation_id FROM command WHERE command_key=?1",
    .Args = struct { key: []const u8 },
    .Row = struct { target: Bounded(session_id.max_reference_bytes), turn_id: ?i64, operation_id: ?i64 },
    .cardinality = .one,
});

const interrupt_operation = model_attempt.Write(.{
    .end = .resolution,
    .set = "retry_due_at_ms=NULL," ++ store_schema.resolutionIs("resolution_code", .interrupted) ++ ",interrupted_by_command_key=?2",
    .where = "operation_id=?1 AND session_ref=@session(?3) AND resolution_code IS NULL",
    .Args = struct { operation_id: u64, command_key: []const u8, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.InterruptionTargetChanged } },
    .effect = .{ .resolves = .interrupted },
});

fn modelInterruptionTarget(row: *const interruption_target.Row) error{CorruptStore}!ModelInterruptionTarget {
    var target: ModelInterruptionTarget = .{ .session = .{}, .turn_id = 0, .operation_id = 0 };
    target.session.set(row.target.slice()) catch unreachable;
    target.turn_id = try requestId(row.turn_id);
    target.operation_id = try requestId(row.operation_id);
    return target;
}

fn interruptionRejection(
    command: *const command_input.ModelInterruptionCommand,
    target: target_session.Result,
    operation: interruption_operation.Result,
) ?mutation_answer.ModelInterruptionRejection {
    if (!session_id.valid(command.session.slice())) return .invalid_session_reference;
    if (!validId(command.turn_id) or !validId(command.operation_id)) return .invalid_target;
    if (target == null) return .unknown_session;
    const found = operation orelse return .unknown_operation;
    if (found.turn_id.get() != command.turn_id or !found.session_ref.eql(command.session.slice())) return .target_mismatch;
    if (!found.unresolved) return .operation_resolved;
    if (!found.current) return .target_mismatch;
    return null;
}

pub const InterruptModel = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .replay = .{.branch} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const InterruptModel) transition.Owner {
        return transition.ownerOf(t.input.command.session.slice());
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { command: *const command_input.ModelInterruptionCommand };
    pub const Result = ModelInterruptionReply;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{InterruptionTargetChanged};
    pub const Declined = error{};

    input: Input,
    digest: [32]u8 = undefined,
    saved: saved_command.Result = undefined,
    target: target_session.Result = null,
    operation: interruption_operation.Result = null,
    pending: applicable_pending.Result = .{ .pending = false },
    saved_target: interruption_target.Result = undefined,
    answer: StoredAnswer = undefined,
    reply: ModelInterruptionReply = undefined,
    trace: ?store_core.ControlTrace = null,

    pub fn step(t: *InterruptModel, r: *transition.Round(InterruptModel), ran: ?rounds.At) !transition.Next(InterruptModel) {
        const command = t.input.command;
        const session = command.session.slice();
        const at = ran orelse {
            t.digest = command.semanticDigest();
            r.resetDeclarations();
            try lookupMutation(r, command.key.slice(), &t.saved);
            if (validId(command.turn_id) and validId(command.operation_id)) {
                readTarget(r, session, &t.target);
                if (session_id.valid(session)) {
                    r.read(interruption_operation, .{ .operation_id = command.operation_id }, &t.operation);
                    r.read(applicable_pending, .{ .session = session }, &t.pending);
                }
            }
            return .{ .round = .facts };
        };
        if (at == .replay) {
            const named = try modelInterruptionTarget(&t.saved_target);
            if (!named.session.eql(session) or named.turn_id != command.turn_id or named.operation_id != command.operation_id) return error.CorruptStore;
            return .{ .done = t.reply };
        }
        const replay = try classify(mutation_answer.ModelInterruptionRejection, &t.saved, .model_interruption, session, &t.digest);
        if (replay != .fresh) {
            t.reply = switch (replay) {
                .fresh => unreachable,
                .conflict => .conflict,
                .accepted => .{ .accepted = .{ .replayed = true } },
                .rejected => |code| .{ .rejected = .{ .replayed = true, .code = code } },
            };
            if (replay == .conflict) return .{ .done = t.reply };
            r.read(interruption_target, .{ .key = command.key.slice() }, &t.saved_target);
            return .{ .round = .replay };
        }

        const rejection = interruptionRejection(command, t.target, t.operation);
        t.answer = .{ .accepted = rejection == null };
        if (rejection) |code| try t.answer.code.set(@tagName(code));
        try queueCommand(r, command.key.slice(), .model_interruption, session, &t.digest, null, null, &t.answer, .{ .turn_id = command.turn_id, .operation_id = command.operation_id });
        if (rejection == null) {
            const head = t.target.?.session;
            try interrupt_operation.queue(r, .{ .operation_id = command.operation_id, .command_key = command.key.slice(), .session = head });
            if (!t.pending.pending) try turn_domain.queueCloseOr(r, try r.positions(head), command.turn_id, .cancelled, &failure_report.Report.empty, error.InterruptionTargetChanged);
        }
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        t.trace = r.faults().control_trace;
        t.reply = if (rejection) |code| .{ .rejected = .{ .replayed = false, .code = code } } else .{ .accepted = .{ .replayed = false } };
        return .commit;
    }

    pub fn committed(t: *const InterruptModel) Result {
        if (t.reply == .accepted) if (t.trace) |trace| trace.mark(.durable_acceptance);
        return t.reply;
    }
};

const permission_target_session = rsql.Read(.{
    .sql = "SELECT f.source_ref AS source,a.session_ref AS action_session FROM session s JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "LEFT JOIN action_operation a ON a.action_id=?2 " ++
        "LEFT JOIN session_inbox f @index(session_inbox_source) ON f.target_ref=s.session_ref AND f.kind='approval' AND f.source_id=?2 AND f.position IS NOT NULL " ++
        "WHERE s.session_ref=?1",
    .Args = struct { session: []const u8, action: u64 },
    .Row = struct { source: ?Bounded(session_id.bytes), action_session: ?Bounded(session_id.bytes) },
    .cardinality = .optional,
});

pub const PermissionTarget = permission_target_session.Result;

pub fn permissionTarget(a: anytype, command: *const command_input.PermissionDecisionCommand) !PermissionTarget {
    const session = command.session.slice();
    if (!session_id.valid(session) or !validId(command.action_id)) return null;
    var target: PermissionTarget = null;
    a.read(permission_target_session, .{ .session = session, .action = command.action_id }, &target);
    try a.run();
    return target;
}

const decision_action = rsql.Read(.{
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",a.authorized,a.background_position IS NOT NULL AS background," ++ rules.render(action_domain.actionStopped("a", "operation")) ++ " AS stopped,a.resolution_code IS NULL AS unresolved,(t.outcome_at=0 OR a.background_position IS NOT NULL) AS turn_open,a.parent_operation_id,t.turn_id " ++
        "FROM action_operation a JOIN session s ON s.session_ref=a.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "JOIN model_call operation ON operation.operation_id=a.parent_operation_id JOIN turn t ON t.turn_id=operation.turn_id WHERE a.action_id=?1 AND a.session_ref=?2",
    .Args = struct { action_id: u64, session: []const u8 },
    .Row = struct { session: rsql.SessionHead, authorized: bool, background: bool, stopped: bool, unresolved: bool, turn_open: bool, parent_operation_id: rsql.Positive, turn_id: rsql.Positive },
    .cardinality = .optional,
});

const external_decision_eligible = rsql.Read(.{
    .sql = "SELECT " ++ rules.render(action_domain.externalDecisionEligible("a", "t")) ++ " AS eligible FROM action_operation a " ++
        "JOIN model_call operation ON operation.operation_id=a.parent_operation_id JOIN turn t ON t.turn_id=operation.turn_id WHERE a.action_id=?1 AND a.session_ref=?2",
    .Args = struct { action_id: u64, session: []const u8 },
    .Row = struct { eligible: bool },
    .cardinality = .optional,
});

const allow_action = rsql.Write(.{
    .sql = "UPDATE action_operation SET authorized=1,decided_at=@now WHERE action_id=?1 AND session_ref=@session(?2) AND authorized=0 AND resolution_code IS NULL",
    .Args = struct { action_id: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.ActionSelectionChanged } },
});

const deny_action = rsql.Write(.{
    .sql = "UPDATE action_operation SET resolution_code='denied',resolution_content_id=?2,acceptance_position=?3,resolved_at=@now " ++
        "WHERE action_id=?1 AND session_ref=@session(?4) AND resolution_code IS NULL",
    .Args = struct { action_id: u64, content_id: u64, position: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.ActionSelectionChanged } },
});

const denial_text = "Permission denied.";

const denial: content_domain.Import = blk: {
    @setEvalBranchQuota(1_000_000);
    break :blk .ofBytes(denial_text, false);
};

fn decisionRejection(
    command: *const command_input.PermissionDecisionCommand,
    target: PermissionTarget,
    action: decision_action.Result,
    automatic: bool,
    external_eligible: external_decision_eligible.Result,
) ?mutation_answer.PermissionDecisionRejection {
    if (!session_id.valid(command.session.slice())) return .invalid_session_reference;
    if (!validId(command.action_id)) return .invalid_target;
    const addressed = target orelse return .unknown_session;
    const found = action orelse return .unknown_action;
    if (!command.session.eql(&found.session.ref)) {
        const source = addressed.source orelse return .target_mismatch;
        if (!source.eql(&found.session.ref)) return .target_mismatch;
    }
    if (automatic) {
        if (found.authorized or !found.unresolved or !found.turn_open) return .action_not_pending;
    } else if (!(external_eligible orelse return .action_not_pending).eligible) return .action_not_pending;
    return null;
}

pub const DecidePermission = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .payload = .{.paged} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const DecidePermission) transition.Owner {
        if (t.input.target) |target| if (target.action_session) |ref| return transition.ownerOf(ref.slice());
        return transition.ownerOf(t.input.command.session.slice());
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct {
        command: *const command_input.PermissionDecisionCommand,
        target: PermissionTarget,
        denial_reason: ?[]const u8,
    };
    pub const Result = PermissionDecisionReply;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    final_input: sourced_input.Final = .{},
    digest: [32]u8 = undefined,
    saved: saved_command.Result = undefined,
    action: decision_action.Result = null,
    external_eligible: external_decision_eligible.Result = null,
    content: content_domain.Import = denial,
    answer: StoredAnswer = undefined,
    rejection: ?mutation_answer.PermissionDecisionRejection = null,
    trace: ?store_core.ControlTrace = null,

    pub fn step(t: *DecidePermission, r: *transition.Round(DecidePermission), ran: ?rounds.At) !transition.Next(DecidePermission) {
        const command = t.input.command;
        const session = command.session.slice();
        if (ran == null) {
            t.digest = command.semanticDigest();
            r.resetDeclarations();
            try lookupMutation(r, command.key.slice(), &t.saved);
            if (t.input.target) |*target| if (target.action_session) |*ref| {
                r.read(decision_action, .{ .action_id = command.action_id, .session = ref.slice() }, &t.action);
                if (t.input.denial_reason == null) r.read(external_decision_eligible, .{ .action_id = command.action_id, .session = ref.slice() }, &t.external_eligible);
            };
            if (command.decision == .deny) {
                if (t.input.denial_reason) |reason| t.content = .ofBytes(reason, false);
                content_domain.lookup(r, &t.content);
            }
            return .{ .round = .facts };
        }
        switch (try classify(mutation_answer.PermissionDecisionRejection, &t.saved, .permission_decision, session, &t.digest)) {
            .fresh => {},
            .conflict => return .{ .done = .conflict },
            .accepted => return .{ .done = .{ .accepted = .{ .replayed = true } } },
            .rejected => |code| return .{ .done = .{ .rejected = .{ .replayed = true, .code = code } } },
        }

        if (t.input.denial_reason == null and t.action != null and t.external_eligible == null) return error.CorruptStore;
        t.rejection = decisionRejection(command, t.input.target, t.action, t.input.denial_reason != null, t.external_eligible);
        t.answer = .{ .accepted = t.rejection == null };
        if (t.rejection) |code| try t.answer.code.set(@tagName(code));
        const denied_id = if (t.rejection == null and command.decision == .deny) denied: {
            if (r.faults().content_import) return error.InjectedContentImportFailure;
            break :denied try content_domain.ContentCopy.saveBytes(r, &t.content, t.input.denial_reason orelse denial_text) orelse return .{ .round = .payload };
        } else null;
        try queueCommand(r, command.key.slice(), .permission_decision, session, &t.digest, null, null, &t.answer, .{ .action_id = command.action_id, .decision = command.decision });
        if (t.rejection == null) try t.applyDecision(r, denied_id);
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        t.trace = r.faults().control_trace;
        return .commit;
    }

    fn applyDecision(t: *DecidePermission, r: *transition.Round(DecidePermission), denied_id: ?u64) !void {
        const command = t.input.command;
        const found = &t.action.?;
        const head = found.session;
        switch (command.decision) {
            .allow_once => {
                r.write(allow_action, .{ .action_id = command.action_id, .session = head });
                app_call_domain.allowed(r, command.action_id, head);
            },
            .deny => {
                const positions = try r.positions(head);
                const content_id = denied_id.?;
                const position = try positions.take(1);
                if (!found.background) positions.added(.{ .result = t.content.sized() });
                r.write(deny_action, .{ .action_id = command.action_id, .content_id = content_id, .position = position, .session = head });
                action_domain.queueAction(r, head, command.action_id, .{ .primary = .{
                    .cause = .{ .tool = if (t.input.denial_reason == null) .denied else .superseded },
                    .effect = .excluded,
                } });
                positions.event(.{ .call_answered = .{ .operation = found.parent_operation_id.get(), .background = found.background, .attempted = false } });
                if (!found.background) tool_fulfillment.placeGroup(r, positions, found.parent_operation_id.get(), position);
                try t.final_input.admit(r, &found.session, command.action_id, content_id, t.content.sized(), .{ .background = found.background, .stopped = found.stopped });
                try turn_domain.queueContinuation(r, found.turn_id.get(), head);
            },
        }
    }

    pub fn committed(t: *const DecidePermission) Result {
        if (t.rejection) |code| return .{ .rejected = .{ .replayed = false, .code = code } };
        if (t.trace) |trace| trace.mark(.durable_acceptance);
        return .{ .accepted = .{ .replayed = false } };
    }
};

const ExistingCommand = struct {
    kind: cli_value.CommandKind,
    target: Bounded(session_id.max_reference_bytes),
    digest: [32]u8,
    accepted: bool,
    code: Bounded(outcome_code.max_bytes),
    revision: u64,
    created: bool,
    primary_content_id: ?i64,
};

fn Replay(comptime Rejection: type) type {
    return union(enum) {
        fresh,
        conflict,
        accepted: ExistingCommand,
        rejected: Rejection,
    };
}

const command_by_key = "SELECT kind,target,input_digest,accepted,code,revision,created,primary_content_id,missing_settings,0 AS claimed_key FROM command WHERE command_key=?1";
const target_command = rsql.Read(.{
    .sql = command_by_key ++ " AND target=?2",
    .Args = struct { key: []const u8, target: []const u8 },
    .Row = saved_command.Row,
    .cardinality = .optional,
});

pub const saved_command = rsql.Read(.{
    .sql = command_by_key,
    .Args = struct { key: []const u8 },
    .Row = struct {
        kind: u8,
        target: Bounded(session_id.max_reference_bytes),
        input_digest: [32]u8,
        accepted: bool,
        code: Bounded(outcome_code.max_bytes),
        revision: u64,
        created: bool,
        primary_content_id: ?rsql.Positive,
        missing_settings: ?u8,
        claimed_key: bool,
    },
    .cardinality = .optional,
});

const mutation_key = rsql.Read(.{
    .sql = "SELECT coalesce(c.kind,0) AS kind,coalesce(c.target,b.target_ref) AS target,coalesce(c.input_digest,b.input_digest) AS input_digest," ++
        "coalesce(c.accepted,0) AS accepted,coalesce(c.code,'') AS code,coalesce(c.revision,0) AS revision,coalesce(c.created,0) AS created," ++
        "c.primary_content_id,c.missing_settings,c.command_key IS NULL AS claimed_key FROM @rows(?1) k " ++
        "LEFT JOIN command c ON c.command_key=k.command_key LEFT JOIN birth_reservation b ON b.command_key=k.command_key " ++
        "WHERE c.command_key IS NOT NULL OR b.command_key IS NOT NULL",
    .Args = rsql.RowListOf(struct { command_key: rsql.RowText(idempotency_key.max_bytes) }, 1),
    .Row = saved_command.Row,
    .cardinality = .optional,
});

pub noinline fn lookupMutation(r: anytype, key: []const u8, destination: *saved_command.Result) !void {
    const keys = try r.declarationArena().create(mutation_key.Args.Buffer);
    keys.* = .{};
    keys.add(.{ .command_key = .{ .bytes = key } });
    r.read(mutation_key, keys.args(), destination);
}

fn savedMissing(saved: *const saved_command.Result) error{CorruptStore}!?required_settings.Missing {
    const row = if (saved.*) |*row| row else return error.CorruptStore;
    const named = std.mem.eql(u8, row.code.slice(), "missing_settings");
    const value = row.missing_settings orelse return if (named) error.CorruptStore else null;
    if (!named) return error.CorruptStore;
    return try required_settings.Missing.fromStored(value);
}

pub noinline fn lookupCommand(a: anytype, key: []const u8, destination: *saved_command.Result) void {
    a.read(saved_command, .{ .key = key }, destination);
}

fn savedAnswer(saved: *const saved_command.Result) error{CorruptStore}!?ExistingCommand {
    const row = if (saved.*) |*row| row else return null;
    if (row.claimed_key) return null;
    return .{
        .kind = command_replay.kindOf(row.kind) orelse return error.CorruptStore,
        .target = row.target,
        .digest = row.input_digest,
        .accepted = row.accepted,
        .code = row.code,
        .revision = row.revision,
        .created = row.created,
        .primary_content_id = if (row.primary_content_id) |id| @intCast(id.get()) else null,
    };
}

pub fn classify(
    comptime Rejection: type,
    saved: *const saved_command.Result,
    kind: cli_value.CommandKind,
    target: []const u8,
    digest: *const [32]u8,
) error{CorruptStore}!Replay(Rejection) {
    if (saved.*) |*row| if (row.claimed_key) return .conflict;
    const existing = try savedAnswer(saved);
    const facts: ?command_replay.Saved = if (existing) |*row| .{
        .kind = row.kind,
        .target = row.target.slice(),
        .digest = row.digest,
        .accepted = row.accepted,
        .code = row.code.slice(),
    } else null;
    return switch (try command_replay.classify(Rejection, facts, kind, target, digest)) {
        .fresh => .fresh,
        .conflict => .conflict,
        .accepted => .{ .accepted = existing orelse unreachable },
        .rejected => |code| .{ .rejected = code },
    };
}

pub const pending_messages = rsql.Read(.{
    .sql = pending_message_count_sql,
    .Args = struct { session: []const u8, cutoff: u64 },
    .Row = struct { pending: u64 },
    .cardinality = .each,
});

pub const stop_cutoff = rsql.Read(.{
    .sql = session_stop_cutoff_sql,
    .Args = struct { session: []const u8 },
    .Row = struct { admission_cutoff: u64 },
    .cardinality = .each,
});

const command_columns = "command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq,missing_settings," ++
    "turn_id,operation_id,action_id,decision,archived,pinned,selection,selection_position,resolution_position";

const CommandArgs = struct {
    key: []const u8,
    kind: u8,
    target: []const u8,
    digest: [32]u8,
    primary_content_id: ?u64,
    secondary_content_id: ?u64,
    accepted: bool,
    code: []const u8,
    revision: u64,
    created: bool,
    command_seq: u64,
    missing_settings: ?u8,
    turn_id: ?i64,
    operation_id: ?i64,
    action_id: ?i64,
    decision: ?mutation_answer.PermissionDecision,
    archived: ?bool,
    pinned: ?bool,
    selection: ?@FieldType(Detail, "selection"),
    selection_position: ?u64,
    resolution_position: ?u64,
};

const insert_command = rsql.Write(.{
    .sql = "INSERT INTO command(" ++ command_columns ++ ") VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19,?20,?21)",
    .Args = CommandArgs,
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const Stop = struct { session: rsql.SessionHead, selected_turn_id: ?u64, admission_cutoff: u64, position: u64, parent_caused: bool, action_cutoff: u64 };

const StopArgs = blk: {
    const command_fields = @typeInfo(CommandArgs).@"struct";
    const names = command_fields.field_names.* ++ [_][]const u8{ "session", "selected_turn_id", "admission_cutoff", "position", "parent_caused", "action_cutoff" };
    const types = command_fields.field_types.* ++ [_]type{ rsql.SessionHead, ?u64, u64, u64, bool, u64 };
    break :blk @Struct(.auto, null, &names, &types, &@splat(.{}));
};

const insert_stop = rsql.Write(.{
    .sql = "INSERT INTO command(" ++ command_columns ++ ",session_ref,selected_turn_id,admission_cutoff,stop_position,stopped_at,parent_caused,action_cutoff) " ++
        "VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19,?20,?21,@session(?22),?23,?24,?25,@now,?26,?27)",
    .Args = StopArgs,
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

fn commandArgs(
    key: []const u8,
    kind: cli_value.CommandKind,
    target: []const u8,
    digest: *const [32]u8,
    primary_content_id: ?u64,
    secondary_content_id: ?u64,
    answer: *const StoredAnswer,
    detail: Detail,
    seq: u64,
) CommandArgs {
    return .{
        .key = key,
        .kind = command_replay.codeOf(kind),
        .target = target,
        .digest = digest.*,
        .primary_content_id = primary_content_id,
        .secondary_content_id = secondary_content_id,
        .accepted = answer.accepted,
        .code = answer.code.slice(),
        .revision = answer.revision,
        .created = answer.created,
        .command_seq = seq,
        .missing_settings = if (answer.missing) |missing| missing.stored() else null,
        .turn_id = storedId(detail.turn_id),
        .operation_id = storedId(detail.operation_id),
        .action_id = storedId(detail.action_id),
        .decision = detail.decision,
        .archived = detail.archived,
        .pinned = detail.pinned,
        .selection = detail.selection,
        .selection_position = detail.selection_position,
        .resolution_position = detail.resolution_position,
    };
}

pub noinline fn queueCommand(
    a: anytype,
    key: []const u8,
    kind: cli_value.CommandKind,
    target: []const u8,
    digest: *const [32]u8,
    primary_content_id: ?u64,
    secondary_content_id: ?u64,
    answer: *const StoredAnswer,
    detail: Detail,
) !void {
    a.write(insert_command, commandArgs(key, kind, target, digest, primary_content_id, secondary_content_id, answer, detail, try a.identity(.command_seq)));
}

noinline fn queueStop(a: anytype, key: []const u8, kind: cli_value.CommandKind, target: []const u8, digest: *const [32]u8, answer: *const StoredAnswer, detail: Detail, stop: Stop) !u64 {
    const seq = try a.identity(.command_seq);
    const row = commandArgs(key, kind, target, digest, null, null, answer, detail, seq);
    var args: StopArgs = undefined;
    inline for (@typeInfo(CommandArgs).@"struct".field_names) |name| @field(args, name) = @field(row, name);
    args.session = stop.session;
    args.selected_turn_id = stop.selected_turn_id;
    args.admission_cutoff = stop.admission_cutoff;
    args.position = stop.position;
    args.parent_caused = stop.parent_caused;
    args.action_cutoff = stop.action_cutoff;
    a.write(insert_stop, args);
    return seq;
}

const recovery_range_sql =
    "a.session_ref=m.session_ref AND a.resolution_code='indeterminate' " ++
    "AND a.parent_operation_id BETWEEN (SELECT first_operation.operation_id " ++
    "FROM model_call first_operation @index(model_call_turn_history) " ++
    "WHERE first_operation.turn_id=m.turn_id ORDER BY first_operation.operation_id LIMIT 1) AND t.operation_id";

const message_observation = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT m.session_ref,m.content_id,m.admission_id,m.command_key,m.turn_id,t.operation_id,o.attempt_ordinal," ++
        "t.outcome_code,t.outcome_content_id,CASE WHEN m.turn_id IS NULL THEN (" ++
        "SELECT stopped.command_key FROM command stopped WHERE stopped.session_ref=m.session_ref " ++
        "AND m.admission_id<=stopped.admission_cutoff ORDER BY stopped.command_seq LIMIT 1) END AS excluding_stop," ++
        content_domain.Field.columns("input", "m.content_id") ++ ",answer.byte_length AS answer_length,answer.digest AS answer_digest," ++
        "s.created_at,m.admitted_at,EXISTS(SELECT 1 FROM action_operation a @index(action_operation_indeterminate) WHERE " ++ recovery_range_sql ++ ") AS has_recovery " ++
        "FROM admission m " ++ content_domain.Field.join("input", "m.content_id") ++ "JOIN session s ON s.session_ref=m.session_ref " ++
        "LEFT JOIN turn t ON t.turn_id=m.turn_id " ++
        "LEFT JOIN model_call o ON o.operation_id=t.operation_id " ++
        content_domain.Field.join("answer", "t.outcome_content_id") ++
        "WHERE m.command_key=?1 AND m.source_kind IS NOT NULL",
    .Args = struct { key: []const u8 },
    .Row = struct {
        session_ref: Bounded(session_id.max_reference_bytes),
        content_id: rsql.Positive,
        admission_id: rsql.Positive,
        command_key: Bounded(128),
        turn_id: ?rsql.Positive,
        operation_id: ?rsql.Positive,
        attempt_ordinal: ?rsql.Positive,
        outcome_code: ?Bounded(outcome_code.max_bytes),
        outcome_content_id: ?rsql.Positive,
        excluding_stop: ?Bounded(128),
        input_ref: rsql.Positive,
        input_length: ?u64,
        input_digest: ?[32]u8,
        input_private: ?bool,
        input_form: ?u8,
        answer_length: ?u64,
        answer_digest: ?[32]u8,
        created_at: rsql.Positive,
        admitted_at: rsql.Positive,
        has_recovery: bool,
    },
    .cardinality = .optional,
});

const permission_target = rsql.Read(.{
    .sql = "SELECT action_id,decision FROM command WHERE command_key=?1",
    .Args = struct { key: []const u8 },
    .Row = struct { action_id: ?i64, decision: ?mutation_answer.PermissionDecision },
    .cardinality = .one,
});

pub fn observeCommand(a: anytype, key: []const u8, observation: *CommandObservation) !void {
    var saved: saved_command.Result = undefined;
    lookupCommand(a, key, &saved);
    var message: message_observation.Result = undefined;
    a.read(message_observation, .{ .key = key }, &message);
    var work: report_domain.WorkRead = .{ .session = "" };
    work.queuePending(a, key);
    try store_access.runNamed(a, report_domain.pending_failures, error.StatementFailed);
    const command = try savedAnswer(&saved) orelse {
        observation.* = .{ .status = .absent };
        return;
    };
    observation.* = .{
        .status = if (command.accepted) .accepted else .rejected,
        .target = command.target,
        .code = command.code,
    };
    switch (command.kind) {
        .configure => {
            observation.kind = .{ .configure = .{ .revision = command.revision, .created = command.created } };
            if (command.accepted and command_replay.owesChoice(command.created, command_replay.skillsOf(command.code.slice()) != null)) {
                var choice: choice_read.Result = null;
                a.read(choice_read, .{ .session = command.target.slice(), .revision = command.revision }, &choice);
                try a.run();
                observation.kind.configure.choice = choice orelse return error.CorruptStore;
            }
        },
        .message => {
            observation.kind = .{ .message = null };
            if (!command.accepted) return;
            const accepted = try acceptedMessage(command.target.slice(), command.primary_content_id, &message);
            var found: MessageObservation = .{ .content = accepted.content, .queue = accepted.queue, .admitted_at = accepted.row.admitted_at.get() };
            if (accepted.row.has_recovery) try readRecovery(a, key, &found.recovery);
            switch (accepted.queue.state) {
                .queued, .processing => {
                    try work.advanceFor(command.target.slice());
                    try report_domain.readWorks(a, (&work)[0..1]);
                    const current = try work.work(accepted.row.created_at.get(), std.math.cast(u64, try store_core.readUnixMilliseconds(a.store.io)) orelse return error.IntegerOutOfRange);
                    if (accepted.queue.state == .processing and current.turn != accepted.queue.state.processing.turn_id) return error.CorruptStore;
                    found.work = current;
                },
                else => {},
            }
            observation.kind.message = found;
        },
        .session_stop => {
            observation.kind = .{ .session_stop = null };
            if (!command.accepted) return;
            var row: stop_selection.Row = undefined;
            a.read(stop_selection, .{ .key = key }, &row);
            try a.run();
            observation.kind.session_stop = stopObservation(&row);
        },
        .session_archive => {
            observation.kind = .{ .session_archive = null };
            if (!command.accepted) return;
            var request: archive_request.Row = undefined;
            a.read(archive_request, .{ .key = key }, &request);
            try a.run();
            var completion: mutation_answer.SessionStopCompletion = .completed;
            const archived = request.archived orelse return error.CorruptStore;
            if (archived) {
                var selection: stop_selection.Row = undefined;
                a.read(stop_selection, .{ .key = key }, &selection);
                try a.run();
                completion = stopObservation(&selection).completion;
            }
            observation.kind.session_archive = .{ .archived = archived, .completion = completion };
        },
        .session_retry => {
            observation.kind = .{ .session_retry = if (command.accepted) try readRetryReceipt(a, key) else null };
        },
        .session_pin => {
            observation.kind = .{ .session_pin = null };
            if (!command.accepted) return;
            var request: pin_request.Row = undefined;
            a.read(pin_request, .{ .key = key }, &request);
            try a.run();
            observation.kind.session_pin = .{ .pinned = request.pinned orelse return error.CorruptStore };
        },
        .model_interruption => {
            var row: interruption_target.Row = undefined;
            a.read(interruption_target, .{ .key = key }, &row);
            try a.run();
            observation.kind = .{ .model_interruption = try modelInterruptionTarget(&row) };
        },
        .action_stop => {
            observation.kind = .{ .action_stop = try @import("action_stop.zig").readSaved(a, key) };
        },
        .action_background => {
            observation.kind = .{ .action_background = try @import("action_control.zig").readSaved(a, key) };
        },
        .permission_decision => {
            var row: permission_target.Row = undefined;
            a.read(permission_target, .{ .key = key }, &row);
            try a.run();
            observation.kind = .{ .permission_decision = .{
                .action_id = try requestId(row.action_id),
                .decision = row.decision orelse return error.CorruptStore,
            } };
        },
    }
}

const AcceptedMessageRead = struct {
    content: content_value.Available,
    queue: AcceptedMessageQueue,
    row: *const message_observation.Row,
};

fn acceptedMessage(target: []const u8, content_id: ?i64, message: *const message_observation.Result) !AcceptedMessageRead {
    const row = if (message.*) |*found| found else return error.CorruptStore;
    const id = content_id orelse return error.CorruptStore;
    if (!row.session_ref.eql(target) or row.content_id.get() != id) return error.CorruptStore;
    const queue = try messageQueue(row);
    return .{
        .content = try content_parts.publicAvailable(try content_domain.Field.of(row, "input"), .{ .message = queue.admission_id }),
        .queue = queue,
        .row = row,
    };
}

test "an accepted Message observes its admission only when the row names its command's Session and input, and its queue follows the row's turn" {
    const Positive = rsql.Positive;
    const Row = message_observation.Row;
    const base: Row = .{
        .session_ref = try .from("abcdef"),
        .content_id = .of(7),
        .admission_id = .of(3),
        .command_key = try .from("key"),
        .turn_id = null,
        .operation_id = null,
        .attempt_ordinal = null,
        .outcome_code = null,
        .outcome_content_id = null,
        .excluding_stop = null,
        .input_ref = .of(7),
        .input_length = null,
        .input_digest = null,
        .input_private = null,
        .input_form = null,
        .answer_length = null,
        .answer_digest = null,
        .created_at = .of(11),
        .admitted_at = .of(13),
        .has_recovery = false,
    };
    const Want = union(enum) { corrupt, queued, excluded, processing };
    const Case = struct { row: ?Row, target: []const u8 = "abcdef", content_id: ?i64 = 7, want: Want, input: content_value.Available = .unavailable };
    var present = base;
    present.input_length = 5;
    present.input_digest = @splat(9);
    present.input_private = false;
    present.input_form = 0;
    var private = present;
    private.input_private = true;
    var stopped = base;
    stopped.excluding_stop = try .from("stop-key");
    var running = base;
    running.turn_id = Positive.of(4);
    running.operation_id = Positive.of(5);
    running.attempt_ordinal = Positive.of(1);
    var running_stopped = running;
    running_stopped.excluding_stop = try .from("stop-key");
    var running_unbound = running;
    running_unbound.operation_id = null;
    var other_session = base;
    other_session.session_ref = try .from("ghijkl");
    var other_content = base;
    other_content.content_id = .of(8);
    const cases = [_]Case{
        .{ .row = base, .want = .queued },
        .{ .row = present, .want = .queued, .input = .{ .value = .{ .text = .{ .length = 5, .digest = @splat(9) } } } },
        .{ .row = stopped, .want = .excluded },
        .{ .row = running, .want = .processing },
        .{ .row = null, .want = .corrupt },
        .{ .row = base, .content_id = null, .want = .corrupt },
        .{ .row = other_session, .want = .corrupt },
        .{ .row = base, .target = "ghijkl", .want = .corrupt },
        .{ .row = other_content, .want = .corrupt },
        .{ .row = base, .content_id = 8, .want = .corrupt },
        .{ .row = private, .want = .corrupt },
        .{ .row = running_stopped, .want = .corrupt },
        .{ .row = running_unbound, .want = .corrupt },
    };
    for (cases) |case| {
        const message: message_observation.Result = case.row;
        const got = acceptedMessage(case.target, case.content_id, &message) catch |err| {
            try std.testing.expectEqual(error.CorruptStore, err);
            try std.testing.expectEqual(Want.corrupt, case.want);
            continue;
        };
        try std.testing.expectEqual(@as(u64, 13), got.row.admitted_at.get());
        try std.testing.expectEqual(@as(u64, 3), got.queue.admission_id);
        try std.testing.expectEqualDeep(case.input, got.content);
        switch (case.want) {
            .corrupt => return error.TestExpectedError,
            .queued => try std.testing.expect(got.queue.state == .queued),
            .excluded => try std.testing.expectEqualStrings("session_stopped", got.queue.state.excluded.code.slice()),
            .processing => try std.testing.expectEqual(@as(u64, 4), got.queue.state.processing.turn_id),
        }
    }
}

fn messageQueue(row: *const message_observation.Row) !AcceptedMessageQueue {
    const projection = try projectMessage(row, if (row.excluding_stop) |*stop| stop.slice() else null);
    return switch (projection.state) {
        .pending => .{ .admission_id = projection.admission_id, .state = .queued },
        .excluded => blk: {
            var code: Bounded(outcome_code.max_bytes) = .{};
            try code.set("session_stopped");
            break :blk .{ .admission_id = projection.admission_id, .state = .{ .excluded = .{ .code = code } } };
        },
        .applied => |applied| blk: {
            const outcome = applied.outcome_code orelse
                break :blk .{ .admission_id = projection.admission_id, .state = .{ .processing = applied.binding } };
            break :blk switch (try TurnOutcome.decode(outcome.slice(), applied.outcome_content_id)) {
                .completed => |answer_id| .{ .admission_id = projection.admission_id, .state = .{ .completed = .{
                    .binding = applied.binding,
                    .answer = switch (try (turn_domain.TurnOutcome{ .completed = answer_id }).answer(row.answer_length, row.answer_digest)) {
                        .present => |found| .{ .length = found.length, .digest = found.digest },
                        .unavailable => null,
                        .none => unreachable,
                    },
                } } },
                .cancelled => .{ .admission_id = projection.admission_id, .state = .{ .cancelled = .{ .binding = applied.binding, .code = outcome } } },
                .retry_exhausted, .resource_exceeded, .failed => .{ .admission_id = projection.admission_id, .state = .{ .failed = .{ .binding = applied.binding, .code = outcome } } },
            };
        },
    };
}

const recovery_actions = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT a.action_id,a.parent_operation_id,a.call_ordinal,a.resolved_at," ++ reads_domain.call_line_columns("c", "call_name", "call_subject", "call_") ++ " " ++
        "FROM admission m JOIN turn t ON t.turn_id=m.turn_id " ++
        "JOIN action_operation a @index(action_operation_indeterminate) ON a.session_ref=m.session_ref " ++
        "JOIN model_output_item c ON c.operation_id=a.parent_operation_id AND c.call_ordinal=a.call_ordinal " ++ reads_domain.call_line_joins("c", "call_name", "call_subject") ++ " " ++
        "WHERE m.command_key=?1 AND m.source_kind IS NOT NULL AND " ++ recovery_range_sql ++ " " ++
        "ORDER BY a.parent_operation_id DESC,a.call_ordinal DESC LIMIT 5",
    .Args = struct { key: []const u8 },
    .Row = struct { action_id: rsql.Positive, parent_operation_id: rsql.Positive, call_ordinal: u64, resolved_at: rsql.Positive, call_tool: ?reads_domain.CallTool, call_gone_name: ?[32]u8, call_rejection: ?tool_proposal.Rejection, call_label: ?Bounded(tool_presentation.max_description_bytes), call_subject: ?reads_domain.CallSubject, call_subject_label: ?Bounded(tool_presentation.max_label_bytes) },
    .cardinality = .{ .at_most = 5 },
});

fn readRecovery(a: anytype, key: []const u8, out: *reads_domain.Recovery) !void {
    var actions: recovery_actions.Result = undefined;
    a.read(recovery_actions, .{ .key = key }, &actions);
    try a.run();
    if (actions.len == 0) return error.CorruptStore;
    out.count = @intCast(@min(actions.len, reads_domain.Recovery.capacity));
    out.more = actions.len > reads_domain.Recovery.capacity;
    for (actions.items[0..out.count], 0..) |row, i| {
        out.calls[i] = .{
            .action_id = row.action_id.get(),
            .operation_id = row.parent_operation_id.get(),
            .call = row.call_ordinal,
            .description = try reads_domain.StoredCall.of(row, "call_").text(),
            .at = row.resolved_at.get(),
        };
    }
}

const message_result = rsql.Read(.{
    .compound = true,
    .sql = "SELECT t.outcome_code,t.outcome_content_id,EXISTS(" ++
        "SELECT 1 FROM command stopped WHERE stopped.session_ref=m.session_ref " ++
        "AND m.admission_id<=stopped.admission_cutoff) AS stopped,answer.byte_length AS answer_length,answer.digest AS answer_digest,answer.private AS outcome_private,0 AS direct " ++
        "FROM command command JOIN admission m ON m.command_key=command.command_key AND m.source_kind IS NOT NULL " ++
        "LEFT JOIN turn t ON t.turn_id=m.turn_id " ++ content_domain.Field.join("answer", "t.outcome_content_id") ++
        "WHERE command.command_key=?1 AND command.kind=2 AND command.accepted=1 UNION ALL " ++
        "SELECT NULL,CASE WHEN command.kind=2 THEN command.secondary_content_id ELSE command.primary_content_id END,0,outcome.byte_length,outcome.digest,outcome.private,1 " ++
        "FROM command command " ++ content_domain.Field.join("outcome", "CASE WHEN command.kind=2 THEN command.secondary_content_id ELSE command.primary_content_id END") ++
        "WHERE command.command_key=?1 AND (CASE WHEN command.kind=2 THEN command.secondary_content_id ELSE command.primary_content_id END) IS NOT NULL AND " ++
        "(command.accepted=0 OR (command.kind=1 AND command.code IN ('skills_reloaded','skills_unchanged')))",
    .Args = struct { key: []const u8 },
    .Row = struct {
        outcome_code: ?Bounded(outcome_code.max_bytes),
        outcome_content_id: ?rsql.Positive,
        stopped: bool,
        answer_length: ?u64,
        answer_digest: ?[32]u8,
        outcome_private: ?bool,
        direct: bool,
    },
    .cardinality = .optional,
});

pub fn commandResult(a: anytype, key: []const u8) !ContentReference {
    var result: message_result.Result = null;
    a.read(message_result, .{ .key = key }, &result);
    try store_access.runAs(a, error.ResultReadFailed);
    const row = result orelse return error.ResultNotFound;
    if (row.direct) {
        if (row.outcome_content_id == null) return error.CorruptStore;
        const length = row.answer_length orelse return error.ResultDeleted;
        if (row.outcome_private != false) return error.CorruptStore;
        return .{ .length = length, .digest = row.answer_digest orelse return error.CorruptStore };
    }
    const outcome = row.outcome_code orelse return if (row.stopped) error.ResultFailed else error.ResultNotReady;
    return switch (try (try TurnOutcome.decode(outcome.slice(), if (row.outcome_content_id) |id| @intCast(id.get()) else null)).answer(row.answer_length, row.answer_digest)) {
        .present => |answer| .{ .length = answer.length, .digest = answer.digest },
        .unavailable => error.ResultDeleted,
        .none => error.ResultFailed,
    };
}

pub fn projectMessage(row: anytype, excluding_stop: ?[]const u8) !MessageProjection {
    var projection: MessageProjection = .{
        .admission_id = row.admission_id.get(),
        .command_key = row.command_key,
        .content_id = @intCast(row.content_id.get()),
        .state = .pending,
    };
    const turn_id = row.turn_id orelse {
        if (row.operation_id != null or row.attempt_ordinal != null or row.outcome_code != null or row.outcome_content_id != null) return error.CorruptStore;
        if (excluding_stop) |key| {
            var stop_key: Bounded(128) = .{};
            try stop_key.set(key);
            projection.state = .{ .excluded = stop_key };
        }
        return projection;
    };
    if (excluding_stop != null) return error.CorruptStore;
    if (row.outcome_code) |code| if (code.len == 0) return error.CorruptStore;
    if (row.outcome_code == null and row.outcome_content_id != null) return error.CorruptStore;
    if (row.session_ref.len != session_id.bytes) return error.CorruptStore;
    projection.state = .{ .applied = .{
        .binding = .{
            .session = row.session_ref.slice()[0..session_id.bytes].*,
            .turn_id = turn_id.get(),
            .operation_id = (row.operation_id orelse return error.CorruptStore).get(),
            .attempt_ordinal = (row.attempt_ordinal orelse return error.CorruptStore).get(),
        },
        .outcome_code = row.outcome_code,
        .outcome_content_id = if (row.outcome_content_id) |id| @intCast(id.get()) else null,
    } };
    return projection;
}

test "cancelled Actions answer the newest operation's calls by kind and every older one as background, and place its tool group at its last foreground call" {
    const Row = struct { operation: u64, background: bool };
    const Case = struct { rows: []const Row, newest: u64, foreground: u8, background: u8, older: u8, last_foreground: u8 };
    const cases = [_]Case{
        .{ .rows = &.{}, .newest = 0, .foreground = 0, .background = 0, .older = 0, .last_foreground = 0 },
        .{ .rows = &.{ .{ .operation = 40, .background = false }, .{ .operation = 40, .background = true } }, .newest = 40, .foreground = 1, .background = 1, .older = 0, .last_foreground = 0 },
        .{ .rows = &.{ .{ .operation = 39, .background = false }, .{ .operation = 41, .background = false }, .{ .operation = 40, .background = true }, .{ .operation = 41, .background = true } }, .newest = 41, .foreground = 1, .background = 1, .older = 2, .last_foreground = 1 },
        .{ .rows = &.{ .{ .operation = 41, .background = false }, .{ .operation = 39, .background = false } }, .newest = 41, .foreground = 1, .background = 0, .older = 1, .last_foreground = 0 },
        .{ .rows = &.{ .{ .operation = 41, .background = false }, .{ .operation = 41, .background = true }, .{ .operation = 41, .background = false } }, .newest = 41, .foreground = 2, .background = 1, .older = 0, .last_foreground = 2 },
    };
    for (cases) |case| {
        var answered: CancelChunk.Answered = .{};
        for (case.rows, 0..) |row, offset| answered.add(row.operation, row.background, @intCast(offset));
        try std.testing.expectEqual(case.last_foreground, answered.last_foreground);
        const events = answered.events();
        try std.testing.expectEqual(session_state.Event{ .call_answered = .{ .operation = case.newest, .background = false, .attempted = false, .count = case.foreground } }, events[0]);
        try std.testing.expectEqual(session_state.Event{ .call_answered = .{ .operation = case.newest, .background = true, .attempted = false, .count = case.background } }, events[1]);
        try std.testing.expectEqual(session_state.Event{ .call_answered = .{ .operation = 0, .background = true, .attempted = false, .count = case.older } }, events[2]);
    }
}
