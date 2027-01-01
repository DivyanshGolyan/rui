const std = @import("std");
const session_settings = @import("session_settings.zig");
const model_capability = @import("model_capability.zig");
const product_defaults = @import("product_defaults.zig");
const host_drain = @import("host_drain.zig");
const caller_error = @import("caller_error.zig");
const cli_value = @import("cli_value.zig");
const provider_name = @import("provider_name.zig");
const retention_capacity = @import("retention_capacity.zig");

const cli_grammar = @import("cli_grammar.zig");
const serve_grammar = @import("serve_grammar.zig");
const option_manifest = @import("cli_option_names.zig");
pub const Resource = cli_grammar.Resource;
pub const Refusal = cli_grammar.Refusal;
pub const Definition = cli_grammar.Definition;
pub const Parsed = cli_grammar.Parsed;
const Option = cli_grammar.Option;
const Conflict = cli_grammar.Conflict;
const PositionalConflict = cli_grammar.PositionalConflict;
const value = cli_grammar.value;
const numeric = cli_grammar.numeric;
const choice = cli_grammar.choice;
const flag = cli_grammar.flag;
const hex = cli_grammar.hex;
const hiddenValue = cli_grammar.hiddenValue;
pub const Command = enum {
    session_start,
    session_configure,
    session_send,
    session_inspect,
    session_list,
    session_search,
    diagnostics_show,
    diagnostics_list,
    session_stop,
    session_archive,
    session_unarchive,
    session_pin,
    session_unpin,
    session_interrupt_model,
    session_read_content,
    session_list_parts,
    session_read_part,
    session_resume,
    request_inspect,
    request_wait,
    request_recover,
    request_read_result,
    request_list,
    action_inspect,
    action_read,
    action_background,
    action_stop,
    action_publish,
    action_allow,
    action_deny,
    action_read_call_id,
    action_read_arguments,
    action_list_parts,
    action_read_part,
    host_start,
    host_pause,
    host_status,
    host_restart,
    host_serve,
    mcp_list,
    mcp_get,
    mcp_add,
    mcp_update,
    mcp_enable,
    mcp_disable,
    mcp_remove,
    mcp_sign_in,
    mcp_sign_out,
    mcp_reload,
    host_set,
    host_unset,
    host_settings,
    defaults_inspect,
    defaults_configure,
    auth_login,
    auth_logout,
    auth_status,
    store_schema,
    store_check,

    pub fn definition(self: Command) Definition {
        return switch (self) {
            inline else => |command| comptime command.definitionValue(),
        };
    }

    fn definitionValue(self: Command) Definition {
        return switch (self) {
            .session_start => .{ .resource = .session, .name = "start", .description = "Compose the first Message from stdin and ordered --text, --text-file and --image operands, atomically create a Session and admit that Message. Print a JSON mutation receipt with the new ID in .context.session, the request handle in .context.key and the resolved configuration, not a completed answer. Set instructions separately with session configure --instructions -. Recover the original request as kind message after lost output.", .details = label_help ++ parent_help ++ tools_help ++ message_help, .options = destination ++ capture ++ parent ++ binding ++ start_settings ++ message_operands, .mutation = true },
            .session_configure => .{ .resource = .session, .name = "configure", .description = "Capture settings, including the Session's Label (its name or title), then admit configuration only. Omit the Session selector to create a fresh address with concrete defaults or a named preset; addressed changes preserve omitted settings. --reload-skills only rescans this Session catalog, appends changed catalog instructions, and acknowledges without starting model work. Do not combine it with settings.", .details = compaction_help, .options = destination ++ session ++ capture ++ parent ++ preset ++ binding ++ settings ++ &[_]Option{flag("reload-skills")}, .conflicts = settings_conflicts, .mutation = true },
            .session_send => .{ .resource = .session, .name = "send", .description = "Compose a Message from stdin and ordered --text, --text-file and --image operands and admit it to --session ID, exactly six lowercase Crockford characters (for example k7m2qx). Peers use their sender's Store and reject a conflicting --store. Without a sender, --store or saved Store defaults apply. Returns an admission receipt, before the recipient completes. Each /name word in the text that names one of the recipient's advertised skills appends that skill's complete SKILL.md and absolute path to what the model reads; the text itself is saved as written. An empty composition sends nothing.", .details = message_help, .options = destination ++ session ++ capture ++ message_operands, .mutation = true, .requires = need_session },
            .session_inspect => .{ .resource = .session, .name = "inspect", .description = "Read saved Session settings and work as JSON, or export exact retained failed-response bytes. Inspection never admits work.", .details = "--failed-response body|metadata requires --operation ID and --attempt N, excludes --profile, and writes only that stored byte stream to stdout. Redirect body output to a file; it can contain binary or private data. Missing records or omitted bodies fail on stderr. Partial bodies export their retained prefix; inspect metadata for status. No Host is started and no provider is contacted.\n", .options = destination ++ session ++ &[_]Option{ choice("profile", cli_value.ReportProfile), choice("failed-response", cli_value.FailedResponsePart), value("operation", "ID"), value("attempt", "N") }, .conflicts = &.{.{ .code = .profile_excludes_failed_response, .a = "profile", .b = "failed-response" }}, .requires = need_session },
            .session_list => .{ .resource = .session, .name = "list", .description = "List active Sessions in the selected Store as one JSON value. --archived lists only archived Sessions; --include-archived includes both. --since TOKEN, the since of an earlier listing, lists only the Sessions that may have changed since it (delta changed), nothing (not_modified), or every Session (full).", .options = destination ++ &[_]Option{ flag("archived"), flag("include-archived"), value("since", "TOKEN") }, .conflicts = &.{.{ .code = .archive_visibility_conflict, .a = "archived", .b = "include-archived" }} },
            .diagnostics_show => .{
                .resource = .diagnostics,
                .name = "show",
                .description = "Explain one recorded failure. Supply --operation and --attempt, or --action, --occurrence and --edge. The result excludes private response data.",
                .options = destination ++ session ++ &[_]Option{ value("operation", "ID"), value("attempt", "N"), value("action", "ID"), numeric("occurrence", "N", 0, std.math.maxInt(i64), .count_malformed), choice("edge", @import("diagnostic_read.zig").ActionEdge), flag("json") },
                .requires = need_session ++ &[_][]const []const u8{&.{ "operation", "action" }},
                .conflicts = &.{.{ .code = .invocation_invalid, .a = "operation", .b = "action" }},
            },
            .diagnostics_list => .{
                .resource = .diagnostics,
                .name = "list",
                .description = "List recorded failures by Operation and Action in one Session. Continue with --cursor using the same Store and Session.",
                .options = destination ++ session ++ &[_]Option{ value("cursor", "TOKEN"), flag("json") },
                .requires = need_session,
            },
            .session_search => .{
                .resource = .session,
                .name = "search",
                .description = "Search Session labels and public Session Activity. Continue with --cursor and omit the query, --kind, and --limit.",
                .positional = "QUERY",
                .options = destination ++ &[_]Option{ value("cursor", "TOKEN"), choice("kind", @import("session_search.zig").Kind), numeric("limit", "N", 1, @import("session_search.zig").max_hits, .count_malformed), flag("json") },
                .requires = &.{&.{ "", "cursor" }},
                .positional_conflicts = &.{.{ .code = .invocation_invalid, .option = "cursor" }},
                .conflicts = &.{
                    .{ .code = .invocation_invalid, .a = "cursor", .b = "kind" },
                    .{ .code = .invocation_invalid, .a = "cursor", .b = "limit" },
                },
            },
            .session_stop => .{ .resource = .session, .name = "stop", .description = "Admit a stop for selected Session work. The stop is saved, so a restarted Host does not resume that work. The address remains reusable by later input; acknowledgment is not physical retirement. --all stops every Session in the Store that is pending, working, retrying, running Bash or awaiting approval, as overview ctrl+x would, each as its own recoverable request with one JSON reply line and a recovery handle on stderr; it needs a running Host.", .options = destination ++ session ++ capture ++ &[_]Option{flag("all")}, .conflicts = &.{ .{ .code = .all_excludes_session, .a = "all", .b = "session" }, .{ .code = .all_excludes_record, .a = "all", .b = "record" }, .{ .code = .all_excludes_key, .a = "all", .b = "key" }, .{ .code = .all_excludes_key, .a = "all", .b = "key-hex" } }, .mutation = true, .requires = &.{&.{ "session", "all" }} },
            .session_archive => .{ .resource = .session, .name = "archive", .description = "Stop current and queued work, then archive once it has settled. The saved intent survives Host restart. Pending archival rejects new Messages; a later Message to an archived Session restores it. The receipt reports pending or completed archival.", .options = destination ++ session ++ capture, .mutation = true, .requires = need_session },
            .session_unarchive => .{ .resource = .session, .name = "unarchive", .description = "Restore an archived Session to active lists without resuming stopped work. Refused while archival is still settling.", .options = destination ++ session ++ capture, .mutation = true, .requires = need_session },
            .session_pin => .{ .resource = .session, .name = "pin", .description = "Pin a Session above unpinned Sessions. Repeated pinning preserves its position. Refused for archiving or archived Sessions.", .options = destination ++ session ++ capture, .mutation = true, .requires = need_session },
            .session_unpin => .{ .resource = .session, .name = "unpin", .description = "Unpin a Session without changing its work. An already unpinned Session is unchanged.", .options = destination ++ session ++ capture, .mutation = true, .requires = need_session },
            .session_interrupt_model => .{ .resource = .session, .name = "interrupt-model", .description = "Interrupt the exact model Operation after inspecting its Session and Turn.", .options = destination ++ session ++ capture ++ &[_]Option{ value("turn", "ID"), value("operation", "ID") }, .mutation = true, .requires = need_session ++ &[_][]const []const u8{ &.{"turn"}, &.{"operation"} } },
            .session_read_content => .{ .resource = .session, .name = "read-content", .description = "Stream the exact saved content of the Activity row at position and ordinal.", .options = destination ++ session ++ &[_]Option{ value("position", "POSITION"), value("ordinal", "ORDINAL") }, .requires = need_session ++ &[_][]const []const u8{ &.{"position"}, &.{"ordinal"} } },
            .session_list_parts => .{ .resource = .session, .name = "list-parts", .description = "List the certified parts of a Message's parts value as JSON.", .options = destination ++ session ++ &[_]Option{admission}, .requires = need_session ++ &[_][]const []const u8{&.{"admission"}} },
            .session_read_part => .{ .resource = .session, .name = "read-part", .description = "Stream the exact bytes of one Text or Image part of a Message.", .options = destination ++ session ++ &[_]Option{ admission, part }, .requires = need_session ++ &[_][]const []const u8{ &.{"admission"}, &.{"part"} } },
            .session_resume => .{ .resource = .session, .name = "resume", .description = "Open an existing Session in the live terminal frontend. Requires terminal input/output; starts or attaches to a managed Host.", .options = destination ++ session, .positional = "ID", .positional_conflicts = &.{.{ .code = .session_selector_repeated, .option = "session" }}, .requires = &.{&.{ "", "session" }} },
            .request_inspect => .{ .resource = .request, .name = "inspect", .description = "Observe the original submitted command once. HANDLE loads its saved identity; --store and --key address it explicitly. Never transmits captured intent.", .options = destination ++ key, .positional = "HANDLE", .positional_conflicts = saved_identity, .requires = &.{&.{ "", "key", "key-hex" }} },
            .request_wait => .{ .resource = .request, .name = "wait", .description = "Wait for the original request to end or need permission. Prints the latest request inspect JSON, never an answer or token. Follows the request on at most one background live line, polling when refused, holds no capture, and never starts, resumes or retargets work. --timeout-seconds defaults to 300 (1..86400). Exits 0 when ended or waiting for permission, 5 on timeout or signal while pending, 4 if absent: rui request recover HANDLE.", .options = destination ++ key ++ &[_]Option{numeric("timeout-seconds", "N", 1, @import("request_wait.zig").max_timeout_seconds, .count_malformed)}, .positional = "HANDLE", .positional_conflicts = saved_identity, .requires = &.{&.{ "", "key", "key-hex" }} },
            .request_recover => .{ .resource = .request, .name = "recover", .description = "Retransmit the original saved command and inputs only if the wire version matches. Use request inspect to check an incompatible record. Recovery may first admit work if the original never committed. Use HANDLE, or --store PATH --record FILE --kind KIND.", .options = destination ++ &[_]Option{ value("record", "FILE"), choice("kind", cli_value.RecoveryKind) }, .positional = "HANDLE", .positional_conflicts = &.{ .{ .code = .handle_names_store_record_and_kind, .option = "store" }, .{ .code = .handle_names_store_record_and_kind, .option = "store-hex" }, .{ .code = .handle_names_store_record_and_kind, .option = "record" }, .{ .code = .handle_names_store_record_and_kind, .option = "kind" } }, .mutation = true, .requires = &.{&.{ "", "record" }} },
            .request_read_result => .{ .resource = .request, .name = "read-result", .description = "Stream the originally bound saved answer, skill refusal or reload acknowledgement, without waiting or substituting newer Session work. Use HANDLE or --store and --key.", .options = destination ++ key, .positional = "HANDLE", .positional_conflicts = saved_identity, .requires = &.{&.{ "", "key", "key-hex" }} },
            .request_list => .{ .resource = .request, .name = "list", .description = "Enumerate local generated captures as JSON. This is not Store history or guaranteed correlation after all output from concurrent calls is lost." },
            .action_inspect => .{ .resource = .action, .name = "inspect", .description = "Read the exact saved Action proposal before allowing or denying it. Inspection grants nothing.", .options = destination ++ session ++ action, .requires = need_action },
            .action_publish => .{ .resource = .action, .name = "publish", .description = "Publish a progress value from inside the running Action. Pipe exact UTF-8 text to stdin and use a distinct --key for each new value.", .options = &.{value("key", "KEY")}, .requires = &.{&.{"key"}} },
            .action_stop => .{ .resource = .action, .name = "stop", .description = "Stop one owned Action. Preserve its existing Resolution if ended; read completion with action read. Reuse the captured request handle to recover a lost reply.", .options = destination ++ session ++ action ++ capture, .mutation = true, .requires = need_action },
            .action_background => .{ .resource = .action, .name = "background", .description = "Release the original tool call with a receipt while the same Action continues under its Session. Rui delivers the final result as new input and can wake an idle Session. Use action read to inspect the saved result.", .options = destination ++ session ++ action ++ capture, .mutation = true, .requires = need_action },
            .action_allow => .{ .resource = .action, .name = "allow", .description = "Admit permission to run this exact inspected Action once; the Host revalidates its target.", .options = destination ++ session ++ action ++ capture, .mutation = true, .requires = need_action },
            .action_deny => .{ .resource = .action, .name = "deny", .description = "Admit denial of this exact inspected Action.", .options = destination ++ session ++ action ++ capture, .mutation = true, .requires = need_action },
            .action_read => .{ .resource = .action, .name = "read", .description = "Inspect Action state, published values, and any saved final result without waiting or consuming it. For text results, pass final.window.next to --offset. Pass values.next to --after for more published values.", .options = destination ++ session ++ action ++ &[_]Option{ numeric("offset", "BYTES", 0, @import("content_string.zig").max_bytes, .count_malformed), numeric("after", "ORDINAL", 0, std.math.maxInt(i64), .count_malformed) }, .requires = need_action },
            .action_read_call_id => .{ .resource = .action, .name = "read-call-id", .description = "Stream the exact saved Action call ID bytes.", .options = destination ++ session ++ action, .requires = need_action },
            .action_read_arguments => .{ .resource = .action, .name = "read-arguments", .description = "Stream the exact saved Action argument bytes.", .options = destination ++ session ++ action, .requires = need_action },
            .action_list_parts => .{ .resource = .action, .name = "list-parts", .description = "List the certified parts of an Action Resolution's parts value as JSON.", .options = destination ++ session ++ action, .requires = need_action },
            .action_read_part => .{ .resource = .action, .name = "read-part", .description = "Stream the exact bytes of one Text or Image part of an Action Resolution.", .options = destination ++ session ++ action ++ &[_]Option{part}, .requires = need_action ++ &[_][]const []const u8{&.{"part"}} },
            .host_start => .{ .resource = .host, .name = "start", .description = "Start or connect to a managed Host. An already-running Host keeps its original settings.", .options = serve_grammar.settings_options },
            .host_set => .{ .resource = .host, .name = "set", .description = "Save one Host setting. @FILE reads a JSON value from a file.", .options = serve_grammar.host_destination, .positional = "PATH", .positional_tail = "VALUE", .requires = &.{ &.{""}, &.{"#2"} } },
            .host_unset => .{ .resource = .host, .name = "unset", .description = "Remove one saved Host setting, restoring its default.", .options = serve_grammar.host_destination, .positional = "PATH", .requires = &.{&.{""}} },
            .host_settings => .{
                .resource = .host,
                .name = "settings",
                .description = "Show saved Host settings with defaults, --edit host.json, list --paths, or --check the effective settings without starting.",
                .options = serve_grammar.settings_options ++ &[_]Option{ flag("paths"), flag("check"), flag("edit"), cli_grammar.hiddenFlag(@import("host_settings_handoff.zig").check_option) },
                .conflicts = &.{
                    .{ .code = .host_settings_modes_conflict, .a = "paths", .b = "check" },
                    .{ .code = .host_settings_modes_conflict, .a = "edit", .b = "paths" },
                    .{ .code = .host_settings_modes_conflict, .a = "edit", .b = "check" },
                    .{ .code = .host_settings_modes_conflict, .a = "edit", .b = "settings" },
                    .{ .code = .host_settings_modes_conflict, .a = "edit", .b = "set" },
                },
            },
            .host_pause => .{ .resource = .host, .name = "pause", .description = std.fmt.comptimePrint("Shut down the Host, interrupting all work in this Store. Saved work resumes when a Host starts again, including on the next rui; to end a Session's work for good, use rui session stop. Waits up to {d} seconds for the Host to release the Store and reports retirement confirmed or unconfirmed. Retry lost acknowledgment with the original --instance only. --drain first holds new Turns and lets running work finish, up to --drain-seconds (default {d}, 1..{d}; implies --drain): work waiting on a person or a held Turn never holds it open, and what is still running at the limit is interrupted as pause does. The Host keeps draining if this command is interrupted; a repeat can only make the stop sooner.", .{ product_defaults.host_shutdown_seconds, host_drain.default_seconds, host_drain.max_seconds }), .options = destination ++ &[_]Option{ value("instance", "HEX"), flag("drain"), numeric("drain-seconds", "N", 1, host_drain.max_seconds, .count_malformed) } },
            .host_status => .{ .resource = .host, .name = "status", .description = "Read protected Host readiness and capabilities without starting it.", .options = destination },
            .host_restart => .{ .resource = .host, .name = "restart", .description = "Restart every eligible running Host of this user on the selected installed build, one at a time. Saved work resumes; unsupported Hosts are left running with a reason. Requires --all.", .options = &.{flag("all")}, .requires = &.{&.{"all"}} },
            .host_serve => serve_grammar.definition,
            .mcp_list => .{ .resource = .mcp, .name = "list", .description = "List MCP servers as JSON. A running Host reports connection and tool status. Offline, show saved URLs or local commands and HTTP authentication state.", .options = destination },
            .mcp_get => mcpNamed("get", "Show MCP server NAME as JSON, including live status when the Host is running."),
            .mcp_add => mcpConfig("add", "Save a new MCP server NAME and connect it on a running Host. Refused if NAME already exists."),
            .mcp_update => mcpConfig("update", "Replace the entire configuration of MCP server NAME, preserving its enabled state. A running Host applies the replacement immediately."),
            .mcp_enable => mcpNamed("enable", "Enable saved MCP server NAME and connect it on a running Host."),
            .mcp_disable => mcpNamed("disable", "Disable MCP server NAME and withdraw its tools on a running Host. Keep the configuration and sign-in."),
            .mcp_remove => mcpNamed("remove", "Remove MCP server NAME from saved settings and the running Host. To end the sign-in too, run rui mcp sign-out NAME before removing it."),
            .mcp_sign_in => mcpSignIn("Sign in to HTTP MCP server NAME. With a running Host, open authorization_url from the JSON reply in your browser and check progress with rui mcp get NAME. Offline, follow the prompts to complete sign-in locally. --scope adds space-separated OAuth scopes to those already granted and those the server asks for."),
            .mcp_sign_out => mcpNamed("sign-out", "End the sign-in to HTTP MCP server NAME through the running Host or locally when offline. Rui requests revocation and keeps the app registration for the next sign-in."),
            .mcp_reload => .{ .resource = .mcp, .name = "reload", .description = "Ask the running Host to list the MCP server NAME, or every configured server with no NAME, again, and wait until each list lands. Prints one JSON line with each server's outcome (listed or failed), tool count (tools) and number left out (left_out). If polling fails or the wait exceeds 60 seconds, exits nonzero and marks unfinished servers unresolved without counts.", .options = destination, .positional = "NAME" },
            .defaults_inspect => .{ .resource = .defaults, .name = "inspect", .description = "Read future-Session defaults without writing preferences or changing Sessions." },
            .defaults_configure => .{ .resource = .defaults, .name = "configure", .description = "Save explicit future-Session defaults and the notification choice. Existing Sessions are unchanged. --store sets the global default Store for commands without --store (saved requests keep their recorded Store), and stderr names it. --clear-model removes only the saved model. --notifications on|off chooses whether an open overview or conversation sends a desktop notification, while its terminal is out of focus, when a Session finishes, fails or needs approval; on by default. --permission-mode ask|bypass saves how new Sessions approve Bash commands; an explicit Session flag wins. --reasoning-effort sets the effort new Sessions start at when their model offers it, as /effort LEVEL in a conversation does; default uses the client product choice.", .options = destination ++ binding ++ &[_]Option{ flag("clear-model"), notifications, settingOption("reasoning_effort"), settingOption("permission_mode") }, .conflicts = &.{.{ .code = .model_excludes_clear_model, .a = "model", .b = "clear-model" }}, .requires = &.{&.{ "store", "store-hex", session_settings.cliName("provider"), session_settings.cliName("model"), "clear-model", "notifications", session_settings.cliName("reasoning_effort"), session_settings.cliName("permission_mode") }} },
            .store_schema => .{ .resource = .store, .name = "schema", .description = "Print this build's MySQL DDL for a new Store, or with --from N print every forward migration from format N to this build. The current format prints nothing. The Host never changes MySQL tables.", .options = &.{ value("engine", "mysql"), numeric("from", "N", 0, std.math.maxInt(u64), .count_malformed) }, .requires = &.{&.{"engine"}} },
            .store_check => .{ .resource = .store, .name = "check", .description = "Count the rows of a SQLite Store that break a rule its schema holds: one line per broken column rule, cross-column rule or reference, with the number of rows. Reads the Store file without changing it, needs the Host stopped, and refuses a Store of another format. Exit 0 means no row breaks a rule. With --engine mysql no Store is opened and --store is ignored: it prints this build's check statements, one per rule and reference under a comment naming it, for a database team to run read-only through its own client.", .options = destination ++ &[_]Option{value("engine", "mysql")} },
            .auth_login => .{ .resource = .auth, .name = "login", .description = "Explicit operator sign-in: rui auth login chatgpt signs in with ChatGPT in your browser, so Rui uses your ChatGPT plan: it prints a link to open, and on a machine whose browser cannot reach back, you paste the address the browser ends on; add --device-code to sign in with a code instead (for SSH or machines without a browser); add --connection NAME to keep this sign-in as its own account under that name, in its own file, leaving the default sign-ins and the default for new Sessions alone; rui auth login openai saves an OpenAI API key read from stdin. Either ChatGPT sign-in replaces the other as the default for new Sessions; Sessions already open keep theirs. Ordinary peer calls never sign in or prompt.", .options = plan_fixture ++ &[_]Option{ flag("device-code"), value("connection", "NAME") }, .positional = "PROVIDER", .requires = &.{&.{""}} },
            .auth_logout => .{ .resource = .auth, .name = "logout", .description = "rui auth logout chatgpt ends both ChatGPT sign-ins: Rui asks ChatGPT to revoke the browser sign-in, then deletes its tokens, and deletes the tokens of one made with --device-code. If ChatGPT does not confirm the revocation, Rui says so and how to disconnect it there. It fails, saying which sign-in may remain, if a sign-in could not be ended. Rui keeps its app registration and host id, so the next rui auth login chatgpt reuses them. A running Host refuses new ChatGPT work until you sign in again. Add --connection NAME to end only the sign-in kept under that name; the default sign-ins stay.", .options = plan_fixture ++ &[_]Option{value("connection", "NAME")}, .positional = "PROVIDER", .requires = &.{&.{""}} },
            .auth_status => .{ .resource = .auth, .name = "status", .description = "Show each provider's local sign-in: whether it is signed in, and for ChatGPT the account's email and when its access token expires. Reads local files only; remote acceptance is not checked." },
        };
    }
};

pub const compaction_policy =
    \\--compaction-trigger TOKENS|default sets a positive estimated context pressure threshold.
    \\--output-reservation TOKENS|default sets nonnegative extra compaction headroom, not a guaranteed output budget.
    \\Omission preserves an existing Session's setting; default resets it to client policy.
    \\Changes apply to new model requests. Requests already accepted keep their original settings, even when retried.
    \\
++ std.fmt.comptimePrint("A model Rui does not list is assumed to have a {d}-token context.", .{product_defaults.unlisted_context_window});

pub const label_help =
    \\--label TEXT names, renames or titles the Session, shown in lists and chat info: one line of at most 100 bytes. --label "" clears it.
    \\A Label is display text only; it never addresses or selects a Session.
    \\
;

const persistent_ids = blk: {
    var joined: []const u8 = "";
    for (@import("model_catalog.zig").persistent_reasoning_ids, 0..) |id, i| joined = joined ++ (if (i == 0) "" else ", ") ++ id;
    break :blk joined;
};

pub const reasoning_help =
    \\--reasoning-effort VALUE selects an effort; default selects the client default.
    \\Omission preserves an existing choice. New Sessions and resets prefer low, else the lowest listed effort.
    \\
++ "Efforts depend on the model: none, low, medium, high, xhigh, max and persistent" ++
    (if (model_capability.ids_without_max_effort.len == 0) "" else ". The default connection’s bundled catalog does not list max for: " ++ model_capability.ids_without_max_effort) ++
    ". Listed models accept only their catalog efforts.\n" ++
    \\Unlisted models pass any effort word through; the provider decides support.
    \\
++ "persistent reasons for up to 24 hours in one turn and is offered only for " ++ persistent_ids ++ " on openai, codex, and chatgpt connections.\n" ++
    \\Choose persistent when creating a Session. Switching to or from it requires a new Session.
    \\The setting applies to new model requests, including compaction; retries keep their frozen effort.
    \\
;

const parent_help =
    \\--parent ID creates an attached Session. Choose its own --connection and --model or use the usual defaults.
    \\Omit --workspace. The child uses the parent's Workspace and saved Bash environment.
    \\Tools must be within the parent's configured set. If the parent asks, the child must ask.
    \\The start receipt names the parent and the child's connection.
    \\Existing Sessions cannot change parent.
    \\
;

const tools_help =
    \\--tools takes a comma-separated list of tools offered by the Host. Use --tools none to disable tools.
    \\--loaded-tools selects which of those tools to load initially. For a smaller subset, include find_tools.
    \\
;

const preset_help =
    \\--preset NAME creates from a named Host Settings preset; only explicitly supplied settings override it.
    \\Presets are only available to session configure creation; session start does not support them.
    \\Omitted settings inherit the preset. default sends null: output reservation clears; effort clears only where the model permits; compaction trigger is refused.
    \\
;

const compaction_help = label_help ++ parent_help ++ tools_help ++ preset_help ++ reasoning_help ++ compaction_policy ++
    \\ Inspect settings with rui session inspect.
    \\Omit --session to allocate a new six-character ID. --session ID updates only an existing Session; unknown IDs never create one.
    \\
++ model_capability.model_help ++ "Your connection determines which models and limits are available.\n";

const message_help =
    \\--text TEXT, --text-file FILE and --image FILE may be repeated in Message order. Images are local still PNG, JPEG, GIF or WebP files.
    \\--text-file - selects stdin once. Without explicit text, nonterminal stdin precedes images when nonempty.
    \\With explicit text, nonempty stdin must be selected with --text-file -; with no operands stdin supplies the Message.
    \\
;
const message_operands = &[_]Option{
    .{ .name = "image", .argument = "FILE", .repeated = true, .ordered = true },
    .{ .name = "text", .argument = "TEXT", .repeated = true, .ordered = true },
    .{ .name = "text-file", .argument = "FILE", .repeated = true, .ordered = true },
};
fn mcpNamed(name: []const u8, description: []const u8) Definition {
    return .{ .resource = .mcp, .name = name, .description = description, .options = destination, .positional = "NAME", .requires = &.{&.{""}} };
}

fn mcpSignIn(description: []const u8) Definition {
    var definition = mcpNamed("sign-in", description);
    definition.options = destination ++ &[_]Option{value("scope", "SCOPE")};
    return definition;
}

fn mcpConfig(name: []const u8, description: []const u8) Definition {
    return .{
        .resource = .mcp,
        .name = name,
        .description = description,
        .details = "Give TARGET as an HTTPS URL, a loopback HTTP URL or a local command with one --arg per argument in order. Alternatively, use --config-file FILE for the complete tools.mcp.NAME JSON object, including any authentication settings or stdio environment.\n",
        .options = serve_grammar.host_destination ++ &[_]Option{ .{ .name = "arg", .argument = "ARG", .repeated = true }, value("config-file", "FILE") },
        .positional = "NAME",
        .positional_tail = "TARGET",
        .requires = &.{ &.{""}, &.{ "#2", "config-file" } },
    };
}

const destination = serve_grammar.destination;
const session = &[_]Option{value("session", "ID")};
const parent = &[_]Option{value("parent", "ID")};
const preset = &[_]Option{value("preset", "NAME")};
const key = &[_]Option{ value("key", "KEY"), hex("key-hex", "key", 128) };
const capture = &[_]Option{ value("record", "FILE"), value("key", "KEY"), hex("key-hex", "key", 128), hiddenValue("test-drop-reply") };
const binding = settingOptions(.binding, false);
const plan_fixture = &[_]Option{hiddenValue("test-chatgpt-fixture-endpoint")};
const notifications = choice("notifications", cli_value.Notification);
const action = &[_]Option{value("action", "ID")};
const admission = numeric("admission", "ID", 1, std.math.maxInt(i64), .id_malformed);
const part = numeric("part", "N", 0, @import("input_parts.zig").max_parts - 1, .count_malformed);
const need_session = &[_][]const []const u8{&.{"session"}};
const need_action = need_session ++ &[_][]const []const u8{&.{"action"}};
const saved_identity = &[_]PositionalConflict{
    .{ .code = .handle_names_store_and_key, .option = "store" },
    .{ .code = .handle_names_store_and_key, .option = "store-hex" },
    .{ .code = .handle_names_store_and_key, .option = "key" },
    .{ .code = .handle_names_store_and_key, .option = "key-hex" },
};
const settings = settingOptions(.settings, false);
const start_settings = settingOptions(.settings, true);

fn settingOptions(comptime group: @FieldType(session_settings.Cli, "group"), comptime on_start: bool) []const Option {
    var options: []const Option = &.{};
    for (session_settings.entries) |entry| {
        const cli = entry.cli orelse continue;
        if (cli.group != group or (on_start and !cli.on_start)) continue;
        options = options ++ .{settingOption(entry.field)};
        if (std.mem.eql(u8, entry.field, "output_schema")) options = options ++ .{flag("text-output")};
    }
    return options;
}

fn settingOption(comptime field: []const u8) Option {
    for (session_settings.entries) |entry| {
        if (!std.mem.eql(u8, entry.field, field)) continue;
        const cli = entry.cli orelse @compileError("setting has no CLI option: " ++ field);
        return switch (entry.kind) {
            .text => value(cli.name, if (std.mem.eql(u8, field, "workspace")) "PATH" else if (std.mem.eql(u8, field, "model")) "MODEL" else "TEXT"),
            .content => value(cli.name, if (entry.nullable) "FILE|-" else "-"),
            .tools => value(cli.name, "a,b|none"),
            .decimal_policy => value(cli.name, "TOKENS|default"),
            .app_tools => @compileError("app_tools has no CLI option"),
            .choice => if (std.mem.eql(u8, field, "provider")) value(cli.name, "NAME") else if (std.mem.eql(u8, field, "permission_mode")) choice(cli.name, cli_value.PermissionMode) else if (std.mem.eql(u8, field, "reasoning_effort")) choice(cli.name, cli_value.ReasoningChoice) else @compileError("choose CLI values for " ++ field),
        };
    }
    @compileError("unknown Session setting: " ++ field);
}

const settings_conflicts = &[_]Conflict{.{ .code = .output_schema_excludes_text_output, .a = "output-schema", .b = "text-output" }};
pub const fresh_session: Definition = .{ .resource = .session, .name = "", .description = "", .options = &.{ value("store", "PATH"), settingOption("provider"), settingOption("model") } };
pub const live_configure: Definition = .{ .resource = .session, .name = "/configure", .description = "", .options = binding ++ settings ++ &[_]Option{flag("reload-skills")}, .conflicts = settings_conflicts };
pub const live_setup: Definition = .{ .resource = .defaults, .name = "/setup", .description = "", .options = &.{ value("store", "PATH"), settingOption("provider"), settingOption("model"), flag("clear-model"), notifications, settingOption("reasoning_effort"), settingOption("permission_mode") }, .conflicts = &.{.{ .code = .model_excludes_clear_model, .a = "model", .b = "clear-model" }} };

const option_names = blk: {
    @setEvalBranchQuota(100_000);
    var grammars: []const Definition = &.{ fresh_session, live_configure, live_setup };
    for (std.enums.values(Command)) |command| grammars = grammars ++ .{command.definition()};
    var names: []const []const u8 = &.{};
    for (grammars) |grammar| {
        for (grammar.options) |option| {
            for (names) |name| {
                if (std.mem.eql(u8, name, option.name)) break;
            } else {
                names = names ++ .{option.name};
            }
        }
    }
    break :blk names;
};

fn hasOptionName(name: []const u8) bool {
    for (option_names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

comptime {
    @setEvalBranchQuota(100_000);
    for (option_names) |name| {
        if (!option_manifest.contains(name)) @compileError("add option to cli_option_names.zig: " ++ name);
    }
    for (option_manifest.names) |name| {
        if (!hasOptionName(name)) @compileError("remove unused option from cli_option_names.zig: " ++ name);
    }
}

pub fn resourceHelp(resource: Resource, writer: *std.Io.Writer) !void {
    try writer.print("rui {s} COMMAND\n", .{@tagName(resource)});
    inline for (comptime std.meta.tags(Command)) |command| {
        const definition = command.definition();
        if (definition.resource == resource) try writer.print("  {s}: {s}\n", .{ definition.name, definition.description });
    }
    try writer.print("Use rui {s} COMMAND --help for options.\n", .{@tagName(resource)});
}

pub fn find(resource: Resource, name: []const u8) ?Command {
    inline for (comptime std.meta.tags(Command)) |command| {
        const definition = command.definition();
        if (definition.resource == resource and std.mem.eql(u8, definition.name, name)) return command;
    }
    return null;
}

fn testParse(definition: Definition, args: []const []const u8, storage: []u8) Definition.Error!Parsed {
    var fixed = std.heap.FixedBufferAllocator.init(storage);
    var problem: Refusal = undefined;
    return definition.parse(args, fixed.allocator(), &problem);
}

fn expectValidation(command: Command, args: []const []const u8, expected: anyerror!bool) !void {
    var storage: [1024]u8 = undefined;
    const parsed = testParse(command.definition(), args, &storage);
    if (expected) |help| {
        try std.testing.expectEqual(help, (try parsed).help);
    } else |err| try std.testing.expectError(err, parsed);
}

fn expectMissing(command: Command, args: []const []const u8) !?[]const u8 {
    var storage: [1024]u8 = undefined;
    const parsed = try testParse(command.definition(), args, &storage);
    return if (parsed.missing()) |group| group[0] else null;
}

test "option name set covers every grammar and rejects unknown names" {
    for (std.enums.values(Command)) |command| {
        for (command.definition().options) |option| try std.testing.expect(hasOptionName(option.name));
    }
    for ([_]Definition{ fresh_session, live_configure, live_setup }) |grammar| {
        for (grammar.options) |option| try std.testing.expect(hasOptionName(option.name));
    }
    try std.testing.expect(!hasOptionName("made-up-option-name"));
}

test "CLI-2 invalid_input_is_local" {
    try expectValidation(.session_send, &.{ "--session", "a", "--session", "a", "hi" }, error.DuplicateArgument);
    try expectValidation(.session_send, &.{ "--session", "a", "--text", "f" }, false);
    try expectValidation(.session_send, &.{ "--session", "a", "hi", "again" }, error.InvalidArguments);
    try expectValidation(.session_send, &.{ "--session", "a", "--bogus" }, error.UnknownArgument);
    for ([_][]const u8{ "--to", "--session-hex" }) |old|
        try expectValidation(.session_send, &.{ "--session", "a", old, "value", "hi" }, error.UnknownArgument);
    try expectValidation(.session_send, &.{ "--store", "path", "--session", "k7m2qx" }, false);
    try expectValidation(.session_send, &.{"--session"}, error.MissingArgumentValue);
    try expectValidation(.session_configure, &.{ "--output-schema", "f", "--text-output" }, error.ConflictingArguments);
    try expectValidation(.defaults_configure, &.{ "--model", "m", "--clear-model" }, error.ConflictingArguments);
    try expectValidation(.request_inspect, &.{ "--key", "k", "HANDLE" }, error.ConflictingArguments);
    try expectValidation(.request_wait, &.{ "--key", "k", "HANDLE" }, error.ConflictingArguments);
    try expectValidation(.session_stop, &.{ "--store", "/s", "--all" }, false);
    for ([_][]const u8{ "--session", "--record", "--key", "--key-hex" }) |single|
        try expectValidation(.session_stop, &.{ "--all", single, "6b" }, error.ConflictingArguments);
    try expectValidation(.session_list, &.{"--json"}, error.UnknownArgument);
    try expectValidation(.session_send, &.{ "--session", "--help" }, false);
    try expectValidation(.session_send, &.{ "--session", "a", "--", "-" }, error.InvalidArguments);
    try expectValidation(.session_send, &.{ "--session", "a", "-" }, error.InvalidArguments);
    try expectValidation(.session_start, &.{"inline text"}, error.InvalidArguments);
    try expectValidation(.session_start, &.{ "--instructions", "-" }, error.UnknownArgument);
    try expectValidation(.session_configure, &.{ "--instructions", "file" }, error.InvalidInstructionsSource);
    try expectValidation(.session_configure, &.{ "--instructions", "-", "--output-schema", "-" }, error.ConflictingArguments);
    try expectValidation(.session_configure, &.{ "--instructions", "-" }, false);
    try expectValidation(.session_send, &.{ "--session", "a", "--help" }, true);
    try expectValidation(.session_resume, &.{ "--store", "/s", "REF" }, false);
    try expectValidation(.session_resume, &.{ "--session", "a", "REF" }, error.ConflictingArguments);
    try expectValidation(.session_resume, &.{ "--store", "/s", "--last" }, error.UnknownArgument);
    try expectValidation(.host_serve, &.{ "--test-phase-trace", "--fault", "before-commit", "--set", "example=value" }, false);
    const Selector = struct { command: Command, id: []const u8, id_flag: []const u8, part: bool };
    for ([_]Selector{
        .{ .command = .session_list_parts, .id = "admission", .id_flag = "--admission", .part = false },
        .{ .command = .session_read_part, .id = "admission", .id_flag = "--admission", .part = true },
        .{ .command = .action_list_parts, .id = "action", .id_flag = "--action", .part = false },
        .{ .command = .action_read_part, .id = "action", .id_flag = "--action", .part = true },
    }) |selector| {
        if (std.mem.eql(u8, selector.id, "admission")) try checkNumericRange(.{ .command = selector.command, .name = selector.id, .code = .id_malformed, .low = "1", .high = "9223372036854775807" });
        var storage: [1024]u8 = undefined;
        const selected = [_][]const u8{ "--session", "k7m2qx", selector.id_flag, "7" };
        try std.testing.expectEqualStrings(selector.id, (try expectMissing(selector.command, &.{ "--session", "k7m2qx" })).?);
        if (!selector.part) {
            const parsed = try testParse(selector.command.definition(), &selected, &storage);
            try std.testing.expect(parsed.missing() == null);
            try std.testing.expectEqual(@as(u64, 7), try std.fmt.parseInt(u64, parsed.getNamed(selector.id).?, 10));
            try expectValidation(selector.command, &(selected ++ .{ "--part", "2" }), error.UnknownArgument);
            continue;
        }
        try checkNumericRange(.{ .command = selector.command, .name = "part", .code = .count_malformed, .low = "0", .high = "1499" });
        const parsed = try testParse(selector.command.definition(), &(selected ++ .{ "--part", "2" }), &storage);
        try std.testing.expect(parsed.missing() == null);
        try std.testing.expectEqual(@as(u64, 7), try std.fmt.parseInt(u64, parsed.getNamed(selector.id).?, 10));
        try std.testing.expectEqual(@as(?u64, 2), try parsed.number(u64, "part"));
        try std.testing.expectEqualStrings("part", (try expectMissing(selector.command, &selected)).?);
        try expectValidation(selector.command, &(selected ++ .{ "--part", "2", "--part", "3" }), error.DuplicateArgument);
    }
    try expectValidation(.session_list, &.{"--test-drop-reply"}, error.UnknownArgument);
}

test "every advertised operation is reachable through its own resource" {
    inline for (comptime std.meta.tags(Command)) |command| {
        const definition = command.definition();
        try std.testing.expectEqual(command, find(definition.resource, definition.name).?);
        try std.testing.expect(definition.options.len <= 64);
    }
    try std.testing.expect(find(.session, "exec") == null);
    try std.testing.expect(find(.request, "follow") == null);
}

test "every grammar's conflict and spelling data names its own options" {
    const live = [_]Definition{ fresh_session, live_configure, live_setup };
    inline for (comptime std.meta.tags(Command)) |command| try expectCoherent(command.definition());
    for (live) |definition| try expectCoherent(definition);
}

fn expectCoherent(definition: Definition) !void {
    try std.testing.expect(definition.options.len <= 64);
    for (definition.conflicts) |pair| {
        try std.testing.expect(definition.indexOf(pair.a) != null and definition.indexOf(pair.b) != null);
    }
    for (definition.positional_conflicts) |conflict| try std.testing.expect(definition.positional != null and definition.indexOf(conflict.option) != null);
    for (definition.options) |option| if (option.hex_of) |named| {
        try std.testing.expect(definition.indexOf(named) != null and option.hex_limit != 0);
    };
    for (definition.requires) |group| for (group) |name| {
        const positional = name.len == 0 or name[0] == '#';
        try std.testing.expect(positional or definition.indexOf(name) != null);
    };
}

test "a hex spelling fills its named option and conflicts with it" {
    var storage: [1024]u8 = undefined;
    const plain = try testParse(Command.session_inspect.definition(), &.{ "--store", "/a/b", "--session", "k7m2qx" }, &storage);
    const spelled = try testParse(Command.session_inspect.definition(), &.{ "--store-hex", "2f612f62", "--session", "k7m2qx" }, &storage);
    try std.testing.expectEqualStrings(plain.get("store").?, spelled.get("store").?);
    try std.testing.expect(spelled.has("store-hex") and !spelled.has("store"));
    try expectValidation(.session_inspect, &.{ "--store", "a", "--store-hex", "61" }, error.ConflictingArguments);
    try expectValidation(.session_inspect, &.{ "--store-hex", "61", "--store", "a" }, error.ConflictingArguments);
    const store_over: [2 * 493]u8 = @splat('6');
    inline for (.{ "6", "zz", "ff", &store_over }) |bad| try expectValidation(.session_inspect, &.{ "--store-hex", bad, "--session", "k7m2qx" }, error.InvalidHexIdentity);
    try expectValidation(.session_inspect, &.{ "--store-hex", &store_over, "--session", "a" }, error.InvalidHexIdentity);
    try expectValidation(.session_inspect, &.{ "--store-hex", store_over[2..], "--session", "a" }, false);
    try expectValidation(.session_inspect, &.{ "--store-hex", "zz", "--help" }, true);
    try expectValidation(.session_inspect, &.{ "--session-hex", "6b376d327178" }, error.UnknownArgument);
}

test "hidden test options belong to their operation and stay out of help" {
    var storage: [1024]u8 = undefined;
    const serve = try testParse(Command.host_serve.definition(), &.{ "--fault", "before-commit", "--test-phase-trace", "--fault", "content-read", "--test-retry-waits-ms", "1,1,1" }, &storage);
    try std.testing.expectEqual(@as(usize, 2), serve.all("fault").len);
    try std.testing.expectEqualStrings("content-read", serve.all("fault")[1]);
    var mixed_storage: [1024]u8 = undefined;
    const mixed = try testParse(Command.host_serve.definition(), &.{ "--fault", "a", "--set", "a=1", "--fault", "b", "--set", "a=2" }, &mixed_storage);
    try std.testing.expectEqualSlices([]const u8, &.{ "a", "b" }, mixed.all("fault"));
    try std.testing.expectEqualSlices([]const u8, &.{ "a=1", "a=2" }, mixed.all("set"));
    try std.testing.expectEqual(@as(usize, 0), mixed.all("store").len);
    try std.testing.expect(serve.has("test-phase-trace") and serve.get("test-phase-trace") == null);
    try std.testing.expectEqualStrings("1,1,1", serve.get("test-retry-waits-ms").?);
    try expectValidation(.host_serve, &.{ "--test-phase-trace", "--test-phase-trace" }, error.DuplicateArgument);
    try expectValidation(.host_serve, &.{"--test-unknown"}, error.UnknownArgument);
    try expectValidation(.session_list, &.{"--fault"}, error.UnknownArgument);
    try expectValidation(.session_stop, &.{ "--session", "a", "--test-drop-reply", "x" }, false);
    try expectValidation(.request_recover, &.{ "HANDLE", "--test-drop-reply", "x" }, error.UnknownArgument);
    var bytes: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try Command.host_serve.definition().help(&writer);
    try Command.session_send.definition().help(&writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "--test-") == null and std.mem.indexOf(u8, writer.buffered(), "--fault") == null);
}

test "live /configure and /setup share the one-shot grammar" {
    for (live_configure.options) |option| {
        const shared = Command.session_configure.definition().optionNamed(option.name).?;
        try std.testing.expectEqual(option.argument == null, shared.argument == null);
    }
    for ([_][]const u8{ "default", "none", "low", "medium", "high", "xhigh", "max", "persistent" }) |effort| {
        var argument_storage: [256]u8 = undefined;
        const parsed = try testParse(live_configure, &.{ "--reasoning-effort", effort }, &argument_storage);
        try std.testing.expectEqualStrings(effort, parsed.get("reasoning-effort").?);
        const one_shot = try testParse(Command.session_configure.definition(), &.{ "--reasoning-effort", effort }, &argument_storage);
        try std.testing.expectEqualStrings(effort, one_shot.get("reasoning-effort").?);
    }
    for ([_][]const u8{ "ask", "bypass" }) |mode| {
        var argument_storage: [256]u8 = undefined;
        const parsed = try testParse(live_setup, &.{ "--permission-mode", mode }, &argument_storage);
        try std.testing.expectEqualStrings(mode, parsed.get("permission-mode").?);
    }
    for (live_setup.options) |option| try std.testing.expect(Command.defaults_configure.definition().optionNamed(option.name) != null);
    var storage: [256]u8 = undefined;
    try std.testing.expectError(error.UnknownArgument, testParse(live_configure, &.{ "--session", "other" }, &storage));
    try std.testing.expectError(error.ConflictingArguments, testParse(live_configure, &.{ "--text-output", "--output-schema", "f" }, &storage));
    try std.testing.expectError(error.ConflictingArguments, testParse(live_setup, &.{ "--clear-model", "--model", "m" }, &storage));
    try std.testing.expectError(error.InvalidArguments, testParse(fresh_session, &.{ "--model", "m", "--", "--store" }, &storage));
    try std.testing.expectError(error.DuplicateArgument, testParse(fresh_session, &.{ "--model", "m", "--model", "n" }, &storage));
}

test "bare rui refuses an initial positional operand" {
    var storage: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var refusal: Refusal = undefined;
    if (fresh_session.parse(&.{"hello"}, fixed.allocator(), &refusal)) |_| return error.ExpectedRefusal else |_| {}
    try std.testing.expectEqual(caller_error.Code.positional_unexpected, refusal.code);
    try std.testing.expectEqualStrings("hello", refusal.token);
}

test "complete syntax still names the first missing requirement" {
    try std.testing.expectEqualStrings("session", (try expectMissing(.session_send, &.{})).?);
    try std.testing.expect(try expectMissing(.session_send, &.{ "--session", "a" }) == null);
    try std.testing.expectEqualStrings("record", (try expectMissing(.session_send, &.{ "--session", "a", "--key", "k" })).?);
    try std.testing.expectEqualStrings("key", (try expectMissing(.session_send, &.{ "--session", "a", "--record", "r" })).?);
    try std.testing.expect(try expectMissing(.session_send, &.{ "--session", "a", "--test-drop-reply", "x" }) == null);
    try std.testing.expect(try expectMissing(.session_resume, &.{ "--store", "/s", "--session", "a" }) == null);
    try std.testing.expect(try expectMissing(.session_resume, &.{ "--store", "/s" }) != null);
    try std.testing.expect(try expectMissing(.session_stop, &.{"--all"}) == null);
    try std.testing.expect(try expectMissing(.session_stop, &.{ "--store", "/s" }) != null);
    try std.testing.expect(try expectMissing(.request_recover, &.{"HANDLE"}) == null);
    try std.testing.expectEqualStrings("kind", (try expectMissing(.request_recover, &.{ "--record", "r" })).?);
    try std.testing.expect(try expectMissing(.defaults_configure, &.{}) != null);
    try std.testing.expect(try expectMissing(.session_configure, &.{}) == null);
}

test "store schema requires an explicit mysql engine" {
    const definition = Command.store_schema.definition();
    var storage: [1024]u8 = undefined;
    const parsed = try testParse(definition, &.{ "--engine", "mysql" }, &storage);
    try std.testing.expect(parsed.missing() == null);
    try std.testing.expectEqualStrings("mysql", parsed.get("engine").?);
    try expectValidation(.store_schema, &.{ "--store", "/tmp/s" }, error.UnknownArgument);
}

test "store schema --from parses formats and requires an explicit engine" {
    const definition = Command.store_schema.definition();
    var storage: [1024]u8 = undefined;
    for ([_]u64{ 0, 1, std.math.maxInt(u32) + 1, std.math.maxInt(u64) }) |from| {
        var text: [32]u8 = undefined;
        const parsed = try testParse(definition, &.{ "--engine", "mysql", "--from", try std.fmt.bufPrint(&text, "{d}", .{from}) }, &storage);
        try std.testing.expect(parsed.missing() == null);
        try std.testing.expectEqual(@as(?u64, from), try parsed.number(u64, "from"));
    }
    const missing = try testParse(definition, &.{ "--from", "1" }, &storage);
    try std.testing.expectEqualStrings("engine", missing.missing().?[0]);
    try expectValidation(.store_schema, &.{ "--engine", "mysql", "--from", "not-a-number" }, error.InvalidOptionValue);
    try expectValidation(.store_schema, &.{ "--engine", "mysql", "--from" }, error.MissingArgumentValue);
}

test "loaded tools are accepted beside tools on configure and start" {
    inline for (.{ Command.session_configure.definition(), Command.session_start.definition(), live_configure }) |grammar| {
        var storage: [256]u8 = undefined;
        const parsed = try testParse(grammar, &.{ "--tools", "bash,web_search", "--loaded-tools", "bash" }, &storage);
        try std.testing.expectEqualStrings("bash,web_search", parsed.get("tools").?);
        try std.testing.expectEqualStrings("bash", parsed.get("loaded-tools").?);
        try std.testing.expectError(error.DuplicateArgument, testParse(grammar, &.{ "--loaded-tools", "none", "--loaded-tools", "bash" }, &storage));
    }
}

fn expectRefusal(command: Command, args: []const []const u8, code: caller_error.Code, token: []const u8) !Refusal {
    var storage: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var refusal: Refusal = undefined;
    if (command.definition().parse(args, fixed.allocator(), &refusal)) |_| return error.ExpectedRefusal else |_| {}
    try std.testing.expectEqual(code, refusal.code);
    try std.testing.expectEqualStrings(token, refusal.token);
    return refusal;
}

test "parser refusals identify each invocation cause and its witness" {
    _ = try expectRefusal(.session_list, &.{"--bogus"}, .option_unknown, "--bogus");
    _ = try expectRefusal(.session_send, &.{ "--session", "a", "--session", "b" }, .option_repeated, "session");
    _ = try expectRefusal(.session_send, &.{"--session"}, .option_value_missing, "session");
    _ = try expectRefusal(.session_list, &.{"literal"}, .positional_unexpected, "literal");
    _ = try expectRefusal(.session_start, &.{"literal"}, .message_not_stdin, "literal");
    const bad_hex = try expectRefusal(.session_inspect, &.{ "--store-hex", "zz" }, .hex_malformed, "store-hex");
    try std.testing.expectEqualStrings("zz", bad_hex.value.?);
    try std.testing.expectEqualStrings("nonempty even-length hex of at most 492 UTF-8 bytes", bad_hex.accepted.?.grammar);
    _ = try expectRefusal(.session_configure, &.{ "--instructions", "file" }, .instructions_source, "instructions");
    _ = try expectRefusal(.session_configure, &.{ "--instructions", "-", "--output-schema", "-" }, .stdin_sources_conflict, "instructions");
    _ = try expectRefusal(.session_inspect, &.{ "--store", "s", "--store-hex", "73" }, .identity_spelling_repeated, "store");
    var repeated: [34][]const u8 = undefined;
    for (0..17) |i| {
        repeated[2 * i] = "--set";
        repeated[2 * i + 1] = "codex";
    }
    _ = try expectRefusal(.host_serve, &repeated, .option_repeat_limit, "set");
    var nothing: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&nothing);
    var refusal: Refusal = undefined;
    try std.testing.expectError(error.OutOfMemory, Command.session_inspect.definition().parse(&.{ "--store-hex", "73" }, fixed.allocator(), &refusal));
    try std.testing.expectEqual(.memory_exhausted, refusal.code);
}

test "every declared conflict emits its own catalog code" {
    inline for (comptime std.meta.tags(Command)) |command| {
        const definition = command.definition();
        for (definition.conflicts) |conflict| {
            var storage: [6][]const u8 = undefined;
            var tokens: usize = 0;
            var first: [128]u8 = undefined;
            var second: [128]u8 = undefined;
            storage[tokens] = try std.fmt.bufPrint(&first, "--{s}", .{conflict.a});
            tokens += 1;
            if (definition.optionNamed(conflict.a).?.argument != null) {
                storage[tokens] = "x";
                tokens += 1;
            }
            storage[tokens] = try std.fmt.bufPrint(&second, "--{s}", .{conflict.b});
            tokens += 1;
            if (definition.optionNamed(conflict.b).?.argument != null) {
                storage[tokens] = "x";
                tokens += 1;
            }
            const refusal = try expectRefusal(command, storage[0..tokens], conflict.code, conflict.a);
            try std.testing.expectEqualStrings(conflict.b, refusal.other.?);
        }
        for (definition.positional_conflicts) |conflict| {
            var spelling: [128]u8 = undefined;
            const refusal = try expectRefusal(command, &.{ "HANDLE", try std.fmt.bufPrint(&spelling, "--{s}", .{conflict.option}), "x" }, conflict.code, conflict.option);
            try std.testing.expectEqualStrings(definition.positional.?, refusal.other.?);
        }
    }
}

test "typed choices share enum names with help and refuse unknown values" {
    const Case = struct { command: Command, name: []const u8, choices: []const []const u8 };
    const cases = [_]Case{
        .{ .command = .host_serve, .name = "paused", .choices = &.{ "true", "false" } },
        .{ .command = .session_start, .name = "permission-mode", .choices = &.{ "ask", "bypass" } },
        .{ .command = .defaults_configure, .name = "permission-mode", .choices = &.{ "ask", "bypass" } },
        .{ .command = .session_configure, .name = "reasoning-effort", .choices = &.{ "none", "low", "medium", "high", "xhigh", "max", "persistent", "default" } },
        .{ .command = .defaults_configure, .name = "notifications", .choices = &.{ "on", "off" } },
        .{ .command = .request_recover, .name = "kind", .choices = &.{ "configure", "message", "session-stop", "session-archive", "model-interruption", "permission-decision", "session-pin", "action-background", "action-stop", "session-retry" } },
        .{ .command = .session_inspect, .name = "profile", .choices = &.{ "current", "full" } },
        .{ .command = .session_inspect, .name = "failed-response", .choices = &.{ "body", "metadata" } },
    };
    for (cases) |case| {
        var spelling: [64]u8 = undefined;
        const flag_name = try std.fmt.bufPrint(&spelling, "--{s}", .{case.name});
        const refusal = try expectRefusal(case.command, &.{ flag_name, "unsupported" }, .choice_unsupported, case.name);
        try std.testing.expectEqualStrings("unsupported", refusal.value.?);
        try std.testing.expectEqual(case.choices.len, refusal.accepted.?.closed.len);
        for (case.choices, refusal.accepted.?.closed) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
        const option = case.command.definition().optionNamed(case.name).?;
        var placeholder = std.mem.splitScalar(u8, option.argument.?, '|');
        for (case.choices) |expected| {
            try std.testing.expectEqualStrings(expected, placeholder.next().?);
            var storage: [1024]u8 = undefined;
            _ = try testParse(case.command.definition(), &.{ flag_name, expected }, &storage);
        }
        try std.testing.expect(placeholder.next() == null);
        var storage: [1024]u8 = undefined;
        const help = try testParse(case.command.definition(), &.{ flag_name, "unsupported", "--help" }, &storage);
        try std.testing.expect(help.help);
    }
}

test "session search CLI refuses a cursor mixed with a query or its filters" {
    for ([_][]const []const u8{
        &.{ "--cursor", "opaque", "parser" },
        &.{ "--cursor", "opaque", "--kind", "user" },
        &.{ "--cursor", "opaque", "--limit", "2" },
    }) |args| _ = try expectRefusal(.session_search, args, .invocation_invalid, "cursor");
}

test "Action read accepts a bounded value ordinal cursor" {
    for ([_][]const u8{ "0", "1", "9223372036854775807" }) |valid| {
        var storage: [1024]u8 = undefined;
        const parsed = try testParse(Command.action_read.definition(), &.{ "--after", valid }, &storage);
        try std.testing.expectEqualStrings(valid, parsed.get("after").?);
    }
    for ([_][]const u8{ "12x", "-1", "+1", "1_0", "", "9223372036854775808", "18446744073709551616" }) |invalid| {
        const refusal = try expectRefusal(.action_read, &.{ "--after", invalid }, .count_malformed, "after");
        try std.testing.expectEqualStrings(invalid, refusal.value.?);
        try std.testing.expect(std.mem.indexOf(u8, refusal.accepted.?.grammar, "0") != null);
        try std.testing.expect(std.mem.indexOf(u8, refusal.accepted.?.grammar, "9223372036854775807") != null);
    }
}
const NumericCase = struct { command: Command, name: []const u8, code: caller_error.Code, low: []const u8, high: []const u8 };

test "numeric options reject malformed decimals and state their accepted range" {
    const cases = [_]NumericCase{
        .{ .command = .action_read, .name = "offset", .code = .count_malformed, .low = "0", .high = std.fmt.comptimePrint("{d}", .{@import("content_string.zig").max_bytes}) },
        .{ .command = .action_inspect, .name = "action", .code = .id_malformed, .low = "1", .high = "9223372036854775807" },
        .{ .command = .session_interrupt_model, .name = "turn", .code = .id_malformed, .low = "1", .high = "9223372036854775807" },
        .{ .command = .session_interrupt_model, .name = "operation", .code = .id_malformed, .low = "1", .high = "9223372036854775807" },
        .{ .command = .session_read_content, .name = "position", .code = .id_malformed, .low = "1", .high = "9223372036854775807" },
        .{ .command = .session_read_content, .name = "ordinal", .code = .count_malformed, .low = "0", .high = "9223372036854775807" },
        .{ .command = .session_inspect, .name = "attempt", .code = .count_malformed, .low = "1", .high = "9223372036854775807" },
        .{ .command = .request_wait, .name = "timeout-seconds", .code = .count_malformed, .low = "1", .high = "86400" },
        .{ .command = .host_pause, .name = "drain-seconds", .code = .count_malformed, .low = "1", .high = "86400" },
        .{ .command = .store_schema, .name = "from", .code = .count_malformed, .low = "0", .high = std.fmt.comptimePrint("{d}", .{std.math.maxInt(u64)}) },
        .{ .command = .host_serve, .name = "test-retention-entry-capacity", .code = .count_malformed, .low = "2", .high = std.fmt.comptimePrint("{d}", .{retention_capacity.entries}) },
    };
    for (cases) |case| try checkNumericRange(case);
}

fn checkNumericRange(case: NumericCase) !void {
    var spelling: [64]u8 = undefined;
    const flag_name = try std.fmt.bufPrint(&spelling, "--{s}", .{case.name});
    for ([_][]const u8{ "12x", "-1", "+1", "1_0", "", "18446744073709551616" }) |invalid| {
        const refusal = try expectRefusal(case.command, &.{ flag_name, invalid }, case.code, case.name);
        try std.testing.expectEqualStrings(invalid, refusal.value.?);
        try std.testing.expect(std.mem.indexOf(u8, refusal.accepted.?.grammar, case.low) != null);
        try std.testing.expect(std.mem.indexOf(u8, refusal.accepted.?.grammar, case.high) != null);
    }
    if (!std.mem.eql(u8, case.low, "0")) _ = try expectRefusal(case.command, &.{ flag_name, "0" }, case.code, case.name);
    const upper = try std.fmt.parseInt(u64, case.high, 10);
    if (upper < std.math.maxInt(u64)) {
        var beyond: [32]u8 = undefined;
        _ = try expectRefusal(case.command, &.{ flag_name, try std.fmt.bufPrint(&beyond, "{d}", .{upper + 1}) }, case.code, case.name);
    }
    for ([_][]const u8{ case.low, case.high }) |valid| {
        var storage: [1024]u8 = undefined;
        _ = try testParse(case.command.definition(), &.{ flag_name, valid }, &storage);
    }
}

test "fresh value validation can wait for the capture replay authority" {
    var refusal: Refusal = undefined;
    const definition = Command.session_configure.definition();
    const parsed = try definition.parseSyntax(&.{ "--record", "saved.json", "--key", "k", "--permission-mode", "historical-mode" }, std.testing.allocator, &refusal);
    try std.testing.expectEqualStrings("historical-mode", parsed.get("permission-mode").?);
    try std.testing.expectError(error.InvalidOptionValue, parsed.validateValues(&refusal));
    try std.testing.expectEqual(.choice_unsupported, refusal.code);
}

test "parser refusal golden lines cover the three invocation regressions" {
    const Case = struct { command: Command, args: []const []const u8, code: caller_error.Code, token: []const u8, expected: []const u8 };
    const cases = [_]Case{
        .{ .command = .session_start, .args = &.{ "--permission-mode", "auto" }, .code = .choice_unsupported, .token = "permission-mode", .expected = "rui session start: --permission-mode auto: That value is not supported. Accepted: ask, bypass. Next: Use one of the accepted values. Nothing was captured or sent. [choice_unsupported]\n" },
        .{ .command = .request_inspect, .args = &.{ "HANDLE", "--store", "P" }, .code = .handle_names_store_and_key, .token = "store", .expected = "rui request inspect: --store with HANDLE: A saved HANDLE already names its Store and key. Accepted: HANDLE alone, or (--store PATH or --store-hex HEX) with (--key KEY or --key-hex HEX). Next: Keep one of the two. Nothing was captured or sent. [handle_names_store_and_key]\n" },
        .{ .command = .session_interrupt_model, .args = &.{ "--session", "k7m2qx", "--turn", "12x", "--operation", "3" }, .code = .id_malformed, .token = "turn", .expected = "rui session interrupt-model: --turn 12x: That is not an ID. Accepted: a decimal from 1 to 9223372036854775807. Next: Copy the ID from rui session inspect. Nothing was captured or sent. [id_malformed]\n" },
    };
    for (cases) |case| {
        const refusal = try expectRefusal(case.command, case.args, case.code, case.token);
        const definition = case.command.definition();
        var storage: [1024]u8 = undefined;
        var out = std.Io.Writer.fixed(&storage);
        try caller_error.writeLine(&out, refusal.code, refusal.held(@tagName(definition.resource), definition.name));
        try std.testing.expectEqualStrings(case.expected, out.buffered());
    }
}

test "conflict golden lines name every incompatible spelling and complete repair" {
    const Case = struct { command: Command, args: []const []const u8, code: caller_error.Code, token: []const u8, expected: []const u8 };
    const cases = [_]Case{
        .{ .command = .session_configure, .args = &.{ "--output-schema", "x", "--text-output" }, .code = .output_schema_excludes_text_output, .token = "output-schema", .expected = "rui session configure: --output-schema with --text-output: A schema and plain text output are alternative output modes. Accepted: --output-schema FILE or --text-output, not both. Next: Keep the desired output mode only. Nothing was captured or sent. [output_schema_excludes_text_output]\n" },
        .{ .command = .session_inspect, .args = &.{ "--profile", "x", "--failed-response", "x" }, .code = .profile_excludes_failed_response, .token = "profile", .expected = "rui session inspect: --profile with --failed-response: A Session report and a failed-response export are different inspections. Accepted: --profile PROFILE or --failed-response PART, not both. Next: Keep one inspection mode. Nothing was captured or sent. [profile_excludes_failed_response]\n" },
        .{ .command = .session_stop, .args = &.{ "--all", "--session", "x" }, .code = .all_excludes_session, .token = "all", .expected = "rui session stop: --all with --session: Stopping all Sessions excludes a single Session selector. Accepted: --all or --session ID, not both. Next: Keep --all or select one Session. Nothing was captured or sent. [all_excludes_session]\n" },
        .{ .command = .session_stop, .args = &.{ "--all", "--record", "x" }, .code = .all_excludes_record, .token = "all", .expected = "rui session stop: --all with --record: Stopping all Sessions creates a separate capture for each Session. Accepted: --all without --record, or --session ID with an explicit capture. Next: Remove --record or stop a single Session. Nothing was captured or sent. [all_excludes_record]\n" },
        .{ .command = .session_stop, .args = &.{ "--all", "--key", "x" }, .code = .all_excludes_key, .token = "all", .expected = "rui session stop: --all with --key: Stopping all Sessions creates a separate key for each Session. Accepted: --all without --key or --key-hex, or --session ID with an explicit capture. Next: Remove the explicit key or stop a single Session. Nothing was captured or sent. [all_excludes_key]\n" },
        .{ .command = .session_stop, .args = &.{ "--all", "--key-hex", "x" }, .code = .all_excludes_key, .token = "all", .expected = "rui session stop: --all with --key-hex: Stopping all Sessions creates a separate key for each Session. Accepted: --all without --key or --key-hex, or --session ID with an explicit capture. Next: Remove the explicit key or stop a single Session. Nothing was captured or sent. [all_excludes_key]\n" },
        .{ .command = .defaults_configure, .args = &.{ "--model", "x", "--clear-model" }, .code = .model_excludes_clear_model, .token = "model", .expected = "rui defaults configure: --model with --clear-model: Setting and clearing the saved model conflict. Accepted: --model MODEL or --clear-model, not both. Next: Keep the desired model change only. Nothing was captured or sent. [model_excludes_clear_model]\n" },
        .{ .command = .request_inspect, .args = &.{ "request-handle", "--store", "P" }, .code = .handle_names_store_and_key, .token = "store", .expected = "rui request inspect: --store with HANDLE: A saved HANDLE already names its Store and key. Accepted: HANDLE alone, or (--store PATH or --store-hex HEX) with (--key KEY or --key-hex HEX). Next: Keep one of the two. Nothing was captured or sent. [handle_names_store_and_key]\n" },
        .{ .command = .request_inspect, .args = &.{ "request-handle", "--store-hex", "P" }, .code = .handle_names_store_and_key, .token = "store-hex", .expected = "rui request inspect: --store-hex with HANDLE: A saved HANDLE already names its Store and key. Accepted: HANDLE alone, or (--store PATH or --store-hex HEX) with (--key KEY or --key-hex HEX). Next: Keep one of the two. Nothing was captured or sent. [handle_names_store_and_key]\n" },
        .{ .command = .request_inspect, .args = &.{ "request-handle", "--key", "P" }, .code = .handle_names_store_and_key, .token = "key", .expected = "rui request inspect: --key with HANDLE: A saved HANDLE already names its Store and key. Accepted: HANDLE alone, or (--store PATH or --store-hex HEX) with (--key KEY or --key-hex HEX). Next: Keep one of the two. Nothing was captured or sent. [handle_names_store_and_key]\n" },
        .{ .command = .request_inspect, .args = &.{ "request-handle", "--key-hex", "P" }, .code = .handle_names_store_and_key, .token = "key-hex", .expected = "rui request inspect: --key-hex with HANDLE: A saved HANDLE already names its Store and key. Accepted: HANDLE alone, or (--store PATH or --store-hex HEX) with (--key KEY or --key-hex HEX). Next: Keep one of the two. Nothing was captured or sent. [handle_names_store_and_key]\n" },
        .{ .command = .request_read_result, .args = &.{ "request-handle", "--store", "P" }, .code = .handle_names_store_and_key, .token = "store", .expected = "rui request read-result: --store with HANDLE: A saved HANDLE already names its Store and key. Accepted: HANDLE alone, or (--store PATH or --store-hex HEX) with (--key KEY or --key-hex HEX). Next: Keep one of the two. Nothing was captured or sent. [handle_names_store_and_key]\n" },
        .{ .command = .request_read_result, .args = &.{ "request-handle", "--store-hex", "P" }, .code = .handle_names_store_and_key, .token = "store-hex", .expected = "rui request read-result: --store-hex with HANDLE: A saved HANDLE already names its Store and key. Accepted: HANDLE alone, or (--store PATH or --store-hex HEX) with (--key KEY or --key-hex HEX). Next: Keep one of the two. Nothing was captured or sent. [handle_names_store_and_key]\n" },
        .{ .command = .request_read_result, .args = &.{ "request-handle", "--key", "P" }, .code = .handle_names_store_and_key, .token = "key", .expected = "rui request read-result: --key with HANDLE: A saved HANDLE already names its Store and key. Accepted: HANDLE alone, or (--store PATH or --store-hex HEX) with (--key KEY or --key-hex HEX). Next: Keep one of the two. Nothing was captured or sent. [handle_names_store_and_key]\n" },
        .{ .command = .request_read_result, .args = &.{ "request-handle", "--key-hex", "P" }, .code = .handle_names_store_and_key, .token = "key-hex", .expected = "rui request read-result: --key-hex with HANDLE: A saved HANDLE already names its Store and key. Accepted: HANDLE alone, or (--store PATH or --store-hex HEX) with (--key KEY or --key-hex HEX). Next: Keep one of the two. Nothing was captured or sent. [handle_names_store_and_key]\n" },
        .{ .command = .request_recover, .args = &.{ "request-handle", "--store", "P" }, .code = .handle_names_store_record_and_kind, .token = "store", .expected = "rui request recover: --store with HANDLE: A saved HANDLE already names its Store, record and kind. Accepted: HANDLE alone, or (--store PATH or --store-hex HEX) with --record FILE --kind KIND. Next: Keep one of the two. Nothing was captured or sent. [handle_names_store_record_and_kind]\n" },
        .{ .command = .request_recover, .args = &.{ "request-handle", "--store-hex", "P" }, .code = .handle_names_store_record_and_kind, .token = "store-hex", .expected = "rui request recover: --store-hex with HANDLE: A saved HANDLE already names its Store, record and kind. Accepted: HANDLE alone, or (--store PATH or --store-hex HEX) with --record FILE --kind KIND. Next: Keep one of the two. Nothing was captured or sent. [handle_names_store_record_and_kind]\n" },
        .{ .command = .request_recover, .args = &.{ "request-handle", "--record", "P" }, .code = .handle_names_store_record_and_kind, .token = "record", .expected = "rui request recover: --record with HANDLE: A saved HANDLE already names its Store, record and kind. Accepted: HANDLE alone, or (--store PATH or --store-hex HEX) with --record FILE --kind KIND. Next: Keep one of the two. Nothing was captured or sent. [handle_names_store_record_and_kind]\n" },
        .{ .command = .request_recover, .args = &.{ "request-handle", "--kind", "P" }, .code = .handle_names_store_record_and_kind, .token = "kind", .expected = "rui request recover: --kind with HANDLE: A saved HANDLE already names its Store, record and kind. Accepted: HANDLE alone, or (--store PATH or --store-hex HEX) with --record FILE --kind KIND. Next: Keep one of the two. Nothing was captured or sent. [handle_names_store_record_and_kind]\n" },
        .{ .command = .session_resume, .args = &.{ "k7m2qx", "--session", "k7m2qx" }, .code = .session_selector_repeated, .token = "session", .expected = "rui session resume: --session with ID: The positional ID already names the Session. Accepted: ID alone, or --session ID. Next: Keep one Session selector. Nothing was captured or sent. [session_selector_repeated]\n" },
        .{ .command = .session_configure, .args = &.{ "--instructions", "-", "--output-schema", "-" }, .code = .stdin_sources_conflict, .token = "instructions", .expected = "rui session configure: --instructions with --output-schema: Instructions and the output schema cannot both read stdin. Accepted: --instructions - with --output-schema FILE, or --output-schema - without --instructions. Next: Read the schema from a file or supply instructions in a separate command. Nothing was captured or sent. [stdin_sources_conflict]\n" },
        .{ .command = .session_configure, .args = &.{ "--store", "61", "--store-hex", "61" }, .code = .identity_spelling_repeated, .token = "store", .expected = "rui session configure: --store with --store-hex: Both spellings name the same identity. Accepted: one spelling of the identity, plain or hex. Next: Keep the plain flag or its hex spelling, not both. Nothing was captured or sent. [identity_spelling_repeated]\n" },
        .{ .command = .session_configure, .args = &.{ "--store-hex", "61", "--store", "61" }, .code = .identity_spelling_repeated, .token = "store-hex", .expected = "rui session configure: --store-hex with --store: Both spellings name the same identity. Accepted: one spelling of the identity, plain or hex. Next: Keep the plain flag or its hex spelling, not both. Nothing was captured or sent. [identity_spelling_repeated]\n" },
        .{ .command = .session_configure, .args = &.{ "--key", "61", "--key-hex", "61" }, .code = .identity_spelling_repeated, .token = "key", .expected = "rui session configure: --key with --key-hex: Both spellings name the same identity. Accepted: one spelling of the identity, plain or hex. Next: Keep the plain flag or its hex spelling, not both. Nothing was captured or sent. [identity_spelling_repeated]\n" },
        .{ .command = .session_configure, .args = &.{ "--key-hex", "61", "--key", "61" }, .code = .identity_spelling_repeated, .token = "key-hex", .expected = "rui session configure: --key-hex with --key: Both spellings name the same identity. Accepted: one spelling of the identity, plain or hex. Next: Keep the plain flag or its hex spelling, not both. Nothing was captured or sent. [identity_spelling_repeated]\n" },
    };
    for (cases) |case| {
        const refusal = try expectRefusal(case.command, case.args, case.code, case.token);
        const definition = case.command.definition();
        var storage: [1024]u8 = undefined;
        var out = std.Io.Writer.fixed(&storage);
        try caller_error.writeLine(&out, refusal.code, refusal.held(@tagName(definition.resource), definition.name));
        try std.testing.expectEqualStrings(case.expected, out.buffered());
    }
}

test "Session IDs in positional argv name the missing selector flag" {
    _ = try expectRefusal(.session_send, &.{"v948er"}, .session_id_needs_session, "v948er");
    _ = try expectRefusal(.session_send, &.{ "v948er", "--store", "/s" }, .session_id_needs_session, "v948er");
    _ = try expectRefusal(.session_send, &.{ "v948er", "--session", "k7m2qx" }, .message_not_stdin, "v948er");
    _ = try expectRefusal(.session_send, &.{ "--session", "k7m2qx", "v948er" }, .message_not_stdin, "v948er");
    _ = try expectRefusal(.session_send, &.{ "--record", "--session", "v948er" }, .session_id_needs_session, "v948er");
    _ = try expectRefusal(.session_send, &.{"message text"}, .message_not_stdin, "message text");
    inline for (.{ Command.session_inspect, Command.session_stop, Command.session_archive, Command.session_unarchive, Command.session_pin, Command.session_unpin, Command.session_interrupt_model, Command.session_read_content, Command.action_allow, Command.action_deny, Command.action_background, Command.action_stop }) |command| {
        _ = try expectRefusal(command, &.{"v948er"}, .session_id_needs_session, "v948er");
    }
}

test "request wait accepts only one original identity and a bounded timeout" {
    try std.testing.expect(try expectMissing(.request_wait, &.{"HANDLE"}) == null);
    try std.testing.expect(try expectMissing(.request_wait, &.{ "--store", "PATH", "--key", "k" }) == null);
    try std.testing.expectEqualStrings("", (try expectMissing(.request_wait, &.{})).?);
    for ([_][]const u8{ "store", "store-hex", "key", "key-hex" }) |option| {
        var flag_buffer: [32]u8 = undefined;
        const flag_name = try std.fmt.bufPrint(&flag_buffer, "--{s}", .{option});
        _ = try expectRefusal(.request_wait, &.{ "HANDLE", flag_name, "P" }, .handle_names_store_and_key, option);
    }
    try expectValidation(.request_wait, &.{ "HANDLE", "--timeout-seconds", "1", "--timeout-seconds", "2" }, error.DuplicateArgument);
    try expectValidation(.request_wait, &.{ "HANDLE", "--since", "TOKEN" }, error.UnknownArgument);
    var storage: [1024]u8 = undefined;
    const parsed = try testParse(Command.request_wait.definition(), &.{ "HANDLE", "--timeout-seconds", "86400" }, &storage);
    try std.testing.expectEqual(@as(?u32, 86400), try parsed.number(u32, "timeout-seconds"));
}

test "archive commands require a Session and retain capture recovery options" {
    inline for (.{ Command.session_archive, Command.session_unarchive, Command.session_pin, Command.session_unpin }) |command| {
        try std.testing.expect(try expectMissing(command, &.{}) != null);
        try std.testing.expect(try expectMissing(command, &.{ "--session", "k7m2qx" }) == null);
        try expectValidation(command, &.{ "--session", "k7m2qx", "--store", "/s", "--key", "key", "--record", "saved.json" }, false);
        try expectValidation(command, &.{ "--session", "k7m2qx", "--all" }, error.UnknownArgument);
    }
}

test "the Session list selects the entire Store with an optional archive filter" {
    try expectValidation(.session_list, &.{}, false);
    try expectValidation(.session_list, &.{"--all"}, error.UnknownArgument);
    try expectValidation(.session_list, &.{"--archived"}, false);
    try expectValidation(.session_list, &.{"--include-archived"}, false);
    _ = try expectRefusal(.session_list, &.{ "--archived", "--include-archived" }, .archive_visibility_conflict, "archived");
}

test "Session settings CLI membership and order preserve configure and start" {
    inline for (.{
        .{ settings, &[_][]const u8{ "workspace", "instructions", "tools", "loaded-tools", "permission-mode", "output-schema", "text-output", "compaction-trigger", "output-reservation", "reasoning-effort", "label", "compaction-instructions" } },
        .{ start_settings, &[_][]const u8{ "workspace", "tools", "loaded-tools", "permission-mode", "compaction-trigger", "output-reservation", "reasoning-effort", "label" } },
        .{ binding, &[_][]const u8{ "connection", "model" } },
    }) |case| {
        try std.testing.expectEqual(case[1].len, case[0].len);
        for (case[0], 0..) |option, index| try std.testing.expectEqualStrings(case[1][index], option.name);
    }
}

test "tool help describes Host selections and the initially loaded subset" {
    for ([_]Command{ .session_configure, .session_start }) |command| {
        var help: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer help.deinit();
        try command.definition().help(&help.writer);
        for ([_][]const u8{ "--tools a,b|none", "--loaded-tools a,b|none", "--tools none", "include find_tools" }) |phrase| {
            try std.testing.expect(std.mem.indexOf(u8, help.written(), phrase) != null);
        }
    }
}

test "mcp edits require names and accept a replacement target or complete configuration" {
    for ([_]Command{ .mcp_get, .mcp_enable, .mcp_disable, .mcp_remove, .mcp_sign_in, .mcp_sign_out, .mcp_add, .mcp_update }) |command| {
        try std.testing.expectEqualStrings("", (try expectMissing(command, &.{})).?);
    }
    for ([_]Command{ .mcp_add, .mcp_update }) |command| {
        try std.testing.expectEqualStrings("#2", (try expectMissing(command, &.{"docs"})).?);
        try std.testing.expect(try expectMissing(command, &.{ "docs", "--config-file", "server.json" }) == null);
        var storage: [1024]u8 = undefined;
        const parsed = try testParse(command.definition(), &.{ "docs", "node", "--arg", "one", "--arg", "two" }, &storage);
        try std.testing.expect(parsed.missing() == null);
        try std.testing.expectEqualStrings("node", parsed.positional_tail.?);
        try std.testing.expectEqualStrings("one", parsed.all("arg")[0]);
        try std.testing.expectEqualStrings("two", parsed.all("arg")[1]);
    }
}

test "mcp reload takes an optional server name, and sign-in and sign-out require one" {
    var storage: [1024]u8 = undefined;
    const named = try testParse(Command.mcp_reload.definition(), &.{"docs"}, &storage);
    try std.testing.expectEqualStrings("docs", named.positional.?);
    const all = try testParse(Command.mcp_reload.definition(), &.{}, &storage);
    try std.testing.expect(all.positional == null);
    const scoped = try testParse(Command.mcp_sign_in.definition(), &.{ "docs", "--scope", "-x y" }, &storage);
    try std.testing.expectEqualStrings("-x y", scoped.get("scope").?);
    const sign_in = try testParse(Command.mcp_sign_in.definition(), &.{ "docs", "--store", "/s" }, &storage);
    try std.testing.expectEqualStrings("docs", sign_in.positional.?);
}

test "Host restart requires all and refuses Store selection" {
    try expectValidation(.host_restart, &.{ "--all", "--store", "/s" }, error.UnknownArgument);
    try expectValidation(.host_restart, &.{ "--all", "--store-hex", "2f73" }, error.UnknownArgument);
    try std.testing.expectEqualStrings("all", (try expectMissing(.host_restart, &.{})).?);
    try std.testing.expect(try expectMissing(.host_restart, &.{"--all"}) == null);
}

test "Host set and unset declare required positional operands without changing other commands" {
    try std.testing.expectEqualStrings("", (try expectMissing(.host_set, &.{})).?);
    try std.testing.expectEqualStrings("#2", (try expectMissing(.host_set, &.{"example.path"})).?);
    try std.testing.expectEqualStrings("", (try expectMissing(.host_unset, &.{})).?);
    var storage: [1024]u8 = undefined;
    for ([_][]const []const u8{
        &.{ "example.path", "value" },
        &.{ "--store", "directory", "example.path", "value" },
        &.{ "example.path", "--store", "directory", "value" },
    }) |args| {
        const parsed = try testParse(Command.host_set.definition(), args, &storage);
        try std.testing.expectEqualStrings("example.path", parsed.positional.?);
        try std.testing.expectEqualStrings("value", parsed.positional_tail.?);
        try std.testing.expect(parsed.missing() == null);
    }
    const literal = try testParse(Command.host_set.definition(), &.{ "example.path", "--", "--literal-value" }, &storage);
    try std.testing.expectEqualStrings("--literal-value", literal.positional_tail.?);
    const dash = try testParse(Command.host_set.definition(), &.{ "example.path", "-" }, &storage);
    try std.testing.expectEqualStrings("-", dash.positional_tail.?);
    const unset = try testParse(Command.host_unset.definition(), &.{ "example.path", "--store", "directory" }, &storage);
    try std.testing.expect(unset.missing() == null and unset.positional_tail == null);
    try expectValidation(.host_set, &.{ "example.path", "value", "extra" }, error.InvalidArguments);
    try expectValidation(.host_unset, &.{ "example.path", "extra" }, error.InvalidArguments);
    try expectValidation(.session_resume, &.{ "a", "b" }, error.InvalidArguments);
    var bytes: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try Command.host_set.definition().help(&writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "Requires: PATH; VALUE.") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "#2") == null);
}

test "Host settings modes and generic overrides share the start grammar" {
    inline for (.{ Command.host_start, Command.host_serve, Command.host_settings }) |command| {
        var storage: [1024]u8 = undefined;
        const parsed = try testParse(command.definition(), &.{ "--settings", "-", "--set", "example.path=first", "--set", "example.path=last" }, &storage);
        try std.testing.expectEqualStrings("-", parsed.get("settings").?);
        try std.testing.expectEqualSlices([]const u8, &.{ "example.path=first", "example.path=last" }, parsed.all("set"));
        var bytes: [2048]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        try command.definition().help(&writer);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "--store-hex") == null);
    }
    try expectValidation(.host_settings, &.{"--paths"}, false);
    for ([_][2][]const u8{ .{ "--settings", "other.json" }, .{ "--set", "example.path=value" } }) |source| {
        try expectValidation(.host_settings, &.{ "--check", source[0], source[1] }, false);
        const conflict = try expectRefusal(.host_settings, &.{ "--edit", source[0], source[1] }, .host_settings_modes_conflict, "edit");
        try std.testing.expectEqualStrings(source[0][2..], conflict.other.?);
    }
    for ([_][]const u8{ "--paths", "--check" }) |mode| {
        _ = try expectRefusal(.host_settings, &.{ "--edit", mode }, .host_settings_modes_conflict, "edit");
    }
    _ = try expectRefusal(.host_settings, &.{ "--paths", "--check" }, .host_settings_modes_conflict, "paths");
}

test "parent relation reaches only creating command grammars without hiding canonical refusals" {
    for ([_]Command{ .session_start, .session_configure }) |command| {
        var storage: [1024]u8 = undefined;
        const parsed = try testParse(command.definition(), &.{ "--parent", "k7m2qx", "--connection", "codex", "--workspace", "/same" }, &storage);
        try std.testing.expectEqualStrings("k7m2qx", parsed.getNamed("parent").?);
        try std.testing.expectEqualStrings("codex", parsed.getNamed("connection").?);
        try std.testing.expectEqualStrings("/same", parsed.getNamed("workspace").?);
        try expectValidation(command, &.{ "--parent", "k7m2qx", "--parent", "k7m2qx" }, error.DuplicateArgument);
        try expectValidation(command, &.{"--parent"}, error.MissingArgumentValue);
    }
    try expectValidation(.session_configure, &.{ "--session", "k7m2qx", "--parent", "09azvw" }, false);
    try expectValidation(.session_send, &.{ "--session", "k7m2qx", "--parent", "09azvw" }, error.UnknownArgument);
}

test "preset is a Configure option and Start refuses it" {
    var storage: [1024]u8 = undefined;
    const parsed = try testParse(Command.session_configure.definition(), &.{ "--preset", "restricted" }, &storage);
    try std.testing.expectEqualStrings("restricted", parsed.getNamed("preset").?);
    try expectValidation(.session_configure, &.{ "--preset", "x", "--preset", "x" }, error.DuplicateArgument);
    try expectValidation(.session_start, &.{ "--preset", "x" }, error.UnknownArgument);
    try expectValidation(.session_configure, &.{ "--session", "k7m2qx", "--preset", "x" }, false);
}

test "action publish requires its key without a capture record" {
    try expectValidation(.action_publish, &.{ "--key", "first" }, false);
    try std.testing.expectEqualStrings("key", (try expectMissing(.action_publish, &.{})).?);
    try expectValidation(.action_publish, &.{ "--key", "first", "payload" }, error.InvalidArguments);
}

test "CLI-20 preserve interleaving for start and send" {
    for ([_]Command{ .session_start, .session_send }) |command| {
        const argv = &[_][]const u8{ "--text", "first", "--image", "a.png", "--text-file", "-", "--image", "b.jpg", "--text", "last" };
        var storage: [1024]u8 = undefined;
        const definition = command.definition();
        const parsed = try testParse(definition, argv, &storage);
        var iterator = parsed.ordered();
        const names = [_][]const u8{ "text", "image", "text-file", "image", "text" };
        const values = [_][]const u8{ "first", "a.png", "-", "b.jpg", "last" };
        for (names, values) |name, expected| {
            const operand = iterator.next().?;
            try std.testing.expectEqualStrings(name, operand.name);
            try std.testing.expectEqualStrings(expected, operand.value);
        }
        try std.testing.expect(iterator.next() == null);
        try std.testing.expectError(error.UnknownArgument, testParse(definition, &.{ "--image", "a", "--bogus" }, &storage));
        try std.testing.expectError(error.MissingArgumentValue, testParse(definition, &.{"--image"}, &storage));
    }
}
