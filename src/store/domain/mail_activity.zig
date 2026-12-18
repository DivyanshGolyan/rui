const session_id = @import("../../session_id.zig");
const rsql = @import("../rsql.zig");
const session_inbox = @import("session_inbox.zig");
const Ref = @import("../../bounded.zig").Bounded(session_id.bytes);
const protocol = @import("../session_mail.zig");
const content = @import("content.zig");
const codec = @import("frozen_creation.zig");
const mail_stage = @import("mail.zig").Stage;
const Description = @import("../../tool_record.zig").Description;
const validId = @import("../mail_value.zig").validId;

const approval_bytes = 1024;

pub const Approval = struct {
    origin: protocol.Birth,
    action: u64,
    operation: u64,
    ordinal: u64,
    position: u64,
    at: u64,
    tool: CallText.Tool,
    server: ?CallText.Server,
    label: ?Description,
    subject: ?Description,
    fields: [3]?u64,
    certificate: @import("../../activity_read.zig").FieldCertificate.Bytes,

    const CallText = @import("../../activity_read.zig").CallText;
    pub const Servers = rsql.Read(.{
        .sql = "SELECT tool.name,tool.server FROM @rows(?1) k JOIN model_call op ON op.operation_id=k.operation " ++
            "JOIN tool_set_member member ON member.tool_set_id=op.tool_set_id AND member.ordinal=k.ordinal " ++
            "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE tool.owner='mcp'",
        .Args = rsql.RowListOf(struct { operation: u64, ordinal: u64 }, @import("../../tool_name.zig").max_tools),
        .Row = struct { name: CallText.Tool, server: CallText.Server },
        .cardinality = .{ .at_most = @import("../../tool_name.zig").max_tools },
    });

    pub fn readServers(r: anytype, operation: u64) !*Servers.Result {
        const keys = try r.declarationArena().create(Servers.Args.Buffer);
        keys.* = .{};
        for (0..Servers.Args.max) |ordinal| keys.add(.{ .operation = operation, .ordinal = ordinal });
        const servers = try r.declarationArena().create(Servers.Result);
        servers.* = .{};
        r.read(Servers, keys.args(), servers);
        return servers;
    }

    pub fn serverName(servers: ?*const Servers.Result, tool: []const u8) !?CallText.Server {
        const saved = servers orelse return error.CorruptStore;
        for (saved.slice()) |*row| if (row.name.eql(tool)) return row.server;
        return null;
    }

    pub fn validate(self: *const Approval) !void {
        if (!session_id.valid(&self.origin.ref) or !validId(self.origin.id) or !validId(self.action) or !validId(self.operation) or !validId(self.position) or !validId(self.at)) return error.CorruptStore;
        const name = @import("../../activity_read.zig").FieldCertificate.read(&self.certificate, 0);
        if (self.tool.len != name.length or !@import("std").mem.eql(u8, &@import("../../content_string.zig").digest(self.tool.slice()), &name.digest)) return error.CorruptStore;
        for (self.fields) |field| if (!validId(field orelse return error.CorruptStore)) return error.CorruptStore;
    }

    pub fn publish(self: *const Approval, r: anytype) !void {
        try self.validate();
        const bytes = try codec.encode(r.declarationArena(), self);
        if (bytes.len > approval_bytes) return error.CorruptStore;
        const id = try content.uniqueFrame(r, bytes);
        try publishParent(r, self.origin.ref, .approval, id);
    }
};

const upward = rsql.Write(.{
    .sql = "INSERT INTO session_mail(sender_ref,sender_birth,target_ref,target_birth,outbox_id,kind,content_id) " ++
        "SELECT r.session,s.birth_id,s.parent_ref,s.parent_seq,r.id,r.kind,r.content_id FROM @rows(?1) r JOIN session s ON s.session_ref=r.session WHERE s.parent_ref IS NOT NULL LIMIT 1",
    .Args = rsql.RowListOf(struct { session: [session_id.bytes]u8, id: u64, kind: protocol.Kind, content_id: u64 }, 1),
    .expect = .{ .at_most = 1 },
});

fn publishParent(r: anytype, sender: [session_id.bytes]u8, kind: protocol.Kind, id: u64) !void {
    const rows = try r.declarationArena().create(upward.Args.Buffer);
    rows.* = .{};
    rows.add(.{ .session = sender, .id = try r.identity(.outbox_id), .kind = kind, .content_id = id });
    r.write(upward, rows.args());
}

const position_mail = rsql.Write(.{
    .sql = "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,message_delivered,applied_at,outcome,frame_content_id) VALUES(?1,?2,?3,?4,?5,?6,?7,@now,'applied',?8)",
    .Args = struct { id: u64, target: []const u8, source: []const u8, kind: session_inbox.Kind, subject: u64, position: u64, delivered: ?bool, content: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn positionMail(r: anytype, receiver: *const [session_id.bytes]u8, at: u64, kind: session_inbox.Kind, source: []const u8, subject: u64, id: u64) !void {
    r.write(position_mail, .{ .id = try r.identity(.inbox_id), .target = receiver, .source = source, .kind = kind, .subject = subject, .position = at, .delivered = if (kind == .ending) true else null, .content = id });
    try publishParent(r, receiver.*, if (kind == .approval) .approval else .event, id);
}

const local_head = rsql.Read(.{
    .sql = "SELECT " ++ rsql.session_head_columns ++ " FROM session s JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE s.session_ref=?1 AND s.birth_id=?2",
    .Args = struct { session: []const u8, birth: u64 },
    .Row = struct { session: rsql.SessionHead },
    .cardinality = .one,
});

pub const Request = struct {
    bytes: [approval_bytes]u8 = undefined,
    saved: Approval = undefined,
    row: local_head.Row = undefined,

    pub fn stage(self: *Request, r: anytype, receiver: *const protocol.Birth, handle: content.Field.Present, ran: ?mail_stage) !mail_stage {
        const meta = handle.metadata;
        if (!meta.private or meta.form != 0 or meta.byte_length == 0 or meta.byte_length > self.bytes.len) return error.CorruptStore;
        const bytes = self.bytes[0..meta.byte_length];
        if (ran == null) {
            r.read(local_head, .{ .session = &receiver.ref, .birth = receiver.id }, &self.row);
            return .metadata;
        }
        if (ran == .metadata) {
            try r.readRaw(handle.content_id, 0, bytes);
            return .payload;
        }
        if (!@import("std").mem.eql(u8, &@import("../../content_string.zig").digest(bytes), &meta.digest)) return error.CorruptStore;
        self.saved = try codec.decode(r.declarationArena(), bytes, Approval);
        try positionMail(r, &receiver.ref, try r.activityPosition(self.row.session), .approval, &self.saved.origin.ref, self.saved.action, handle.content_id);
        return .done;
    }
};
