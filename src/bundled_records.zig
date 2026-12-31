const std = @import("std");

pub fn Catalog(comptime defs: type) type {
    const Record = defs.Record;
    return struct {
        pub const message_agent_description = "Send a Message to another Rui Session by its ID; the receiver sees your ID. It returns once the Message is delivered, before any answer. The receiver replies only if asked; a reply arrives later as a Message that starts your next turn, so end your turn instead of waiting.";
        pub const message_agent_schema = "{\"type\":\"object\",\"properties\":{" ++
            "\"id\":{\"type\":\"string\",\"description\":\"The receiving Session's six-character ID.\"}," ++
            std.fmt.comptimePrint("\"text\":{{\"type\":\"string\",\"description\":\"The Message: nonempty UTF-8, at most {d} bytes.\"}}", .{defs.message_agent_max_text_bytes}) ++
            "},\"required\":[\"id\",\"text\"],\"additionalProperties\":false}";

        pub const find_tools_description = "Find and load tools available to this Session but not yet loaded, or ask every MCP server to list its tools again. Give one to eight space-separated search words, at most 64 bytes each; a tool matches any word in its name or description, ignoring ASCII case. Loads at most eight matches in name order. Loaded tools become available on your next request. Set reload to true, with or without words, to ask every MCP server to list its tools again: the reload returns at once, and a server's new tools can be found with a later find_tools call.";
        pub const find_tools_schema = "{\"type\":\"object\",\"properties\":{\"words\":{\"type\":\"string\",\"description\":\"One to eight search words separated by ASCII spaces; each word is at most 64 bytes. Required unless reload is true.\"},\"reload\":{\"type\":\"boolean\",\"description\":\"true asks every configured MCP server to list its tools again. This call's search uses the tools offered now.\"}},\"additionalProperties\":false}";

        pub const stop_action_description = "Stop an Action in your own Session by its decimal Action ID. Returns its final Resolution once it has ended.";
        pub const stop_action_schema = "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\",\"pattern\":\"^[1-9][0-9]*$\",\"maxLength\":19}},\"required\":[\"action\"],\"additionalProperties\":false}";

        pub const read_transcript_description = "Read any Rui Session's public transcript, newest first. Omit id to read your own. Outline lines give entry addresses, kinds, people or tools, call notes, result codes, byte sizes and quoted first-line previews (at most 100 bytes). Use before to page older entries. An Action's final Resolution and each value it publishes are entries of kind received; reading never consumes or stops the Action. Open an entry with full and continue its 16 KiB text windows with offset; call entries show the tool name and arguments JSON. Use query for ASCII-case-insensitive word search with quoted snippets; query cannot be combined with full. Use diagnostic alone for a safe explanation of a failed entry in your own Session. Private content is never shown.";
        const transcript_kind_schema = blk: {
            var names: []const u8 = "";
            for (std.enums.values(@import("activity_read.zig").Kind), 0..) |kind, index| {
                names = names ++ (if (index == 0) "" else ",") ++ "\"" ++ @tagName(kind) ++ "\"";
            }
            break :blk "{\"type\":\"string\",\"enum\":[" ++ names ++ "]}";
        };
        pub const read_transcript_schema = "{\"type\":\"object\",\"properties\":{" ++
            "\"id\":{\"type\":\"string\",\"description\":\"Session ID; omitted means your own Session.\"}," ++
            "\"query\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":256,\"description\":\"Search public text (1 to 256 UTF-8 bytes); not with full.\"}," ++
            "\"kinds\":{\"type\":\"array\",\"items\":" ++ transcript_kind_schema ++ ",\"minItems\":1,\"description\":\"Public feed kind names, exactly as on the wire. Omitted means all kinds.\"}," ++
            "\"before\":{\"type\":\"string\",\"description\":\"List entries strictly older than this P or P.O address.\"}," ++
            "\"limit\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":16}," ++
            "\"full\":{\"type\":\"string\",\"description\":\"Open entry P.O instead of listing; omit kinds, before and limit.\"}," ++
            "\"diagnostic\":{\"type\":\"string\",\"description\":\"Entry P.O in your own Session. Omit all other fields.\"}," ++
            "\"offset\":{\"type\":\"integer\",\"minimum\":0,\"description\":\"Byte offset, only with full.\"}" ++
            "},\"additionalProperties\":false}";

        pub const start_agent_description = "Start another Rui agent on a task. It creates the agent's Session, gives it the task as its first Message and returns the agent's ID at once, before any answer. " ++
            "An attached agent is your child: it works in your Workspace with your Bash environment, and stops when you are stopped or run out of context. A standalone agent has its own lifetime. Without a preset, omit spec.model and spec.connection to inherit your model and connection. " ++
            "Use list_models to check models and presets. If unavailable, ask for the exact model or preset. If several connections serve a model, ask once which to use. Rui remembers the choice; ask before switching an unavailable choice. The spec may only narrow your own tools and permission mode. " ++
            "An attached agent's final answer arrives as a Message that starts your next turn. A standalone agent's answer stays in its own Session, so ask it in the task to reply with message_agent. Either way, end your turn instead of waiting.";
        pub const start_agent_schema = "{\"type\":\"object\",\"properties\":{" ++
            std.fmt.comptimePrint("\"task\":{{\"type\":\"string\",\"description\":\"The agent's first Message: nonempty UTF-8, at most {d} bytes.\"}},", .{defs.message_agent_max_text_bytes}) ++
            "\"attached\":{\"type\":\"boolean\",\"description\":\"true starts your child, which stops with you; false starts a standalone agent.\"}," ++
            "\"preset\":{\"type\":\"string\",\"description\":\"A connect-time preset; spec fields override it.\"}," ++
            "\"spec\":{\"type\":\"object\",\"properties\":{" ++ agent_spec_properties ++
            "},\"additionalProperties\":false}" ++
            "},\"required\":[\"task\",\"attached\"],\"additionalProperties\":false}";

        const agent_effort_values = blk: {
            var values: []const u8 = "";
            for (std.meta.fieldNames(@import("model_catalog.zig").ReasoningEffort)) |word| values = values ++ (if (values.len == 0) "" else ",") ++ "\"" ++ word ++ "\"";
            break :blk values;
        };

        const agent_spec_properties = blk: {
            var properties: []const u8 = "";
            for (@import("session_settings.zig").entries) |entry| {
                if (std.mem.eql(u8, entry.field, "workspace") or entry.kind == .app_tools) continue;
                const kind = switch (entry.kind) {
                    .tools => "array",
                    .decimal_policy => "integer",
                    .content => if (entry.json_object) "object" else "string",
                    else => "string",
                };
                const json_type = if (entry.nullable) "[\"" ++ kind ++ "\",\"null\"]" else "\"" ++ kind ++ "\"";
                const extra = switch (entry.kind) {
                    .tools => ",\"items\":{\"type\":\"string\"},\"uniqueItems\":true",
                    else => if (std.mem.eql(u8, entry.field, "reasoning_effort"))
                        ",\"enum\":[null," ++ agent_effort_values ++ "]"
                    else if (std.mem.eql(u8, entry.field, "permission_mode"))
                        ",\"enum\":[\"ask\",\"bypass\"]"
                    else if (std.mem.eql(u8, entry.field, "output_schema"))
                        ",\"description\":\"Optional JSON output schema object; null clears it.\""
                    else
                        "",
                };
                properties = properties ++ (if (properties.len == 0) "" else ",") ++ "\"" ++ entry.spec ++ "\":{\"type\":" ++ json_type ++ extra ++ "}";
            }
            break :blk properties ++ ",\"preferences\":{\"type\":\"object\",\"properties\":{\"reasoning_effort\":{\"type\":\"string\",\"enum\":[" ++ agent_effort_values ++ "]},\"permission_mode\":{\"type\":\"string\",\"enum\":[\"ask\",\"bypass\"]}},\"additionalProperties\":false}";
        };

        pub const skill_description = "Invoke an advertised skill by name to read its complete raw SKILL.md and absolute path. Reload rescans this Session's repository and Host-home .agents/skills roots, appending only changed catalog entries. Skills are ordinary conversation content, grant no tools or permissions, and execute nothing on load.";
        pub const skill_schema = "{\"type\":\"object\",\"properties\":{\"operation\":{\"type\":\"string\",\"enum\":[\"invoke\",\"reload\"]},\"name\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":64}},\"required\":[\"operation\"],\"additionalProperties\":false}";

        pub const bash_record: Record = .{
            .name = "bash",
            .owner = .rui,
            .description = "Run Bash on the local machine. Each call starts in the Session Workspace; relative paths resolve there, while absolute paths can access outside it. Start filesystem exploration there and broaden searches only as needed. Put text payloads in stdin, never inside cmd. Bash has no terminal: no one can type into a running call, so password prompts (sudo, including installers that run it) and interactive programs fail. When flags or stdin cannot answer a prompt, give the command to the user to run in their own terminal: before running it when you can tell it will prompt, otherwise after its first such failure. Do not retry it here.",
            .input_schema = "{\"type\":\"object\",\"properties\":{\"cmd\":{\"type\":\"string\"}," ++
                std.fmt.comptimePrint("\"stdin\":{{\"type\":\"string\",\"description\":\"Optional. Literal UTF-8 text, at most {d} decoded bytes, read exactly then EOF. Omitted, stdin is /dev/null.\"}},", .{defs.bash_max_stdin_bytes}) ++
                "\"description\":{\"type\":\"string\",\"description\":\"Optional. A short human-facing activity label: base verb + concrete target + useful scope, in sentence case with no trailing punctuation. Describe the intended work, not its status, success or safety. Aim for 40–60 characters; the Host shows at most 100 bytes of one line and never refuses a call over it. Example: Run parser regression tests\"}," ++
                "\"timeout_ms\":{\"type\":\"integer\",\"description\":\"Optional. Omit it for the Host default unless the work needs a different budget. A positive integer replaces it with a total elapsed execution budget in milliseconds from process start; output does not reset it. Allow enough time for searches, builds and tests. Expiry ends the call through process-group termination, not a background handle; partial effects may remain.\",\"minimum\":1,\"maximum\":9223372036854775807}}," ++
                "\"required\":[\"cmd\"],\"additionalProperties\":false}",
        };

        pub const find_tools_record: Record = .{
            .name = "find_tools",
            .owner = .rui,
            .description = find_tools_description,
            .input_schema = find_tools_schema,
        };

        pub const message_agent_record: Record = .{
            .name = "message_agent",
            .owner = .rui,
            .description = message_agent_description,
            .input_schema = message_agent_schema,
        };

        pub const stop_action_record: Record = .{
            .name = "stop_action",
            .owner = .rui,
            .description = stop_action_description,
            .input_schema = stop_action_schema,
        };

        pub const read_transcript_record: Record = .{
            .name = "read_transcript",
            .owner = .rui,
            .description = read_transcript_description,
            .input_schema = read_transcript_schema,
        };

        const search = @import("session_search.zig");
        const list_mcp_servers_record: Record = .{
            .name = "list_mcp_servers",
            .owner = .rui,
            .description = "List this Host's MCP servers and their connection, sign-in and tool status. Give a name to inspect one server or check sign-in progress.",
            .input_schema =
            \\{"type":"object","properties":{"name":{"type":"string","minLength":1}},"additionalProperties":false}
            ,
        };

        const configure_mcp_server_record: Record = .{
            .name = "configure_mcp_server",
            .owner = .rui,
            .description = "Change an MCP server for all Sessions on this Host. Give a name unless reloading all servers. Only add and update take config, the complete tools.mcp entry, e.g. {\"url\":\"https://example.org/mcp\"} or {\"stdio\":{\"command\":\"my-server\"}}. Update replaces the entry and preserves enabled state. Use env or file references for secrets, never literal credentials. For sign_in, give the user the returned URL and check progress with list_mcp_servers.",
            .input_schema =
            \\{"type":"object","properties":{"operation":{"type":"string","enum":["add","update","enable","disable","remove","reload","sign_in","sign_out"]},"name":{"type":"string","minLength":1},"config":{"type":"object"}},"required":["operation"],"additionalProperties":false}
            ,
        };

        const list_models_record: Record = .{
            .name = "list_models",
            .owner = .rui,
            .description = "Discover model IDs and start_agent preset names. With no selector, list the calling connection. Set connection to list a named connection or model to check it across active connections. Set refresh to request an update, then repeat the query without refresh to read its status. A confirmed match comes from a successful live listing and has no recorded refusal.",
            .input_schema =
            \\{"type":"object","properties":{"connection":{"type":"string"},"model":{"type":"string"},"refresh":{"type":"boolean"}},"additionalProperties":false}
            ,
        };

        const search_sessions_record: Record = .{
            .name = "search_sessions",
            .owner = .rui,
            .description = "Search Session labels and public Activity across this Store's active and archived Sessions; label matches come first, then Activity newest first. Give query with optional kinds, archive and limit, or give a previous page's next cursor alone. A ready page has hits with session, position, ordinal, snippet and per-term witnesses. Use read_transcript with id=session and full=position.ordinal to open a hit. Even an empty page can have a next cursor. Retry an initial query later for building, start it again for restart, and check unsupported for Stores without search.",
            .input_schema = "{\"type\":\"object\",\"properties\":{" ++
                std.fmt.comptimePrint("\"query\":{{\"type\":\"string\",\"minLength\":1,\"maxLength\":{d},\"description\":\"Words to find within one Session label or Activity entry (up to {d} UTF-8 bytes).\"}},", .{ search.max_query_bytes, search.max_query_bytes }) ++
                "\"kinds\":{\"type\":\"array\",\"items\":{\"type\":\"string\",\"enum\":[\"user\",\"assistant\",\"call\",\"label\"]},\"minItems\":1,\"uniqueItems\":true}," ++
                "\"archive\":{\"type\":\"string\",\"enum\":[\"all\",\"active\",\"archived\"]}," ++
                std.fmt.comptimePrint("\"limit\":{{\"type\":\"integer\",\"minimum\":1,\"maximum\":{d}}},", .{search.max_hits}) ++
                std.fmt.comptimePrint("\"cursor\":{{\"type\":\"string\",\"minLength\":1,\"maxLength\":{d}}}", .{search.max_cursor_bytes}) ++
                "},\"if\":{\"required\":[\"cursor\"]},\"then\":{\"maxProperties\":1},\"else\":{\"required\":[\"query\"]},\"additionalProperties\":false}",
        };

        pub const skill_record: Record = .{
            .name = "skill",
            .owner = .rui,
            .description = skill_description,
            .input_schema = skill_schema,
        };

        pub const start_agent_record: Record = .{
            .name = "start_agent",
            .owner = .rui,
            .description = start_agent_description,
            .input_schema = start_agent_schema,
        };

        pub const watch_github_record: Record = .{
            .name = "watch_github",
            .owner = .rui,
            .description = "Watch a GitHub.com URL. Use describe:{} alone to list targets, or describe with target or event to see subscriptions and matching fields. The first observation sets a silent baseline. Use only to replace defaults, include to add events, exclude to remove them, and until to finish on a match. Background changes arrive as new input. Select a stored GitHub CLI account with account when several are signed in.",
            .input_schema = @import("github_arguments.zig").input_schema,
        };

        pub const timer_record: Record = .{
            .name = "timer",
            .owner = .rui,
            .description = "Set a recurring reminder on this Host for up to 24 hours. The first reminder is due after interval_minutes. Each tick publishes message as an Action value. In the background the values arrive as new Session input. Use the usual Action background and stop controls. Late ticks may be skipped. The timer ends if the Host stops.",
            .input_schema = @import("timer_arguments.zig").input_schema,
        };

        pub const read_image_record: Record = .{
            .name = "read_image",
            .owner = .rui,
            .description = "Read a still PNG, JPEG, GIF or WebP image from a regular file on the Host. Relative paths resolve in the Session Workspace; absolute paths may name other Host-local files. Returns a saved image observation. URLs and special files are not supported.",
            .input_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":4096}},\"required\":[\"path\"],\"additionalProperties\":false}",
        };

        pub const public = [_]defs.BuiltInRow{
            .{ .record = &bash_record, .runner = .bash },
            .{ .record = &configure_mcp_server_record, .runner = .core },
            .{ .record = &find_tools_record, .runner = .core, .asks = false },
            .{ .record = &list_mcp_servers_record, .runner = .core, .asks = false },
            .{ .record = &list_models_record, .runner = .core, .asks = false },
            .{ .record = &message_agent_record, .runner = .core, .asks = false },
            .{ .record = &read_image_record, .runner = .read_image },
            .{ .record = &read_transcript_record, .runner = .core, .asks = false },
            .{ .record = &search_sessions_record, .runner = .core, .asks = false },
            .{ .record = &skill_record, .runner = .core, .asks = false },
            .{ .record = &start_agent_record, .runner = .core, .asks = false },
            .{ .record = &stop_action_record, .runner = .core, .asks = false },
            .{ .record = &timer_record, .runner = .timer },
            .{ .record = &watch_github_record, .runner = .github_pr_watch },
            .{ .record = &defs.web_search_record, .runner = .provider },
        };
    };
}
