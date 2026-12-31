const std = @import("std");
const core_boundary = @import("core_boundary.zig");
const plain_value = @import("plain_value.zig");

const shells = .{
    .{ "AppScreen.zig", @import("AppScreen.zig") },
    .{ "TerminalApp.zig", @import("TerminalApp.zig") },
    .{ "keys_panel.zig", @import("keys_panel.zig") },
    .{ "panel_editor.zig", @import("panel_editor.zig") },
    .{ "Root.zig", @import("Root.zig") },
    .{ "SessionFrontend.zig", @import("SessionFrontend.zig") },
    .{ "Overview.zig", @import("Overview.zig") },
    .{ "SignIn.zig", @import("SignIn.zig") },
};

const per_client = .{
    .{ "app_settings.zig", @import("app_settings.zig") },
    .{ "BackgroundTools.zig", @import("BackgroundTools.zig") },
    .{ "cancellation.zig", @import("cancellation.zig") },
    .{ "connection_receipts.zig", @import("connection_receipts.zig") },
    .{ "chat_info.zig", @import("chat_info.zig") },
    .{ "chat_info_read.zig", @import("chat_info_read.zig") },
    .{ "ClientTask.zig", @import("ClientTask.zig") },
    .{ "Composer.zig", @import("Composer.zig") },
    .{ "composer_thumbnails.zig", @import("composer_thumbnails.zig") },
    .{ "ConnectionEditor.zig", @import("ConnectionEditor.zig") },
    .{ "McpPanel.zig", @import("McpPanel.zig") },
    .{ "mcp_form.zig", @import("mcp_form.zig") },
    .{ "connections_cache.zig", @import("connections_cache.zig") },
    .{ "connections_panel.zig", @import("connections_panel.zig") },
    .{ "ConversationViewport.zig", @import("ConversationViewport.zig") },
    .{ "DiagramRuntime.zig", @import("DiagramRuntime.zig") },
    .{ "diagram_feed.zig", @import("diagram_feed.zig") },
    .{ "render_scratch.zig", @import("render_scratch.zig") },
    .{ "Dialog.zig", @import("Dialog.zig") },
    .{ "DocumentView.zig", @import("DocumentView.zig") },
    .{ "DraftEditor.zig", @import("DraftEditor.zig") },
    .{ "sign_in_form.zig", @import("sign_in_form.zig") },
    .{ "feed_window.zig", @import("feed_window.zig") },
    .{ "FeedView.zig", @import("FeedView.zig") },
    .{ "focus_place.zig", @import("focus_place.zig") },
    .{ "GroupedList.zig", @import("GroupedList.zig") },
    .{ "widgets/Hover.zig", @import("widgets/Hover.zig") },
    .{ "host_pid.zig", @import("host_pid.zig") },
    .{ "ImageViewer.zig", @import("ImageViewer.zig") },
    .{ "InputArea.zig", @import("InputArea.zig") },
    .{ "InputCapture.zig", @import("InputCapture.zig") },
    .{ "list_walk.zig", @import("list_walk.zig") },
    .{ "line_client.zig", @import("line_client.zig") },
    .{ "model_choice.zig", @import("model_choice.zig") },
    .{ "overview_options.zig", @import("overview_options.zig") },
    .{ "mutation_reply.zig", @import("mutation_reply.zig") },
    .{ "overview_frames.zig", @import("overview_frames.zig") },
    .{ "overview_rows.zig", @import("overview_rows.zig") },
    .{ "overview_search_worker.zig", @import("overview_search_worker.zig") },
    .{ "OverviewLines.zig", @import("OverviewLines.zig") },
    .{ "Palette.zig", @import("Palette.zig") },
    .{ "widgets/Panel.zig", @import("widgets/Panel.zig") },
    .{ "PermissionCard.zig", @import("PermissionCard.zig") },
    .{ "overview_images.zig", @import("overview_images.zig") },
    .{ "first_line_answer.zig", @import("first_line_answer.zig") },
    .{ "ReleaseWatch.zig", @import("ReleaseWatch.zig") },
    .{ "SessionChrome.zig", @import("SessionChrome.zig") },
    .{ "SessionInput.zig", @import("SessionInput.zig") },
    .{ "sign_in_layout.zig", @import("sign_in_layout.zig") },
    .{ "sign_in_run.zig", @import("sign_in_run.zig") },
    .{ "sign_in_handoff.zig", @import("sign_in_handoff.zig") },
    .{ "sign_in_browser.zig", @import("sign_in_browser.zig") },
    .{ "sign_in_receipts.zig", @import("sign_in_receipts.zig") },
    .{ "SessionScreen.zig", @import("SessionScreen.zig") },
    .{ "SessionSubmission.zig", @import("SessionSubmission.zig") },
    .{ "session_read_job.zig", @import("session_read_job.zig") },
    .{ "settings_read.zig", @import("settings_read.zig") },
    .{ "TerminalEditor.zig", @import("TerminalEditor.zig") },
    .{ "UpgradeJob.zig", @import("UpgradeJob.zig") },
    .{ "upgrade_kept.zig", @import("upgrade_kept.zig") },
};

const plain = .{
    @import("app_input.zig").Input,
    @import("app_input.zig").Effects,
    @import("chat_core.zig").Demand,
    @import("chat_core.zig").Purpose,
    @import("chat_core.zig").Read,
    @import("chat_core.zig").Watch,
    @import("chat_core.zig").Presentation,
    @import("chat_core.zig").Launch,
    @import("chat_core.zig").Evidence,
    @import("chat_core.zig").Item,
    @import("chat_core.zig").Placement,
    @import("chat_core.zig").Turn.Effect,
    @import("client_core.zig").Clock,
    @import("client_core.zig").Schedule,
    @import("client_core.zig").Service,
    @import("client_core.zig").Service.Effect,
    @import("client_core.zig").Surface,
    @import("client_core.zig").Leaving,
    @import("client_core.zig").Handoff,
    @import("feed_scan.zig").Entry,
    @import("feed_scan.zig").Progress,
    @import("feed_scan.zig").Reveal,
    @import("overview_search.zig").ActivationFacts,
    @import("overview_view.zig").Opening.Facts,
    @import("overview_view.zig").Opening.SelectionEffect,
    @import("overview_view.zig").Opening.Placement,
    @import("overview_view.zig").Opening.Cancellation,
    @import("overview_view.zig").ChatRead,
    @import("overview_view.zig").UpgradeRequest,
    @import("settings_requests.zig").McpRefresh,
    @import("settings_requests.zig").View,
    @import("settings_requests.zig").Event,
    @import("settings_requests.zig").Effect,
    @import("sign_in_landing.zig").Event,
    @import("sign_in_landing.zig").Decision,
    @import("sign_in_landing.zig").Launch,
    @import("sign_in_landing.zig").Resources,
    @import("command_queue.zig").Rule,
    @import("host_link.zig").Event,
    @import("host_link.zig").Effect,
    @import("ticket_ledger.zig").Class,
    @import("upgrade_lifecycle.zig").Effect,
    @import("upgrade_lifecycle.zig").Lifecycle.Event,
};

const cores = .{
    .{ "action_control.zig", @import("action_control.zig") },
    .{ "action_read.zig", @import("action_read.zig") },
    .{ "action_receipt.zig", @import("action_receipt.zig") },
    .{ "action_text.zig", @import("action_text.zig") },
    .{ "action_value_limits.zig", @import("action_value_limits.zig") },
    .{ "ActionConsent.zig", @import("ActionConsent.zig") },
    .{ "activity_facts.zig", @import("activity_facts.zig") },
    .{ "activity_group.zig", @import("activity_group.zig") },
    .{ "activity_read.zig", @import("activity_read.zig") },
    .{ "activity_reply.zig", @import("activity_reply.zig") },
    .{ "activity_window.zig", @import("activity_window.zig") },
    .{ "admission_rule.zig", @import("admission_rule.zig") },
    .{ "answer_copy.zig", @import("answer_copy.zig") },
    .{ "answer_grid.zig", @import("answer_grid.zig") },
    .{ "answer_link_click.zig", @import("answer_link_click.zig") },
    .{ "app_input.zig", @import("app_input.zig") },
    .{ "attempt.zig", @import("attempt.zig") },
    .{ "attempt_settlement.zig", @import("attempt_settlement.zig") },
    .{ "attention.zig", @import("attention.zig") },
    .{ "background_list.zig", @import("background_list.zig") },
    .{ "bash_action_text.zig", @import("bash_action_text.zig") },
    .{ "bash_display.zig", @import("bash_display.zig") },
    .{ "bash_paths.zig", @import("bash_paths.zig") },
    .{ "BashLifecycle.zig", @import("BashLifecycle.zig") },
    .{ "bounded.zig", @import("bounded.zig") },
    .{ "built_in_tool.zig", @import("built_in_tool.zig") },
    .{ "bundled_records.zig", @import("bundled_records.zig") },
    .{ "byte_size.zig", @import("byte_size.zig") },
    .{ "call_classification.zig", @import("call_classification.zig") },
    .{ "caller_error.zig", @import("caller_error.zig") },
    .{ "caller_exit.zig", @import("caller_exit.zig") },
    .{ "catalog_etag.zig", @import("catalog_etag.zig") },
    .{ "change_ring.zig", @import("change_ring.zig") },
    .{ "chat_choice.zig", @import("chat_choice.zig") },
    .{ "chat_compose.zig", @import("chat_compose.zig") },
    .{ "chat_core.zig", @import("chat_core.zig") },
    .{ "chat_creation.zig", @import("chat_creation.zig") },
    .{ "chat_info_edit.zig", @import("chat_info_edit.zig") },
    .{ "chat_info_focus.zig", @import("chat_info_focus.zig") },
    .{ "chat_info_rows.zig", @import("chat_info_rows.zig") },
    .{ "chat_info_save.zig", @import("chat_info_save.zig") },
    .{ "chat_open.zig", @import("chat_open.zig") },
    .{ "chat_panel.zig", @import("chat_panel.zig") },
    .{ "chat_status.zig", @import("chat_status.zig") },
    .{ "chatgpt_plan_wire.zig", @import("chatgpt_plan_wire.zig") },
    .{ "child_model_choice.zig", @import("child_model_choice.zig") },
    .{ "citation_marker.zig", @import("citation_marker.zig") },
    .{ "cli_args.zig", @import("cli_args.zig") },
    .{ "cli_grammar.zig", @import("cli_grammar.zig") },
    .{ "cli_invocation.zig", @import("cli_invocation.zig") },
    .{ "cli_option_names.zig", @import("cli_option_names.zig") },
    .{ "cli_value.zig", @import("cli_value.zig") },
    .{ "client_core.zig", @import("client_core.zig") },
    .{ "codec_abi.zig", @import("codec_abi.zig") },
    .{ "codecs/chat_completions.zig", @import("codecs/chat_completions.zig") },
    .{ "codecs/encoding_steps.zig", @import("codecs/encoding_steps.zig") },
    .{ "codecs/event_scan.zig", @import("codecs/event_scan.zig") },
    .{ "codecs/json.zig", @import("codecs/json.zig") },
    .{ "codecs/json_document.zig", @import("codecs/json_document.zig") },
    .{ "codecs/messages.zig", @import("codecs/messages.zig") },
    .{ "codecs/object_check.zig", @import("codecs/object_check.zig") },
    .{ "codecs/responses.zig", @import("codecs/responses.zig") },
    .{ "codecs/responses_clock.zig", @import("codecs/responses_clock.zig") },
    .{ "codecs/rui_document.zig", @import("codecs/rui_document.zig") },
    .{ "codex_credential_policy.zig", @import("codex_credential_policy.zig") },
    .{ "codex_header_admission.zig", @import("codex_header_admission.zig") },
    .{ "codex_token_wire.zig", @import("codex_token_wire.zig") },
    .{ "command_input.zig", @import("command_input.zig") },
    .{ "command_queue.zig", @import("command_queue.zig") },
    .{ "command_reply.zig", @import("command_reply.zig") },
    .{ "command_spec.zig", @import("command_spec.zig") },
    .{ "compaction_floor.zig", @import("compaction_floor.zig") },
    .{ "configuration_admission.zig", @import("configuration_admission.zig") },
    .{ "configuration_apply.zig", @import("configuration_apply.zig") },
    .{ "configuration_defaults.zig", @import("configuration_defaults.zig") },
    .{ "configure_gate.zig", @import("configure_gate.zig") },
    .{ "configure_input.zig", @import("configure_input.zig") },
    .{ "configure_outcome.zig", @import("configure_outcome.zig") },
    .{ "configure_shape.zig", @import("configure_shape.zig") },
    .{ "connection.zig", @import("connection.zig") },
    .{ "connection_check_frame.zig", @import("connection_check_frame.zig") },
    .{ "connection_display.zig", @import("connection_display.zig") },
    .{ "connection_form.zig", @import("connection_form.zig") },
    .{ "connection_limits.zig", @import("connection_limits.zig") },
    .{ "connection_name.zig", @import("connection_name.zig") },
    .{ "connection_names.zig", @import("connection_names.zig") },
    .{ "connection_pause.zig", @import("connection_pause.zig") },
    .{ "connection_rules.zig", @import("connection_rules.zig") },
    .{ "connections_refresh.zig", @import("connections_refresh.zig") },
    .{ "content_string.zig", @import("content_string.zig") },
    .{ "content_value.zig", @import("content_value.zig") },
    .{ "conversation_read.zig", @import("conversation_read.zig") },
    .{ "copy_gesture.zig", @import("copy_gesture.zig") },
    .{ "corpus_pace.zig", @import("corpus_pace.zig") },
    .{ "corpus_window.zig", @import("corpus_window.zig") },
    .{ "creation_receipt.zig", @import("creation_receipt.zig") },
    .{ "creation_receipt_wire.zig", @import("creation_receipt_wire.zig") },
    .{ "credential_queue.zig", @import("credential_queue.zig") },
    .{ "deadline.zig", @import("deadline.zig") },
    .{ "defaults_report.zig", @import("defaults_report.zig") },
    .{ "descriptor_capacity.zig", @import("descriptor_capacity.zig") },
    .{ "diagnostic.zig", @import("diagnostic.zig") },
    .{ "diagnostic_key.zig", @import("diagnostic_key.zig") },
    .{ "diagnostic_read.zig", @import("diagnostic_read.zig") },
    .{ "diagnostic_wire.zig", @import("diagnostic_wire.zig") },
    .{ "display_text.zig", @import("display_text.zig") },
    .{ "download_policy.zig", @import("download_policy.zig") },
    .{ "draft_check_scope.zig", @import("draft_check_scope.zig") },
    .{ "draft_layout.zig", @import("draft_layout.zig") },
    .{ "draft_loan.zig", @import("draft_loan.zig") },
    .{ "draft_recall.zig", @import("draft_recall.zig") },
    .{ "duration_text.zig", @import("duration_text.zig") },
    .{ "endpoint_name.zig", @import("endpoint_name.zig") },
    .{ "endpoint_value.zig", @import("endpoint_value.zig") },
    .{ "entry_text.zig", @import("entry_text.zig") },
    .{ "environment.zig", @import("environment.zig") },
    .{ "error_response.zig", @import("error_response.zig") },
    .{ "error_set.zig", @import("error_set.zig") },
    .{ "excerpt.zig", @import("excerpt.zig") },
    .{ "failed_response_name.zig", @import("failed_response_name.zig") },
    .{ "failed_response_record.zig", @import("failed_response_record.zig") },
    .{ "failure_class.zig", @import("failure_class.zig") },
    .{ "failure_presentation.zig", @import("failure_presentation.zig") },
    .{ "failure_report.zig", @import("failure_report.zig") },
    .{ "failure_settlement.zig", @import("failure_settlement.zig") },
    .{ "feed_drag.zig", @import("feed_drag.zig") },
    .{ "feed_reads.zig", @import("feed_reads.zig") },
    .{ "feed_scan.zig", @import("feed_scan.zig") },
    .{ "feed_tools.zig", @import("feed_tools.zig") },
    .{ "file_excerpt.zig", @import("file_excerpt.zig") },
    .{ "find_tools_words.zig", @import("find_tools_words.zig") },
    .{ "first_line.zig", @import("first_line.zig") },
    .{ "fuzzy_match.zig", @import("fuzzy_match.zig") },
    .{ "github_arguments.zig", @import("github_arguments.zig") },
    .{ "github_catalog.zig", @import("github_catalog.zig") },
    .{ "github_discovery.zig", @import("github_discovery.zig") },
    .{ "github_fields_generated.zig", @import("github_fields_generated.zig") },
    .{ "github_observation.zig", @import("github_observation.zig") },
    .{ "github_polling.zig", @import("github_polling.zig") },
    .{ "github_pr_watch.zig", @import("github_pr_watch.zig") },
    .{ "github_pr_watch_descriptor.zig", @import("github_pr_watch_descriptor.zig") },
    .{ "github_reply.zig", @import("github_reply.zig") },
    .{ "github_rest_link.zig", @import("github_rest_link.zig") },
    .{ "github_selector.zig", @import("github_selector.zig") },
    .{ "github_target.zig", @import("github_target.zig") },
    .{ "github_watch_origin.zig", @import("github_watch_origin.zig") },
    .{ "github_workflow_attempt.zig", @import("github_workflow_attempt.zig") },
    .{ "github_workflow_attempt_baseline.zig", @import("github_workflow_attempt_baseline.zig") },
    .{ "github_workflow_poll.zig", @import("github_workflow_poll.zig") },
    .{ "github_workflow_requests.zig", @import("github_workflow_requests.zig") },
    .{ "held_failure.zig", @import("held_failure.zig") },
    .{ "helper_capture.zig", @import("helper_capture.zig") },
    .{ "hex_value.zig", @import("hex_value.zig") },
    .{ "history_import_limits.zig", @import("history_import_limits.zig") },
    .{ "history_totals.zig", @import("history_totals.zig") },
    .{ "home_path.zig", @import("home_path.zig") },
    .{ "host_activation.zig", @import("host_activation.zig") },
    .{ "host_away.zig", @import("host_away.zig") },
    .{ "host_drain.zig", @import("host_drain.zig") },
    .{ "host_facts.zig", @import("host_facts.zig") },
    .{ "host_link.zig", @import("host_link.zig") },
    .{ "host_reply.zig", @import("host_reply.zig") },
    .{ "host_request.zig", @import("host_request.zig") },
    .{ "host_restart.zig", @import("host_restart.zig") },
    .{ "host_settings.zig", @import("host_settings.zig") },
    .{ "host_settings_command.zig", @import("host_settings_command.zig") },
    .{ "host_settings_handoff.zig", @import("host_settings_handoff.zig") },
    .{ "hosted_action.zig", @import("hosted_action.zig") },
    .{ "HostStartupWait.zig", @import("HostStartupWait.zig") },
    .{ "http/connection_state.zig", @import("http/connection_state.zig") },
    .{ "http/job_state.zig", @import("http/job_state.zig") },
    .{ "idempotency_key.zig", @import("idempotency_key.zig") },
    .{ "image_tiles.zig", @import("image_tiles.zig") },
    .{ "image_viewer.zig", @import("image_viewer.zig") },
    .{ "import_hold.zig", @import("import_hold.zig") },
    .{ "import_transcript.zig", @import("import_transcript.zig") },
    .{ "ingress_scan.zig", @import("ingress_scan.zig") },
    .{ "input_bytes.zig", @import("input_bytes.zig") },
    .{ "input_media.zig", @import("input_media.zig") },
    .{ "input_parts.zig", @import("input_parts.zig") },
    .{ "input_walk.zig", @import("input_walk.zig") },
    .{ "installation_admission.zig", @import("installation_admission.zig") },
    .{ "intake_transitions.zig", @import("intake_transitions.zig") },
    .{ "intake_wait.zig", @import("intake_wait.zig") },
    .{ "intake_worker.zig", @import("intake_worker.zig") },
    .{ "interruption.zig", @import("interruption.zig") },
    .{ "json_ascii.zig", @import("json_ascii.zig") },
    .{ "json_limits.zig", @import("json_limits.zig") },
    .{ "json_scalar.zig", @import("json_scalar.zig") },
    .{ "keymap.zig", @import("keymap.zig") },
    .{ "launch_readiness.zig", @import("launch_readiness.zig") },
    .{ "lifecycle_measurement.zig", @import("lifecycle_measurement.zig") },
    .{ "line.zig", @import("line.zig") },
    .{ "line_wire.zig", @import("line_wire.zig") },
    .{ "listing_refresh.zig", @import("listing_refresh.zig") },
    .{ "listing_slot.zig", @import("listing_slot.zig") },
    .{ "markdown_link.zig", @import("markdown_link.zig") },
    .{ "markdown_table.zig", @import("markdown_table.zig") },
    .{ "MarkdownBlock.zig", @import("MarkdownBlock.zig") },
    .{ "MarkdownCode.zig", @import("MarkdownCode.zig") },
    .{ "MarkdownInline.zig", @import("MarkdownInline.zig") },
    .{ "marks.zig", @import("marks.zig") },
    .{ "mcp/arguments.zig", @import("mcp/arguments.zig") },
    .{ "mcp/auth_machine.zig", @import("mcp/auth_machine.zig") },
    .{ "mcp/auth_record.zig", @import("mcp/auth_record.zig") },
    .{ "mcp/EventStream.zig", @import("mcp/EventStream.zig") },
    .{ "mcp/headers.zig", @import("mcp/headers.zig") },
    .{ "mcp/listen.zig", @import("mcp/listen.zig") },
    .{ "mcp/message.zig", @import("mcp/message.zig") },
    .{ "mcp/post.zig", @import("mcp/post.zig") },
    .{ "mcp/reconnect.zig", @import("mcp/reconnect.zig") },
    .{ "mcp/refresh_outcome.zig", @import("mcp/refresh_outcome.zig") },
    .{ "mcp/relist.zig", @import("mcp/relist.zig") },
    .{ "mcp/reply.zig", @import("mcp/reply.zig") },
    .{ "mcp/result_parts.zig", @import("mcp/result_parts.zig") },
    .{ "mcp/result_text.zig", @import("mcp/result_text.zig") },
    .{ "mcp/result_text_golden_test.zig", @import("mcp/result_text_golden_test.zig") },
    .{ "mcp/stdio_answer.zig", @import("mcp/stdio_answer.zig") },
    .{ "mcp_action_text.zig", @import("mcp_action_text.zig") },
    .{ "mcp_task_poll.zig", @import("mcp_task_poll.zig") },
    .{ "memory_budget.zig", @import("memory_budget.zig") },
    .{ "memory_text.zig", @import("memory_text.zig") },
    .{ "message_admission.zig", @import("message_admission.zig") },
    .{ "message_agent_arguments.zig", @import("message_agent_arguments.zig") },
    .{ "message_observation.zig", @import("message_observation.zig") },
    .{ "message_operands.zig", @import("message_operands.zig") },
    .{ "message_reveal.zig", @import("message_reveal.zig") },
    .{ "model_binding.zig", @import("model_binding.zig") },
    .{ "model_capability.zig", @import("model_capability.zig") },
    .{ "model_catalog.zig", @import("model_catalog.zig") },
    .{ "model_catalog_snapshot.zig", @import("model_catalog_snapshot.zig") },
    .{ "model_catalog_test_facts.zig", @import("model_catalog_test_facts.zig") },
    .{ "model_choice_step.zig", @import("model_choice_step.zig") },
    .{ "model_effort.zig", @import("model_effort.zig") },
    .{ "model_evidence.zig", @import("model_evidence.zig") },
    .{ "model_list.zig", @import("model_list.zig") },
    .{ "model_observation.zig", @import("model_observation.zig") },
    .{ "model_picker.zig", @import("model_picker.zig") },
    .{ "model_picker_view.zig", @import("model_picker_view.zig") },
    .{ "model_refresh_state.zig", @import("model_refresh_state.zig") },
    .{ "model_refusals.zig", @import("model_refusals.zig") },
    .{ "models_dev.zig", @import("models_dev.zig") },
    .{ "more_lines.zig", @import("more_lines.zig") },
    .{ "mutation_answer.zig", @import("mutation_answer.zig") },
    .{ "mysql_limits.zig", @import("mysql_limits") },
    .{ "mysql_url_value.zig", @import("mysql_url_value.zig") },
    .{ "oauth/authorize.zig", @import("oauth/authorize.zig") },
    .{ "oauth/challenge.zig", @import("oauth/challenge.zig") },
    .{ "oauth/discovery.zig", @import("oauth/discovery.zig") },
    .{ "oauth/grant.zig", @import("oauth/grant.zig") },
    .{ "oauth/registration.zig", @import("oauth/registration.zig") },
    .{ "oauth/scope.zig", @import("oauth/scope.zig") },
    .{ "obligation_rule.zig", @import("obligation_rule.zig") },
    .{ "outcome_code.zig", @import("outcome_code.zig") },
    .{ "output_item.zig", @import("output_item.zig") },
    .{ "output_record.zig", @import("output_record.zig") },
    .{ "output_rejection.zig", @import("output_rejection.zig") },
    .{ "overview_search.zig", @import("overview_search.zig") },
    .{ "overview_style.zig", @import("overview_style.zig") },
    .{ "overview_view.zig", @import("overview_view.zig") },
    .{ "packed_parts.zig", @import("packed_parts.zig") },
    .{ "part_text.zig", @import("part_text.zig") },
    .{ "path_list.zig", @import("path_list.zig") },
    .{ "pending_command.zig", @import("pending_command.zig") },
    .{ "pending_part.zig", @import("pending_part.zig") },
    .{ "plain_value.zig", @import("plain_value.zig") },
    .{ "poll_timeout.zig", @import("poll_timeout.zig") },
    .{ "preference_document.zig", @import("preference_document.zig") },
    .{ "preference_publication.zig", @import("preference_publication.zig") },
    .{ "preset_value.zig", @import("preset_value.zig") },
    .{ "pressure_limit.zig", @import("pressure_limit.zig") },
    .{ "previous_turn.zig", @import("previous_turn.zig") },
    .{ "private_mode.zig", @import("private_mode.zig") },
    .{ "process_memory.zig", @import("process_memory.zig") },
    .{ "product_defaults.zig", @import("product_defaults.zig") },
    .{ "protocol.zig", @import("protocol.zig") },
    .{ "provider_name.zig", @import("provider_name.zig") },
    .{ "provider_route.zig", @import("provider_route.zig") },
    .{ "provider_selection.zig", @import("provider_selection.zig") },
    .{ "queue_horizon.zig", @import("queue_horizon.zig") },
    .{ "queue_lifecycle.zig", @import("queue_lifecycle.zig") },
    .{ "queued_line.zig", @import("queued_line.zig") },
    .{ "read_diagnostic.zig", @import("read_diagnostic.zig") },
    .{ "read_image_arguments.zig", @import("read_image_arguments.zig") },
    .{ "read_phase.zig", @import("read_phase.zig") },
    .{ "readiness_rule.zig", @import("readiness_rule.zig") },
    .{ "ready_set.zig", @import("ready_set.zig") },
    .{ "release_archive.zig", @import("release_archive.zig") },
    .{ "release_schedule.zig", @import("release_schedule.zig") },
    .{ "replay_binding.zig", @import("replay_binding.zig") },
    .{ "replay_recipe.zig", @import("replay_recipe.zig") },
    .{ "reply_send.zig", @import("reply_send.zig") },
    .{ "request_record.zig", @import("request_record.zig") },
    .{ "request_wait.zig", @import("request_wait.zig") },
    .{ "required_settings.zig", @import("required_settings.zig") },
    .{ "result_fault.zig", @import("result_fault.zig") },
    .{ "result_layout.zig", @import("result_layout.zig") },
    .{ "resume_notice.zig", @import("resume_notice.zig") },
    .{ "retention_capacity.zig", @import("retention_capacity.zig") },
    .{ "retry_policy.zig", @import("retry_policy.zig") },
    .{ "retry_recovery_hold.zig", @import("retry_recovery_hold.zig") },
    .{ "saved_label.zig", @import("saved_label.zig") },
    .{ "schema_json.zig", @import("schema_json.zig") },
    .{ "screen_view.zig", @import("screen_view.zig") },
    .{ "secret_value.zig", @import("secret_value.zig") },
    .{ "serve_grammar.zig", @import("serve_grammar.zig") },
    .{ "session_action.zig", @import("session_action.zig") },
    .{ "session_archive.zig", @import("session_archive.zig") },
    .{ "session_chrome.zig", @import("session_chrome.zig") },
    .{ "session_class.zig", @import("session_class.zig") },
    .{ "session_consent.zig", @import("session_consent.zig") },
    .{ "session_departure.zig", @import("session_departure.zig") },
    .{ "session_follow.zig", @import("session_follow.zig") },
    .{ "session_id.zig", @import("session_id.zig") },
    .{ "session_keys.zig", @import("session_keys.zig") },
    .{ "session_line.zig", @import("session_line.zig") },
    .{ "session_list.zig", @import("session_list.zig") },
    .{ "session_metadata.zig", @import("session_metadata.zig") },
    .{ "session_notice.zig", @import("session_notice.zig") },
    .{ "session_pin.zig", @import("session_pin.zig") },
    .{ "session_read_arguments.zig", @import("session_read_arguments.zig") },
    .{ "session_reading.zig", @import("session_reading.zig") },
    .{ "session_search.zig", @import("session_search.zig") },
    .{ "session_search_cursor.zig", @import("session_search_cursor.zig") },
    .{ "session_settings.zig", @import("session_settings.zig") },
    .{ "session_state.zig", @import("session_state.zig") },
    .{ "session_upgrade.zig", @import("session_upgrade.zig") },
    .{ "session_work.zig", @import("session_work.zig") },
    .{ "setting_words.zig", @import("setting_words.zig") },
    .{ "settings_page.zig", @import("settings_page.zig") },
    .{ "settings_requests.zig", @import("settings_requests.zig") },
    .{ "settlement_rule.zig", @import("settlement_rule.zig") },
    .{ "setup_input.zig", @import("setup_input.zig") },
    .{ "sign_in.zig", @import("sign_in.zig") },
    .{ "sign_in_freeze.zig", @import("sign_in_freeze.zig") },
    .{ "sign_in_keys.zig", @import("sign_in_keys.zig") },
    .{ "sign_in_landing.zig", @import("sign_in_landing.zig") },
    .{ "skill_catalog_head.zig", @import("skill_catalog_head.zig") },
    .{ "skill_completion.zig", @import("skill_completion.zig") },
    .{ "skill_reference.zig", @import("skill_reference.zig") },
    .{ "skill_suggestions.zig", @import("skill_suggestions.zig") },
    .{ "slash_commands.zig", @import("slash_commands.zig") },
    .{ "slash_menu.zig", @import("slash_menu.zig") },
    .{ "slash_route.zig", @import("slash_route.zig") },
    .{ "source_kind.zig", @import("source_kind.zig") },
    .{ "sse_staging.zig", @import("sse_staging.zig") },
    .{ "start_report.zig", @import("start_report.zig") },
    .{ "status_page.zig", @import("status_page.zig") },
    .{ "store/command_replay.zig", @import("store/command_replay.zig") },
    .{ "store/engine/mysql_commit.zig", @import("store/engine/mysql_commit.zig") },
    .{ "store/engine/mysql_refusal.zig", @import("store/engine/mysql_refusal.zig") },
    .{ "store/mail_value.zig", @import("store/mail_value.zig") },
    .{ "store/page_slots.zig", @import("store/page_slots.zig") },
    .{ "store/pass_plan.zig", @import("store/pass_plan.zig") },
    .{ "store/round_order.zig", @import("store/round_order.zig") },
    .{ "store/row_value.zig", @import("store/row_value.zig") },
    .{ "store/rules/char_set.zig", @import("store/rules/char_set.zig") },
    .{ "store/rules/eval.zig", @import("store/rules/eval.zig") },
    .{ "store/rules/row.zig", @import("store/rules/row.zig") },
    .{ "store/rules/rule.zig", @import("store/rules/rule.zig") },
    .{ "store/schema_catalog.zig", @import("store/schema_catalog.zig") },
    .{ "store/session_mail.zig", @import("store/session_mail.zig") },
    .{ "store/sqlite_cell.zig", @import("store/sqlite_cell.zig") },
    .{ "store/wire/mysql.zig", @import("store/wire/mysql.zig") },
    .{ "store/write_batch.zig", @import("store/write_batch.zig") },
    .{ "store_destination.zig", @import("store_destination.zig") },
    .{ "store_id.zig", @import("store_id.zig") },
    .{ "store_path.zig", @import("store_path.zig") },
    .{ "store_slice.zig", @import("store_slice.zig") },
    .{ "store_target.zig", @import("store_target.zig") },
    .{ "stored_json.zig", @import("stored_json.zig") },
    .{ "submission_core.zig", @import("submission_core.zig") },
    .{ "submission_state.zig", @import("submission_state.zig") },
    .{ "terminal.zig", @import("terminal.zig") },
    .{ "TerminalText.zig", @import("TerminalText.zig") },
    .{ "testing/say_text.zig", @import("testing/say_text.zig") },
    .{ "text_cut.zig", @import("text_cut.zig") },
    .{ "text_drag.zig", @import("text_drag.zig") },
    .{ "theme.zig", @import("theme.zig") },
    .{ "ticket_ledger.zig", @import("ticket_ledger.zig") },
    .{ "timer_arguments.zig", @import("timer_arguments.zig") },
    .{ "timer_failures.zig", @import("timer_failures.zig") },
    .{ "timer_interval.zig", @import("timer_interval.zig") },
    .{ "tool_digests_generated.zig", @import("tool_digests_generated.zig") },
    .{ "tool_fold.zig", @import("tool_fold.zig") },
    .{ "tool_input.zig", @import("tool_input.zig") },
    .{ "tool_line.zig", @import("tool_line.zig") },
    .{ "tool_name.zig", @import("tool_name.zig") },
    .{ "tool_presentation.zig", @import("tool_presentation.zig") },
    .{ "tool_proposal.zig", @import("tool_proposal.zig") },
    .{ "tool_record.zig", @import("tool_record.zig") },
    .{ "tool_schema.zig", @import("tool_schema.zig") },
    .{ "transcript_outline.zig", @import("transcript_outline.zig") },
    .{ "transcript_read.zig", @import("transcript_read.zig") },
    .{ "transport_policy.zig", @import("transport_policy.zig") },
    .{ "tui_keys.zig", @import("tui_keys.zig") },
    .{ "tui_settle.zig", @import("tui_settle.zig") },
    .{ "turn_ending.zig", @import("turn_ending.zig") },
    .{ "turn_policy.zig", @import("turn_policy.zig") },
    .{ "unit_test_partition.zig", @import("unit_test_partition.zig") },
    .{ "upgrade_discovery.zig", @import("upgrade_discovery.zig") },
    .{ "upgrade_lifecycle.zig", @import("upgrade_lifecycle.zig") },
    .{ "upgrade_run.zig", @import("upgrade_run.zig") },
    .{ "upgrade_status.zig", @import("upgrade_status.zig") },
    .{ "url.zig", @import("url") },
    .{ "usage_fetch.zig", @import("usage_fetch.zig") },
    .{ "utf8_validation.zig", @import("utf8_validation.zig") },
    .{ "ViewportPosition.zig", @import("ViewportPosition.zig") },
    .{ "widgets/disclosure.zig", @import("widgets/disclosure.zig") },
    .{ "widgets/Feed.zig", @import("widgets/Feed.zig") },
    .{ "widgets/glyphs.zig", @import("widgets/glyphs.zig") },
    .{ "widgets/key_list_step.zig", @import("widgets/key_list_step.zig") },
    .{ "widgets/lit.zig", @import("widgets/lit.zig") },
    .{ "widgets/panel_cursor.zig", @import("widgets/panel_cursor.zig") },
    .{ "wire_field.zig", @import("wire_field.zig") },
    .{ "wire_version.zig", @import("wire_version.zig") },
    .{ "word_search.zig", @import("word_search.zig") },
    .{ "work_line.zig", @import("work_line.zig") },
    .{ "workspace_path.zig", @import("workspace_path.zig") },
};

test {
    _ = @import("render_scratch.zig");
    _ = @import("credential_location.zig");
    _ = @import("testing/host_settings.zig");
    _ = @import("testing/app_events.zig");
    _ = @import("AnswerRenderer.zig");
    _ = @import("core_boundary.zig");
    _ = @import("code_digest.zig");
    _ = @import("github_watch_file.zig");
    _ = @import("github_workflow_poll_test.zig");
    _ = @import("execution.zig");
    _ = @import("execution_turn.zig");
    _ = @import("slot_table.zig");
    _ = @import("bash_lanes.zig");
    _ = @import("guarded.zig");
    _ = @import("index_list.zig");
    _ = @import("history_memo.zig");
    _ = @import("named_scratch.zig");
    _ = @import("prefix_seal.zig");
    _ = @import("codec_abi.zig");
    _ = @import("codecs_tests.zig");
    _ = @import("new_session_selection.zig");
    _ = @import("request_encoding.zig");
    _ = @import("ResponseTiming.zig");
    _ = @import("ConversationViewport.zig");
    _ = @import("transcript_selection.zig");
    _ = @import("session_drafts.zig");
    _ = @import("SessionInput.zig");
    _ = @import("composer_thumbnails.zig");
    _ = @import("image_tiles.zig");
    _ = @import("tile_layout.zig");
    _ = @import("TerminalEditor.zig");
    _ = @import("DraftEditor.zig");
    _ = @import("verify_render.zig");
    _ = @import("keypress.zig");
    _ = @import("tools.zig");
    _ = @import("core_tools.zig");
    inline for (cores) |core| _ = core[1];
}

test "positional I/O errors retain provenance across the whole domain" {
    const fault = @import("result_fault.zig");
    inline for (.{ std.Io.File.ReadPositionalError, std.Io.File.WritePositionalError }) |ErrorSet| {
        inline for (@typeInfo(ErrorSet).error_set.error_names.?) |name| {
            const err = @field(anyerror, name);
            try std.testing.expectEqual(fault.Fault.rejected, fault.classify(.{ .source = err }));
            try std.testing.expectEqual(fault.Fault.uncertain, fault.classify(.{ .capture = err }));
            try std.testing.expectEqual(fault.Fault.uncertain, fault.classify(.{ .store = err }));
        }
    }
}

test "client cores hold no allocator" {
    inline for (cores) |core| {
        const held = comptime publicAllocator(core[1]);
        if (importedByShell(core[0])) if (held) |path| {
            std.debug.print("{s}: {s} holds an allocator; the shell lends the core its memory instead\n", .{ core[0], path[1..] });
            return error.CoreHoldsAllocator;
        };
    }
}

fn importedByShell(comptime path: []const u8) bool {
    inline for (shell_paths) |shell| {
        if (std.mem.indexOf(u8, @embedFile(shell), "@import(\"" ++ path ++ "\")") != null) return true;
    }
    return false;
}

const shell_paths = blk: {
    @setEvalBranchQuota(1_000_000);
    const source = @embedFile("logic_tests.zig");
    const start = std.mem.indexOf(u8, source, "const shells = .{").?;
    var rest: []const u8 = source[start .. start + std.mem.indexOf(u8, source[start..], "\n};").?];
    var names: []const []const u8 = &.{};
    while (std.mem.indexOf(u8, rest, ".{ \"")) |at| {
        rest = rest[at + 4 ..];
        const close = std.mem.indexOfScalar(u8, rest, '"').?;
        names = names ++ .{rest[0..close]};
        rest = rest[close..];
    }
    break :blk names;
};

fn publicAllocator(comptime module: type) ?[]const u8 {
    @setEvalBranchQuota(1_000_000);
    var seen: []const type = &.{};
    return allocatorIn(module, &seen);
}

fn declaredAllocator(comptime T: type, comptime names: []const [:0]const u8, comptime seen: *[]const type) ?[]const u8 {
    if (!std.mem.startsWith(u8, @typeName(T), @typeName(seen.*[0]))) return null;
    for (names) |name| {
        const value = @field(T, name);
        if (@TypeOf(value) != type) continue;
        if (allocatorIn(value, seen)) |path| return "." ++ name ++ path;
    }
    return null;
}

fn allocatorIn(comptime T: type, comptime seen: *[]const type) ?[]const u8 {
    if (T == std.mem.Allocator) return "";
    for (seen.*) |known| if (known == T) return null;
    seen.* = seen.* ++ .{T};
    return switch (@typeInfo(T)) {
        .@"struct" => |info| for (info.field_names, info.field_types) |name, field| {
            if (allocatorIn(field, seen)) |path| break "." ++ name ++ path;
        } else declaredAllocator(T, info.decl_names, seen),
        .@"union" => |info| for (info.field_names, info.field_types) |name, field| {
            if (allocatorIn(field, seen)) |path| break "." ++ name ++ path;
        } else declaredAllocator(T, info.decl_names, seen),
        .@"enum" => |info| declaredAllocator(T, info.decl_names, seen),
        .optional => |info| allocatorIn(info.child, seen),
        .array => |info| allocatorIn(info.child, seen),
        .pointer => |info| allocatorIn(info.child, seen),
        .error_union => |info| allocatorIn(info.payload, seen),
        else => null,
    };
}

test "functional cores stay within the core boundary" {
    var previous: ?[]const u8 = null;
    inline for (cores) |core| {
        if (previous) |path| {
            if (std.ascii.orderIgnoreCase(path, core[0]) == .gt) {
                std.debug.print("functional cores out of order: {s} before {s}; move {s} before {s}\n", .{ path, core[0], core[0], path });
                return error.CoreOrderViolation;
            }
        }
        previous = core[0];
        const path = comptime blk: {
            var name = @typeName(core[1]).*;
            std.mem.replaceScalar(u8, &name, '.', '/');
            const slashed = name;
            break :blk &slashed ++ ".zig";
        };
        try std.testing.expectEqualStrings(core[0], path);
        const names = comptime importNames(core[0]);
        if (core_boundary.check(@embedFile(core[0]), &names)) |violation| {
            std.debug.print("{s}:{d}: `{s}` is outside the core boundary; see src/core_boundary.zig\n", .{ core[0], violation.line, violation.text });
            return error.CoreBoundaryViolation;
        }
    }
}

test "only tui_keys binds keys to actions" {
    inline for (.{ "session_keys.zig", "app_input.zig", "overview_view.zig", "overview_search.zig" }) |core| {
        const source = @embedFile(core);
        inline for (.{ "keymap.zig", "keypress.zig", "tui_keys.zig", "vaxis" }) |banned| {
            if (std.mem.indexOf(u8, source, "@import(\"" ++ banned ++ "\")")) |found| {
                std.debug.print("{s}:{d}: imports {s}; key names belong in src/tui_keys.zig\n", .{ core, 1 + std.mem.count(u8, source[0..found], "\n"), banned });
                return error.KeyNamesInCore;
            }
        }
    }
}

test "client core values are plain" {
    inline for (plain) |T| try plain_value.expectRoundTrip(T);
}

fn importNames(comptime importer: []const u8) [cores.len][]const u8 {
    @setEvalBranchQuota(4 * cores.len * cores.len);
    const directory = importer[0..if (std.mem.lastIndexOfScalar(u8, importer, '/')) |slash| slash + 1 else 0];
    var up: []const u8 = "";
    for (0..std.mem.count(u8, directory, "/")) |_| up = up ++ "../";
    var names: [cores.len][]const u8 = undefined;
    for (cores, &names) |core, *name| name.* = if (directory.len > 0 and std.mem.startsWith(u8, core[0], directory))
        core[0][directory.len..]
    else
        up ++ core[0];
    return names;
}

test "the HTTP/1.1 parser stays within the core boundary" {
    if (core_boundary.check(@embedFile("http1/Parser.zig"), &.{})) |violation| {
        std.debug.print("http1/Parser.zig:{d}: `{s}` is outside the core boundary; see src/core_boundary.zig\n", .{ violation.line, violation.text });
        return error.CoreBoundaryViolation;
    }
}

test "the HTTP/2 client's proxy logic stays within the core boundary" {
    if (core_boundary.check(@embedFile("http/proxy.zig"), &.{})) |violation| {
        std.debug.print("http/proxy.zig:{d}: `{s}` is outside the core boundary; see src/core_boundary.zig\n", .{ violation.line, violation.text });
        return error.CoreBoundaryViolation;
    }
}

test "the HTTP/2 client's policy stays within the core boundary" {
    if (core_boundary.check(@embedFile("http/policy.zig"), &.{})) |violation| {
        std.debug.print("http/policy.zig:{d}: `{s}` is outside the core boundary; see src/core_boundary.zig\n", .{ violation.line, violation.text });
        return error.CoreBoundaryViolation;
    }
}

test "the HTTP/2 client's liveness stays within the core boundary" {
    if (core_boundary.check(@embedFile("http/liveness.zig"), &.{})) |violation| {
        std.debug.print("http/liveness.zig:{d}: `{s}` is outside the core boundary; see src/core_boundary.zig\n", .{ violation.line, violation.text });
        return error.CoreBoundaryViolation;
    }
}

test "the HTTP/2 client's dial policy stays within the core boundary" {
    if (core_boundary.check(@embedFile("http/dial_policy.zig"), &.{"policy.zig"})) |violation| {
        std.debug.print("http/dial_policy.zig:{d}: `{s}` is outside the core boundary; see src/core_boundary.zig\n", .{ violation.line, violation.text });
        return error.CoreBoundaryViolation;
    }
}

const overview_view = @import("overview_view.zig");
const GroupedList = @import("GroupedList.zig");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");

test "the overview core reads session list pages as the client decodes them" {
    comptime {
        std.debug.assert(overview_view.max_label_bytes == protocol.max_label_bytes);
        std.debug.assert(overview_view.max_page_rows == protocol.session_list_page_size);
    }
    var page: protocol_reply.SessionListPage = .{ .count = 2, .delta = .changed, .since = .{ .instance = @splat(7), .generation = 42 }, .next = .{ .since = null, .changed = .{ .through = 41, .after_reference = "r4t9vw".* } } };
    page.rows[0] = .{ .read_version = page.since, .work = .{ .state = .{ .approval = .{ .since = 1_792_925_300 } } }, .peers = .{ .from_person_at = 1_792_925_001 } };
    try page.rows[0].reference.set("k7m2qx");
    try page.rows[0].workspace.set("/home/d/code/rui");
    page.rows[0].label = .{};
    try page.rows[0].label.?.set("Review PR 412");
    page.rows[0].first_message = .{ .position = 1, .admission = 4, .admitted_at = 1_792_925_001, .sender = null, .content = .{ .value = .{ .text = .{ .length = 5, .digest = @splat(0xaa) } } } };
    page.rows[1] = .{ .read_version = page.since, .work = .{ .state = .{ .stopped = .{ .since = 1_792_925_400, .cause = .stop } } } };
    try page.rows[1].reference.set("r4t9vw");
    try page.rows[1].workspace.set("/srv/work");
    page.rows[1].first_message = .{ .position = 1, .admission = 9, .admitted_at = 1_792_925_002, .sender = .{ .session = .{} }, .content = .unavailable };
    try page.rows[1].first_message.?.sender.?.session.set("k7m2qx");

    var traversal = protocol_reply.SessionTraversal.init(.{ .instance = @splat(7), .generation = 40 });
    var buffer: [overview_view.max_page_rows]overview_view.Listed = undefined;
    const read = overview_view.Page.of(&traversal, &page, &buffer, true);
    try std.testing.expect(!read.restarts);
    try std.testing.expectEqual(@as(?overview_view.Answer, null), read.answer);
    try std.testing.expectEqualDeep(page.next.?, traversal.cursor);
    try std.testing.expectEqual(@as(usize, 2), read.rows.len);
    const started = read.rows[0];
    try std.testing.expectEqualStrings("k7m2qx", &started.reference);
    try std.testing.expectEqualStrings("Review PR 412", started.label.?);
    try std.testing.expectEqual(page.rows[0].work.state, started.state);
    try std.testing.expectEqualDeep(overview_view.First{ .position = 1, .admission = 4, .sender = null, .content = .{ .text = .{ .length = 5, .digest = @splat(0xaa) } } }, started.first.?);
    try std.testing.expectEqual(@as(?u64, 1_792_925_001), started.from_person_at);
    const delegated = read.rows[1];
    try std.testing.expectEqual(@as(?[]const u8, null), delegated.label);
    try std.testing.expectEqualStrings("k7m2qx", &delegated.first.?.sender.?);
    try std.testing.expectEqual(@as(?@import("content_value.zig").Value, null), delegated.first.?.content);
    try std.testing.expectEqual(@as(?u64, null), delegated.from_person_at);

    var state: overview_view.State = undefined;
    const storage: *overview_view.Storage = try .create(std.testing.allocator);
    defer storage.destroy(std.testing.allocator);
    state.init(storage, .{ .home = "/home/d" });
    try overview_view.testPolling(&state, 1_792_925_500_000, .{ .instance = page.since.instance, .started_at = 1_792_925_000, .slots = 2, .slots_in_use = 0 });
    _ = try overview_view.step(&state, .{ .list = .{ .page = read } });
    var full: protocol_reply.SessionListPage = .{ .count = 1, .delta = .full, .since = .{ .instance = @splat(9), .generation = 3 }, .next = null };
    full.rows[0] = page.rows[1];
    full.rows[0].read_version = full.since;
    const restarted = overview_view.Page.of(&traversal, &full, &buffer, true);
    try std.testing.expect(restarted.restarts);
    try std.testing.expectEqual(overview_view.Answer{ .delta = .full, .since = full.since }, restarted.answer.?);
    _ = try overview_view.step(&state, .{ .list = .{ .page = restarted } });
    try std.testing.expect(state.walk.stale and !state.listedOnce());
    try std.testing.expect(state.walk.token() == null);
    _ = try overview_view.step(&state, .{ .host = .{ .instance = full.since.instance, .started_at = 1_792_925_501, .slots = 2, .slots_in_use = 0 } });
    _ = try overview_view.testWalk(&state);
    _ = try overview_view.step(&state, .{ .list = .{ .page = restarted } });
    try std.testing.expectEqual(@as(usize, 1), state.rows.items.len);
    try std.testing.expect(state.find("r4t9vw".*) != null);
    try std.testing.expectEqual(full.since, state.walk.token().?);
}

const CountingAllocator = struct {
    child: std.mem.Allocator,
    count: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.count += 1;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.count += 1;
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn benchmarkRows(rows: []overview_view.Listed, now_s: u64, shift: u64) void {
    const alphabet = "0123456789abcdefghjkmnpqrstvwxyz";
    const kinds = std.enums.values(overview_view.Kind);
    for (rows, 0..) |*row, at| {
        var reference: overview_view.Reference = undefined;
        var rest = at;
        for (0..reference.len) |digit| {
            reference[reference.len - 1 - digit] = alphabet[rest % alphabet.len];
            rest /= alphabet.len;
        }
        const since = now_s - (at * 37 + shift) % 86_400;
        const state: overview_view.WorkState = switch (kinds[(at + shift) % kinds.len]) {
            .idle => .{ .idle = .{ .since = since } },
            .pending => .{ .pending = .{ .since = since } },
            .working => .{ .working = .{ .since = since } },
            .retrying => .{ .retrying = .{ .since = since, .due_at_ms = (now_s + 30) * 1000, .cause = .{}, .attempt = 1 } },
            .bash => .{ .bash = .{ .since = since, .call = 0, .description = null, .running = 1, .approvals = 0 } },
            .approval => .{ .approval = .{ .since = since } },
            .stopping => .{ .stopping = .{ .since = since } },
            .finished => .{ .finished = .{ .since = since } },
            .failed => .{ .failed = .{ .since = since, .code = .{}, .resets_at = null } },
            .stopped => .{ .stopped = .{ .since = since, .cause = .stop } },
        };
        row.* = .{
            .reference = reference,
            .provider = @import("connection.zig").Name.parse("codex").?,
            .label = if (at % 3 == 0) null else "Find why the store tests fail on the second run",
            .state = state,
            .state_change_at = since,
            .subtree_state_change_at = since,
            .descendant_count = 0,
            .descendant_needs_you_count = 0,
            .first = .{ .position = 1, .admission = at + 1, .sender = null, .content = .{ .text = .{ .length = 5, .digest = @splat(0xaa) } } },
            .from_person_at = if (at % 10 == 0) since else null,
        };
    }
}

fn listAll(gpa: std.mem.Allocator, state: *overview_view.State, rows: []const overview_view.Listed, delta: overview_view.Delta, generation: u64) !u64 {
    var at: usize = 0;
    while (true) {
        const end = @min(at + overview_view.max_page_rows, rows.len);
        const start = nanosecondsNow();
        const answer: ?overview_view.Answer = if (end == rows.len) .{ .delta = delta, .since = .{ .instance = @splat(1), .generation = generation } } else null;
        var stamped: [overview_view.max_page_rows]overview_view.Listed = undefined;
        for (rows[at..end], stamped[0 .. end - at]) |row, *copy| {
            copy.* = row;
            copy.read_version = .{ .instance = @splat(1), .generation = generation };
        }
        _ = try overview_view.stepWithAllocator(gpa, state, .{ .list = .{ .page = .{ .rows = stamped[0 .. end - at], .answer = answer } } });
        if (end == rows.len) return nanosecondsNow() - start;
        at = end;
    }
}

fn nanosecondsNow() u64 {
    return @intCast(std.Io.Clock.awake.now(std.testing.io).nanoseconds);
}

test "overview_view releases most of a large roster's bytes as soon as a completed poll has few held chats" {
    const now_s = 1_792_937_000;
    const remaining: usize = overview_view.archived_page_rows;
    for ([_]bool{ false, true }) |hold_archived| {
        var account: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
        const gpa = account.allocator();
        const storage: *overview_view.Storage = try .create(gpa);
        defer storage.destroy(gpa);
        var state: overview_view.State = undefined;
        state.init(storage, .{ .home = "/home/d" });
        try overview_view.testPolling(&state, now_s * 1000, .{ .instance = @splat(1), .started_at = now_s, .slots = 2, .slots_in_use = 0 });
        const empty = account.allocated_bytes - account.freed_bytes;
        var rows: [4 * remaining]overview_view.Listed = undefined;
        benchmarkRows(&rows, now_s, 0);
        _ = try listAll(gpa, &state, &rows, .full, 1);
        const large = account.allocated_bytes - account.freed_bytes;
        const archived = rows[remaining].reference;
        if (hold_archived) _ = try overview_view.stepWithAllocator(gpa, &state, .{ .conversation = archived });
        for (rows[remaining..], 1..) |*row, i| {
            row.archive_state = .archived;
            row.archive_seq = i;
        }
        _ = try overview_view.testWalk(&state);
        _ = try listAll(gpa, &state, rows[remaining..], .changed, 2);
        try std.testing.expectEqual(remaining, state.order.items.len);
        try std.testing.expectEqual(hold_archived, state.find(archived) != null);
        if (hold_archived) {
            _ = try overview_view.stepWithAllocator(gpa, &state, .{ .conversation = rows[0].reference });
            try std.testing.expect(state.find(archived) == null);
            _ = try overview_view.testWalk(&state);
            _ = try listAll(gpa, &state, &.{}, .not_modified, 2);
        }
        try std.testing.expect(state.find(rows[0].reference) != null);
        try std.testing.expectEqual(remaining, state.order.items.len);
        const small = account.allocated_bytes - account.freed_bytes;
        try std.testing.expect(small - empty < (large - empty) / 2);
    }
}

test "overview benchmark: batched initial and refreshed listings at 1,000 and 10,000 rows" {
    for ([_]usize{ 1_000, 10_000 }) |total| {
        const runs = 5;
        const now_s = 1_792_937_000;
        const rows = try std.testing.allocator.alloc(overview_view.Listed, total);
        defer std.testing.allocator.free(rows);
        var merge_ns: [runs]u64 = undefined;
        var initial_ns: [runs]u64 = undefined;
        var listing_ns: [runs]u64 = undefined;
        var render_ns: [runs]u64 = undefined;
        var render_allocations: usize = 0;
        for (0..runs) |run| {
            var list: GroupedList = .{};
            var counting: CountingAllocator = .{ .child = std.heap.smp_allocator };
            var state: overview_view.State = undefined;
            const storage: *overview_view.Storage = try .create(std.heap.smp_allocator);
            defer storage.destroy(std.heap.smp_allocator);
            state.init(storage, .{ .home = "/home/d" });
            try overview_view.testPolling(&state, now_s * 1000, .{ .instance = @splat(1), .started_at = now_s, .slots = 2, .slots_in_use = 0 });
            benchmarkRows(rows, now_s, 0);
            initial_ns[run] = try listAll(std.heap.smp_allocator, &state, rows, .full, 1);
            _ = try overview_view.stepWithAllocator(std.heap.smp_allocator, &state, .{ .tick = (now_s + 1) * 1000 });
            benchmarkRows(rows, now_s, run + 1);
            const listing_start = nanosecondsNow();
            merge_ns[run] = try listAll(std.heap.smp_allocator, &state, rows, .full, 2);
            listing_ns[run] = nanosecondsNow() - listing_start;
            try std.testing.expectEqual(@min(@as(usize, total), overview_view.max_rows), state.rows.items.len);

            _ = try overview_view.stepWithAllocator(std.heap.smp_allocator, &state, .{ .layout = .{ .size = .{ .width = 200, .height = 60 } } });
            counting.count = 0;
            const render_start = nanosecondsNow();
            var frame: std.heap.ArenaAllocator = .init(counting.allocator());
            _ = try overview_view.headerSegments(frame.allocator(), &state, 200, .{});
            const Source = struct {
                fn row(userdata: *const anyopaque, index: usize, arena: std.mem.Allocator) std.mem.Allocator.Error!GroupedList.Row {
                    const shown: *const overview_view.State = @ptrCast(@alignCast(userdata));
                    const built = (try overview_view.Lines.at(arena, shown, index, 200, .{}, 0)).?;
                    return .{ .segments = built.segments, .heading = built.heading };
                }
            };
            list.props.rows = .{ .userdata = &state, .count = @intCast(overview_view.Lines.count(&state)), .rowFn = Source.row };
            list.props.selected = if (overview_view.Lines.named(&state)) |at| @intCast(at) else null;
            _ = try list.widget().draw(.{ .arena = frame.allocator(), .cell_arena = frame.allocator(), .min = .{}, .max = .{ .width = 200, .height = 53 }, .cell_size = .{} });
            const footer: @import("widgets/Footer.zig") = .{ .left = "", .right = overview_view.footerRight(&state), .notice = if (overview_view.footerNotice(&state)) |said| said.words else null };
            _ = try footer.widget().draw(.{ .arena = frame.allocator(), .cell_arena = frame.allocator(), .min = .{}, .max = .{ .width = 200, .height = 1 }, .cell_size = .{} });
            render_ns[run] = nanosecondsNow() - render_start;
            render_allocations = @max(render_allocations, counting.count);
            frame.deinit();
        }
        std.mem.sortUnstable(u64, &initial_ns, {}, std.sort.asc(u64));
        std.debug.print("overview initial batched merge, {d} rows: {d}us median\n", .{ total, initial_ns[runs / 2] / 1000 });
        std.mem.sortUnstable(u64, &merge_ns, {}, std.sort.asc(u64));
        std.mem.sortUnstable(u64, &listing_ns, {}, std.sort.asc(u64));
        std.mem.sortUnstable(u64, &render_ns, {}, std.sort.asc(u64));
        std.debug.print("overview benchmark, {d} rows: merging step {d}us median ({d}-{d}); whole listing {d}us median ({d}-{d}); frame rows 200x60 {d}us median ({d}-{d}), {d} allocations\n", .{
            total,
            merge_ns[runs / 2] / 1000,
            merge_ns[0] / 1000,
            merge_ns[runs - 1] / 1000,
            listing_ns[runs / 2] / 1000,
            listing_ns[0] / 1000,
            listing_ns[runs - 1] / 1000,
            render_ns[runs / 2] / 1000,
            render_ns[0] / 1000,
            render_ns[runs - 1] / 1000,
            render_allocations,
        });
        try std.testing.expect(render_allocations <= total);
    }
}

test "a since walk the Host answers in full ends on that page, and a full walk pages on" {
    var traversal = protocol_reply.SessionTraversal.init(.{ .instance = @splat(7), .generation = 40 });
    var page: protocol_reply.SessionListPage = .{ .count = 0, .delta = .full, .since = .{ .instance = @splat(9), .generation = 3 }, .next = .{ .before = 8 } };
    var buffer: [overview_view.max_page_rows]overview_view.Listed = undefined;
    const ended = overview_view.Page.of(&traversal, &page, &buffer, true);
    try std.testing.expectEqual(overview_view.Answer{ .delta = .full, .since = page.since }, ended.answer.?);
    var full_walk = protocol_reply.SessionTraversal.init(null);
    const paged = overview_view.Page.of(&full_walk, &page, &buffer, false);
    try std.testing.expectEqual(@as(?overview_view.Answer, null), paged.answer);
}
