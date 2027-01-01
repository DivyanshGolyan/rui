const std = @import("std");
const required_settings = @import("required_settings.zig");
const session_settings = @import("session_settings.zig");
const session_metadata = @import("session_metadata.zig");
const TerminalText = @import("TerminalText.zig");
const cli_value = @import("cli_value.zig");
const utf8_validation = @import("utf8_validation.zig");

pub const Code = enum {
    option_unknown,
    host_settings_modes_conflict,
    option_repeated,
    option_repeat_limit,
    option_value_missing,
    option_required,
    positional_unexpected,
    message_not_stdin,
    hex_malformed,
    id_malformed,
    count_malformed,
    choice_unsupported,
    invocation_invalid,
    instructions_source,
    handle_names_store_and_key,
    handle_names_store_record_and_kind,
    session_selector_repeated,
    output_schema_excludes_text_output,
    profile_excludes_failed_response,
    archive_visibility_conflict,
    all_excludes_session,
    all_excludes_record,
    all_excludes_key,
    model_excludes_clear_model,
    identity_spelling_repeated,
    stdin_sources_conflict,
    memory_exhausted,
    rejection_unrecognized,
    model_id_malformed,
    terminal_required,
    message_empty,
    message_stdin_unselected,
    message_parts_limit,
    message_image_invalid,
    message_image_animated,
    environment_too_large,
    internal_unexpected,
    host_not_serving,
    host_incompatible,
    host_identity_unconfirmed,
    host_restart_failed,
    sign_in_connection_changed,
    sign_in_connection_pending,
    sign_in_report_unavailable,
    upgrade_ineligible,
    upgrade_release_invalid,
    upgrade_preparation_failed,
    upgrade_download_failed,
    host_stopping,
    mysql_host_unavailable,
    store_path_malformed,
    store_unavailable,
    peer_context_invalid,
    selection_provider_unsupported,
    selection_model_unsupported,
    preferences_invalid,
    preferences_unavailable,
    preference_store_changed,
    preference_store_invalid,
    preference_provider_invalid,
    preference_model_invalid,
    preference_provider_required,
    home_unavailable,
    session_id_needs_session,
    invalid_session_reference,
    unknown_session,
    unknown_mcp_server,
    archive_pending,
    session_archiving,
    session_importing,
    unsupported_permission_mode,
    unknown_connection,
    connection_unserved,
    connection_required,
    connection_model_required,
    invalid_model,
    model_not_allowed,
    model_capability_unavailable,
    invalid_output_schema,
    invalid_compaction_trigger,
    compact_at_too_large,
    invalid_output_reservation,
    unsupported_reasoning_effort,
    effort_requires_new_session,
    unknown_tool,
    mcp_server_unavailable,
    provider_tool_missing,
    loaded_tools_not_in_tools,
    loaded_tools_unreachable,
    invalid_label,
    missing_settings,
    settings_on_reload,
    unknown_preset,
    preset_on_update,
    parent_on_update,
    preferences_on_update,
    invalid_app_tools,
    app_tools_too_large,
    invalid_app_tool_name,
    duplicate_app_tool_name,
    app_tool_built_in_clash,
    app_tool_host_clash,
    invalid_app_tool_policy,
    app_tools_on_child,
    invalid_metadata,
    parent_provider_forbidden,
    parent_workspace_forbidden,
    tools_not_in_parent,
    permission_mode_wider_than_parent,

    invalid_workspace,
    workspace_is_immutable,
    connection_is_immutable,
    connection_wire_differs,
    model_is_immutable,
    revision_exhausted,
    skills_unavailable,
    skill_file_unavailable,
    skill_file_too_large,
    skill_text_invalid,
    invalid_target,
    unknown_operation,
    target_mismatch,
    operation_resolved,
    retry_unavailable,
    unknown_action,
    action_not_pending,
    action_not_backgroundable,
    source_stopped,
    background_unavailable,
    invalid_arguments,
    idempotency_key_conflict,
    host_busy,
    host_starting,
    result_not_ready,
    host_stopped,
    host_unreachable,
    sign_in_required,
    store_locked,
    store_identity_mismatch,
    reply_unconfirmed,
    wait_timed_out,
    request_absent,
    request_wire_incompatible,
};

pub const pending = .{
    "AccessDenied",
    "ActionReadFailed",
    "BadPathName",
    "BrokenPipe",
    "Canceled",
    "Cancelled",
    "CanonicalStoreFailure",
    "ConflictingArguments",
    "ConnectionClosed",
    "ConnectionRefused",
    "ConnectionResetByPeer",
    "ContentBindingMismatch",
    "DuplicateArgument",
    "DuplicateToolName",
    "EffectAwareShutdown",
    "EndOfStream",
    "ExpectedRefusal",
    "FileNotFound",
    "FixtureCredentialPathRequired",
    "HomeRequired",
    "HostInstanceChanged",
    "HostInvocationFailed",
    "HostLaunchFailed",
    "HostModelUnavailable",
    "HostStartupFailed",
    "HostStopUnconfirmed",
    "IncompletePostCommandHold",
    "InputOutput",
    "InvalidApiKey",
    "InvalidCharacter",
    "InvalidHexIdentity",
    "InvalidHostStopResponse",
    "InvalidInstructionsSource",
    "InvalidInteractiveArguments",
    "InvalidKey",
    "InvalidObservation",
    "InvalidOptionValue",
    "InvalidRecordPath",
    "InvalidRequestRecord",
    "InvalidResponse",
    "InvalidSince",
    "InvalidTarget",
    "InvalidTemporaryDirectory",
    "InvalidToolName",
    "InvalidUtf8",
    "IsDir",
    "LoginInterrupted",
    "MissingArgumentValue",
    "MutationNotAccepted",
    "NameTooLong",
    "NoSpaceLeft",
    "NotDir",
    "NullNotAllowed",
    "Overflow",
    "PathAlreadyExists",
    "PermissionDenied",
    "PollFailed",
    "PostCommandHoldClosed",
    "PostCommandHoldSignalFailed",
    "ReadOnlyFileSystem",
    "RecordAlreadyExists",
    "RecordCaptureBusy",
    "RecordChangedDuringSend",
    "RecordDirectorySyncFailed",
    "RenderScratchCleanupFailed",
    "Reported",
    "RequestBindingMismatch",
    "ResponseHeaderTooLarge",
    "ResponseInactive",
    "ResponseTooLarge",
    "SecretEntryInterrupted",
    "SessionNotConfigured",
    "SocketPairFailed",
    "SocketUnconnected",
    "StreamTooLong",
    "SymLinkLoop",
    "SystemResources",
    "TestPipeFailed",
    "TooManyInteractiveArguments",
    "TooManyTools",
    "TransferInactive",
    "TruncatedResponse",
    "TruncatedResult",
    "Unexpected",
    "UnexpectedToken",
    "UnixConnectFailed",
    "UnknownArgument",
    "ValueTooLong",
    "WouldBlock",
    "WriteFailed",
};

fn mapped(err: anyerror) ?Code {
    return switch (err) {
        error.OutOfMemory => .memory_exhausted,
        error.SavedRequestWireVersionMismatch => .request_wire_incompatible,
        error.HostNotServing => .host_not_serving,
        error.HostRestartFailed, error.HostRestartUnconfirmed, error.UnsupportedHostConfiguration => .host_restart_failed,
        error.IncompatibleHost, error.WrongWireVersion => .host_incompatible,
        error.InvalidHostInfo, error.HostPeerNotServing, error.HostServeArgumentsUnreadable, error.HostServeStoreMissing, error.HostServeStoreRelative, error.HostSocketStoreMismatch, error.HostPeerPidMismatch, error.HostPeerIdentityUnavailable, error.HostProcessSnapshotUnavailable, error.InvalidHostProcessSnapshot, error.HostDirectoryUnavailable, error.ForeignHostStatusFailed, error.InvalidForeignHostStatus => .host_identity_unconfirmed,
        error.IneligibleInstallation, error.UpgradeIneligible, error.InvalidInstallationHome => .upgrade_ineligible,
        error.InvalidReleaseVersion, error.InvalidReleaseChecksum, error.DuplicateReleaseChecksum, error.MissingReleaseChecksum, error.InvalidReleaseEndpoint, error.UnsupportedReleasePlatform => .upgrade_release_invalid,
        error.ReleaseDownloadFailed => .upgrade_download_failed,
        error.InvalidManagedBuild, error.InvalidReleaseExecutable, error.ReleaseArchiveTooLarge, error.ReleaseChecksumMismatch, error.ReleaseExecutableVersionMismatch, error.UnsafeReleaseArchive, error.UpgradeChildFailed => .upgrade_preparation_failed,
        error.HostStopping => .host_stopping,
        error.MysqlHostUnavailable => .mysql_host_unavailable,
        error.InvalidStore => .store_path_malformed,
        error.InvalidStorePath => .store_path_malformed,
        error.StorePathTooLong => .store_path_malformed,
        error.StoreUnavailable => .store_unavailable,
        error.StoreAccessFailed => .store_unavailable,
        error.InvalidRuiAddress => .peer_context_invalid,
        error.InvalidWorkspace => .invalid_workspace,
        error.InvalidLabel => .invalid_label,
        error.UnsupportedSelectionProvider => .selection_provider_unsupported,
        error.UnsupportedSelectionModel => .selection_model_unsupported,
        error.InvalidPreferences => .preferences_invalid,
        error.SavedPreferenceStoreInvalid => .preferences_invalid,
        error.SavedPreferenceProviderInvalid => .preferences_invalid,
        error.SavedPreferenceModelInvalid => .preferences_invalid,
        error.SavedPreferenceProviderRequired => .preferences_invalid,
        error.UnsupportedPreferencesVersion => .preferences_invalid,
        error.PreferencesUnavailable => .preferences_unavailable,
        error.InsecurePreferenceDirectory => .preferences_unavailable,
        error.InsecurePreferenceFile => .preferences_unavailable,
        error.UnownedPreferences => .preferences_unavailable,
        error.PreferencePermissionsFailed => .preferences_unavailable,
        error.PreferenceDirectorySyncFailed => .preferences_unavailable,
        error.PreferenceStatFailed => .preferences_unavailable,
        error.PreferencePathTooLong => .preferences_unavailable,
        error.PreferenceStoreChanged => .preference_store_changed,
        error.InvalidPreferenceStore => .preference_store_invalid,
        error.UnsupportedPreferenceProvider => .preference_provider_invalid,
        error.InvalidPreferenceProvider => .preference_provider_invalid,
        error.InvalidPreferenceModel => .preference_model_invalid,
        error.UnsupportedPreferenceModel => .preference_model_invalid,
        error.PreferenceProviderRequired => .preference_provider_required,
        error.HomeUnavailable => .home_unavailable,
        error.InvalidHome => .home_unavailable,
        error.InvalidSession => .invalid_session_reference,
        error.InvalidModel => .model_id_malformed,
        error.InvalidOutputSchema => .invalid_output_schema,
        error.InteractiveTerminalRequired => .terminal_required,
        error.EmptyMessageInput => .message_empty,
        error.UnselectedStdin, error.DuplicateStdin => .message_stdin_unselected,
        error.TooManyInputParts => .message_parts_limit,
        error.AnimatedImage => .message_image_animated,
        error.ImageNotRegular, error.UnsupportedImage, error.TruncatedImage, error.MalformedImage, error.ImageMimeMismatch, error.ImageResourceLimit => .message_image_invalid,
        error.InvalidArguments, error.InvalidPrefix => .invocation_invalid,
        error.InvalidInvocation, error.SettingsInvalid, error.SavedPresence, error.SignInKindMismatch => .invocation_invalid,
        error.CallerFailure, error.ContentChanged => .internal_unexpected,
        error.InsecureDirectoryPermissions => .internal_unexpected,
        error.ConnectionSuperseded => .sign_in_connection_changed,
        error.ConnectionNotActive => .sign_in_connection_pending,
        error.SignInReportingUnavailable => .sign_in_report_unavailable,
        error.ApiKeyMissing => .sign_in_required,
        error.ConnectionUnserved => .connection_unserved,
        error.ConnectionRequired => .connection_required,
        error.ConnectionModelRequired => .connection_model_required,
        error.HostStopped, error.HostAbsent => .host_stopped,
        error.StoreAlreadyOwned => .store_locked,
        error.UnknownMcpServer => .unknown_mcp_server,
        error.StoreIdentityMismatch => .store_identity_mismatch,
        error.HostBusy => .host_busy,
        error.HostReadinessUnconfirmed => .host_starting,
        error.ResultNotReady => .result_not_ready,
        error.EnvironmentTooLarge => .environment_too_large,
        else => null,
    };
}

pub fn of(err: anytype) Code {
    comptime {
        @setEvalBranchQuota(1_000_000);
        if (@typeInfo(@TypeOf(err)).error_set.error_names) |error_names| {
            var missing: []const u8 = "";
            for (error_names) |name| {
                if (mapped(@field(anyerror, name)) == null and !isPending(name)) missing = missing ++ name ++ ", ";
            }
            if (missing.len != 0) @compileError("caller errors need codes or pending entries: " ++ missing);
        }
    }
    return mapped(err) orelse .internal_unexpected;
}

fn isPending(comptime name: []const u8) bool {
    inline for (pending) |entry| if (std.mem.eql(u8, name, entry)) return true;
    return false;
}

pub const Act = enum { fix, wait, operate, recover, report };
pub const Remedy = Act;
pub const Input = enum {
    option,
    positional,
    instructions,
    identity,
    stdin,
    session,
    sender_handle,
    permission_mode,
    provider,
    model,
    output_schema,
    compaction_trigger,
    output_reservation,
    reasoning_effort,
    tools,
    loaded_tools,
    label,
    missing_settings,
    reload_skills,
    preset,
    workspace,
    target,
    operation,
    action,
    arguments,
    key,
    app_tools,
    compaction_instructions,
    metadata,

    fn spelling(self: Input) ?[]const u8 {
        inline for (session_settings.entries) |entry| {
            if (comptime !std.mem.eql(u8, entry.field, "instructions")) {
                if (comptime entry.cli) |cli| {
                    const name = entry.field;
                    if (self == @field(Input, name)) return "--" ++ cli.name;
                }
            }
        }
        return switch (self) {
            .session => "--session",
            .sender_handle => "RUI_SENDER_HANDLE",
            .preset => "preset",
            .missing_settings => "--model, --workspace, --connection",
            .reload_skills => "--reload-skills",
            .target => "--turn / --operation / --action",
            .operation => "--operation",
            .action => "--action",
            .arguments => "arguments",
            .key => "--key",
            else => null,
        };
    }
};
pub const Read = enum { command_help };
pub const Accepted = union(enum) {
    closed: []const []const u8,
    grammar: []const u8,
    read: Read,
    none,
};

pub const Facts = struct {
    act: Remedy,
    input: ?Input,
    accepted: Accepted,
    says: []const u8,
    next: []const u8,
};

pub fn updateFacts(code: Code) ?Facts {
    return switch (code) {
        .tools_not_in_parent => .{ .act = .fix, .input = .tools, .accepted = .{ .grammar = "a subset of the tools granted at creation" }, .says = session_settings.child_tool_limit, .next = "Remove tools the child did not have at creation." },
        .permission_mode_wider_than_parent => .{ .act = .fix, .input = .permission_mode, .accepted = .{ .grammar = "ask" }, .says = session_settings.child_permission_limit, .next = "Use permissionMode ask." },
        else => null,
    };
}

pub fn facts(code: Code) Facts {
    return switch (code) {
        .model_id_malformed => .{ .act = .fix, .input = .model, .accepted = .{ .grammar = "a model ID of 1-256 printable non-space ASCII bytes" }, .says = "The model ID has invalid syntax.", .next = "Supply --model MODEL using a supported ID or a valid unlisted ID with default limits." },
        .terminal_required => .{ .act = .fix, .input = .stdin, .accepted = .{ .grammar = "terminal input and output with cursor addressing" }, .says = "This interactive command needs a terminal.", .next = "Run in a terminal, or use rui session start or rui session send --session ID with Message text on stdin." },
        .message_empty => .{ .act = .fix, .input = .arguments, .accepted = .{ .grammar = "nonempty text or an image" }, .says = "The Message is empty.", .next = "Provide nonempty Message text or an image." },
        .message_stdin_unselected => .{ .act = .fix, .input = .stdin, .accepted = .{ .grammar = "stdin selected once with --text-file -" }, .says = "Standard input is not selected or is selected more than once.", .next = "Use --text-file - once to include piped input, or remove the unused input." },
        .message_parts_limit => .{ .act = .fix, .input = .arguments, .accepted = .{ .grammar = "at most 1500 Message parts" }, .says = "The Message has too many parts.", .next = "Use fewer text and image operands." },
        .message_image_animated => .{ .act = .fix, .input = .arguments, .accepted = .{ .grammar = "a still image" }, .says = "Animated images are not supported.", .next = "Supply a single still frame." },
        .message_image_invalid => .{ .act = .fix, .input = .arguments, .accepted = .{ .grammar = "a regular file containing a still image" }, .says = "An image could not be accepted.", .next = "Supply a local PNG, JPEG, GIF or WebP file within the image size limit." },
        .environment_too_large => .{ .act = .fix, .input = .arguments, .accepted = .{ .grammar = "an inherited environment within the Message byte limit" }, .says = "The inherited environment is too large for a Message.", .next = "Unset or shorten the largest variables, then recover the saved request with rui request recover HANDLE." },
        .internal_unexpected => .{ .act = .report, .input = null, .accepted = .none, .says = "Rui could not complete this operation because of an internal fault.", .next = "Keep the saved request, if any, and report this code with the command to the Rui maintainer." },
        .host_identity_unconfirmed => .{ .act = .operate, .input = null, .accepted = .none, .says = "The Host's exact process/build identity could not be verified.", .next = "Inspect this Store with its owning client. Do not pause a guessed or replacement Host." },
        .sign_in_connection_changed => .{ .act = .operate, .input = null, .accepted = .none, .says = "The selected Host's connection settings changed after this form was opened.", .next = "Reopen Sign-in to reload the API form, then review its endpoint and key source before connecting." },
        .sign_in_connection_pending => .{ .act = .operate, .input = null, .accepted = .none, .says = "The connection was saved but is not proven active in the serving Host.", .next = "Follow the selected-Host pause/start recovery in Sign-in; reopen it if needed. Pausing interrupts all Sessions. No Host was restarted." },
        .sign_in_report_unavailable => .{ .act = .operate, .input = null, .accepted = .none, .says = "Required sign-in diagnostic reporting could not complete.", .next = "Preserve diagnostics already received and any printed private-key cleanup path. Repair temporary storage or terminal output before retrying; receipt delivery is unconfirmed." },
        .host_restart_failed => .{ .act = .operate, .input = null, .accepted = .none, .says = "One or more Hosts could not be restarted or confirmed.", .next = "Follow the per-Host instructions above, then retry rui host restart --all; do not stop a guessed or replacement Host." },
        .upgrade_ineligible => .{ .act = .operate, .input = null, .accepted = .none, .says = "This installation is not eligible for automatic release upgrade.", .next = "Use the standalone release installer for a managed source build, or the application/package owner for an unmanaged binary." },
        .upgrade_release_invalid => .{ .act = .operate, .input = null, .accepted = .none, .says = "Published stable release tag or platform checksums could not be validated.", .next = "Check the published release and supported platform; no installation or Host was changed." },
        .upgrade_download_failed => .{ .act = .operate, .input = null, .accepted = .none, .says = "Rui could not download release information or the archive from GitHub.", .next = "Check network access, then retry; nothing was changed." },
        .upgrade_preparation_failed => .{ .act = .operate, .input = null, .accepted = .none, .says = "Release preparation or validation failed.", .next = "Check network access, disk space and the published archive. The selected build and Host were not changed before publication." },
        .host_not_serving => .{ .act = .operate, .input = null, .accepted = .none, .says = "No Host serves this Store.", .next = "Start its Host with the command below, then retry the same saved request unchanged." },
        .host_incompatible => .{ .act = .operate, .input = null, .accepted = .none, .says = "The Host serving this Store runs a different Rui version that does not speak this rui's protocol.", .next = "Run rui host restart --all to hand over eligible managed Hosts, and follow its per-Host instructions." },
        .host_stopping => .{ .act = .wait, .input = null, .accepted = .none, .says = "The Host for this Store is shutting down and no longer accepts requests.", .next = "Wait for it to exit, then start it again with rui host start --store PATH and retry." },
        .mysql_host_unavailable => .{ .act = .operate, .input = null, .accepted = .none, .says = "The launched MySQL Host for this Store is unavailable.", .next = "Check this Store's settings-based Host and RUI_RUNTIME_DIR, then retry unchanged." },
        .store_path_malformed => .{ .act = .fix, .input = .identity, .accepted = .{ .grammar = "a nonempty UTF-8 filesystem path without controls, whose canonical form is at most 492 bytes" }, .says = "The Store path is malformed.", .next = "Supply --store PATH naming a private Store directory." },
        .store_unavailable => .{ .act = .operate, .input = null, .accepted = .none, .says = "The Store directory is missing, inaccessible or not private.", .next = "Create the directory if missing, give your user access, and restrict its permissions to 0700; then retry unchanged." },
        .peer_context_invalid => .{ .act = .fix, .input = .sender_handle, .accepted = .{ .grammar = "RUI_STORE, RUI_ADDRESS (six lowercase Crockford characters) and nonempty RUI_SENDER_HANDLE together, or none" }, .says = "The inherited peer context is incomplete or malformed.", .next = "Restore all three variables from the Session Bash, or unset RUI_STORE RUI_ADDRESS RUI_SENDER_HANDLE to make an operator call." },
        .selection_provider_unsupported => .{ .act = .operate, .input = .provider, .accepted = .{ .grammar = "a connection name the selected Store serves" }, .says = "The selected provider, possibly from saved preferences, is unsupported.", .next = "Run rui defaults inspect, then rui defaults configure --connection chatgpt --clear-model, or supply --connection explicitly." },
        .selection_model_unsupported => .{ .act = .operate, .input = .model, .accepted = .{ .grammar = "a model supported by the selected provider" }, .says = "The selected model, possibly from saved preferences, is unsupported.", .next = "Run rui defaults inspect; select a supported --connection and --model, or run rui defaults configure --clear-model." },
        .preferences_invalid => .{ .act = .operate, .input = null, .accepted = .none, .says = "The saved preferences are malformed or use an unsupported version.", .next = "Inspect HOME/.config/rui/preferences; repair or remove that file, then run rui defaults configure." },
        .preferences_unavailable => .{ .act = .operate, .input = null, .accepted = .none, .says = "Rui cannot read or save private preferences.", .next = "Check ownership and access to HOME/.config/rui (0700) and its preferences file (0600), then run rui defaults inspect." },
        .preference_store_changed => .{ .act = .operate, .input = null, .accepted = .none, .says = "The default Store changed during setup. Rui saved no preferences.", .next = "Run rui defaults inspect to confirm the Store, then retry the edit." },
        .preference_store_invalid => .{ .act = .fix, .input = .identity, .accepted = .{ .grammar = "an existing private absolute Store directory" }, .says = "The default Store path is invalid.", .next = "Run rui defaults configure --store PATH with an existing private absolute directory." },
        .preference_provider_invalid => .{ .act = .fix, .input = .provider, .accepted = .{ .grammar = "a connection name the selected Store serves" }, .says = "The default provider is unsupported.", .next = "Run rui defaults configure --connection chatgpt or --connection openai." },
        .preference_model_invalid => .{ .act = .fix, .input = .model, .accepted = .{ .grammar = "a supported model ID of 1-256 printable non-space ASCII bytes" }, .says = "The default model is invalid or unsupported.", .next = "Run rui defaults configure --clear-model, or set --connection and a supported --model." },
        .preference_provider_required => .{ .act = .fix, .input = .provider, .accepted = .{ .grammar = "a connection name the selected Store serves" }, .says = "Saving a default model requires a provider.", .next = "Run rui defaults configure --connection chatgpt --model MODEL, or --connection openai --model MODEL." },
        .home_unavailable => .{ .act = .operate, .input = null, .accepted = .none, .says = "HOME is missing or is not an absolute directory.", .next = "Set HOME to your absolute home directory, or supply --store PATH when only a Store is needed." },
        .session_id_needs_session => .{ .act = .fix, .input = .session, .accepted = .{ .grammar = "--session ID" }, .says = "A positional Session ID is not a Session selector for this command.", .next = "Move the Session ID to --session ID." },
        .host_settings_modes_conflict => .{ .act = .fix, .input = .option, .accepted = .{ .grammar = "one of --paths, --check or --edit" }, .says = "These Host settings options conflict.", .next = "Use --edit with only an optional --store. To validate --settings or --set, use --check." },
        .option_unknown => .{ .act = .fix, .input = .option, .accepted = .{ .read = .command_help }, .says = "That option is not supported by this command.", .next = "Use an option listed by this command's help." },
        .option_repeated => .{ .act = .fix, .input = .option, .accepted = .{ .grammar = "one occurrence of this option" }, .says = "That option was given more than once.", .next = "Keep one occurrence." },
        .option_repeat_limit => .{ .act = .fix, .input = .option, .accepted = .{ .grammar = "at most 16 repeated option values in total" }, .says = "The invocation exceeds the repeat limit.", .next = "Remove repeated values until the invocation fits the limit." },
        .option_value_missing => .{ .act = .fix, .input = .option, .accepted = .{ .read = .command_help }, .says = "That option needs a value.", .next = "Put an accepted value immediately after the flag." },
        .option_required => .{ .act = .fix, .input = .option, .accepted = .{ .read = .command_help }, .says = "A required option or selector is missing.", .next = "Supply one of the accepted alternatives." },
        .positional_unexpected => .{ .act = .fix, .input = .positional, .accepted = .{ .read = .command_help }, .says = "That positional argument is not supported here.", .next = "Remove it and use this command's declared options and selectors." },
        .message_not_stdin => .{ .act = .fix, .input = .stdin, .accepted = .{ .grammar = "Message text on stdin, not in argv" }, .says = "Message text must come from stdin, not positional arguments.", .next = "Pipe or redirect the Message into this command." },
        .hex_malformed => .{ .act = .fix, .input = .identity, .accepted = .{ .grammar = "nonempty even-length hex encoding valid UTF-8 within the option byte limit" }, .says = "That identity is not valid hex.", .next = "Encode the identity's UTF-8 bytes as two hex digits per byte within the stated bound." },
        .id_malformed => .{ .act = .fix, .input = .option, .accepted = .{ .grammar = "a decimal from 1 to 9223372036854775807" }, .says = "That is not an ID.", .next = "Copy the ID from rui session inspect." },
        .count_malformed => .{ .act = .fix, .input = .option, .accepted = .{ .read = .command_help }, .says = "That is not a count in the accepted range.", .next = "Supply a decimal within the stated range, without signs or separators." },
        .choice_unsupported => .{ .act = .fix, .input = .option, .accepted = .{ .read = .command_help }, .says = "That value is not supported.", .next = "Use one of the accepted values." },
        .instructions_source => .{ .act = .fix, .input = .instructions, .accepted = .{ .closed = &.{"-"} }, .says = "Instructions must be read from stdin.", .next = "Use --instructions - and pipe or redirect the instructions into this command." },
        .handle_names_store_and_key => .{ .act = .fix, .input = .identity, .accepted = .{ .grammar = "HANDLE alone, or (--store PATH or --store-hex HEX) with (--key KEY or --key-hex HEX)" }, .says = "A saved HANDLE already names its Store and key.", .next = "Keep one of the two." },
        .handle_names_store_record_and_kind => .{ .act = .fix, .input = .identity, .accepted = .{ .grammar = "HANDLE alone, or (--store PATH or --store-hex HEX) with --record FILE --kind KIND" }, .says = "A saved HANDLE already names its Store, record and kind.", .next = "Keep one of the two." },
        .session_selector_repeated => .{ .act = .fix, .input = .identity, .accepted = .{ .grammar = "ID alone, or --session ID" }, .says = "The positional ID already names the Session.", .next = "Keep one Session selector." },
        .output_schema_excludes_text_output => .{ .act = .fix, .input = .option, .accepted = .{ .grammar = "--output-schema FILE or --text-output, not both" }, .says = "A schema and plain text output are alternative output modes.", .next = "Keep the desired output mode only." },
        .profile_excludes_failed_response => .{ .act = .fix, .input = .option, .accepted = .{ .grammar = "--profile PROFILE or --failed-response PART, not both" }, .says = "A Session report and a failed-response export are different inspections.", .next = "Keep one inspection mode." },
        .archive_visibility_conflict => .{ .act = .fix, .input = .option, .accepted = .{ .grammar = "--archived or --include-archived, not both" }, .says = "Archived-only and inclusive visibility are alternatives.", .next = "Keep only the desired archive visibility flag." },
        .all_excludes_session => .{ .act = .fix, .input = .option, .accepted = .{ .grammar = "--all or --session ID, not both" }, .says = "Stopping all Sessions excludes a single Session selector.", .next = "Keep --all or select one Session." },
        .all_excludes_record => .{ .act = .fix, .input = .identity, .accepted = .{ .grammar = "--all without --record, or --session ID with an explicit capture" }, .says = "Stopping all Sessions creates a separate capture for each Session.", .next = "Remove --record or stop a single Session." },
        .all_excludes_key => .{ .act = .fix, .input = .identity, .accepted = .{ .grammar = "--all without --key or --key-hex, or --session ID with an explicit capture" }, .says = "Stopping all Sessions creates a separate key for each Session.", .next = "Remove the explicit key or stop a single Session." },
        .model_excludes_clear_model => .{ .act = .fix, .input = .option, .accepted = .{ .grammar = "--model MODEL or --clear-model, not both" }, .says = "Setting and clearing the saved model conflict.", .next = "Keep the desired model change only." },
        .identity_spelling_repeated => .{ .act = .fix, .input = .identity, .accepted = .{ .grammar = "one spelling of the identity, plain or hex" }, .says = "Both spellings name the same identity.", .next = "Keep the plain flag or its hex spelling, not both." },
        .stdin_sources_conflict => .{ .act = .fix, .input = .stdin, .accepted = .{ .grammar = "--instructions - with --output-schema FILE, or --output-schema - without --instructions" }, .says = "Instructions and the output schema cannot both read stdin.", .next = "Read the schema from a file or supply instructions in a separate command." },
        .invalid_session_reference => .{ .act = .fix, .input = .session, .accepted = .{ .grammar = "six lowercase Crockford characters, for example k7m2qx" }, .says = "That Session reference is malformed.", .next = "Copy the Session ID from rui session list." },
        .unknown_mcp_server => .{ .act = .fix, .input = .positional, .accepted = .{ .grammar = "a server name from this Host's configured MCP servers" }, .says = "No MCP server with this name is configured for this Host.", .next = "Use a configured server's name from rui host settings, or omit the name to reload every server." },
        .unknown_session => .{ .act = .fix, .input = .session, .accepted = .{ .grammar = "an existing Session ID from rui session list" }, .says = "No Session with this ID exists in this Store.", .next = "Select the right --store and an ID from rui session list, or create a Session with rui session start." },
        .archive_pending => .{ .act = .wait, .input = .session, .accepted = .none, .says = "This Session is still settling its archive request.", .next = "Inspect the Session and restore it after archival completes." },
        .session_archiving => .{ .act = .wait, .input = .session, .accepted = .none, .says = "This Session is still settling its archive request and cannot take new Messages.", .next = "Wait for archival to complete, then send a new Message to restore the Session." },
        .session_importing => .{ .act = .wait, .input = .session, .accepted = .none, .says = "This Session is still importing an earlier conversation and takes no other input until the import is sealed.", .next = "Wait for the import to be sealed, then send the request again." },
        .unsupported_permission_mode => .{ .act = .fix, .input = .permission_mode, .accepted = .{ .closed = names(cli_value.PermissionMode) }, .says = "Rui has no such permission mode.", .next = "Use one of the accepted values." },
        .unknown_connection => .{ .act = .fix, .input = .provider, .accepted = .{ .grammar = "a connection named in the Host settings; see rui host status" }, .says = "Rui has no connection with that name.", .next = "Use a connection this Host serves, or add it to the Host settings." },
        .connection_required => .{ .act = .fix, .input = .provider, .accepted = .{ .grammar = "--connection NAME" }, .says = "Choose a connection for this Session.", .next = "Pass --connection NAME or run rui defaults configure --connection NAME." },
        .connection_model_required => .{ .act = .fix, .input = .model, .accepted = .{ .grammar = "--model MODEL" }, .says = "Choose a model for this connection.", .next = "Pass --model MODEL or run rui defaults configure --connection NAME --model MODEL." },
        .connection_unserved => .{ .act = .fix, .input = .provider, .accepted = .{ .grammar = "a connection this Host serves; see rui host status" }, .says = "This Host does not serve that connection.", .next = "Use a connection this Host serves, or add it to the Host's settings and restart the Host." },
        .invalid_model => .{ .act = .fix, .input = .model, .accepted = .{ .grammar = "a nonempty model ID; see rui session configure --help for syntax and suggested IDs" }, .says = "The model ID is empty.", .next = "Supply a nonempty --model; unlisted IDs are allowed and use default limits." },
        .model_not_allowed => .{ .act = .fix, .input = .model, .accepted = .{ .grammar = "a model permitted by the connection settings" }, .says = "The model is not allowed by the connection settings.", .next = "Choose an allowed model or update the connection models.allow setting." },
        .model_capability_unavailable => .{ .act = .fix, .input = .provider, .accepted = .{ .grammar = "a provider served by this Host; see rui host status" }, .says = "This Host does not serve the Session's required provider.", .next = "Use a Host serving the required provider, or create a Session with a provider listed by rui host status." },
        .invalid_app_tools => .{ .act = .fix, .input = .app_tools, .accepted = .{ .grammar = "a JSON array of up to 16 app tools, each {name, description, input_schema and optionally replay, restart_limit, wait_ms}" }, .says = "The app tools are not a valid declaration.", .next = "Fix the declaration, or omit appTools." },
        .app_tools_too_large => .{ .act = .fix, .input = .app_tools, .accepted = .{ .grammar = "an app tools declaration of at most 65536 bytes" }, .says = "The app tools declaration is larger than the Host accepts.", .next = "Declare fewer app tools or shorter schemas." },
        .invalid_app_tool_name => .{ .act = .fix, .input = .app_tools, .accepted = .{ .grammar = "a name of 1 to 64 ASCII letters, digits, '_' or '-'" }, .says = "An app tool name is not a valid tool name.", .next = "Rename the app tool." },
        .duplicate_app_tool_name => .{ .act = .fix, .input = .app_tools, .accepted = .{ .grammar = "distinct names across the declaration" }, .says = "Two app tools share a name.", .next = "Give each app tool a distinct name." },
        .app_tool_built_in_clash => .{ .act = .fix, .input = .app_tools, .accepted = .{ .grammar = "a name that is not a built-in tool's name" }, .says = "An app tool has the name of a built-in tool.", .next = "Rename the app tool." },
        .app_tool_host_clash => .{ .act = .fix, .input = .app_tools, .accepted = .{ .grammar = "a name that no tool the Host offers has" }, .says = "An app tool has the name of a tool this Host offers.", .next = "Rename the app tool, or remove the MCP server that offers it." },
        .invalid_app_tool_policy => .{ .act = .fix, .input = .app_tools, .accepted = .{ .grammar = "replay safe or unsafe, restart_limit 0 to 16, wait_ms 1000 to 3600000" }, .says = "An app tool's replay, restart limit or wait is out of range.", .next = "Use an accepted replay, restart limit and wait." },
        .app_tools_on_child => .{ .act = .fix, .input = .app_tools, .accepted = .{ .grammar = "appTools only on a Session that is its own lane root" }, .says = "A child Session cannot declare app tools; its lane root declares them.", .next = "Declare the app tools on the lane root." },
        .invalid_metadata => .{ .act = .fix, .input = .metadata, .accepted = .{ .grammar = "a JSON object of at most " ++ std.fmt.comptimePrint("{d}", .{session_metadata.max_bytes}) ++ " bytes whose values are strings" }, .says = "The Session metadata is not a flat object of strings within the size limit.", .next = "Fix the metadata, or omit it." },
        .invalid_output_schema => .{ .act = .fix, .input = .output_schema, .accepted = .{ .grammar = "a file containing valid JSON for the provider's output schema" }, .says = "The output schema is not valid JSON.", .next = "Fix the JSON in --output-schema FILE, or omit the schema." },
        .invalid_compaction_trigger => .{ .act = .fix, .input = .compaction_trigger, .accepted = .{ .grammar = "default or a decimal from 1 to " ++ std.fmt.comptimePrint("{d}", .{std.math.maxInt(i64)}) }, .says = "The compaction trigger is not a positive token count.", .next = "Use --compaction-trigger default or a positive decimal in the accepted range." },
        .compact_at_too_large => .{ .act = .fix, .input = .compaction_trigger, .accepted = .{ .grammar = "a token count no larger than the model's context window" }, .says = "The compaction trigger is larger than the model's context window.", .next = "Use --compaction-trigger default, or a smaller token count." },
        .invalid_output_reservation => .{ .act = .fix, .input = .output_reservation, .accepted = .{ .grammar = "default or a decimal from 0 to " ++ std.fmt.comptimePrint("{d}", .{std.math.maxInt(i64)}) }, .says = "The output reservation is not a nonnegative token count.", .next = "Use --output-reservation default or a nonnegative decimal in the accepted range." },
        .unsupported_reasoning_effort => .{ .act = .fix, .input = .reasoning_effort, .accepted = .{ .closed = names(cli_value.ReasoningChoice) }, .says = "The effort word is invalid, unsupported by the listed model, or clears an assigned effort.", .next = "Use --reasoning-effort default or a supported effort word; unlisted models pass effort words to the provider." },
        .effort_requires_new_session => .{ .act = .fix, .input = .reasoning_effort, .accepted = .{ .grammar = "the effort already saved for this Session" }, .says = "This effort change requires a new Session.", .next = "Keep the current effort or start a new Session with the other effort." },
        .unknown_tool => .{ .act = .fix, .input = .tools, .accepted = .{ .grammar = "tools offered by this Host" }, .says = "A requested tool is not offered by this Host.", .next = "Check --tools against the Host's offered tools, or use --tools none." },
        .mcp_server_unavailable => .{ .act = .fix, .input = .tools, .accepted = .{ .grammar = "tools offered by this Host" }, .says = "A requested tool is unknown and a configured MCP server has no tools; it may provide the name.", .next = "Restore the unavailable MCP servers and restart the Host, or remove the unknown tool from --tools." },
        .provider_tool_missing => .{ .act = .fix, .input = .tools, .accepted = .{ .grammar = "tools offered by this Host and supported by the selected provider" }, .says = "The selected provider cannot run a requested tool.", .next = "Remove the unsupported tool from --tools, or create a Session with a provider that supports it." },
        .loaded_tools_not_in_tools => .{ .act = .fix, .input = .loaded_tools, .accepted = .{ .grammar = "a subset of the Session's --tools, or none" }, .says = "A loaded tool is not one of the Session's tools.", .next = "Remove it from --loaded-tools, or add it to --tools first." },
        .loaded_tools_unreachable => .{ .act = .fix, .input = .loaded_tools, .accepted = .{ .grammar = "every tool in --tools, or a subset when find_tools is loaded" }, .says = "Some tools would never be reachable: the loaded tools leave some out without loading find_tools.", .next = "Add find_tools to --loaded-tools, or load every tool in --tools." },
        .invalid_label => .{ .act = .fix, .input = .label, .accepted = .{ .grammar = "one line of at most 100 UTF-8 bytes, or an empty string to clear it" }, .says = "The Label is too long or contains a line break or control character.", .next = "Shorten --label and remove line breaks and control characters." },
        .settings_on_reload => .{ .act = .fix, .input = .reload_skills, .accepted = .{ .grammar = "--reload-skills alone, with no setting, preset or model requirement" }, .says = "A Skills reload cannot change settings.", .next = "Reload Skills alone, then configure settings in a separate request." },
        .missing_settings => .{ .act = .fix, .input = .missing_settings, .accepted = .{ .grammar = "a model, a Workspace or parent, and a connection when the Host serves several" }, .says = "A new Session is missing a required setting.", .next = "Supply each missing setting with its option, a preset or a parent." },
        .unknown_preset => .{ .act = .fix, .input = .preset, .accepted = .{ .grammar = "a preset name supplied when this Host was launched" }, .says = "The Host does not have that preset.", .next = "Use a preset supplied at connect, or supply a complete creation spec." },
        .preset_on_update => .{ .act = .fix, .input = .preset, .accepted = .{ .grammar = "a preset only when creating a Session" }, .says = "An existing Session cannot apply a preset.", .next = "Omit preset from the update, or create a new Session with it." },
        .preferences_on_update => .{ .act = .fix, .input = .session, .accepted = .{ .grammar = "preferences only on creation" }, .says = "An existing Session cannot apply creation preferences.", .next = "Omit preferences from the update." },
        .parent_on_update => .{ .act = .fix, .input = .session, .accepted = .{ .grammar = "parent only on creation" }, .says = "spec.parent: an existing Session cannot change its parent. Nothing was changed.", .next = "Omit parent from the update." },
        .parent_provider_forbidden => .{ .act = .fix, .input = .provider, .accepted = .{ .grammar = "the parent's provider, inherited without naming provider" }, .says = "A child Session always uses its parent's provider.", .next = "Omit provider from the child spec." },
        .parent_workspace_forbidden => .{ .act = .fix, .input = .workspace, .accepted = .{ .grammar = "the parent's Workspace, inherited without naming workspace" }, .says = "A child Session always works in its parent's Workspace.", .next = "Omit workspace from the child spec." },
        .tools_not_in_parent => .{ .act = .fix, .input = .tools, .accepted = .{ .grammar = "a subset of the parent's configured tools" }, .says = "A requested tool is not one of the parent's tools. Nothing was created.", .next = "Remove tools the parent does not have." },
        .permission_mode_wider_than_parent => .{ .act = .fix, .input = .permission_mode, .accepted = .{ .grammar = "ask when the parent asks" }, .says = "The parent asks before running commands, so its child Session must ask too. Nothing was created.", .next = "Use permissionMode ask." },
        .invalid_workspace => .{ .act = .fix, .input = .workspace, .accepted = .{ .grammar = "an absolute path to an existing directory" }, .says = "The workspace is not a usable absolute directory.", .next = "Set --workspace to an existing absolute directory accessible to the Host." },
        .workspace_is_immutable => .{ .act = .fix, .input = .workspace, .accepted = .{ .grammar = "the workspace already saved for this Session" }, .says = "An existing Session cannot change its workspace.", .next = "Omit --workspace, or create a new Session for the other directory." },
        .connection_is_immutable => .{ .act = .fix, .input = .provider, .accepted = .{ .grammar = "a connection this Host serves" }, .says = "This saved command was rejected when a Session could not change its connection.", .next = "Submit the connection change with a new idempotency key." },
        .connection_wire_differs => .{ .act = .fix, .input = .provider, .accepted = .{ .grammar = "a connection that supports this Session's saved format" }, .says = "This connection cannot continue the Session in its saved format. Nothing was changed.", .next = "Choose another connection, or start a new Session." },
        .model_is_immutable => .{ .act = .fix, .input = .model, .accepted = .{ .grammar = "model changes within the Session's fixed provider" }, .says = "This saved command was rejected when a Session could not change its model.", .next = "Submit the model change with a new idempotency key." },
        .skill_file_unavailable => .{ .act = .fix, .input = .workspace, .accepted = .{ .grammar = "a readable SKILL.md at its advertised absolute path" }, .says = "The selected skill file could not be read.", .next = "Restore the file and access to it, or reload skills before choosing another name." },
        .skill_file_too_large => .{ .act = .fix, .input = .workspace, .accepted = .{ .grammar = "complete SKILL.md files of at most 1 MiB each and in total" }, .says = "The selected skill files exceed the per-file or combined read limit.", .next = "Select fewer skills or reduce their files to fit both limits." },
        .skill_text_invalid => .{ .act = .fix, .input = .workspace, .accepted = .{ .grammar = "UTF-8 SKILL.md text" }, .says = "The selected skill file is not valid UTF-8 text.", .next = "Save the complete file as UTF-8, then invoke it again." },
        .skills_unavailable => .{ .act = .fix, .input = .workspace, .accepted = .{ .grammar = "readable repository and home .agents/skills roots" }, .says = "The skills catalog could not be read completely.", .next = "Restore access to the skill roots, then retry the original request." },
        .revision_exhausted => .{ .act = .fix, .input = .session, .accepted = .{ .grammar = "a Session whose configuration revision can still advance" }, .says = "This Session has exhausted its configuration revisions.", .next = "Create a new Session with the desired configuration." },
        .invalid_target => .{ .act = .fix, .input = .target, .accepted = .{ .grammar = "positive decimal IDs from 1 to 9223372036854775807 for the requested target" }, .says = "A target ID is invalid.", .next = "Copy --turn and --operation for interruption, or --action for a decision, from rui session inspect." },
        .unknown_operation => .{ .act = .fix, .input = .operation, .accepted = .{ .grammar = "an Operation ID belonging to this Session, from rui session inspect" }, .says = "That Operation does not exist in this Session.", .next = "Inspect this Session and use its current --turn and --operation." },
        .target_mismatch => .{ .act = .fix, .input = .target, .accepted = .{ .grammar = "IDs identifying the same saved target in the selected Session" }, .says = "The target IDs do not identify the requested work in this Session.", .next = "Copy the matching Session and target IDs from rui session inspect." },
        .retry_unavailable => .{ .act = .fix, .input = .session, .accepted = .{ .grammar = "a current retry offer from the failed Session" }, .says = "This failure is no longer available for retry.", .next = "Inspect the Session for its current work and available actions." },
        .operation_resolved => .{ .act = .fix, .input = .operation, .accepted = .{ .grammar = "a currently unresolved Operation in this Session" }, .says = "That Operation has already resolved.", .next = "Inspect this Session; interrupt only an Operation that is still running." },
        .unknown_action => .{ .act = .fix, .input = .action, .accepted = .{ .grammar = "an Action ID belonging to this Session, from rui session inspect" }, .says = "That Action does not exist in this Session.", .next = "Select the Session and pending --action shown by rui session inspect." },
        .action_not_pending => .{ .act = .fix, .input = .action, .accepted = .{ .grammar = "the ID of the first eligible Action" }, .says = "That Action was not eligible for a permission decision.", .next = "Run rui session inspect on the source Session. Use the first Action ID in actionable_permissions, if any." },
        .action_not_backgroundable => .{ .act = .fix, .input = .action, .accepted = .{ .grammar = "a live Host-run Action such as Bash or MCP" }, .says = "This core tool does not run as a background Action.", .next = "Let the core tool complete; select a Host-run Action to background." },
        .background_unavailable => .{ .act = .fix, .input = .key, .accepted = .{ .grammar = "a fresh request with a new core idempotency key" }, .says = "This saved promotion was refused under an earlier Host policy.", .next = "Submit a fresh promotion with a new key." },
        .source_stopped => .{ .act = .fix, .input = .action, .accepted = .{ .grammar = "an Action whose Session has not selected Stop" }, .says = "This Action was selected by Session Stop and cannot be promoted.", .next = "Read the Action for its final outcome; start new work with a new request." },
        .invocation_invalid => .{ .act = .fix, .input = .arguments, .accepted = .{ .read = .command_help }, .says = "The command arguments are invalid.", .next = "Correct the invocation using this command's help." },
        .invalid_arguments => .{ .act = .fix, .input = .arguments, .accepted = .{ .grammar = "arguments satisfying the selected tool schema" }, .says = "The tool arguments are invalid.", .next = "Correct the arguments to match the selected tool schema." },
        .idempotency_key_conflict => .{ .act = .fix, .input = .key, .accepted = .{ .grammar = "one immutable captured request per key" }, .says = "This key already belongs to a different request.", .next = "Recover the original capture to inspect it; use a new key only for intentionally different work." },
        .host_busy => .{ .act = .wait, .input = null, .accepted = .none, .says = "The Host is busy.", .next = "Retry the same request unchanged later." },
        .host_starting => .{ .act = .wait, .input = null, .accepted = .none, .says = "This Store's Host has not confirmed it is ready; it may still be starting.", .next = "Retry once rui host status reports the Host ready; do not kill or reclaim a Host that is still starting." },
        .result_not_ready => .{ .act = .wait, .input = null, .accepted = .none, .says = "The saved result is not ready yet.", .next = "Run the same rui request read-result command again later." },
        .host_stopped => .{ .act = .operate, .input = null, .accepted = .none, .says = "The Host is stopped.", .next = "Start this Store's Host with rui host start, then retry unchanged." },
        .host_unreachable => .{ .act = .operate, .input = null, .accepted = .none, .says = "The Host cannot be reached.", .next = "Start or repair this Store's Host, then retry the same saved request unchanged." },
        .sign_in_required => .{ .act = .operate, .input = null, .accepted = .none, .says = "Provider sign-in is required.", .next = "Run rui auth login for the selected provider, then retry unchanged." },
        .store_identity_mismatch => .{ .act = .operate, .input = null, .accepted = .none, .says = "This SQLite Store belongs to a different canonical folder.", .next = "Stop Hosts and preserve the complete Store; restore its saved original canonical folder, or back up this Store and choose a fresh --store." },
        .store_locked => .{ .act = .operate, .input = null, .accepted = .none, .says = "Another Host owns this Store.", .next = "Check rui host status. Follow the recovery steps for a fenced Host. Wait for confirmed shutdown before starting another Host." },
        .wait_timed_out => .{ .act = .wait, .input = null, .accepted = .none, .says = "The wait ended while the request was still pending.", .next = "Run rui request wait with the same HANDLE again; never resubmit with a new key." },
        .request_wire_incompatible => .{ .act = .recover, .input = .identity, .accepted = .none, .says = "The saved request uses a different Rui wire version; it was not sent.", .next = "Keep the original record and key. Check the outcome with rui request inspect and do not resubmit it with a new key." },
        .request_absent => .{ .act = .recover, .input = null, .accepted = .none, .says = "The Store has no such request; admission is not confirmed.", .next = "Run rui request recover with the original HANDLE or record; never resubmit with a new key." },
        .reply_unconfirmed => .{ .act = .recover, .input = null, .accepted = .none, .says = "Admission is not confirmed.", .next = "Run rui request recover with the original HANDLE or record; never resubmit with a new key." },
        .memory_exhausted => .{ .act = .operate, .input = null, .accepted = .none, .says = "Memory was exhausted while reading the arguments.", .next = "Free memory and try the same invocation again." },
        .rejection_unrecognized => .{ .act = .report, .input = null, .accepted = .none, .says = "Rui saved a rejection whose code this rui build does not know; the code is in the JSON answer on stdout.", .next = "Use a rui build that matches the Host, then recover the same saved request to read it." },
    };
}

pub fn names(comptime E: type) []const []const u8 {
    return @typeInfo(E).@"enum".field_names;
}

comptime {
    @setEvalBranchQuota(100_000);
    for (names(Code)) |tag| {
        const f = facts(@field(Code, tag));
        if (f.act == .fix and (f.input == null or f.accepted == .none)) @compileError(tag ++ " needs an input and accepted values");
        for (.{ f.says, f.next }) |sentence| {
            if (sentence.len == 0 or sentence.len > 200 or std.mem.indexOfAny(u8, sentence, "\r\n{") != null)
                @compileError(tag ++ " needs one-line sentences of at most 200 bytes");
            if (sentence[sentence.len - 1] != '.') @compileError(tag ++ " needs a complete sentence");
        }
    }
}

pub const Held = struct {
    resource: ?[]const u8 = null,
    operation: ?[]const u8 = null,
    spelling: ?[]const u8 = null,
    value: ?[]const u8 = null,
    other: ?[]const u8 = null,
    option: bool = true,
    accepted: ?Accepted = null,
    unchanged: ?[]const u8 = null,
    store: ?[]const u8 = null,
    not_sent: bool = true,
    configuration_update: bool = false,
    missing: ?required_settings.Missing = null,
};

fn writeHeld(out: *std.Io.Writer, text: []const u8) error{WriteFailed}!void {
    const bound = 96;
    const end = utf8_validation.scalarStart(text, @min(text.len, bound));
    var safe: TerminalText = .{ .mode = .line };
    safe.feed(out, text[0..end]) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        error.NoSpaceLeft => unreachable,
    };
    safe.finish(out) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        error.NoSpaceLeft => unreachable,
    };
    if (end != text.len) try out.writeAll("...");
}

fn writeHelp(out: *std.Io.Writer, held: Held) error{WriteFailed}!void {
    try out.writeAll("rui");
    if (held.resource) |resource| {
        try out.writeByte(' ');
        try writeHeld(out, resource);
    }
    if (held.operation) |operation| {
        try out.writeByte(' ');
        try writeHeld(out, operation);
    }
    try out.writeAll(" --help");
}

pub fn writeLine(out: *std.Io.Writer, code: Code, held: Held) error{WriteFailed}!void {
    return renderLine(out, code, held, false);
}

pub fn writeSavedLine(out: *std.Io.Writer, code: Code, held: Held) error{WriteFailed}!void {
    return renderLine(out, code, .{ .resource = held.resource, .operation = held.operation, .missing = held.missing, .configuration_update = held.configuration_update }, true);
}

fn writeMissing(out: *std.Io.Writer, missing: required_settings.Missing) error{WriteFailed}!void {
    var flags = missing.iterator();
    var first = true;
    while (flags.next()) |setting| {
        if (!first) try out.writeAll(", ");
        first = false;
        try out.writeAll(switch (setting) {
            .model => comptime Input.model.spelling().?,
            .workspace => comptime Input.workspace.spelling().?,
            .connection => comptime Input.provider.spelling().?,
        });
    }
    try out.writeAll(": A new Session is missing ");
    var nouns = missing.iterator();
    var index: usize = 0;
    const count = missing.count();
    while (nouns.next()) |setting| : (index += 1) {
        if (index != 0) try out.writeAll(if (index + 1 == count) " and " else ", ");
        try out.writeAll(switch (setting) {
            .model => "a model",
            .workspace => "a Workspace",
            .connection => "a connection",
        });
    }
    try out.writeByte('.');
}

fn renderLine(out: *std.Io.Writer, code: Code, held: Held, saved: bool) error{WriteFailed}!void {
    const f = if (held.configuration_update) updateFacts(code) orelse facts(code) else facts(code);
    try out.writeAll("rui");
    if (held.resource) |resource| {
        try out.writeByte(' ');
        try writeHeld(out, resource);
    }
    if (held.operation) |operation| {
        try out.writeByte(' ');
        try writeHeld(out, operation);
    }
    try out.writeAll(": ");
    if (held.spelling) |spelling| {
        if (held.option) try out.writeAll("--");
        try writeHeld(out, spelling);
        if (held.value) |value| {
            try out.writeByte(' ');
            try writeHeld(out, value);
        }
        if (held.other) |other| {
            try out.writeAll(" with ");
            if (!std.mem.eql(u8, other, "HANDLE") and !std.mem.eql(u8, other, "ID") and !std.mem.startsWith(u8, other, "--")) try out.writeAll("--");
            try writeHeld(out, other);
        }
        try out.writeAll(": ");
    }
    if (code == .missing_settings and held.missing != null) {
        try writeMissing(out, held.missing.?);
    } else {
        if (saved) if (f.input) |input| if (input.spelling()) |spelling| {
            try out.writeAll(spelling);
            try out.writeAll(": ");
        };
        try out.writeAll(f.says);
    }
    switch (held.accepted orelse f.accepted) {
        .none => {},
        .grammar => |grammar| {
            try out.writeAll(" Accepted: ");
            try out.writeAll(grammar);
            try out.writeByte('.');
        },
        .closed => |set| {
            try out.writeAll(" Accepted: ");
            for (set, 0..) |value, i| {
                if (i != 0) try out.writeAll(", ");
                try out.writeAll(value);
            }
            try out.writeByte('.');
        },
        .read => |read| switch (read) {
            .command_help => {
                try out.writeAll(" Accepted: options and values listed by ");
                try writeHelp(out, held);
                try out.writeByte('.');
            },
        },
    }
    if (!saved) if (held.store) |store| {
        try out.writeAll(" Store: ");
        try out.writeByte('"');
        try writeHeld(out, store);
        try out.writeAll("\".");
    };
    try out.print(" Next: {s}", .{f.next});
    if (!saved and code == .host_not_serving) {
        try out.writeAll(" rui host start --store ");
        try TerminalText.writeShellWord(out, held.store orelse "PATH");
        try out.writeByte('.');
    }
    try out.writeAll(if (saved) " This rejection was saved and replays as saved; a resend needs a new key." else if (held.not_sent) " Nothing was captured or sent." else "");
    if (held.unchanged) |unchanged| try writeHeld(out, unchanged);
    try out.print(" [{s}]\n", .{@tagName(code)});
}

test "Store selector mismatch has a pathless operating remedy" {
    try std.testing.expectEqual(Code.store_identity_mismatch, of(error.StoreIdentityMismatch));
    try std.testing.expectEqual(Act.operate, facts(.store_identity_mismatch).act);
    var bytes: [1024]u8 = undefined;
    var output = std.Io.Writer.fixed(&bytes);
    try writeLine(&output, .store_identity_mismatch, .{ .resource = "host", .operation = "serve" });
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "preserve the complete Store") != null);
    try std.testing.expect(std.mem.endsWith(u8, output.buffered(), "[store_identity_mismatch]\n"));
}

test "caller error goldens describe choice handle conflict and malformed ID" {
    const Case = struct { code: Code, held: Held, expected: []const u8 };
    const cases = [_]Case{
        .{ .code = .wait_timed_out, .held = .{ .resource = "request", .operation = "wait", .not_sent = false }, .expected = "rui request wait: The wait ended while the request was still pending. Next: Run rui request wait with the same HANDLE again; never resubmit with a new key. [wait_timed_out]\n" },
        .{ .code = .request_absent, .held = .{ .resource = "request", .operation = "wait", .not_sent = false }, .expected = "rui request wait: The Store has no such request; admission is not confirmed. Next: Run rui request recover with the original HANDLE or record; never resubmit with a new key. [request_absent]\n" },
        .{ .code = .choice_unsupported, .held = .{ .resource = "session", .operation = "start", .spelling = "permission-mode", .value = "auto", .accepted = .{ .closed = &.{ "ask", "bypass" } } }, .expected = "rui session start: --permission-mode auto: That value is not supported. Accepted: ask, bypass. Next: Use one of the accepted values. Nothing was captured or sent. [choice_unsupported]\n" },
        .{ .code = .handle_names_store_and_key, .held = .{ .resource = "request", .operation = "inspect", .spelling = "store", .other = "HANDLE" }, .expected = "rui request inspect: --store with HANDLE: A saved HANDLE already names its Store and key. Accepted: HANDLE alone, or (--store PATH or --store-hex HEX) with (--key KEY or --key-hex HEX). Next: Keep one of the two. Nothing was captured or sent. [handle_names_store_and_key]\n" },
        .{ .code = .id_malformed, .held = .{ .resource = "session", .operation = "interrupt-model", .spelling = "turn", .value = "12x" }, .expected = "rui session interrupt-model: --turn 12x: That is not an ID. Accepted: a decimal from 1 to 9223372036854775807. Next: Copy the ID from rui session inspect. Nothing was captured or sent. [id_malformed]\n" },
    };
    for (cases) |case| {
        var storage: [1024]u8 = undefined;
        var out = std.Io.Writer.fixed(&storage);
        try writeLine(&out, case.code, case.held);
        try std.testing.expectEqualStrings(case.expected, out.buffered());
    }
}

test "every caller error code renders accepted facts and a concrete next step" {
    inline for (comptime std.meta.tags(Code)) |code| {
        var storage: [2048]u8 = undefined;
        var out = std.Io.Writer.fixed(&storage);
        try writeLine(&out, code, .{ .resource = "session", .operation = "configure", .spelling = "test" });
        const line = out.buffered();
        try std.testing.expect(std.mem.startsWith(u8, line, "rui session configure: --test: "));
        if (facts(code).accepted != .none) try std.testing.expect(std.mem.indexOf(u8, line, " Accepted: ") != null);
        try std.testing.expect(std.mem.indexOf(u8, line, " Next: ") != null);
        try std.testing.expect(std.mem.endsWith(u8, line, "Nothing was captured or sent. [" ++ @tagName(code) ++ "]\n"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
    }
    try std.testing.expectEqualStrings("option_unknown", names(Code)[0]);
}

test "caller error display escapes controls and truncates only complete UTF-8" {
    const hostile = "bad\x1b[31m\n\r\xff\"\\\u{202e}";
    var storage: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&storage);
    try writeLine(&out, .choice_unsupported, .{ .resource = "session", .operation = "start", .spelling = "permission-mode", .value = hostile, .accepted = .{ .closed = &.{ "ask", "bypass" } } });
    const line = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, line, "bad\\x1b[31m\\n\\r\\xff\\\"\\\\") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "\x1b") == null);
    try std.testing.expect(std.mem.indexOf(u8, line, "\u{202e}") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
    const long = @as([95]u8, @splat('a')) ++ "雪" ++ @as([4096]u8, @splat('b'));
    out = .fixed(&storage);
    try writeLine(&out, .choice_unsupported, .{ .spelling = "permission-mode", .value = long, .accepted = .{ .closed = &.{ "ask", "bypass" } } });
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "...: That value is not supported. Accepted: ask, bypass.") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out.buffered()));
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "Nothing was captured or sent.") != null);
}

test "caller error renderer propagates a bounded writer failure" {
    var bytes: [1]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try std.testing.expectError(error.WriteFailed, writeLine(&out, .option_unknown, .{ .spelling = "bad" }));
}

test "saved rejection facts ignore current rendering overrides" {
    inline for (comptime std.meta.tags(Code)) |code| {
        var storage: [2048]u8 = undefined;
        var out = std.Io.Writer.fixed(&storage);
        try writeSavedLine(&out, code, .{ .resource = "session", .operation = "configure", .spelling = "today", .value = "do not use", .accepted = .{ .closed = &.{"live-policy"} } });
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "today") == null);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "live-policy") == null);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "Nothing was captured or sent") == null);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "replays as saved; a resend needs a new key.") != null);
    }
}

test "historical model immutability rejection explains its saved policy" {
    const code = std.meta.stringToEnum(Code, "model_is_immutable") orelse return error.TestUnexpectedResult;
    var bytes: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try writeSavedLine(&out, code, .{ .resource = "session", .operation = "configure" });
    try std.testing.expectEqualStrings("rui session configure: --model: This saved command was rejected when a Session could not change its model. Accepted: model changes within the Session's fixed provider. Next: Submit the model change with a new idempotency key. This rejection was saved and replays as saved; a resend needs a new key. [model_is_immutable]\n", out.buffered());
}

test "a missing-settings line names each missing setting by flag and noun" {
    const cases = [_]struct { bits: u3, expected: []const u8 }{
        .{ .bits = 0b001, .expected = "rui session configure: --model: A new Session is missing a model." },
        .{ .bits = 0b010, .expected = "rui session configure: --workspace: A new Session is missing a Workspace." },
        .{ .bits = 0b100, .expected = "rui session configure: --connection: A new Session is missing a connection." },
        .{ .bits = 0b011, .expected = "rui session configure: --model, --workspace: A new Session is missing a model and a Workspace." },
        .{ .bits = 0b110, .expected = "rui session configure: --workspace, --connection: A new Session is missing a Workspace and a connection." },
        .{ .bits = 0b111, .expected = "rui session configure: --model, --workspace, --connection: A new Session is missing a model, a Workspace and a connection." },
    };
    const tail = " Accepted: a model, a Workspace or parent, and a connection when the Host serves several. Next: Supply each missing setting with its option, a preset or a parent. This rejection was saved and replays as saved; a resend needs a new key. [missing_settings]\n";
    for (cases) |case| {
        var bytes: [1024]u8 = undefined;
        var out = std.Io.Writer.fixed(&bytes);
        try writeSavedLine(&out, .missing_settings, .{ .resource = "session", .operation = "configure", .missing = .{ .bits = case.bits } });
        try std.testing.expectEqualStrings(case.expected, out.buffered()[0..case.expected.len]);
        try std.testing.expectEqualStrings(tail, out.buffered()[case.expected.len..]);
    }
}

test "saved ambiguous causes do not invent model restrictions" {
    try std.testing.expectEqualStrings("The model ID is empty.", facts(.invalid_model).says);
    try std.testing.expectEqual(Input.provider, facts(.model_capability_unavailable).input.?);
    try std.testing.expectEqualStrings("default or a decimal from 1 to 9223372036854775807", facts(.invalid_compaction_trigger).accepted.grammar);
    try std.testing.expectEqualStrings("default or a decimal from 0 to 9223372036854775807", facts(.invalid_output_reservation).accepted.grammar);
    try std.testing.expectEqualSlices([]const u8, names(cli_value.PermissionMode), facts(.unsupported_permission_mode).accepted.closed);
    try std.testing.expectEqualSlices([]const u8, names(cli_value.ReasoningChoice), facts(.unsupported_reasoning_effort).accepted.closed);
}

test "fresh CLI argument errors are distinct from saved tool refusals" {
    inline for (.{ error.InvalidArguments, error.InvalidInvocation }) |err| {
        const code = of(err);
        try std.testing.expectEqualStrings("invocation_invalid", @tagName(code));
        try std.testing.expectEqual(Read.command_help, facts(code).accepted.read);
        try std.testing.expectEqual(Act.fix, facts(code).act);
    }
    var bytes: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try writeSavedLine(&out, .invalid_arguments, .{ .resource = "session", .operation = "send" });
    try std.testing.expectEqualStrings("rui session send: arguments: The tool arguments are invalid. Accepted: arguments satisfying the selected tool schema. Next: Correct the arguments to match the selected tool schema. This rejection was saved and replays as saved; a resend needs a new key. [invalid_arguments]\n", out.buffered());
}

test "unknown tool guidance points to Host offerings" {
    var bytes: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try writeSavedLine(&out, .unknown_tool, .{ .resource = "session", .operation = "start" });
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "Accepted: tools offered by this Host.") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "--tools none") != null);
}

test "inline skills invalid suggestion prefix has a mapped caller repair" {
    try std.testing.expectEqual(Code.invocation_invalid, of(error.InvalidPrefix));
}

test "inline skills size refusal explains per-file and combined limits" {
    var storage: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&storage);
    try writeSavedLine(&out, .skill_file_too_large, .{ .resource = "session", .operation = "send" });
    const line = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, line, "each and in total") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "Select fewer skills or reduce their files") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "a resend needs a new key") != null);
}

test "Session settings caller spellings retain every existing diagnostic" {
    inline for (.{
        .{ Input.workspace, "--workspace" },
        .{ Input.provider, "--connection" },
        .{ Input.model, "--model" },
        .{ Input.tools, "--tools" },
        .{ Input.loaded_tools, "--loaded-tools" },
        .{ Input.permission_mode, "--permission-mode" },
        .{ Input.output_schema, "--output-schema" },
        .{ Input.compaction_trigger, "--compaction-trigger" },
        .{ Input.output_reservation, "--output-reservation" },
        .{ Input.reasoning_effort, "--reasoning-effort" },
        .{ Input.label, "--label" },
    }) |case| try std.testing.expectEqualStrings(case[1], case[0].spelling().?);
    try std.testing.expect(Input.instructions.spelling() == null);
}

test "saved request wire mismatch has an explicit recovery diagnostic" {
    try std.testing.expectEqual(Code.request_wire_incompatible, of(error.SavedRequestWireVersionMismatch));
    var buffer: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try writeLine(&out, .request_wire_incompatible, .{ .resource = "request", .operation = "recover" });
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "different Rui wire version; it was not sent") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "rui request inspect") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "do not resubmit it with a new key") != null);
}

test "release download failures have their own caller code" {
    try std.testing.expectEqual(Code.upgrade_download_failed, of(error.ReleaseDownloadFailed));
    try std.testing.expectEqual(Code.upgrade_preparation_failed, of(error.UpgradeChildFailed));
    try std.testing.expectEqual(Code.upgrade_release_invalid, of(error.InvalidReleaseEndpoint));
}

test "settings admission has a caller refusal fallback outside startup reporting" {
    try std.testing.expectEqual(Code.invocation_invalid, of(error.SettingsInvalid));
}

test "an escaped replay preflight failure keeps the restart repair" {
    try std.testing.expectEqual(Code.host_restart_failed, of(error.UnsupportedHostConfiguration));
    try std.testing.expectEqual(Code.host_restart_failed, of(error.HostRestartUnconfirmed));
}

test "guided sign-in native caller outcomes keep truthful repair without reclassifying context-free I/O" {
    const Case = struct { cause: anyerror, code: Code, repair: []const u8 };
    for ([_]Case{
        .{ .cause = error.ConnectionSuperseded, .code = .sign_in_connection_changed, .repair = "reload the API form" },
        .{ .cause = error.ConnectionNotActive, .code = .sign_in_connection_pending, .repair = "selected-Host pause/start recovery" },
        .{ .cause = error.SignInReportingUnavailable, .code = .sign_in_report_unavailable, .repair = "receipt delivery is unconfirmed" },
    }) |case| {
        try std.testing.expectEqual(case.code, of(case.cause));
        try std.testing.expectEqual(Act.operate, facts(case.code).act);
        var bytes: [2048]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&bytes);
        try writeLine(&writer, case.code, .{ .not_sent = false });
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), case.repair) != null);
        for ([_][]const u8{ "ConnectionSuperseded", "ConnectionNotActive", "SignInReportingUnavailable" }) |name| try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), name) == null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, writer.buffered(), "\n"));
    }
    for ([_]anyerror{ error.NoSpaceLeft, error.WriteFailed, error.AccessDenied, error.SignInReceiptPartlyReported }) |cause| try std.testing.expectEqual(Code.internal_unexpected, of(cause));
}
