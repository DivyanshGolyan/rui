const std = @import("std");
const protocol = @import("protocol.zig");
const document = @import("preference_document.zig");
const Values = document.Values;
const Edit = document.Edit;
const LastChat = document.LastChat;

pub const LoginDefault = enum {
    filled,
    replaced,
    already,
    kept,
};

pub const Publication = union(enum) {
    login_selected,
    login: protocol.Provider,
    edit,
    chat: struct { revision: u64, choice: LastChat },
};

pub const Published = struct { values: Values, login: ?LoginDefault, remembered: bool = false };

pub const Plan = union(enum) { keep: Published, write: Published };

pub fn loginKeeps(saved: *const Values, publication: Publication) ?Published {
    const provider = switch (publication) {
        .login => |provider| @tagName(provider),
        .login_selected, .edit, .chat => return null,
    };
    if (saved.provider.len == 0 or document.otherWayIn(saved.provider.slice(), provider)) return null;
    return .{ .values = saved.*, .login = if (saved.provider.eql(provider)) .already else .kept };
}

pub fn publish(saved: *const Values, applied: Values, edit: Edit, publication: Publication) Plan {
    var values = applied;
    const changes_defaults = document.changesChatDefaults(edit);
    switch (publication) {
        .edit => if (changes_defaults) {
            values.defaults_revision +%= 1;
            values.last_chat = null;
        },
        .chat => |chat| {
            if (saved.defaults_revision != chat.revision) return .{ .keep = .{ .values = saved.*, .login = null } };
            if (changes_defaults) values.defaults_revision +%= 1;
            values.last_chat = chat.choice;
        },
        .login_selected, .login => {},
    }
    return .{ .write = .{
        .values = values,
        .login = switch (publication) {
            .login => if (saved.provider.len == 0) .filled else .replaced,
            .login_selected, .edit, .chat => null,
        },
        .remembered = publication == .chat,
    } };
}

test "a login keeps a saved sign-in it may not replace, saying whether it was already this one" {
    const Case = struct { saved: []const u8, login: protocol.Provider, want: ?LoginDefault };
    const cases = [_]Case{
        .{ .saved = "", .login = .codex, .want = null },
        .{ .saved = "", .login = .chatgpt, .want = null },
        .{ .saved = "", .login = .openai, .want = null },
        .{ .saved = "codex", .login = .codex, .want = .already },
        .{ .saved = "codex", .login = .chatgpt, .want = null },
        .{ .saved = "codex", .login = .openai, .want = .kept },
        .{ .saved = "chatgpt", .login = .codex, .want = null },
        .{ .saved = "chatgpt", .login = .chatgpt, .want = .already },
        .{ .saved = "chatgpt", .login = .openai, .want = .kept },
        .{ .saved = "openai", .login = .codex, .want = .kept },
        .{ .saved = "openai", .login = .chatgpt, .want = .kept },
        .{ .saved = "openai", .login = .openai, .want = .already },
        .{ .saved = "retired", .login = .codex, .want = .kept },
        .{ .saved = "retired", .login = .chatgpt, .want = .kept },
        .{ .saved = "retired", .login = .openai, .want = .kept },
    };
    try std.testing.expectEqual(5 * std.enums.values(protocol.Provider).len, cases.len);
    for (cases) |case| {
        var saved: Values = .{};
        try saved.provider.set(case.saved);
        try saved.model.set("gpt-6-luna");
        const kept = loginKeeps(&saved, .{ .login = case.login });
        try std.testing.expectEqual(case.want, if (kept) |published| published.login.? else null);
        if (kept) |published| {
            try std.testing.expect(published.values.provider.eql(case.saved) and published.values.model.eql("gpt-6-luna"));
            try std.testing.expect(!published.remembered);
        }
        for ([_]Publication{ .login_selected, .edit, .{ .chat = .{ .revision = 0, .choice = undefined } } }) |other| {
            try std.testing.expect(loginKeeps(&saved, other) == null);
        }
    }
}

test "a publication stamps the defaults revision, remembers a chat only on its revision, and names a login's outcome" {
    var choice: LastChat = undefined;
    choice.store = try .from("/store-a");
    var saved: Values = .{ .defaults_revision = 4 };
    try saved.model.set("old");
    var earlier = choice;
    earlier.store = try .from("/store-b");
    saved.last_chat = earlier;
    var applied = saved;
    try applied.model.set("new");
    const Want = struct { write: bool, revision: u64, chat: ?[]const u8, login: ?LoginDefault = null, remembered: bool = false };
    const Case = struct { edit: Edit, publication: Publication, saved_provider: []const u8 = "", want: Want };
    const changes: Edit = .{ .model = .{ .set = "new" } };
    const quiet: Edit = .{ .notifications = false };
    const cases = [_]Case{
        .{ .edit = quiet, .publication = .edit, .want = .{ .write = true, .revision = 4, .chat = "/store-b" } },
        .{ .edit = changes, .publication = .edit, .want = .{ .write = true, .revision = 5, .chat = null } },
        .{ .edit = .{ .store = .{ .set = "/s" } }, .publication = .edit, .want = .{ .write = true, .revision = 5, .chat = null } },
        .{ .edit = .{ .provider = .{ .set = "codex" } }, .publication = .edit, .want = .{ .write = true, .revision = 5, .chat = null } },
        .{ .edit = .{ .reasoning_effort = .clear }, .publication = .edit, .want = .{ .write = true, .revision = 5, .chat = null } },
        .{ .edit = .{ .permission_mode = .clear }, .publication = .edit, .want = .{ .write = true, .revision = 4, .chat = "/store-b" } },
        .{ .edit = quiet, .publication = .{ .chat = .{ .revision = 4, .choice = choice } }, .want = .{ .write = true, .revision = 4, .chat = "/store-a", .remembered = true } },
        .{ .edit = changes, .publication = .{ .chat = .{ .revision = 4, .choice = choice } }, .want = .{ .write = true, .revision = 5, .chat = "/store-a", .remembered = true } },
        .{ .edit = quiet, .publication = .{ .chat = .{ .revision = 3, .choice = choice } }, .want = .{ .write = false, .revision = 4, .chat = "/store-b" } },
        .{ .edit = changes, .publication = .{ .chat = .{ .revision = 5, .choice = choice } }, .want = .{ .write = false, .revision = 4, .chat = "/store-b" } },
        .{ .edit = changes, .publication = .{ .login = .codex }, .want = .{ .write = true, .revision = 4, .chat = "/store-b", .login = .filled } },
        .{ .edit = changes, .publication = .{ .login = .chatgpt }, .saved_provider = "codex", .want = .{ .write = true, .revision = 4, .chat = "/store-b", .login = .replaced } },
        .{ .edit = changes, .publication = .login_selected, .saved_provider = "codex", .want = .{ .write = true, .revision = 4, .chat = "/store-b" } },
    };
    for (cases) |case| {
        var before = saved;
        try before.provider.set(case.saved_provider);
        const plan = publish(&before, applied, case.edit, case.publication);
        try std.testing.expectEqual(case.want.write, plan == .write);
        const published = switch (plan) {
            inline else => |one| one,
        };
        try std.testing.expect(published.values.model.eql(if (case.want.write) "new" else "old"));
        try std.testing.expectEqual(case.want.revision, published.values.defaults_revision);
        if (case.want.chat) |store| {
            try std.testing.expect(published.values.last_chat.?.store.eql(store));
        } else try std.testing.expect(published.values.last_chat == null);
        try std.testing.expectEqual(case.want.login, published.login);
        try std.testing.expectEqual(case.want.remembered, published.remembered);
    }
    var wrapping = saved;
    wrapping.defaults_revision = std.math.maxInt(u64);
    try std.testing.expectEqual(@as(u64, 0), publish(&wrapping, wrapping, changes, .edit).write.values.defaults_revision);
}
