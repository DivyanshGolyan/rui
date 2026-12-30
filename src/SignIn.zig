const std = @import("std");
const glyphs = @import("widgets/glyphs.zig");
const text_cut = @import("text_cut.zig");
const Caps = @import("terminal.zig").Caps;
const provider_route = @import("provider_route.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const core = @import("sign_in.zig");
const sign_in_keys = @import("sign_in_keys.zig");
const sign_in_freeze = @import("sign_in_freeze.zig");
const ClientTask = @import("ClientTask.zig");
const api_key = @import("api_key.zig");
const host_start = @import("host_start.zig");
const codex_auth = @import("codex_auth.zig");
const provider_login = @import("provider_login.zig");
const plan_login = @import("chatgpt_plan_login.zig");
const pages = @import("os/pages.zig");
const preferences = @import("preferences.zig");
const selection = @import("new_session_selection.zig");
const Panel = @import("widgets/Panel.zig");
const Dialog = @import("Dialog.zig");
const line = vxfw.cell_line;
const Editor = @import("DraftEditor.zig");
const protocol = @import("protocol.zig");
const keymap = @import("keymap.zig");
const Self = @This();
const host_launch = @import("host_launch.zig");

const run_entry = @import("sign_in_run.zig");
const landing = @import("sign_in_landing.zig");
pub const Activation = run_entry.Activation;
const Cancellation = @import("client.zig").Cancellation;
pub const Activate = *const fn (std.process.Init, selection.Intent, ?*const Cancellation) anyerror!Activation;
pub const Ready = *const fn (std.process.Init, []const u8) core.Readinesses;
const Published = run_entry.Published;
const Outcome = run_entry.Outcome;
const Presentation = Receipts.Presentation;
const Receipts = @import("sign_in_receipts.zig");
const max_receipt_bytes = Receipts.max_receipt_bytes;
const browser_entry = @import("sign_in_browser.zig");
pub const Edit = browser_entry.Edit;
pub const Browser = browser_entry.Browser;

const Form = @import("sign_in_form.zig").Form;
const Paste = core.Paste;
const Layout = @import("sign_in_layout.zig");
const Hit = Layout.Hit;

clipboard: *const @import("Clipboard.zig") = &.{},
state: core.State = .{},
init: ?std.process.Init = null,
selectors: selection.Intent = .{},
target: protocol.Bounded(protocol.max_store_bytes) = .{},
activate: ?Activate = null,
ready: ?Ready = null,
scratch: ?*const fn (std.process.Init) anyerror!std.Io.File = null,
receipts: Receipts = .{},
userdata: ?*anyopaque = null,
on_done: ?*const fn (*anyopaque, *vxfw.EventContext, Activation) anyerror!void = null,
on_named: ?*const fn (*anyopaque, *vxfw.EventContext, core.Named) anyerror!void = null,
on_close: ?*const fn (*anyopaque, *vxfw.EventContext) anyerror!void = null,
caps: *const Caps = &default_caps,
form: ?pages.Mapped(Form) = null,
issue: ?[]const u8 = null,
paste: Paste = .none,
layout: Layout = .{},
hold: Dialog.Hold = .{},
task: ClientTask = .{},
exchange: std.Io.Mutex = .init,
handoff: @import("sign_in_handoff.zig") = .{},
code: core.Code = .{},
browser: ?pages.Mapped(Browser) = null,
attempt: core.Attempt = .existing,
discover: @TypeOf(&host_start.discoverAnthropic) = host_start.discoverAnthropic,
run: run_entry = .{},
threadlocal var current: *Self = undefined;

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

pub fn open(self: *Self, intent: selection.Intent, target: []const u8) !void {
    self.selectors = intent;
    try self.reset();
    try self.target.set(target);
}

pub fn reset(self: *Self) !void {
    std.debug.assert(self.task.thread == null and self.browser == null);
    self.closeForm();
    self.code = .{};
    self.handoff.arm();
    self.state = .{};
    self.run.saved = null;
    self.run.frozen = null;
    self.issue = null;
    self.paste = self.paste.next(.reset);
    self.layout.drawn = .{};
    self.layout.scroll = 0;
    if (self.selectors.store) |store| try self.target.set(store);
}

fn ensureForm(self: *Self) !*Form {
    return self.ensureFormWithFault(null);
}
const FormFault = enum { inspect, map };
fn ensureFormWithFault(self: *Self, fault: ?FormFault) !*Form {
    if (self.form) |mapped| return mapped.value;
    if (fault == .inspect) return error.InjectedConnectionInspectFailure;
    const original: host_start.OpenAiForm = if (self.state.setup().form == .builtin) try host_start.openAiForm(self.init, self.target.slice()) else .{};
    if (fault == .map) return error.InjectedFormMapFailure;
    const mapped = try pages.Mapped(Form).map();
    mapped.value.init(original, self.selectors.model);
    self.form = mapped;
    return mapped.value;
}
fn closeForm(self: *Self) void {
    const mapped = self.form orelse return;
    std.crypto.secureZero(u8, std.mem.asBytes(mapped.value));
    mapped.unmap();
    self.form = null;
}

pub fn cancel(self: *Self) void {
    self.handoff.cancel();
    self.task.cancel();
}
pub fn stop(self: *Self) !void {
    self.cancel();
    defer self.closeForm();
    try self.settle(.native_departure);
}
fn stopTo(self: *Self, writer: *std.Io.Writer) !void {
    self.cancel();
    defer self.closeForm();
    try self.settle(.{ .departure = writer });
}
pub fn deinit(self: *Self) void {
    std.debug.assert(self.task.thread == null);
    self.closeForm();
    self.receipts.reset();
    self.run = .{};
}

const ReceiptFault = Receipts.Fault;
noinline fn stageReceipt(self: *Self, fault: ?ReceiptFault) !void {
    if (self.run.outcome == null) return;
    if (self.receipts.reported_current != 0) return self.receipts.retain(.{ .internal = error.SignInReceiptPartlyReported });
    var bytes: [max_receipt_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    const failure = self.writeOutcome(&writer) catch |err| return self.receipts.retain(.{ .internal = err });
    const receipt = writer.buffered();
    if (receipt.len != 0) try self.receipts.stage(self.init, self.scratch, receipt, failure, fault);
    self.run.outcome = null;
}

noinline fn finishReceipts(self: *Self, presentation: Presentation) !void {
    try self.receipts.drain(self.init, presentation);
    var bytes: [max_receipt_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    const current_failure = try self.writeOutcome(&writer);
    const failure = try self.receipts.finish(presentation, writer.buffered(), current_failure);
    self.run.outcome = null;
    if (failure) |err| return err;
}

fn cancelled() bool {
    return current.handoff.cancelled();
}
fn publish() bool {
    return current.handoff.publish();
}
const Shown = union(enum) {
    code: []const u8,
    link: []const u8,
    stray_paste: u16,
    failed: plan_login.Failure,
};
fn publishShown(shown: Shown) !void {
    const self = current;
    self.exchange.lockUncancelable(self.init.?.io);
    defer self.exchange.unlock(self.init.?.io);
    switch (shown) {
        .code => |code| try self.code.set(code),
        .link => |link_| try self.browser.?.value.link.set(link_),
        .stray_paste => {
            self.browser.?.value.edit(.stray);
        },
        .failed => |failure| self.browser.?.value.fail(failure),
    }
    self.handoff.shown();
}
fn display(code: []const u8) !void {
    return publishShown(.{ .code = code });
}
fn show(shown: plan_login.Shown) !void {
    return publishShown(switch (shown) {
        .link => |link_| .{ .link = link_ },
        .stray_paste => |count| .{ .stray_paste = count },
        .failed => |failure| .{ .failed = failure },
    });
}
fn pasted(buffer: []u8) ?usize {
    const self = current;
    self.exchange.lockUncancelable(self.init.?.io);
    defer self.exchange.unlock(self.init.?.io);
    return self.browser.?.value.take(buffer);
}
fn work(raw: *anyopaque, _: *ClientTask) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    current = self;
    self.run.outcome = .ended(self.runAttempt(), cancelled());
}
fn launchSummary(self: *const Self) ?@import("host_facts.zig").Launch {
    const outcome = self.run.outcome orelse return null;
    if (outcome != .published) return null;
    const activation = outcome.published.activation catch |err| return .{ .failed = host_launch.failureOf(err) };
    return if (activation.launch) |*launch| launch.summary() else null;
}
fn runAttempt(self: *Self) !Published {
    const init_ = self.init.?;
    const frozen = self.run.frozen.?;
    const fixture = std.mem.eql(u8, init_.environ_map.get("RUI_TEST_LOGIN") orelse "", "waiting");
    var connection: ?run_entry.Publication = null;
    const store = self.target.slice();
    var failure: @import("start_report.zig").Failure = undefined;
    switch (self.attempt) {
        .browser => try provider_login.chatgpt(init_, .{ .provider = .chatgpt }, if (fixture) .{ .fixture = "http://127.0.0.1:1" } else .openai, show, .{ .read = pasted }, cancelled, publish),
        .device => {
            if (fixture) {
                try display("BDL9-KI88H");
                while (!cancelled()) try init_.io.sleep(.fromMilliseconds(20), .awake);
                return error.LoginInterrupted;
            }
            try provider_login.codex(init_, .{ .provider = .codex }, codex_auth.login, display, cancelled, publish);
        },
        .key, .existing, .recheck => switch (frozen.setup) {
            .account => if (!publish()) return error.LoginInterrupted,
            .reuse => {
                try host_start.requireReusableOpenAi(init_, store);
                if (!publish()) return error.LoginInterrupted;
            },
            .save => |save| {
                const name = save.name orelse free: {
                    const label = switch (save.change) {
                        .anthropic => "Anthropic",
                        .standard_openai => "OpenAI",
                        .add => |add| add.label,
                        .edit, .remove => unreachable,
                    };
                    const existing = try host_start.inspectSavedConnections(init_, store, &failure);
                    break :free @import("connection_name.zig").Name.fromLabel(label, &existing, host_start.SavedConnections.admitsNew) orelse return error.NoConnectionName;
                };
                const model = if (save.change == .anthropic)
                    self.discover(init_, store, name, save.change.anthropic, self.task.requests().stopSignal().?) catch {
                        return if (cancelled()) error.LoginInterrupted else error.AnthropicListingFailed;
                    }
                else
                    try protocol.Bounded(protocol.max_model_bytes).from(frozen.intent.model.?);
                const result = try host_start.editGuidedConnection(init_, store, name, save.change, &failure, publish);
                connection = try run_entry.Publication.fromHost(result, model);
            },
            .recheck => {
                if (!publish()) return error.LoginInterrupted;
                const receipt = self.run.savedReceipt() orelse return error.ConnectionNotActive;
                const result = host_start.confirmSavedConnection(init_, store, receipt.check, &failure) catch |err| host_start.ConnectionPublication{ .unconfirmed = .{ .check = receipt.check, .cause = err } };
                connection = try run_entry.Publication.fromHost(result, receipt.model);
            },
        },
    }
    return self.activatePublished(connection);
}
fn activatePublished(self: *Self, connection: ?run_entry.Publication) Published {
    const init_ = self.init.?;
    const frozen = self.run.frozen.?;
    const plan = self.run.activationPlan(&connection, frozen) orelse return .{ .defaults = null, .activation = error.ConnectionNotActive, .connection = connection };
    const home = init_.environ_map.get("HOME") orelse "";
    const defaults: ?(anyerror!void) = switch (plan.defaults) {
        .keep => null,
        .provider => |provider| preferences.saveProviderAfterLogin(home, provider),
        .named => |receipt| save: {
            var readiness: core.Readinesses = .{};
            readiness.set(receipt.check.name, .configured);
            break :save if (preferences.update(home, receipt.defaults(), &readiness)) |_| {} else |err| err;
        },
    };
    return .{ .defaults = defaults, .activation = self.activate.?(init_, plan.intent, if (frozen.setup == .account) null else self.task.requests().cancellation), .connection = connection };
}
fn closeBrowser(self: *Self) ?core.Failure {
    std.debug.assert(self.task.thread == null);
    const mapped = self.browser orelse return null;
    self.browser = null;
    const failure = mapped.value.failure;
    std.crypto.secureZero(u8, std.mem.asBytes(mapped.value));
    mapped.unmap();
    return failure;
}
fn begin(self: *Self, ctx: *vxfw.EventContext, attempt: core.Attempt) !void {
    return self.beginWithFault(ctx, attempt, null);
}
const SetupFault = enum { browser_map, worker_start };
fn beginWithFault(self: *Self, ctx: *vxfw.EventContext, attempt: core.Attempt, fault: ?SetupFault) !void {
    self.attempt = attempt;
    self.run.serial = self.state.attemptNumber();
    self.code = .{};
    std.debug.assert(self.run.outcome == null);
    self.handoff.arm();
    if (self.init == null) return;
    if (attempt == .browser) {
        if (fault == .browser_map) return self.setupFailed(ctx, .worker, error.InjectedBrowserMapFailure);
        const mapped = pages.Mapped(Browser).map() catch |err| return self.setupFailed(ctx, .worker, err);
        mapped.value.init();
        self.browser = mapped;
    }
    if (fault == .worker_start) {
        _ = self.closeBrowser();
        return self.setupFailed(ctx, .worker, error.InjectedWorkerStartFailure);
    }
    self.task.start(self.init.?.io, self, work) catch |err| {
        _ = self.closeBrowser();
        return self.setupFailed(ctx, .worker, err);
    };
    ctx.redraw = true;
}
fn setupFailed(self: *Self, ctx: *vxfw.EventContext, source: enum { form, worker }, cause: anyerror) !void {
    if (self.form) |mapped| mapped.value.wipeKey();
    self.run.outcome = .{ .failed = .{ .cause = cause } };
    self.issue = "Couldn't begin sign-in. Try again.";
    if (source == .form) return self.deliver(.{ .screen = ctx }, .form_failed);
    try self.settle(.{ .screen = ctx });
}
fn advance(self: *Self, ctx: *vxfw.EventContext) !void {
    if (self.task.thread == null) return;
    self.exchange.lockUncancelable(self.init.?.io);
    const pending = self.handoff.takeShown();
    self.exchange.unlock(self.init.?.io);
    ctx.redraw = ctx.redraw or pending;
    if (self.task.completed()) try self.settle(.{ .screen = ctx });
}

fn writeOutcome(self: *const Self, writer: *std.Io.Writer) !?anyerror {
    if (self.receipts.retention_failure) |failure| try writer.print("Replacement sign-in was not started: previous report could not be retained ({s}).\n", .{@errorName(failure.cause())});
    const outcome = self.run.outcome orelse return null;
    switch (outcome) {
        .cancelled => return null,
        .failed => |failure| {
            try writer.print("{s} ({s})\n", .{ Outcome.failureKind(failure, self.attempt).words(), @errorName(failure.cause) });
            return @as(?anyerror, failure.cause);
        },
        .published => |published| {
            if (published.connection) |connection| switch (connection) {
                .committed => {},
                .unconfirmed => |u| {
                    try writer.print("Connection settings publication unconfirmed ({s}). ", .{@errorName(u.cause)});
                    try writer.writeAll("Recheck before use.\n");
                    return @as(?anyerror, u.cause);
                },
                .failed => |failure| {
                    try failure.writeReport(writer);
                    return @as(?anyerror, failure.cause);
                },
            };
            const default_error = published.defaultError();
            if (default_error) |err| try writer.print("Default not saved ({s}).\n", .{@errorName(err)});
            if (published.activation) |*activation| {
                if (activation.launch) |*launch| try host_launch.writeDiagnostics(launch, writer, 0);
            } else |err| try writer.print("Host activation failed ({s}).\n", .{@errorName(err)});
            switch (published.host()) {
                .failed => |cause| {
                    try writer.print("{s}\n", .{core.Failure.hostDown(default_error != null).words()});
                    return @as(?anyerror, default_error orelse cause);
                },
                .active => {
                    if (default_error != null) try writer.print("{s}\n", .{core.Failure.defaults.words()});
                    return default_error;
                },
            }
        },
    }
}
fn settle(self: *Self, presentation: Presentation) anyerror!void {
    if (self.task.thread != null) {
        const joined = self.task.join();
        const shown = self.closeBrowser();
        defer if (self.form) |mapped| mapped.value.wipeKey();
        try joined;
        if (self.run.outcome) |*outcome| {
            if (outcome.* == .failed) outcome.failed.shown = shown;
        }
    }
    const event_: landing.Event = switch (presentation) {
        .screen => if (self.run.outcome) |*outcome| .{ .screen = .{
            .attempt = self.run.serial,
            .outcome = outcome.facts(self.attempt, self.run.saved != null),
        } } else return,
        .native_departure, .departure => .departure,
    };
    try self.deliver(presentation, event_);
}

fn deliver(self: *Self, presentation: Presentation, event_: landing.Event) !void {
    const result = switch (landing.settle(&self.state, event_)) {
        .retain => return,
        .report => return self.finishReceipts(presentation),
        .present => |present| present,
    };
    switch (result.receipt) {
        .unchanged => {},
        .keep => self.run.saved = self.run.outcome.?.published.receipt(self.run.saved),
        .discard => {
            self.closeForm();
            self.run.frozen = null;
            self.run.saved = null;
        },
    }
    if (result.issue) |issue| self.issue = issue.words();
    const ctx = presentation.screen;
    switch (result.action) {
        .none => {},
        .close => try self.apply(ctx, .close),
        .activate => |active| if (self.on_done) |done| try done(self.userdata.?, ctx, self.run.outcome.?.published.connected(active.default_failed)),
    }
    ctx.redraw = true;
}

fn freeze(self: *Self, plan: landing.Capture) !bool {
    switch (plan) {
        .recheck => {
            self.run.frozen.?.setup = .recheck;
            return true;
        },
        .reuse => return true,
        .account => |provider| {
            var intent = self.selectors;
            intent.provider = intent.provider orelse @tagName(provider);
            self.run.frozen = .{ .set_default = self.state.setup().set_default, .intent = intent, .setup = .{ .account = provider } };
        },
        .form => if (!try self.freezeForm()) return false,
    }
    self.run.saved = null;
    self.issue = null;
    return true;
}

fn freezeForm(self: *Self) !bool {
    const form = try self.ensureForm();
    const answer = switch (sign_in_freeze.freezeForm(self.state.setup(), .{
        .refused = form.refusedField(),
        .base = form.base.text(),
        .key = form.key.text(),
        .model = form.model.text(),
        .openai = form.openai,
        .recommended = @import("product_defaults.zig").recommended_model,
    })) {
        .invalid => |invalid| {
            if (invalid.issue) |words| self.issue = words;
            _ = self.state.step(.{ .invalid = invalid.field });
            return false;
        },
        .ready => |ready| ready,
    };
    self.run.frozen = .{
        .set_default = answer.set_default,
        .intent = .{ .store = if (self.target.slice().len == 0) self.selectors.store else self.target.slice(), .provider = answer.provider, .model = answer.model },
        .setup = answer.setup,
    };
    return true;
}

fn activateDrawn(self: *Self, ctx: *vxfw.EventContext, action: core.Action) !void {
    return self.activateDrawnWithFault(ctx, action, null);
}
fn activateDrawnWithFault(self: *Self, ctx: *vxfw.EventContext, action: core.Action, form_fault: ?FormFault) !void {
    const choice = switch (landing.choose(self.state, .{
        .attempt = self.layout.drawn.attempt,
        .page = self.layout.drawn.page,
        .action = action,
    }, .{
        .worker = self.task.thread != null,
        .publishing = self.handoff.publishing(),
        .form = self.form != null,
        .frozen = self.run.authority(),
    })) {
        .stale => return,
        .unavailable => {
            ctx.redraw = true;
            return;
        },
        .publishing => {
            self.issue = "Finishing publication. Its saved result cannot be cancelled.";
            ctx.redraw = true;
            return;
        },
        .ready => |ready_| ready_,
    };
    const plan = choice.activation;
    if (plan.stage_receipt) {
        self.stageReceipt(null) catch {
            self.issue = "Previous sign-in details could not be retained. Exit Rui to report them before retrying.";
            ctx.redraw = true;
            return;
        };
    }
    if (choice.freeze) |capture| {
        if (!try self.freeze(capture)) {
            ctx.redraw = true;
            return;
        }
    }
    if (choice.replace_form) self.closeForm();
    self.state = choice.next;
    if (plan.wipe_key) if (self.form) |mapped| mapped.value.wipeKey();
    if (plan.open_form) {
        _ = self.ensureFormWithFault(form_fault) catch |err| {
            self.attempt = .key;
            return self.setupFailed(ctx, .form, err);
        };
        self.issue = null;
    }
    try self.apply(ctx, choice.effect);
    ctx.consumeAndRedraw();
}

fn apply(self: *Self, ctx: *vxfw.EventContext, effect: core.Effect) !void {
    switch (effect) {
        .none => {},
        .start => |attempt| try self.begin(ctx, attempt),
        .cancel => self.cancel(),
        .named => |choice| try self.on_named.?(self.userdata.?, ctx, choice),
        .close => {
            if (self.form) |mapped| mapped.value.wipeKey();
            if (self.on_close) |close| try close(self.userdata.?, ctx);
        },
        .callback => self.editAddress(.confirm),
        .copy => |code| try self.copyClipboard(ctx, code.slice()),
        .copy_text => |text| try self.copyClipboard(ctx, text),
        .open => |link_| {
            const init_ = self.init orelse return;
            const opener = @import("os").linkOpener(init_.environ_map) orelse {
                self.issue = if (self.state.current() == .browser) "No browser opener is available. Copy URL to open it manually." else "No browser opener is available. Open the displayed URL manually.";
                return;
            };
            opener.open(init_.io, link_) catch {
                self.issue = if (self.state.current() == .browser) "Couldn't open a browser. Copy URL to open it manually." else "Couldn't open a browser. Open the displayed URL manually.";
                return;
            };
            self.issue = null;
        },
    }
}
fn copyClipboard(self: *Self, ctx: *vxfw.EventContext, text: []const u8) !void {
    try self.clipboard.text(ctx, text);
    self.issue = "Sent to clipboard";
}

fn editAddress(self: *Self, change: Edit) void {
    const mapped = self.browser orelse return;
    const locked = self.task.thread != null;
    if (locked) self.exchange.lockUncancelable(self.init.?.io);
    defer if (locked) self.exchange.unlock(self.init.?.io);
    mapped.value.edit(change);
}
fn formEvent(self: *Self, field: core.Field, input: vxfw.Event, pasting: bool) !void {
    if (!self.layout.drawn.shown().formEditable(self.state, self.task.thread != null)) return;
    const form = try self.ensureForm();
    const editor = form.editor(field);
    _ = @import("panel_editor.zig").event(editor, input, pasting, &self.issue);
    if (input == .paste_end) {
        const text = editor.text();
        const trimmed = api_key.trimNewline(text);
        if (trimmed.len != text.len) {
            _ = editor.set(trimmed, @min(editor.cursor(), trimmed.len));
            const bank: []u8 = switch (field) {
                .base => &form.base_bank,
                .key => &form.key_bank,
                .model => &form.model_bank,
            };
            std.crypto.secureZero(u8, bank[trimmed.len..]);
        }
    }
}
fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    if (input == .tick) return self.advance(ctx);
    if (input == .mouse_enter or input == .mouse_leave) return;
    defer ctx.consumeEvent();
    if (try self.pasteEvent(ctx, input)) return;
    switch (input) {
        .mouse => |mouse| try self.mouseEvent(ctx, mouse),
        .key_press => |key| try self.keyEvent(ctx, input, key),
        else => {},
    }
}

fn pasteEvent(self: *Self, ctx: *vxfw.EventContext, input: vxfw.Event) !bool {
    if (self.state.setup().form == .anthropic and self.state.current() == .api and self.paste != .ignore) {
        const focused = self.layout.drawn.shown().activeField(self.state, self.task.thread != null) == .key;
        const paste = @import("panel_editor.zig").KeyPaste.check(input, self.paste == .field, focused, &self.issue);
        if (paste == .cancel) if (self.form) |form| form.value.wipeKey();
        if (paste != .proceed) {
            self.paste = .ignore;
            ctx.redraw = true;
        }
    }
    switch (input) {
        .focus_out => if (self.paste == .none) return false,
        .paste_start => {
            if (self.paste == .ignore) return true;
            self.paste = self.paste.next(.{ .paste_start = self.layout.drawn.shown().pasteTarget(self.state, self.task.thread != null) });
            if (self.paste == .field) try self.formEvent(self.paste.field, input, true);
            return true;
        },
        .paste_end => {},
        else => {
            if (self.paste == .none) return false;
            try self.pastedKey(input);
            ctx.redraw = true;
            return true;
        },
    }
    if (self.paste == .field) try self.formEvent(self.paste.field, input, false);
    self.paste = self.paste.next(if (input == .focus_out) .focus_out else .paste_end);
    ctx.redraw = true;
    return true;
}

fn pastedKey(self: *Self, input: vxfw.Event) !void {
    if (input != .key_press) return;
    switch (self.paste) {
        .field => |field| try self.formEvent(field, input, true),
        .callback => if (self.layout.drawn.shown().onCallback(self.state)) {
            if (input.key_press.text) |text| self.editAddress(.{ .append = text });
        },
        else => {},
    }
}

fn mouseEvent(self: *Self, ctx: *vxfw.EventContext, mouse: vaxis.Mouse) !void {
    if (mouse.type != .press or mouse.button != .left) return;
    for (self.layout.drawn.hits) |hit| {
        if (mouse.row == hit.row and mouse.col >= hit.start and mouse.col < hit.end) return self.activateDrawn(ctx, hit.action);
    }
}

fn keyEvent(self: *Self, ctx: *vxfw.EventContext, input: vxfw.Event, key: vaxis.Key) !void {
    const shown = self.layout.drawn.shown();
    const focus: sign_in_keys.Focus = .{
        .field = shown.activeField(self.state, self.task.thread != null),
        .action = self.layout.drawn.keyboardAction(self.state),
        .copy = self.layout.drawn.copy,
        .done = self.state.leavesOnEnter(),
    };
    switch (sign_in_keys.take(@import("keypress.zig").signInPress(key), focus)) {
        .none => {},
        .quit => ctx.quit = true,
        .activate => |action| try self.activateDrawn(ctx, action),
        .move => |forward| {
            _ = self.state.step(.{ .move = forward });
            ctx.redraw = true;
        },
        .field_enter => |field| {
            if (!shown.current(self.state)) return;
            const editor = (try self.ensureForm()).editor(field);
            if (@import("panel_editor.zig").event(editor, input, false, &self.issue) == .submit) _ = self.state.step(.{ .move = true });
            ctx.redraw = true;
        },
        .field_key => |field| {
            try self.formEvent(field, input, false);
            ctx.redraw = true;
        },
        .address => |change| {
            self.editAddress(switch (change) {
                .append => |text| .{ .append = text },
                .erase => .erase,
                .confirm => .confirm,
            });
            ctx.redraw = true;
        },
    }
}

const Button = struct { label: []const u8, control: core.Control, action: ?core.Action };
fn button(buttons: *std.ArrayList(Button), alloc: std.mem.Allocator, label: []const u8, control: core.Control, action: ?core.Action) !void {
    try buttons.append(alloc, .{ .label = try std.fmt.allocPrint(alloc, "[ {s} ]", .{label}), .control = control, .action = action });
}
const Row = Layout.Row;
fn append(rows: *std.ArrayList(Row), alloc: std.mem.Allocator, label: []const u8, value: []const u8, control: ?core.Control, action: ?core.Action) !void {
    try rows.append(alloc, .{ .label = label, .value = value, .control = control, .action = action });
}
fn editView(ctx: vxfw.DrawContext, editor: *const Editor, masked: bool, width: u16) !line.Viewport {
    if (width == 0) return .{ .text = "", .caret = 0 };
    if (masked) {
        const start = editor.cursor() -| (width - 1);
        const text = try ctx.arena.alloc(u8, @min(editor.text().len - start, width));
        @memset(text, '*');
        return .{ .text = text, .caret = @intCast(@min(editor.cursor() - start, width - 1)) };
    }
    return line.viewport(ctx, editor.text(), editor.cursor(), width, .codepoint);
}
fn appendEditor(rows: *std.ArrayList(Row), ctx: vxfw.DrawContext, label: []const u8, editor: *const Editor, field: core.Field, width: u16, placeholder: []const u8) !void {
    const view = try editView(ctx, editor, field == .key, width);
    try append(rows, ctx.arena, label, if (editor.text().len == 0) placeholder else view.text, switch (field) {
        .base => .base,
        .key => .key,
        .model => .model,
    }, .{ .field = field });
    rows.items[rows.items.len - 1].caret = view.caret;
}

fn hostCommand(alloc: std.mem.Allocator, operation: []const u8, store: []const u8) std.mem.Allocator.Error![]const u8 {
    var writer: std.Io.Writer.Allocating = .init(alloc);
    errdefer writer.deinit();
    writer.writer.print("rui host {s} --store ", .{operation}) catch return error.OutOfMemory;
    @import("TerminalText.zig").writeShellWord(&writer.writer, store) catch return error.OutOfMemory;
    return writer.written();
}
fn appendWrapped(rows: *std.ArrayList(Row), ctx: vxfw.DrawContext, label: []const u8, text: []const u8, control: core.Control, action: core.Action, width: u16) !void {
    try appendLines(rows, ctx, label, text, control, action, width, .cells);
}
fn appendProse(rows: *std.ArrayList(Row), ctx: vxfw.DrawContext, label: []const u8, text: []const u8, width: u16) !void {
    try appendLines(rows, ctx, label, text, null, null, width, .words);
}
fn appendLines(rows: *std.ArrayList(Row), ctx: vxfw.DrawContext, label: []const u8, text: []const u8, control: ?core.Control, action: ?core.Action, width: u16, breaks: enum { cells, words }) !void {
    const value_width = Panel.valueWidth(width);
    var at: usize = 0;
    var first = true;
    while (first or (at < text.len and value_width > 0)) {
        var part = if (value_width > 0) line.fit(ctx, text[at..], value_width).text else "";
        if (breaks == .words and at + part.len < text.len and text[at + part.len] != ' ') {
            if (std.mem.lastIndexOfScalar(u8, part, ' ')) |space| part = part[0 .. space + 1];
        }
        if (!first and part.len == 0) break;
        const shown = if (breaks == .words) std.mem.trimEnd(u8, part, " ") else part;
        if (first) try append(rows, ctx.arena, label, shown, control, action) else try append(rows, ctx.arena, "", shown, null, if (action) |act| if (act == .open) act else null else null);
        at += part.len;
        if (breaks == .words) while (at < text.len and text[at] == ' ') : (at += 1) {};
        first = false;
    }
}

fn pasteStatus(self: *const Self, a: std.mem.Allocator) std.mem.Allocator.Error!?[]const u8 {
    if (self.state.current() != .api) return null;
    const mapped = self.form orelse return null;
    const field = mapped.value.refusedField() orelse return null;
    return try std.fmt.allocPrint(a, "Paste refused in {s}. Press Enter or edit it to continue.", .{Form.label(field)});
}
const Seen = core.Seen;
fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const size = ctx.max.size();
    self.layout.drawn = .{ .attempt = self.state.attemptNumber(), .page = std.meta.activeTag(self.state.current()) };
    if (size.width == 0 or size.height == 0) return .{ .size = size, .widget = self.widget(), .buffer = &.{}, .children = &.{} };
    var seen: Seen = .{};
    {
        const locked = self.task.thread != null;
        if (locked) self.exchange.lockUncancelable(self.init.?.io);
        defer if (locked) self.exchange.unlock(self.init.?.io);
        seen.code = self.code;
        if (self.browser) |mapped| seen = .{
            .code = self.code,
            .browser_link = try ctx.arena.dupe(u8, mapped.value.link.slice()),
            .browser_typed = mapped.value.typed(),
            .browser_checking = mapped.value.checking,
            .browser_stray = mapped.value.stray,
        };
    }
    if (self.state.current() == .method and self.init != null and self.ready != null) seen.readiness = self.ready.?(self.init.?, self.target.slice());
    return self.drawSeen(ctx, self.widget(), seen);
}
fn drawSeen(self: *Self, ctx: vxfw.DrawContext, owner: vxfw.Widget, seen: Seen) std.mem.Allocator.Error!vxfw.Surface {
    const size = ctx.max.size();
    const look = self.palette();
    const fit = Dialog.bound(size);
    const room = fit.width;
    var rows: std.ArrayList(Row) = .empty;
    var buttons: std.ArrayList(Button) = .empty;
    var code_field: ?usize = null;
    const a = ctx.arena;
    const account_column = 3 + "Custom connection".len + 2;
    const compact = Panel.valueEnd(room) < account_column + "Use your subscription".len;
    const title: []const u8 = switch (self.state.current()) {
        .account => if (self.state.setup().set_default) "Welcome to Rui" else "Add connection",
        .method => "ChatGPT account",
        .api => if (self.state.setup().form == .anthropic) "Connect to Anthropic" else "Connect with an API key",
        .browser => "Continue in your browser",
        .device => "Use a device code",
        .stopping => "Stopping sign-in",
        .saving => "Connecting",
        .failed => "Sign-in needs attention",
        .pending => "Saved, not active",
        .connected => "Connected",
    };
    const code = seen.code;
    const browser_link = seen.browser_link;
    const browser_typed = seen.browser_typed;
    const browser_checking = seen.browser_checking;
    const browser_stray = seen.browser_stray;
    const device_link = "https://auth.openai.com/codex/device";
    switch (self.state.current()) {
        .account => {
            try append(&rows, a, "ChatGPT", if (compact) "Your plan" else "Use your subscription", .chatgpt, .{ .choose = .subscription });
            try append(&rows, a, "OpenAI API key", if (compact) "Metered" else "Pay by usage", .api_key, .{ .choose = .api_key });
            if (self.state.offers(.anthropic)) try append(&rows, a, "Anthropic API key", if (compact) "Claude" else "Use Claude", .anthropic, .{ .choose = .anthropic });
            if (self.state.offers(.custom)) try append(&rows, a, "Custom connection", if (self.state.setup().set_default) (if (compact) "Base URL" else "Responses API URL") else if (compact) "Named API" else "Name a provider", .custom, .{ .choose = .custom });
        },
        .method => {
            if (self.state.offers(.browser)) try append(&rows, a, "Browser", if (compact) "This computer" else "Recommended on this computer.", .browser, .{ .method = .browser });
            if (self.state.offers(.device)) try append(&rows, a, "Device code", if (compact) "SSH or remote" else "For SSH or another device.", .device, .{ .method = .device });
            if (self.state.offers(.reuse)) {
                const readiness = seen.readiness;
                const usable: ?core.Provider = if (readiness.get(provider_route.nameOf(.chatgpt)).usable()) .chatgpt else if (readiness.get(provider_route.nameOf(.codex)).usable()) .codex else null;
                try append(&rows, a, "Use saved login", if (usable != null) (if (compact) "Local login" else "Reuse this account's local sign-in") else if (compact) "Unavailable" else "No usable saved ChatGPT sign-in", .reuse, if (usable) |provider| .{ .reuse = provider } else null);
            }
        },
        .api => {
            if (self.form) |mapped| {
                const form = mapped.value;
                const field_width = Panel.valueWidth(room) -| 1;
                if (self.state.setup().form == .anthropic) {
                    try appendEditor(&rows, ctx, Form.label(.key), &form.key, .key, field_width, "Paste your Anthropic API key");
                } else {
                    const custom = self.state.offers(.base);
                    if (custom) try appendEditor(&rows, ctx, Form.label(.base), &form.base, .base, field_width, "HTTPS base URL");
                    try appendEditor(&rows, ctx, Form.label(.key), &form.key, .key, field_width, if (form.openai.reusable) "Existing source (type to replace)" else "Paste your API key");
                    try appendEditor(&rows, ctx, Form.label(.model), &form.model, .model, field_width, if (custom) "Required for custom services" else @import("product_defaults.zig").recommended_model);
                }
                try button(&buttons, a, "Connect", .connect, .connect);
            }
        },
        .browser => {
            const value_width = Panel.valueWidth(room);
            const link_label = try text_cut.fit(browser_link, value_width, .head, .of(self.caps.drawsUnicode()), ctx.widthMethod()).text(a);
            try append(&rows, a, "Sign-in URL", if (browser_link.len != 0) link_label else glyphs.text(self.caps.drawsUnicode(), "Connecting to ChatGPT…"), .link, if (browser_link.len != 0) .{ .open = browser_link } else null);
            const mask = try a.alloc(u8, @min(browser_typed, Panel.valueWidth(room) -| 1));
            @memset(mask, '*');
            try append(&rows, a, "Paste callback", if (browser_typed != 0) mask else if (browser_stray) "Not the sign-in address. Paste again." else if (browser_checking) glyphs.text(self.caps.drawsUnicode(), "Checking address…") else "Paste final browser address, then enter", .callback, .callback);
            try button(&buttons, a, "Open browser", .open_page, if (browser_link.len != 0) .{ .open = browser_link } else null);
            try button(&buttons, a, "Copy URL", .copy_url, if (browser_link.len != 0) .{ .copy_url = browser_link } else null);
            try button(&buttons, a, if (!self.state.setup().switch_method) "Cancel" else "Change method", .switch_method, .switch_method);
        },
        .device => {
            try appendWrapped(&rows, ctx, "Open URL", device_link, .link, .{ .open = device_link }, room);
            code_field = rows.items.len;
            try append(&rows, a, "Code", if (code.slice().len != 0) try a.dupe(u8, code.slice()) else glyphs.text(self.caps.drawsUnicode(), "Waiting for code…"), null, null);
            try button(&buttons, a, "Copy code", .copy_code, if (code.slice().len != 0) .{ .copy = code } else null);
            try button(&buttons, a, "Open browser", .open_page, .{ .open = device_link });
            try button(&buttons, a, if (!self.state.setup().switch_method) "Cancel" else "Change method", .switch_method, .switch_method);
        },
        .stopping => try append(&rows, a, "Please wait", glyphs.text(self.caps.drawsUnicode(), "Ending the sign-in…"), null, null),
        .saving => {
            try append(&rows, a, "Please wait", glyphs.text(self.caps.drawsUnicode(), "Saving your sign-in…"), null, null);
        },
        .failed => |failure| {
            try append(&rows, a, "Result", failure.failure.words(), null, null);
            if (self.launchSummary()) |report| try append(&rows, a, "Host", report.words(), null, null);
            try button(&buttons, a, "Retry", .retry, .retry);
        },
        .pending => {
            try append(&rows, a, "Saved", "The Host has not loaded the saved settings.", null, null);
            try append(&rows, a, "Warning", "Pause interrupts ALL chats on this Store.", null, null);
            const pause_command = try hostCommand(a, "pause", self.target.slice());
            const start_command = try hostCommand(a, "start", self.target.slice());
            try appendWrapped(&rows, ctx, "Copy pause cmd", pause_command, .pause_command, .{ .command = pause_command }, room);
            try appendWrapped(&rows, ctx, "Copy start cmd", start_command, .start_command, .{ .command = start_command }, room);
            if (self.launchSummary()) |report| try append(&rows, a, "Host", report.words(), null, null);
            try button(&buttons, a, "Recheck", .recheck, .recheck);
            try button(&buttons, a, "Return", .close, .close);
        },
        .connected => {
            try append(&rows, a, "Connected", "New chats use this sign-in.", null, null);
        },
    }
    if (try self.pasteStatus(a)) |message| {
        try appendProse(&rows, ctx, "Status", message, room);
    } else if (self.issue) |issue| try appendProse(&rows, ctx, "Status", issue, room);
    const fields = try a.alloc(Panel.Field, rows.items.len);
    const labels = try a.alloc([]const u8, buttons.items.len);
    var selected: usize = 0;
    for (rows.items, fields, 0..) |row, *field, i| {
        field.* = .{ .label = row.label, .value = row.value, .selectable = row.control != null or row.action != null };
        if (row.control != null and row.control == self.state.focused()) {
            selected = i;
            self.layout.drawn.focused = if (row.action) |action| .{ .control = row.control.?, .action = action } else null;
        }
    }
    var button_width: usize = 3;
    for (buttons.items, labels, 0..) |entry, *label, i| {
        label.* = entry.label;
        button_width += @as(usize, ctx.stringWidth(entry.label)) + if (i == 0) @as(usize, 0) else 5;
        if (entry.control == self.state.focused()) {
            selected = rows.items.len + i;
            self.layout.drawn.focused = if (entry.action) |action| .{ .control = entry.control, .action = action } else null;
        }
    }
    var footer_surface: ?vxfw.Surface = null;
    if (room > 6 and self.state.current() == .device) {
        const footer = try a.create(vxfw.Text);
        footer.* = .{ .text = comptime std.fmt.comptimePrint("{u} copies code. Esc back.", .{keymap.letter(.copy_code)}), .style = look.quiet };
        const natural = try footer.draw(ctx.withConstraints(.{}, .{ .width = room - 6 }));
        if (natural.size.height + 3 + size.height - fit.height <= size.height) footer_surface = natural;
    }
    const footer_height = if (footer_surface) |surface| surface.size.height else @as(u16, 0);
    var panel: Panel = .{
        .props = .{
            .title = title,
            .subtitle = self.state.subtitle(),
            .unicode = self.caps.drawsUnicode(),
            .fields = fields,
            .actions = labels,
            .action_gap = 1,
            .stacked_actions = button_width > room,
            .top_rule = !Dialog.framed(size),
            .centered_heading = true,
            .field_value_column = if (self.state.current() == .account) account_column else Panel.value_column,
            .style = .{
                .ground = look.ground,
                .selection = look.selection,
                .quiet = look.quiet,
                .title = look.title,
                .rule = look.rule(.horizontal),
            },
        },
        .cursor = .{ .selected = selected },
        .scroll = self.layout.scroll,
    };
    const panel_surface = try panel.widget().draw(ctx.withConstraints(.{}, .{ .width = room, .height = fit.height - footer_height }));
    const width = @max(panel_surface.size.width, if (footer_surface) |surface| surface.size.width + 6 else 0);
    const height = panel_surface.size.height + footer_height;
    const origin = Dialog.origin(size, .{ .width = width, .height = height });
    var child = try vxfw.Surface.init(ctx.cell_arena, owner, .{ .width = width, .height = height });
    @memset(child.buffer, .{ .style = look.ground });
    for (0..panel_surface.size.height) |row| @memcpy(child.buffer[row * width ..][0..panel_surface.size.width], panel_surface.buffer[row * panel_surface.size.width ..][0..panel_surface.size.width]);
    child.cursor = panel_surface.cursor;
    const extra: usize = @intFromBool(footer_surface != null);
    const parts = try a.alloc(vxfw.SubSurface, panel_surface.children.len + extra);
    @memcpy(parts[0..panel_surface.children.len], panel_surface.children);
    if (footer_surface) |surface| parts[parts.len - 1] = .{ .origin = .{ .row = @intCast(panel_surface.size.height), .col = 3 }, .surface = surface };
    child.children = parts;
    self.layout.scroll = panel.scroll;
    if (code_field) |index| if (panel.fieldRow(index) != null and code.slice().len != 0 and ctx.stringWidth(code.slice()) <= Panel.valueWidth(width)) {
        self.layout.drawn.copy = code;
    };
    var hits: std.ArrayList(Hit) = .empty;
    var focused_visible = false;
    for (panel.targets) |target_| {
        const field = target_.index < rows.items.len;
        const action_ = if (field) rows.items[target_.index].action else buttons.items[target_.index - rows.items.len].action;
        if (field) if (rows.items[target_.index].caret) |caret| {
            if (target_.index == selected and Panel.valueWidth(width) > 0) child.cursor = .{ .row = target_.row, .col = @min(Panel.valueEnd(width) - 1, Panel.value_column + caret) };
        };
        if (action_) |action| {
            if (action == .copy and self.layout.drawn.copy == null) continue;
            if (target_.index == selected) focused_visible = true;
            if (action == .open and field) {
                const linked = @import("ConversationViewport.zig").linkedSegment(rows.items[target_.index].value, look.ground, action.open);
                for (@min(Panel.value_column, Panel.valueEnd(width))..Panel.valueEnd(width)) |col| child.buffer[@as(usize, target_.row) * width + col].link = linked.link;
            }
            try hits.append(a, .{ .row = @intCast(origin.row + target_.row), .start = @intCast(origin.col + target_.start), .end = @intCast(origin.col + target_.end), .control = if (field) rows.items[target_.index].control else null, .action = action });
        }
    }
    if (height <= 2) {
        @memset(child.buffer, .{ .style = look.ground });
        const selected_action = if (selected < rows.items.len) rows.items[selected].action else buttons.items[selected - rows.items.len].action;
        const selected_label = if (selected < rows.items.len) rows.items[selected].label else buttons.items[selected - rows.items.len].label;
        if (selected_action != null and selected_action.? == .copy and selected_action.?.copy.len <= width) {
            self.layout.drawn.copy = selected_action.?.copy;
            _ = line.paint(ctx, child, try a.dupe(u8, selected_action.?.copy.slice()), 0, 0, look.selection, width);
        } else if (selected_action != null and selected_action.? == .field and self.form != null) {
            const field = selected_action.?.field;
            const view = try editView(ctx, self.form.?.value.editor(field), field == .key, width);
            _ = line.paint(ctx, child, view.text, 0, 0, look.selection, width);
            child.cursor = .{ .row = 0, .col = view.caret };
        } else {
            if (self.state.current() == .device) self.layout.drawn.copy = null;
            _ = line.paint(ctx, child, selected_label, 0, 0, look.selection, width);
        }
        if (selected_action) |action| {
            if (action != .copy or self.layout.drawn.copy != null) {
                try hits.append(a, .{ .row = @intCast(origin.row), .start = @intCast(origin.col), .end = @intCast(origin.col + width), .action = action });
                focused_visible = true;
            }
        }
    }
    self.layout.drawn.hits = hits.items;
    if (!focused_visible) self.layout.drawn.focused = null;
    const laid = try self.hold.lay(ctx, owner, look, child, size, .{ .leave = Dialog.leave_key }, @backingInt(std.meta.activeTag(self.state.current())));
    if (self.hold.leave) |spot| {
        try hits.append(a, .{ .row = spot.row, .start = spot.col, .end = spot.col + spot.width, .action = .back });
        self.layout.drawn.hits = hits.items;
    }
    return laid;
}

fn palette(self: *const Self) Dialog.Look {
    return .of(self.caps.*);
}

const default_caps: Caps = .{};

const BrowserRig = struct {
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    arena: std.heap.ArenaAllocator,
    argv: [1][*:0]const u8 = .{"rui"},
    page: Self = .{},
    ctx: vxfw.EventContext = undefined,

    fn open(self: *BrowserRig) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var home_bytes: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = home_bytes[0..try self.tmp.dir.realPath(std.testing.io, &home_bytes)];
        self.env = .init(std.testing.allocator);
        errdefer self.env.deinit();
        try self.env.put("HOME", home);
        try self.env.put("RUI_TEST_LOGIN", "waiting");
        self.arena = .init(std.testing.allocator);
        const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &self.argv }, .environ = .empty }, .arena = &self.arena, .gpa = std.testing.allocator, .io = std.testing.io, .environ_map = &self.env, .preopens = .empty };
        self.page = .{ .init = init, .ready = missing, .scratch = testingScratch };
        self.ctx = .{ .io = std.testing.io, .alloc = self.arena.allocator(), .cmds = .empty };
    }

    fn close(self: *BrowserRig) void {
        self.page.stop() catch @panic("browser attempt escaped its test");
        std.debug.assert(self.page.browser == null);
        self.arena.deinit();
        self.env.deinit();
        self.tmp.cleanup();
    }

    fn missing(_: std.process.Init, _: []const u8) core.Readinesses {
        return .initFill(.missing);
    }

    fn send(self: *BrowserRig, bytes: []const u8) !void {
        var events: @import("testing/app_events.zig").Events = .init(bytes);
        while (events.next()) |input| {
            _ = try testingDraw(&self.page, self.arena.allocator(), 90, 28);
            try self.page.widget().handleEvent(&self.ctx, input);
        }
    }

    fn wait(self: *BrowserRig, comptime condition: fn (*Self) bool) !void {
        const poll = @import("test_poll");
        try poll.waitUntil(std.testing.io, poll.after(std.testing.io, .fromSeconds(10)), &self.page, condition);
    }

    fn browserField(page: *Self, comptime field: []const u8) bool {
        page.exchange.lockUncancelable(page.init.?.io);
        defer page.exchange.unlock(page.init.?.io);
        const browser = (page.browser orelse return false).value;
        return if (comptime std.mem.eql(u8, field, "link")) browser.link.len != 0 else @field(browser, field);
    }

    fn linked(page: *Self) bool {
        return browserField(page, "link");
    }

    fn strayed(page: *Self) bool {
        return browserField(page, "stray");
    }

    fn deviceCode(page: *Self) bool {
        page.exchange.lockUncancelable(page.init.?.io);
        defer page.exchange.unlock(page.init.?.io);
        return page.code.len != 0;
    }

    fn port(self: *BrowserRig) ![]const u8 {
        const link = self.page.browser.?.value.link.slice();
        const at = (std.mem.indexOf(u8, link, "127.0.0.1%3A") orelse return error.TestUnexpectedResult) + "127.0.0.1%3A".len;
        var end = at;
        while (end < link.len and std.ascii.isDigit(link[end])) end += 1;
        return try self.arena.allocator().dupe(u8, link[at..end]);
    }
};

fn testingDraw(page: *Self, alloc: std.mem.Allocator, width: u16, height: u16) !vxfw.Surface {
    return page.widget().draw(.{ .arena = alloc, .cell_arena = alloc, .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} });
}
fn testingSend(page: *Self, ctx: *vxfw.EventContext, bytes: []const u8, width: u16, height: u16) !void {
    var events: @import("testing/app_events.zig").Events = .init(bytes);
    while (events.next()) |input| {
        _ = try testingDraw(page, ctx.alloc, width, height);
        try page.widget().handleEvent(ctx, input);
    }
}
fn testingText(surface: vxfw.Surface, alloc: std.mem.Allocator) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (surface.buffer) |cell| try text.appendSlice(alloc, cell.char.grapheme);
    for (surface.children) |child| try text.appendSlice(alloc, try testingText(child.surface, alloc));
    return text.items;
}
fn testingActivation(init_: std.process.Init) !Activation {
    var answer: Activation = .{ .binding = .{}, .store = .{} };
    try answer.binding.provider.set("openai");
    try answer.binding.model.set(@import("product_defaults.zig").recommended_model);
    try answer.store.set(init_.environ_map.get("HOME").?);
    return answer;
}
fn testingCompleted(page: *Self) bool {
    return page.task.completed();
}

test "SUI-134 Sign-in departure keeps a handover's unconfirmed certainty" {
    var launch: host_launch.Result = .failed(.setup, error.HostRestartFailed);
    host_start.handoverFailed(&launch, .{ .outcome = .{ .unconfirmed = .verifying } });
    var page: Self = .{
        .state = .{ .page = .{ .saving = .existing } },
        .run = .{ .outcome = .{ .published = .{ .defaults = {}, .activation = .{ .binding = .{}, .store = .{}, .launch = launch } } } },
    };
    var report: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer report.deinit();
    try std.testing.expectError(error.HostRestartUnconfirmed, page.stopTo(&report.writer));
}

test "Sign-in guided fields keep edits focus caret masking and paste authority" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    var page: Self = .{};
    defer page.closeForm();
    try testingSend(&page, &ctx, "\t\t\t\r\t", 90, 28);
    try std.testing.expect(page.state.page == .api and page.state.focus == .key);
    try testingSend(&page, &ctx, "\x1b[200~sk-private-key\n\x1b[201~", 90, 28);
    try std.testing.expect(page.task.thread == null and page.state.page == .api);
    const form = page.form.?.value;
    try std.testing.expectEqualStrings("sk-private-key", form.key.text());
    var surface = try testingDraw(&page, ctx.alloc, 90, 28);
    var text = try testingText(surface, ctx.alloc);
    try std.testing.expect(std.mem.indexOf(u8, text, "sk-private-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "**************") != null);
    try std.testing.expect(surface.children[0].surface.cursor != null);
    try testingSend(&page, &ctx, "\x1b[D\x7fX", 90, 28);
    try std.testing.expectEqualStrings("sk-private-kXy", form.key.text());
    try testingSend(&page, &ctx, "\x1b[Z", 90, 28);
    try std.testing.expectEqual(core.Control.base, page.state.focus);
    _ = form.base.set("https://custom.invalid/v1", "https://custom.invalid/v1".len);
    try testingSend(&page, &ctx, "\t\t", 90, 28);
    try std.testing.expectEqual(core.Control.model, page.state.focus);
    try testingSend(&page, &ctx, "\x1b[200~c\t\r\x1b[201~", 90, 28);
    try std.testing.expectEqual(core.Control.model, page.state.focus);
    try std.testing.expect(page.task.thread == null and page.state.page == .api);
    _ = form.model.set("service-model", "service-model".len);
    form.model.release();
    try std.testing.expect(try page.freeze(.form));
    try std.testing.expectEqualStrings("service-model", page.run.frozen.?.intent.model.?);
    try std.testing.expect(page.run.frozen.?.setup.save.change == .add);
    @memset(&form.key_bank, 'q');
    form.wipeKey();
    for (form.key_bank) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    _ = form.key.set("secret", 3);
    page.state.focus = .key;
    for ([_]u16{ 1, 2 }) |height| {
        surface = try testingDraw(&page, ctx.alloc, 8, height);
        text = try testingText(surface, ctx.alloc);
        try std.testing.expect(std.mem.indexOf(u8, text, "secret") == null);
        try std.testing.expect(surface.children[0].surface.cursor != null);
    }
}

test "Sign-in accepts a visible provider immediately but editing requires committed focus" {
    const Input = struct {
        fn send(page: *Self, ctx: *vxfw.EventContext, bytes: []const u8) !void {
            var events: @import("testing/app_events.zig").Events = .init(bytes);
            while (events.next()) |input| try page.widget().handleEvent(ctx, input);
        }
    };
    {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        var page: Self = .{};
        defer page.closeForm();
        _ = try testingDraw(&page, ctx.alloc, 90, 28);
        try Input.send(&page, &ctx, "\t\r");
        try std.testing.expect(page.state.page == .api and page.task.thread == null);
    }
    {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        var page: Self = .{ .state = .{ .page = .api, .destination = .custom, .focus = .key } };
        defer page.closeForm();
        const form = try page.ensureForm();
        _ = form.key.set("sk-before", "sk-before".len);
        _ = form.base.set("https://before.example/v1", "https://before.example/v1".len);
        _ = form.model.set("model-before", "model-before".len);
        _ = try testingDraw(&page, ctx.alloc, 90, 28);
        try Input.send(&page, &ctx, "\t\rchanged\x1b[200~pasted\x1b[201~");
        try std.testing.expect(page.state.page == .api and page.state.attempt == 0 and page.run.frozen == null);
        try std.testing.expectEqualStrings("sk-before", form.key.text());
        try std.testing.expectEqualStrings("https://before.example/v1", form.base.text());
        try std.testing.expectEqualStrings("model-before", form.model.text());
        _ = try testingDraw(&page, ctx.alloc, 90, 28);
        try Input.send(&page, &ctx, "Z");
        try std.testing.expectEqualStrings("model-beforeZ", form.model.text());
    }
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    var page: Self = .{ .state = .{ .page = .browser, .focus = .callback } };
    page.browser = try pages.Mapped(Browser).map();
    defer _ = page.closeBrowser();
    const browser = page.browser.?.value;
    browser.init();
    browser.edit(.{ .append = "before" });
    _ = try testingDraw(&page, ctx.alloc, 90, 28);
    try Input.send(&page, &ctx, "\t\rchanged\x1b[200~pasted\x1b[201~");
    try std.testing.expectEqualStrings("before", browser.entry[0..browser.len]);
    try std.testing.expectEqual(@as(usize, 0), browser.confirmed);
    page.state.focus = .callback;
    _ = try testingDraw(&page, ctx.alloc, 90, 28);
    try Input.send(&page, &ctx, "\x1b[200~");
    page.state.focus = .open_page;
    try Input.send(&page, &ctx, "pasted\x1b[201~");
    try std.testing.expectEqualStrings("before", browser.entry[0..browser.len]);
    page.state.focus = .callback;
    _ = try testingDraw(&page, ctx.alloc, 90, 28);
    try Input.send(&page, &ctx, "Z\r");
    try std.testing.expectEqualStrings("beforeZ\n", browser.entry[0..browser.len]);
    try std.testing.expectEqual(browser.len, browser.confirmed);
}

test "Sign-in queued edits cannot change frozen fields before redraw or worker join" {
    const Gate = struct {
        page: *Self,
        entered: std.Io.Event = .unset,
        released: std.Io.Event = .unset,
        key: core.Code = .{},
        base: core.Code = .{},
        model: core.Code = .{},

        fn ready(gate: *@This()) bool {
            return gate.entered.isSet();
        }
        fn run(raw: *anyopaque, task: *ClientTask) !void {
            const gate: *@This() = @ptrCast(@alignCast(raw));
            gate.entered.set(task.io);
            gate.released.waitUncancelable(task.io);
            const frozen = gate.page.run.frozen.?;
            try gate.key.set(frozen.setup.save.change.add.credential.pasted_key);
            try gate.base.set(frozen.setup.save.change.add.base_url);
            try gate.model.set(frozen.intent.model.?);
        }
    };
    {
        const bytes = "changed";
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        var page: Self = .{ .state = .{ .page = .api, .destination = .custom, .focus = .key } };
        defer page.closeForm();
        const form = try page.ensureForm();
        _ = form.key.set("sk-before", "sk-before".len);
        _ = form.base.set("https://before.example/v1", "https://before.example/v1".len);
        _ = form.model.set("model-before", "model-before".len);
        _ = try testingDraw(&page, ctx.alloc, 90, 28);
        var clicked = false;
        for (page.layout.drawn.hits) |hit| if (hit.action == .connect) {
            try page.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(hit.row), .col = @intCast(hit.start), .button = .left, .type = .press, .mods = .{} } });
            clicked = true;
            break;
        };
        try std.testing.expect(clicked and page.state.page == .saving and page.run.frozen != null);
        var gate: Gate = .{ .page = &page };
        try page.task.start(std.testing.io, &gate, Gate.run);
        defer {
            gate.released.set(std.testing.io);
            page.task.join() catch @panic("frozen form borrower failed");
        }
        const poll = @import("test_poll");
        try poll.waitUntil(std.testing.io, poll.after(std.testing.io, .fromSeconds(10)), &gate, Gate.ready);
        var events: @import("testing/app_events.zig").Events = .init(bytes);
        while (events.next()) |input| try page.widget().handleEvent(&ctx, input);
        try std.testing.expectEqualStrings("sk-before", form.key.text());
        try std.testing.expectEqualStrings("https://before.example/v1", form.base.text());
        try std.testing.expectEqualStrings("model-before", form.model.text());
        gate.released.set(std.testing.io);
        try page.task.join();
        try std.testing.expectEqualStrings("sk-before", gate.key.slice());
        try std.testing.expectEqualStrings("https://before.example/v1", gate.base.slice());
        try std.testing.expectEqualStrings("model-before", gate.model.slice());
        page.state.page = .api;
        page.state.focus = .key;
        events = .init(bytes);
        while (events.next()) |input| try page.widget().handleEvent(&ctx, input);
        try std.testing.expectEqualStrings("sk-before", form.key.text());
        try std.testing.expectEqualStrings("https://before.example/v1", form.base.text());
        try std.testing.expectEqualStrings("model-before", form.model.text());
        _ = try testingDraw(&page, ctx.alloc, 90, 28);
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = 'x', .text = "x" } });
        try std.testing.expectEqualStrings("sk-beforex", form.key.text());
    }
}

fn testingClickConnect(page: *Self, ctx: *vxfw.EventContext) !void {
    for (page.layout.drawn.hits) |hit| if (hit.action == .connect) {
        try page.widget().handleEvent(ctx, .{ .mouse = .{ .row = @intCast(hit.row), .col = @intCast(hit.start), .button = .left, .type = .press, .mods = .{} } });
        return;
    };
    return error.TestConnectNotDrawn;
}

fn testingStatusFor(page: *Self, ctx: *vxfw.EventContext) ![]const u8 {
    return testingText(try testingDraw(page, ctx.alloc, 90, 28), ctx.alloc);
}

test "SUI-63 Sign-in paste refusals block Connect until acknowledged in their field; typed refusals only report" {
    for (std.enums.values(core.Field)) |field| for ([_]bool{ false, true }) |paste| {
        errdefer std.debug.print("Sign-in refusal field={s} paste={}\n", .{ @tagName(field), paste });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        var page: Self = .{ .state = .{ .page = .api, .destination = .custom, .focus = switch (field) {
            .base => .base,
            .key => .key,
            .model => .model,
        } } };
        defer page.closeForm();
        const form = try page.ensureForm();
        _ = form.base.set("https://custom.invalid/v1", "https://custom.invalid/v1".len);
        _ = form.key.set("sk-valid", 8);
        _ = form.model.set("service-model", 13);
        _ = try testingDraw(&page, ctx.alloc, 90, 28);
        const editor = form.editor(field);
        const before = try arena.allocator().dupe(u8, editor.text());
        try testingSend(&page, &ctx, if (paste) "\x1b[200~\xff\x1b[201~" else "\xff", 90, 28);
        const status = try testingStatusFor(&page, &ctx);
        try std.testing.expectEqualStrings(before, editor.text());
        if (!paste) {
            try std.testing.expect(std.mem.indexOf(u8, status, " · text couldn't be entered") != null);
            try std.testing.expect(std.mem.indexOf(u8, status, "Paste refused") == null);
            try std.testing.expect(try page.freeze(.form));
            continue;
        }
        const label = switch (field) {
            .base => "Base URL",
            .key => "API key",
            .model => "Model ID",
        };
        const message = try std.fmt.allocPrint(arena.allocator(), "Paste refused in {s}.", .{label});
        try std.testing.expect(std.mem.indexOf(u8, status, message) != null);
        try testingClickConnect(&page, &ctx);
        try std.testing.expect(page.state.page == .api and page.task.thread == null and page.run.frozen == null);
        try testingSend(&page, &ctx, "\r", 90, 28);
        try std.testing.expect(std.mem.indexOf(u8, try testingStatusFor(&page, &ctx), "Paste refused") == null);
        try std.testing.expect(try page.freeze(.form));
    };
}

test "SUI-63 Sign-in Status shows the whole refusal at every width, breaking only between words" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]u16{ 46, 90, 140 }) |width| {
        errdefer std.debug.print("width={d}\n", .{width});
        var page: Self = .{ .state = .{ .page = .api, .destination = .custom, .focus = .key } };
        defer page.closeForm();
        _ = try page.ensureForm();
        _ = try testingDraw(&page, ctx.alloc, width, 30);
        try testingSend(&page, &ctx, "\x1b[200~\xff\x1b[201~", width, 30);
        const text = try testingText(try testingDraw(&page, ctx.alloc, width, 30), ctx.alloc);
        var words = std.mem.tokenizeScalar(u8, (try page.pasteStatus(ctx.alloc)).?, ' ');
        while (words.next()) |word| try std.testing.expect(std.mem.indexOf(u8, text, word) != null);
    }
}

test "SUI-63 Sign-in cross-field paste refusals name the locked field, block Connect and move focus to it until acknowledged there" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };

    errdefer std.debug.print("cross-field block 1\n", .{});
    {
        var page: Self = .{ .state = .{ .page = .api, .destination = .custom, .focus = .key } };
        defer page.closeForm();
        const form = try page.ensureForm();
        _ = form.base.set("https://custom.invalid/v1", "https://custom.invalid/v1".len);
        _ = form.key.set("sk-valid", 8);
        _ = form.model.set("service-model", 13);
        _ = try testingDraw(&page, ctx.alloc, 90, 28);
        try testingSend(&page, &ctx, "\x1b[200~\xff\x1b[201~", 90, 28);
        try testingSend(&page, &ctx, "\t", 90, 28);
        try testingSend(&page, &ctx, "q", 90, 28);
        try std.testing.expectEqual(core.Control.model, page.state.focus);
        try std.testing.expect(std.mem.indexOfScalar(u8, form.model.text(), 'q') != null);
        const status = try testingStatusFor(&page, &ctx);
        try std.testing.expect(std.mem.indexOf(u8, status, "Paste refused in API key.") != null);
        try testingClickConnect(&page, &ctx);
        try std.testing.expect(page.task.thread == null and page.run.frozen == null);
        try std.testing.expectEqual(core.Control.key, page.state.focus);
    }

    errdefer std.debug.print("cross-field block 2\n", .{});
    {
        var page: Self = .{ .state = .{ .page = .api, .destination = .custom, .focus = .key } };
        defer page.closeForm();
        const form = try page.ensureForm();
        _ = form.key.set("sk-valid", 8);
        _ = try testingDraw(&page, ctx.alloc, 90, 28);
        try testingSend(&page, &ctx, "\x1b[200~\xff\x1b[201~", 90, 28);
        try testingSend(&page, &ctx, "\x1b[200~zz\x1b[201~", 90, 28);
        try std.testing.expectEqualStrings("sk-valid", form.key.text());
        try std.testing.expect(form.key.rejected != null);
        try std.testing.expect(std.mem.indexOf(u8, try testingStatusFor(&page, &ctx), "Paste refused in API key.") != null);
        try std.testing.expect(!try page.freeze(.form));
    }
}

test "Sign-in choices subtitle footer and action buttons keep separate drawn keyboard and mouse authority, and the edge's esc leaves like Esc" {
    const Owner = struct {
        closed: usize = 0,
        fn close(raw: *anyopaque, _: *vxfw.EventContext) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.closed += 1;
        }
    };
    for ([_]u16{ 46, 140 }) |width| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        var owner: Owner = .{};
        var page: Self = .{ .userdata = &owner, .on_close = Owner.close };
        defer page.closeForm();
        _ = try page.ensureForm();
        try page.code.set("ABCD-1234");
        try page.target.set("/synthetic store");
        const account = try testingDraw(&page, ctx.alloc, width, 30);
        const text = try testingText(account, ctx.alloc);
        try std.testing.expectEqual(@as(usize, 5), page.layout.drawn.hits.len);
        try std.testing.expect(std.mem.indexOf(u8, text, "Choose account") == null and std.mem.indexOf(u8, text, "Navigation") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Sign in to begin.") != null and std.mem.indexOf(u8, text, "Tab / Shift-Tab") == null);
        try std.testing.expectEqual(@as(usize, 1), account.children[0].surface.children.len);
        const leave_hit = page.layout.drawn.hits[4];
        try std.testing.expect(leave_hit.action == .back and leave_hit.row > page.layout.drawn.hits[1].row + 1);
        try std.testing.expectEqualStrings("e", account.children[1].surface.readCell(@intCast(leave_hit.start - account.children[1].origin.col), @intCast(leave_hit.row - account.children[1].origin.row)).char.grapheme);
        try std.testing.expect(std.mem.indexOf(u8, text, "Close") == null);
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.escape } });
        try std.testing.expectEqual(@as(usize, 1), owner.closed);
        _ = try testingDraw(&page, ctx.alloc, width, 30);
        try page.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(leave_hit.row), .col = @intCast(leave_hit.start), .button = .left, .type = .press, .mods = .{} } });
        try std.testing.expectEqual(@as(usize, 2), owner.closed);
        const Case = struct { page: core.Page, labels: []const []const u8, controls: []const core.Control };
        const cases = [_]Case{
            .{ .page = .api, .labels = &.{"[ Connect ]"}, .controls = &.{.connect} },
            .{ .page = .browser, .labels = &.{ "[ Open browser ]", "[ Change method ]" }, .controls = &.{ .open_page, .switch_method } },
            .{ .page = .device, .labels = &.{ "[ Copy code ]", "[ Open browser ]", "[ Change method ]" }, .controls = &.{ .copy_code, .open_page, .switch_method } },
            .{ .page = .{ .failed = .{ .failure = .expired, .retry = .device } }, .labels = &.{"[ Retry ]"}, .controls = &.{.retry} },
            .{ .page = .pending, .labels = &.{ "[ Recheck ]", "[ Return ]" }, .controls = &.{ .recheck, .close } },
        };
        for (cases) |case| {
            page.state.page = case.page;
            for (case.controls, case.labels) |control, label| {
                page.state.focus = control;
                const frame = try testingDraw(&page, ctx.alloc, width, 30);
                try std.testing.expect(std.mem.indexOf(u8, try testingText(frame, ctx.alloc), label) != null);
                if (case.page == .browser and control == .open_page) {
                    try std.testing.expect(page.layout.drawn.focused == null);
                    continue;
                }
                try std.testing.expectEqual(control, page.layout.drawn.focused.?.control);
                var visible = false;
                for (page.layout.drawn.hits) |hit| {
                    try std.testing.expect(hit.row < 30 and hit.start < hit.end and hit.end <= width);
                    if (std.meta.activeTag(hit.action) == std.meta.activeTag(page.layout.drawn.focused.?.action)) visible = true;
                }
                try std.testing.expect(visible);
            }
        }
        for ([_]core.Page{ .api, .device }) |from| {
            page.state = .{ .page = from, .focus = .back };
            _ = try testingDraw(&page, ctx.alloc, width, 30);
            var clicked = false;
            for (page.layout.drawn.hits) |hit| if (hit.action == .back) {
                try page.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(hit.row), .col = @intCast(hit.start), .button = .left, .type = .press, .mods = .{} } });
                clicked = true;
                break;
            };
            try std.testing.expect(clicked);
            try std.testing.expectEqual(if (from == .device) @as(std.meta.Tag(core.Page), .method) else .account, std.meta.activeTag(page.state.page));
        }
    }
}

test "SUI-7 Sign-in copy preserves drawn browser and device values across input and layout domains" {
    {
        const url = "https://example.invalid/authorize?client_id=synthetic&state=synthetic&scope=example";
        const status = "Couldn't open a browser. Copy URL to open it manually.";
        for ([_]u16{ 46, 140 }) |width| {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            var page: Self = .{ .state = .{ .page = .browser, .focus = .callback }, .issue = status };
            page.browser = try pages.Mapped(Browser).map();
            defer _ = page.closeBrowser();
            page.browser.?.value.init();
            try page.browser.?.value.link.set(url);
            const frame = try testingDraw(&page, ctx.alloc, width, 30);
            const text = try testingText(frame, ctx.alloc);
            try std.testing.expect(std.mem.indexOf(u8, text, "[ Copy URL ]") != null);
            var compact: std.ArrayList(u8) = .empty;
            for (text) |byte| if (!std.ascii.isWhitespace(byte)) try compact.append(ctx.alloc, byte);
            try std.testing.expect(std.mem.indexOf(u8, compact.items, "Couldn'topenabrowser.CopyURLtoopenitmanually.") != null);
            try std.testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
            try testingSend(&page, &ctx, "\t\t\r", width, 30);
            try std.testing.expectEqual(@as(usize, 1), ctx.cmds.items.len);
            try std.testing.expectEqualStrings(url, ctx.cmds.items[0].copy_to_clipboard);
        }
    }
    {
        const url = "https://auth.openai.com/codex/device";
        for ([_]u16{ 46, 140 }) |width| {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            var page: Self = .{ .state = .{ .page = .device, .focus = .copy_code } };
            try page.code.set("ABCD-1234");
            const frame = try testingDraw(&page, ctx.alloc, width, 30);
            var readable: std.ArrayList(u8) = .empty;
            const dialog = frame.children[0].surface;
            var url_rows: usize = 0;
            for (0..dialog.size.height) |row| {
                var linked = false;
                for (0..dialog.size.width) |col| {
                    const cell = dialog.readCell(@intCast(col), @intCast(row));
                    if (cell.link.uri.len == 0) continue;
                    try std.testing.expectEqualStrings(url, cell.link.uri);
                    if (std.mem.eql(u8, cell.char.grapheme, " ")) continue;
                    try readable.appendSlice(ctx.alloc, cell.char.grapheme);
                    linked = true;
                }
                url_rows += @intFromBool(linked);
            }
            try std.testing.expectEqualStrings(url, readable.items);
            try std.testing.expectEqual(@as(usize, if (width == 46) 2 else 1), url_rows);
            try std.testing.expectEqualStrings("ABCD-1234", page.layout.drawn.copy.?.slice());
            try std.testing.expect(std.mem.indexOf(u8, try testingText(frame, ctx.alloc), "c copies code. Esc back.") != null);
            try std.testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
            var copied = false;
            for (page.layout.drawn.hits) |hit| if (hit.action == .copy) {
                try page.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(hit.row), .col = @intCast(hit.start), .button = .left, .type = .press, .mods = .{} } });
                copied = true;
                break;
            };
            try std.testing.expect(copied);
            try std.testing.expectEqual(@as(usize, 1), ctx.cmds.items.len);
            try std.testing.expectEqualStrings("ABCD-1234", ctx.cmds.items[0].copy_to_clipboard);
        }
    }
    {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        var page: Self = .{ .state = .{ .page = .device, .focus = .copy_code } };
        try page.code.set("ABCD-1234");
        _ = try testingDraw(&page, ctx.alloc, 90, 28);
        try std.testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
        try std.testing.expectEqualStrings("ABCD-1234", page.layout.drawn.copy.?.slice());
        try testingSend(&page, &ctx, "\x1b[200~c\r\x1b[201~", 90, 28);
        try std.testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
        try testingSend(&page, &ctx, "c", 90, 28);
        try std.testing.expectEqual(@as(usize, 1), ctx.cmds.items.len);
        try std.testing.expectEqualStrings("ABCD-1234", ctx.cmds.items[0].copy_to_clipboard);
        page.state.focus = .open_page;
        const tiny = try testingDraw(&page, ctx.alloc, 72, 3);
        try std.testing.expect(page.layout.drawn.copy == null);
        try std.testing.expect(std.mem.indexOf(u8, try testingText(tiny, ctx.alloc), "ABCD-1234") == null);
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = keymap.letter(.copy_code), .text = "c" } });
        try std.testing.expectEqual(@as(usize, 1), ctx.cmds.items.len);
        for ([_]u16{ 0, 1, 2, 3 }) |height| for ([_]u16{ 0, 1, 8, 9, 28, 72 }) |width| {
            page.state.focus = .copy_code;
            const frame = try testingDraw(&page, ctx.alloc, width, height);
            if (page.layout.drawn.copy != null) try std.testing.expect(std.mem.indexOf(u8, try testingText(frame, ctx.alloc), "ABCD-1234") != null);
        };
        for ([_]u16{ 27, 28, 29, 30, 31 }) |width| {
            page.state.focus = .copy_code;
            const frame = try testingDraw(&page, ctx.alloc, width, 30);
            try std.testing.expectEqual(width >= 30, page.layout.drawn.copy != null);
            if (page.layout.drawn.copy != null) try std.testing.expect(std.mem.indexOf(u8, try testingText(frame, ctx.alloc), "ABCD-1234") != null);
        }
    }

    for ([_]bool{ false, true }) |browser_method| for ([_]u16{ 46, 140 }) |width| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        var page: Self = .{ .state = .{ .page = if (browser_method) .browser else .device, .focus = if (browser_method) .copy_url else .copy_code } };
        try page.code.set("ABCD-1234");
        if (browser_method) {
            page.browser = try pages.Mapped(Browser).map();
            page.browser.?.value.init();
            try page.browser.?.value.link.set("https://example.invalid/?a=1&b=2");
        }
        defer _ = page.closeBrowser();
        _ = try testingDraw(&page, ctx.alloc, width, 30);
        try testingSend(&page, &ctx, "\x1b[200~c\r\x1b[201~", width, 30);
        try std.testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
        _ = try testingDraw(&page, ctx.alloc, 0, 0);
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        try std.testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
        _ = try testingDraw(&page, ctx.alloc, width, 30);
        const copy_tag: std.meta.Tag(core.Action) = if (browser_method) .copy_url else .copy;
        for (page.layout.drawn.hits) |hit| if (std.meta.activeTag(hit.action) == copy_tag) {
            try page.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(hit.row), .col = @intCast(hit.start), .button = .left, .type = .press, .mods = .{} } });
            break;
        };
        try std.testing.expectEqual(@as(usize, 1), ctx.cmds.items.len);
        try std.testing.expectEqualStrings(if (browser_method) "https://example.invalid/?a=1&b=2" else "ABCD-1234", ctx.cmds.items[0].copy_to_clipboard);
    };
}

test "Sign-in browser fails on a wrong answer, changes method only after the worker joins, and reports the failure once" {
    var rig: BrowserRig = undefined;
    try rig.open();
    defer rig.close();
    try rig.send("\r\r");
    try rig.wait(BrowserRig.linked);
    const link = rig.page.browser.?.value.link.slice();
    try std.testing.expect(std.mem.startsWith(u8, link, "http://127.0.0.1:1/"));
    try std.testing.expectEqual(@as(usize, 0), rig.ctx.cmds.items.len);
    const wrong = try std.fmt.allocPrint(rig.arena.allocator(), "http://127.0.0.1:{s}/auth/callback?code=wrong&state=not-this-login", .{try rig.port()});
    rig.page.editAddress(.{ .append = wrong });
    rig.page.editAddress(.confirm);
    try rig.wait(testingCompleted);
    {
        rig.page.exchange.lockUncancelable(rig.page.init.?.io);
        defer rig.page.exchange.unlock(rig.page.init.?.io);
        try std.testing.expect(rig.page.task.thread != null and rig.page.browser != null);
        try std.testing.expect(rig.page.browser.?.value.failure == .answer);
    }
    _ = try testingDraw(&rig.page, rig.ctx.alloc, 90, 28);
    try rig.page.activateDrawn(&rig.ctx, .switch_method);
    try std.testing.expect(rig.page.state.page == .stopping);
    try rig.page.advance(&rig.ctx);
    try std.testing.expect(rig.page.task.thread == null and rig.page.browser == null and rig.page.state.page == .method);
    try std.testing.expect(rig.page.run.outcome != null and rig.page.run.outcome.? == .failed and rig.page.run.outcome.?.failed.cause == error.Reported and rig.page.run.outcome.?.failed.shown == .answer);
    var report: std.Io.Writer.Allocating = .init(rig.arena.allocator());
    try std.testing.expectError(error.Reported, rig.page.stopTo(&report.writer));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report.written(), "Sign-in answer not valid. (Reported)"));
    try std.testing.expect(rig.page.task.thread == null and rig.page.browser == null and rig.page.receipts.kept == null and rig.page.run.outcome == null);
    try std.testing.expect(rig.page.receipts.reported_current == 0 and rig.page.receipts.retention_failure == null and rig.page.receipts.reporting_failure == null);
    const reported = report.written().len;
    try rig.page.stopTo(&report.writer);
    try std.testing.expectEqual(reported, report.written().len);
}

fn tickRedraws(rig: *BrowserRig) !bool {
    rig.ctx.redraw = false;
    try rig.page.widget().handleEvent(&rig.ctx, .tick);
    return rig.ctx.redraw;
}

test "SUI-234 a code, link, stray paste or failure from the sign-in worker is shown once on the next tick, Escape returns to the methods, and a reset forgets it" {
    const Case = enum { device_code, browser_link, stray_paste, browser_failure };
    for ([_]Case{ .device_code, .browser_link, .stray_paste, .browser_failure }) |case| {
        var rig: BrowserRig = undefined;
        try rig.open();
        defer rig.close();
        try rig.send("\r");
        if (case == .device_code) try rig.send("\t");
        try rig.send("\r");
        switch (case) {
            .device_code => try rig.wait(BrowserRig.deviceCode),
            .browser_link, .stray_paste, .browser_failure => try rig.wait(BrowserRig.linked),
        }
        if (case == .stray_paste) {
            try std.testing.expect(try tickRedraws(&rig));
            try std.testing.expect(!try tickRedraws(&rig));
            try rig.send("\x1b[200~not-the-address\x1b[201~\r");
            try rig.wait(BrowserRig.strayed);
        }
        if (case == .browser_failure) {
            rig.page.state.focus = .callback;
            const wrong = try std.fmt.allocPrint(rig.arena.allocator(), "http://127.0.0.1:{s}/auth/callback?code=wrong&state=not-this-login", .{try rig.port()});
            rig.page.editAddress(.{ .append = wrong });
            rig.page.editAddress(.confirm);
            try rig.wait(testingCompleted);
        }
        try std.testing.expect(try tickRedraws(&rig));
        try std.testing.expect(!try tickRedraws(&rig));
        const frame = try testingDraw(&rig.page, rig.ctx.alloc, 90, 28);
        const text = try testingText(frame, rig.ctx.alloc);
        const expected: []const u8 = switch (case) {
            .device_code => "BDL9-KI88H",
            .browser_link => "127.0.0.1:1",
            .stray_paste => "Not the sign-in address. Paste again.",
            .browser_failure => "Sign-in answer not valid.",
        };
        try std.testing.expect(std.mem.indexOf(u8, text, expected) != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "not-the-address") == null);
        if (rig.page.task.thread != null) {
            try rig.page.widget().handleEvent(&rig.ctx, .{ .key_press = .{ .codepoint = vaxis.Key.escape } });
            try std.testing.expect(rig.page.state.page == .stopping);
            try rig.wait(testingCompleted);
            _ = try tickRedraws(&rig);
            try std.testing.expect(rig.page.task.thread == null and rig.page.state.page == .method);
            for ([_][]const u8{ ".config/rui/preferences", ".config/rui/codex.json", ".config/rui/chatgpt.json", ".config/rui/requests" }) |path|
                try std.testing.expectError(error.FileNotFound, rig.tmp.dir.access(std.testing.io, path, .{}));
        }
        var departure: std.Io.Writer.Allocating = .init(rig.arena.allocator());
        rig.page.stopTo(&departure.writer) catch |err| try std.testing.expectEqual(error.Reported, err);
        try rig.page.reset();
        try std.testing.expect(!BrowserRig.deviceCode(&rig.page) and rig.page.browser == null);
    }
}

test "SUI-6 Sign-in ignores typing on the account page" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    var page: Self = .{};
    try testingSend(&page, &ctx, "hello", 90, 28);
    try std.testing.expect(page.state.page == .account and page.state.focus == .chatgpt and page.task.thread == null and page.form == null);
    try std.testing.expect(std.mem.indexOf(u8, try testingText(try testingDraw(&page, ctx.alloc, 90, 28), ctx.alloc), "hello") == null);
}

test "Sign-in a published Host failure fails the page as saved and departure reports its first cause once" {
    for ([_]bool{ false, true }) |activation_error| for ([_]bool{ false, true }) |defaults_failed| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        var activation: Activation = .{ .binding = .{}, .store = .{}, .launch = host_launch.Result.failed(.child_refused, error.HostStartupFailed) };
        try activation.store.set("/synthetic-store");
        activation.launch.?.outcome.failed.store = activation.store;
        var page: Self = .{
            .state = .{ .page = .browser, .attempt = 1 },
            .attempt = .browser,
            .run = .{ .serial = 1, .outcome = .{ .published = .{
                .defaults = if (defaults_failed) error.UnsupportedPreferencesVersion else {},
                .activation = if (activation_error) error.HostReadinessUnconfirmed else activation,
            } } },
        };
        try page.settle(.{ .screen = &ctx });
        try std.testing.expect(page.state.page == .failed);
        try std.testing.expectEqual(if (defaults_failed) core.Failure.defaults_and_host else .host, page.state.page.failed.failure);
        var report: std.Io.Writer.Allocating = .init(arena.allocator());
        const original: anyerror = if (defaults_failed) error.UnsupportedPreferencesVersion else if (activation_error) error.HostReadinessUnconfirmed else error.HostStartupFailed;
        try std.testing.expectError(original, page.stopTo(&report.writer));
        const count = report.written().len;
        try page.stopTo(&report.writer);
        try std.testing.expectEqual(count, report.written().len);
    };
}

test "Sign-in whole joined receipt survives screen settlement and departure reports exactly once" {
    const Case = enum { refused, success, pending, activation_error };
    const Worker = struct {
        fn finish(_: *anyopaque, _: *ClientTask) !void {}
    };
    for (std.enums.values(Case)) |case| for ([_]bool{ false, true }) |screen_first| for ([_]bool{ false, true }) |defaults_failed| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var env: std.process.Environ.Map = .init(std.testing.allocator);
        defer env.deinit();
        try env.put("HOME", "/synthetic-home");
        const init_: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = std.testing.io, .environ_map = &env, .preopens = .empty };
        var answer = try testingActivation(init_);
        answer.launch = switch (case) {
            .refused => .failed(.child_refused, error.HostStartupFailed),
            .activation_error => null,
            .pending => .failed(.child_closed, error.HostRestartFailed),
            .success => .{ .outcome = .{ .ready = .{ .facts = .{ .store = answer.store, .instance = @splat(1), .active_capacity = 4, .started_at = 1, .custody_occupied = 0, .paused = false, .capabilities = .{ .bash = true, .connections = protocol.connectionsOfRoutes(.{ .codex = .unserved, .openai = .key_file, .chatgpt = .unserved }) } } } } },
        };
        if (answer.launch) |*launch| {
            if (launch.outcome == .failed) {
                launch.outcome.failed.store = answer.store;
                if (case == .refused) launch.outcome.failed.detail = .{ .refusal = @import("start_report.zig").Failure.init(.settings_invalid, "retained refusal body") };
            }
            const marker = "retained child transcript\n";
            @memcpy(launch.startup_bytes[0..marker.len], marker);
            launch.startup_len = marker.len;
        }
        var page: Self = .{ .init = init_, .state = .{ .page = .{ .saving = .existing } }, .run = .{ .outcome = .{ .published = .{ .defaults = if (defaults_failed) error.UnsupportedPreferencesVersion else {}, .activation = if (case == .activation_error) error.HostReadinessUnconfirmed else answer, .connection = if (case == .pending) .{ .committed = testingReceipt() } else null } } } };
        const form = try page.ensureForm();
        @memset(&form.key_bank, 's');
        try page.task.start(init_.io, &page, Worker.finish);
        page.handoff.gate.store(.publishing, .release);
        page.cancel();
        try std.testing.expectEqual(.publishing, page.handoff.gate.load(.acquire));
        var ctx: vxfw.EventContext = .{ .io = init_.io, .alloc = arena.allocator(), .cmds = .empty };
        page.state.focus = .back;
        _ = try testingDraw(&page, ctx.alloc, 46, 30);
        var back_clicked = false;
        for (page.layout.drawn.hits) |hit| if (hit.action == .back) {
            try page.widget().handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(hit.row), .col = @intCast(hit.start), .button = .left, .type = .press, .mods = .{} } });
            back_clicked = true;
            break;
        };
        try std.testing.expect(back_clicked and page.state.page == .saving and page.task.thread != null);
        try testingSend(&page, &ctx, "\r", 46, 30);
        try std.testing.expect(page.state.page == .saving and page.handoff.gate.load(.acquire) == .publishing and page.task.thread != null);
        try std.testing.expect(std.mem.indexOf(u8, page.issue.?, "cannot be cancelled") != null);
        if (screen_first) {
            try page.settle(.{ .screen = &ctx });
            try std.testing.expect(page.task.thread == null and page.run.outcome.? == .published);
            for (form.key_bank) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
            if (answer.launch) |launch| try std.testing.expectEqualStrings(launch.startup(), (try page.run.outcome.?.published.activation).launch.?.startup());
        }
        var report: std.Io.Writer.Allocating = .init(arena.allocator());
        const ended = page.stopTo(&report.writer);
        const expected: ?anyerror = if (defaults_failed) error.UnsupportedPreferencesVersion else switch (case) {
            .refused => error.HostStartupFailed,
            .activation_error => error.HostReadinessUnconfirmed,
            .pending => error.HostRestartFailed,
            .success => null,
        };
        if (expected) |err| try std.testing.expectError(err, ended) else try ended;
        const text = report.written();
        try std.testing.expectEqual(defaults_failed, std.mem.indexOf(u8, text, "UnsupportedPreferencesVersion") != null);
        switch (case) {
            .refused, .success, .pending => try std.testing.expect(std.mem.indexOf(u8, text, "retained child transcript") != null),
            .activation_error => try std.testing.expect(std.mem.indexOf(u8, text, "HostReadinessUnconfirmed") != null),
        }
        try std.testing.expect(page.task.thread == null and page.form == null and page.run.outcome == null);
        const count = text.len;
        try page.stopTo(&report.writer);
        try std.testing.expectEqual(count, report.written().len);
    };
}

test "Sign-in cleanup failure retains original error resource identity and departure recovery" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var path: host_start.KeyPath = .{};
    try path.set("/synthetic path/.openai-owned.key");
    var page: Self = .{ .run = .{ .outcome = .{ .published = .{ .defaults = {}, .activation = error.ConnectionNotActive, .connection = .{ .failed = .{ .cause = error.DirectorySyncFailed, .cleanup = .{ .cause = error.AccessDenied, .key_file = path } } } } } } };
    var report: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.testing.expectError(error.DirectorySyncFailed, page.stopTo(&report.writer));
    for ([_][]const u8{ "DirectorySyncFailed", "AccessDenied", "rm -f -- $'/synthetic path/.openai-owned.key'" }) |needle| try std.testing.expect(std.mem.indexOf(u8, report.written(), needle) != null);
    const count = report.written().len;
    try page.stopTo(&report.writer);
    try std.testing.expectEqual(count, report.written().len);
}

fn testingReceipt() run_entry.Receipt {
    return .{ .check = .{ .name = provider_route.nameOf(.openai), .expected = .{ .entry = @splat(1) } }, .model = .{} };
}

test "Sign-in API pending receipt never authorizes a later ChatGPT method" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    var page: Self = .{ .run = .{ .saved = .{ .connection = .{ .committed = testingReceipt() } } } };
    try std.testing.expect(try page.freeze(.{ .account = .chatgpt }));
    try page.begin(&ctx, .browser);
    try std.testing.expect(page.run.saved == null);
    page.run.outcome = .{ .published = .{ .defaults = error.UnsupportedPreferencesVersion, .activation = error.HostReadinessUnconfirmed } };
    var report: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.testing.expectError(error.UnsupportedPreferencesVersion, page.stopTo(&report.writer));
    try std.testing.expect(std.mem.indexOf(u8, report.written(), "UnsupportedPreferencesVersion") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.written(), "HostReadinessUnconfirmed") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.written(), "not active") == null);
}

test "Sign-in scoped retry keeps admitted model and Store instead of old selectors" {
    var page: Self = .{
        .selectors = .{ .store = "/old-store", .provider = "codex", .model = "old-model" },
        .run = .{ .frozen = .{ .intent = .{ .store = "/selected-store", .provider = "openai", .model = "custom-model" }, .setup = .recheck }, .saved = .{ .connection = .{ .committed = testingReceipt() } } },
    };
    page.state = .{ .page = .{ .failed = .{ .failure = .host, .retry = .existing } } };
    const retry = landing.choose(page.state, .{ .attempt = 0, .page = .failed, .action = .retry }, .{ .frozen = page.run.authority() });
    try std.testing.expect(try page.freeze(retry.ready.freeze.?));
    try std.testing.expectEqualStrings("/selected-store", page.run.frozen.?.intent.store.?);
    try std.testing.expectEqualStrings("openai", page.run.frozen.?.intent.provider.?);
    try std.testing.expectEqualStrings("custom-model", page.run.frozen.?.intent.model.?);
    try std.testing.expect(page.run.frozen.?.setup == .recheck);
    page.state = .{ .page = .method };
    const reuse = landing.choose(page.state, .{ .attempt = 0, .page = .method, .action = .{ .reuse = .codex } }, .{ .frozen = page.run.authority() });
    try std.testing.expect(try page.freeze(reuse.ready.freeze.?));
    try std.testing.expectEqual(core.Provider.codex, page.run.frozen.?.setup.account);
}

test "Connect on the API form stops at the field the sign-in core names, with its words" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    var page: Self = .{};
    defer page.closeForm();
    try testingSend(&page, &ctx, "\t\t\t\r", 90, 28);
    const form = page.form.?.value;
    const Step = struct { base: []const u8, key: []const u8, field: core.Field, words: ?[]const u8 = null };
    for ([_]Step{
        .{ .base = "http://plain.invalid/v1", .key = "", .field = .base, .words = "Use an HTTPS base URL without credentials, query or fragment." },
        .{ .base = "https://custom.invalid/v1", .key = "", .field = .key, .words = "Enter one API key without spaces. Pasted keys stay masked." },
        .{ .base = "https://custom.invalid/v1", .key = "sk-private-key", .field = .model, .words = "Enter the model ID served by this custom Responses API." },
    }) |step| {
        errdefer std.debug.print("step {any}\n", .{step});
        _ = form.base.set(step.base, step.base.len);
        _ = form.key.set(step.key, step.key.len);
        page.issue = null;
        const frozen = try page.freeze(.form);
        try std.testing.expect(!frozen);
        const field = step.field;
        try std.testing.expectEqual(@as(core.Control, switch (field) {
            .base => .base,
            .key => .key,
            .model => .model,
        }), page.state.focus);
        try std.testing.expectEqualStrings(step.words.?, page.issue.?);
    }
}

test "Sign-in paste goes to the target focused at paste start; focus loss ignores its rest; paste end closes it" {
    const PasteRow = struct { focus: core.Control, text: []const u8, lose_focus: bool, expect: []const u8 };
    const rows = [_]PasteRow{
        .{ .focus = .key, .text = "sk-prefix", .lose_focus = false, .expect = "sk-prefix" },
        .{ .focus = .key, .text = "sk-prefix", .lose_focus = true, .expect = "sk-prefix" },
        .{ .focus = .key, .text = "sk-prefix\n", .lose_focus = true, .expect = "sk-prefix\n" },
        .{ .focus = .connect, .text = "sk-prefix", .lose_focus = false, .expect = "" },
    };
    for (rows) |row| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        var page: Self = .{ .state = .{ .page = .api, .focus = row.focus } };
        defer page.closeForm();
        _ = try page.ensureForm();
        try testingSend(&page, &ctx, try std.fmt.allocPrint(arena.allocator(), "\x1b[200~{s}", .{row.text}), 90, 28);
        if (row.lose_focus) {
            try page.widget().handleEvent(&ctx, .focus_out);
            try std.testing.expect(!page.form.?.value.key.pasting());
            try testingSend(&page, &ctx, "discarded\t\r", 90, 28);
        }
        try testingSend(&page, &ctx, "\x1b[201~", 90, 28);
        try std.testing.expect(page.paste == .none);
        try std.testing.expectEqualStrings(row.expect, page.form.?.value.key.text());
        try std.testing.expect(page.state.page == .api and page.task.thread == null);
        try std.testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
    }
}

fn testingScratch(init_: std.process.Init) !std.Io.File {
    var directory = try std.Io.Dir.cwd().openDir(init_.io, init_.environ_map.get("HOME").?, .{});
    defer directory.close(init_.io);
    const file = try directory.createFile(init_.io, ".sign-in-receipts", .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
    errdefer file.close(init_.io);
    try directory.deleteFile(init_.io, ".sign-in-receipts");
    return file;
}

test "Sign-in replacement retains whole prior launch and cleanup receipts across retry reset and later outcome" {
    const Later = enum { success, failed, cancelled };
    const Hooks = struct {
        var starts: usize = 0;
        var connected: usize = 0;

        fn done(_: *anyopaque, _: *vxfw.EventContext, _: Activation) !void {
            connected += 1;
        }
        fn ready(_: std.process.Init, _: []const u8) core.Readinesses {
            var result: core.Readinesses = .initFill(.missing);
            result.set(provider_route.nameOf(.codex), .configured);
            return result;
        }
        fn activate(init_: std.process.Init, _: selection.Intent, apply_settings: ?*const Cancellation) !Activation {
            starts += 1;
            try std.testing.expect(apply_settings == null);
            if (std.mem.eql(u8, init_.environ_map.get("LATER").?, "failed")) return error.HostReadinessUnconfirmed;
            return testingActivation(init_);
        }
    };
    for (std.enums.values(Later)) |later| {
        var rig: BrowserRig = undefined;
        try rig.open();
        defer rig.close();
        const page = &rig.page;
        Hooks.starts = 0;
        Hooks.connected = 0;
        page.userdata = &rig;
        page.on_done = Hooks.done;
        page.activate = Hooks.activate;
        page.ready = Hooks.ready;
        try rig.env.put("LATER", @tagName(later));
        var answer = try testingActivation(page.init.?);
        answer.launch = .failed(.child_refused, error.HostStartupFailed);
        const marker = "first attempt diagnostic marker\n";
        @memcpy(answer.launch.?.startup_bytes[0..marker.len], marker);
        answer.launch.?.startup_len = marker.len;
        answer.launch.?.outcome.failed.store = answer.store;
        page.attempt = .existing;
        page.state = .{ .page = .{ .saving = .existing } };
        page.run.frozen = .{ .setup = .{ .account = .codex }, .intent = .{} };
        page.run.outcome = .{ .published = .{ .defaults = error.UnsupportedPreferencesVersion, .activation = answer } };
        try page.settle(.{ .screen = &rig.ctx });
        try std.testing.expect(page.state.page == .failed);
        try rig.send("\r");
        try rig.wait(testingCompleted);
        try page.advance(&rig.ctx);
        try page.settle(.{ .screen = &rig.ctx });
        try std.testing.expectEqual(@as(usize, 1), Hooks.starts);
        try std.testing.expectEqual(@as(usize, if (later == .failed) 0 else 1), Hooks.connected);
        try std.testing.expect(page.receipts.kept != null);
        try page.stageReceipt(null);
        var key_file: host_start.KeyPath = .{};
        try key_file.set("/synthetic owned/.openai-retained.key");
        page.state = .{ .page = .{ .saving = .key }, .attempt = 2 };
        page.run.serial = 2;
        page.run.outcome = .{ .published = .{ .defaults = {}, .activation = error.ConnectionNotActive, .connection = .{ .failed = .{ .cause = error.InjectedCredentialWriteFailure, .cleanup = .{ .cause = error.AccessDenied, .key_file = key_file } } } } };
        try page.settle(.{ .screen = &rig.ctx });
        try std.testing.expect(page.state.page == .failed);
        const committed = page.receipts.kept.?.committed_end;
        try page.reset();
        try std.testing.expect(page.run.outcome != null and page.receipts.kept.?.committed_end == committed);
        try rig.send("\r");
        if (later == .cancelled) {
            try rig.send("\r");
            try rig.wait(BrowserRig.linked);
            try rig.send("\x1b");
        } else try rig.send("\t\t\r");
        try rig.wait(testingCompleted);
        try page.advance(&rig.ctx);
        try std.testing.expectEqual(@as(usize, if (later == .cancelled) 1 else 2), Hooks.starts);
        try std.testing.expectEqual(@as(usize, switch (later) {
            .success => 2,
            .cancelled => 1,
            .failed => 0,
        }), Hooks.connected);
        const fd = page.receipts.kept.?.file.handle;
        var report: std.Io.Writer.Allocating = .init(rig.arena.allocator());
        try std.testing.expectError(error.UnsupportedPreferencesVersion, page.stopTo(&report.writer));
        const text = report.written();
        for ([_][]const u8{ marker, "UnsupportedPreferencesVersion", "/synthetic owned/.openai-retained.key", "InjectedCredentialWriteFailure", "AccessDenied" }) |needle| {
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, needle));
        }
        try std.testing.expect(page.receipts.kept == null and page.run.outcome == null);
        try std.testing.expect(page.task.thread == null and page.browser == null and page.form == null);
        try std.testing.expect(std.c.fcntl(fd, std.c.F.GETFD) < 0);
        const count = text.len;
        try page.stopTo(&report.writer);
        try std.testing.expectEqual(count, report.written().len);
    }
}

test "Sign-in receipt admission retains old metadata when the scratch file cannot be made" {
    const Hooks = struct {
        fn unavailable(_: std.process.Init) !std.Io.File {
            return error.DiskQuota;
        }
    };
    var rig: BrowserRig = undefined;
    try rig.open();
    defer rig.close();
    const page = &rig.page;
    page.state = .{ .page = .method, .attempt = 7, .focus = .browser };
    page.attempt = .key;
    page.run.frozen = .{ .intent = .{ .store = "/old-store", .provider = "openai", .model = "old-model" }, .setup = .recheck };
    page.run.saved = .{ .connection = .{ .committed = testingReceipt() } };
    page.run.outcome = .{ .failed = .{ .cause = error.LoginDenied } };
    page.scratch = Hooks.unavailable;
    try rig.send("\r");
    try std.testing.expect(page.receipts.retention_failure.?.unavailable == error.DiskQuota);
    try std.testing.expect(page.receipts.kept == null);
    try std.testing.expectEqual(@as(u64, 7), page.state.attempt);
    try std.testing.expect(page.state.page == .method and page.attempt == .key and page.task.thread == null);
    try std.testing.expectEqualStrings("old-model", page.run.frozen.?.intent.model.?);
    try std.testing.expect(page.run.saved != null and page.run.outcome.?.failed.cause == error.LoginDenied);
    page.scratch = testingScratch;
    try page.stageReceipt(null);
    page.run.outcome = .{ .failed = .{ .cause = error.LoginExpired } };
    var report: std.Io.Writer.Allocating = .init(rig.arena.allocator());
    try std.testing.expectError(error.LoginDenied, page.stopTo(&report.writer));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report.written(), "LoginDenied"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report.written(), "LoginExpired"));
}

test "Sign-in native departure fully acknowledged successful launch remains successful after an append refusal" {
    const marker = "successful operation diagnostic marker\n";
    {
        var rig: BrowserRig = undefined;
        try rig.open();
        defer rig.close();
        const page = &rig.page;
        defer page.deinit();
        var answer = try testingActivation(page.init.?);
        answer.launch = .{ .outcome = .{ .ready = .{ .facts = .{ .store = answer.store, .instance = @splat(1), .active_capacity = 4, .started_at = 1, .custody_occupied = 0, .paused = false, .capabilities = .{ .bash = true, .connections = protocol.connectionsOfRoutes(.{ .codex = .unserved, .openai = .key_file, .chatgpt = .unserved }) } } } } };
        @memcpy(answer.launch.?.startup_bytes[0..marker.len], marker);
        answer.launch.?.startup_len = marker.len;
        const outcome: Outcome = .{ .published = .{ .defaults = {}, .activation = answer } };
        page.run.outcome = outcome;
        const committed: usize = 1;
        const cause = error.NoSpaceLeft;
        try page.stageReceipt(null);
        page.run.outcome = outcome;
        try std.testing.expectError(cause, page.stageReceipt(.{ .after = 7, .cause = cause }));
        try std.testing.expect(page.run.outcome != null);
        try std.testing.expectEqual(cause, page.receipts.retention_failure.?.unavailable);
        try std.testing.expect(page.receipts.reporting_failure == null);
        const fd = page.receipts.kept.?.file.handle;
        try std.testing.expect(page.receipts.kept.?.first_failure == null and page.receipts.kept.?.reported == 0);
        var expected: std.Io.Writer.Allocating = .init(rig.arena.allocator());
        for (0..committed) |_| try expected.writer.writeAll(marker);
        try expected.writer.print("Replacement sign-in was not started: previous report could not be retained ({s}).\n", .{@errorName(cause)});
        try expected.writer.writeAll(marker);
        const output = try rig.tmp.dir.createFile(page.init.?.io, "native-departure", .{ .read = true });
        defer output.close(page.init.?.io);
        const saved_stderr = std.c.dup(2);
        if (saved_stderr < 0) return error.TestRedirectFailed;
        defer _ = std.c.close(saved_stderr);
        if (std.c.dup2(output.handle, 2) != 2) return error.TestRedirectFailed;
        defer std.debug.assert(std.c.dup2(saved_stderr, 2) == 2);
        try page.stop();
        const bytes = try rig.arena.allocator().alloc(u8, expected.written().len + 1);
        const report = bytes[0..try output.readPositionalAll(page.init.?.io, bytes, 0)];
        try std.testing.expectEqualStrings(expected.written(), report);
        try std.testing.expectEqual(committed + 1, std.mem.count(u8, report, marker));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report, "Replacement sign-in was not started"));
        try std.testing.expect(page.receipts.kept == null and page.run.outcome == null and page.receipts.retention_failure == null and page.receipts.reporting_failure == null);
        try std.testing.expect(std.c.fcntl(fd, std.c.F.GETFD) < 0);
        try page.stop();
        try std.testing.expectEqual(@as(u64, report.len), (try output.stat(page.init.?.io)).size);
    }
}

test "Sign-in setup map and worker start failures retain cause and permit recovery handoff" {
    for (std.enums.values(SetupFault)) |fault| {
        var rig: BrowserRig = undefined;
        try rig.open();
        defer rig.close();
        const page = &rig.page;
        page.run.frozen = .{ .intent = .{}, .setup = .{ .account = .chatgpt } };
        page.state = .{ .page = .browser };
        try page.beginWithFault(&rig.ctx, .browser, fault);
        const expected = if (fault == .browser_map) error.InjectedBrowserMapFailure else error.InjectedWorkerStartFailure;
        try std.testing.expectEqual(expected, page.run.outcome.?.failed.cause);
        try std.testing.expect(page.task.thread == null and page.browser == null and page.state.page == .failed);
        try page.stageReceipt(null);
        page.run.outcome = .cancelled;
        var report: std.Io.Writer.Allocating = .init(rig.arena.allocator());
        try std.testing.expectError(expected, page.stopTo(&report.writer));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report.written(), @errorName(expected)));
    }
}

test "Sign-in deferred read failure retains custody and teardown closes the single descriptor" {
    var rig: BrowserRig = undefined;
    try rig.open();
    defer rig.close();
    const page = &rig.page;
    page.run.outcome = .{ .failed = .{ .cause = error.RetainedOperationFailure } };
    try page.stageReceipt(null);
    const fd = page.receipts.kept.?.file.handle;
    try page.receipts.kept.?.file.setLength(page.init.?.io, 0);
    var report: std.Io.Writer.Allocating = .init(rig.arena.allocator());
    try std.testing.expectError(error.SignInReceiptReadFailed, page.stopTo(&report.writer));
    try std.testing.expect(page.receipts.kept != null and page.receipts.kept.?.reported == 0);
    try std.testing.expect(page.receipts.kept.?.first_failure.? == error.RetainedOperationFailure);
    try std.testing.expect(std.c.fcntl(fd, std.c.F.GETFD) >= 0);
    page.deinit();
    try std.testing.expect(page.receipts.kept == null and page.run.outcome == null);
    try std.testing.expect(std.c.fcntl(fd, std.c.F.GETFD) < 0);
    page.deinit();
}

test "Sign-in receipt budget admits the full escaped cleanup identity" {
    var rig: BrowserRig = undefined;
    try rig.open();
    defer rig.close();
    const page = &rig.page;
    var path: host_start.KeyPath = .{};
    var native_path: @FieldType(host_start.KeyPath, "bytes") = @splat(1);
    native_path[0] = '/';
    try path.set(&native_path);
    const retained: Outcome = .{ .published = .{ .defaults = {}, .activation = error.ConnectionNotActive, .connection = .{ .failed = .{ .cause = error.RetainedSaveCause, .cleanup = .{ .cause = error.RetainedCleanupCause, .key_file = path } } } } };
    page.run.outcome = retained;
    try page.stageReceipt(null);
    page.run.outcome = retained;
    const fd = page.receipts.kept.?.file.handle;
    var report: std.Io.Writer.Allocating = .init(rig.arena.allocator());
    try std.testing.expectError(error.RetainedSaveCause, page.stopTo(&report.writer));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, report.written(), "RetainedSaveCause"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, report.written(), "RetainedCleanupCause"));
    try std.testing.expect(page.receipts.kept == null and page.run.outcome == null);
    try std.testing.expect(std.c.fcntl(fd, std.c.F.GETFD) < 0);
}

test "Sign-in departure resumes only acknowledged bytes after an output failure" {
    const Sink = struct {
        writer: std.Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },
        bytes: []u8,
        count: usize = 0,
        limit: usize,

        fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @alignCast(@fieldParentPtr("writer", writer));
            std.debug.assert(data.len == 1 and splat == 1);
            if (self.count == self.limit) return error.WriteFailed;
            const count = @min(data[0].len, self.limit - self.count);
            @memcpy(self.bytes[self.count..][0..count], data[0][0..count]);
            self.count += count;
            return count;
        }
    };
    {
        var rig: BrowserRig = undefined;
        try rig.open();
        defer rig.close();
        const page = &rig.page;
        page.run.outcome = .{ .failed = .{ .cause = error.FirstOperationCause } };
        var expected: std.Io.Writer.Allocating = .init(rig.arena.allocator());
        _ = try page.writeOutcome(&expected.writer);
        const first_length = expected.written().len;
        try page.stageReceipt(null);
        page.run.outcome = .{ .failed = .{ .cause = error.LastOperationCause } };
        _ = try page.writeOutcome(&expected.writer);
        const bytes = try rig.arena.allocator().alloc(u8, expected.written().len);
        var sink: Sink = .{ .bytes = bytes, .limit = first_length + 7 };
        const fd = page.receipts.kept.?.file.handle;
        try std.testing.expectError(error.WriteFailed, page.stopTo(&sink.writer));
        try std.testing.expect(page.receipts.kept != null and page.run.outcome != null);
        try std.testing.expectEqual(@as(u64, first_length), page.receipts.kept.?.reported);
        try std.testing.expectEqual(@as(usize, 7), page.receipts.reported_current);
        try std.testing.expect(std.c.fcntl(fd, std.c.F.GETFD) >= 0);
        sink.limit = bytes.len;
        try std.testing.expectError(error.FirstOperationCause, page.stopTo(&sink.writer));
        try std.testing.expectEqualStrings(expected.written(), bytes[0..sink.count]);
        try std.testing.expect(page.receipts.kept == null and page.run.outcome == null);
        try std.testing.expect(std.c.fcntl(fd, std.c.F.GETFD) < 0);
        try page.stopTo(&sink.writer);
        try std.testing.expectEqual(bytes.len, sink.count);
    }
}

test "Sign-in native departure contextualizes a deferred read failure then resumes exactly once" {
    {
        var rig: BrowserRig = undefined;
        try rig.open();
        defer rig.close();
        const page = &rig.page;
        defer page.deinit();
        const io = page.init.?.io;
        page.run.outcome = .{ .failed = .{ .cause = error.FirstOperationCause } };
        var expected: std.Io.Writer.Allocating = .init(rig.arena.allocator());
        _ = try page.writeOutcome(&expected.writer);
        const first_length = expected.written().len;
        try page.stageReceipt(null);
        page.run.outcome = .{ .failed = .{ .cause = error.LastOperationCause } };
        _ = try page.writeOutcome(&expected.writer);
        const retained_fd = page.receipts.kept.?.file.handle;
        const output = try rig.tmp.dir.createFile(io, "native-departure", .{ .read = true });
        defer output.close(io);
        const saved_stderr = std.c.dup(2);
        if (saved_stderr < 0) return error.TestRedirectFailed;
        defer _ = std.c.close(saved_stderr);
        if (std.c.dup2(output.handle, 2) != 2) return error.TestRedirectFailed;
        defer std.debug.assert(std.c.dup2(saved_stderr, 2) == 2);
        try page.receipts.kept.?.file.setLength(io, 7);
        try std.testing.expectError(error.SignInReportingUnavailable, page.stop());
        try std.testing.expectEqual(error.ReceiptReadFailed, page.receipts.reporting_failure.?);
        try std.testing.expect(page.receipts.kept != null and page.run.outcome != null);
        try std.testing.expect(page.receipts.retention_failure == null);
        try std.testing.expectEqual(error.FirstOperationCause, page.receipts.kept.?.first_failure.?);
        try std.testing.expectEqual(error.LastOperationCause, page.run.outcome.?.failed.cause);
        const acknowledged = 7;
        try std.testing.expectEqual(@as(u64, acknowledged), page.receipts.kept.?.reported);
        try std.testing.expectEqual(@as(usize, 0), page.receipts.reported_current);
        try std.testing.expect(std.c.fcntl(retained_fd, std.c.F.GETFD) >= 0);
        const bytes = try rig.arena.allocator().alloc(u8, expected.written().len + 1);
        const partial = bytes[0..try output.readPositionalAll(io, bytes, 0)];
        try std.testing.expectEqualStrings(expected.written()[0..acknowledged], partial);
        try page.receipts.kept.?.file.writePositionalAll(io, expected.written()[0..first_length], 0);
        if (std.c.dup2(output.handle, 2) != 2) return error.TestRedirectFailed;
        try std.testing.expectError(error.FirstOperationCause, page.stop());
        const report = bytes[0..try output.readPositionalAll(io, bytes, 0)];
        try std.testing.expectEqualStrings(expected.written(), report);
        for ([_][]const u8{ "FirstOperationCause", "LastOperationCause" }) |name| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report, name));
        try std.testing.expect(page.receipts.kept == null and page.run.outcome == null and page.receipts.reporting_failure == null);
        try std.testing.expectEqual(@as(usize, 0), page.receipts.reported_current);
        try std.testing.expect(std.c.fcntl(retained_fd, std.c.F.GETFD) < 0);
        try page.stop();
        try std.testing.expectEqual(@as(u64, report.len), (try output.stat(io)).size);
    }
}

test "Sign-in every guided page and focused control stays bounded and masked over resize" {
    var caps: Caps = .{};
    const Check = struct {
        fn surface(value: vxfw.Surface, unicode: bool) !void {
            if (value.cursor) |cursor| {
                try std.testing.expect(cursor.row < value.size.height and cursor.col < value.size.width);
            }
            for (value.buffer) |cell| if (!unicode) for (cell.char.grapheme) |byte| try std.testing.expect(byte < 128);
            for (value.children) |child| {
                try std.testing.expect(child.origin.row >= 0 and child.origin.col >= 0);
                try std.testing.expect(child.origin.row + child.surface.size.height <= value.size.height);
                try std.testing.expect(child.origin.col + child.surface.size.width <= value.size.width);
                try surface(child.surface, unicode);
            }
        }
    };
    var page: Self = .{ .caps = &caps };
    defer page.closeForm();
    const form = try page.ensureForm();
    _ = form.key.set("never-render-this-key", "never-render-this-key".len);
    try page.code.set("DRAWN-1234");
    try page.target.set("/synthetic store");
    const pages_ = [_]core.Page{ .account, .method, .api, .browser, .device, .{ .stopping = .method }, .{ .saving = .key }, .{ .failed = .{ .failure = .expired, .retry = .browser } }, .pending, .connected };
    const widths = [_]u16{ 0, 1, 2, 3, 14, 19, 20, 39, 40, 71, 72, 80 };
    const heights = [_]u16{ 0, 1, 2, 3, 4, 7, 12, 24 };
    for ([_]bool{ false, true }) |unicode| for (pages_) |page_| {
        page.state.page = page_;
        caps.unicode = unicode;
        for (page.state.controls()) |focus| {
            page.state.focus = focus;
            for (widths) |width| for (heights) |height| {
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                const value = try testingDraw(&page, arena.allocator(), width, height);
                try Check.surface(value, unicode);
                const text = try testingText(value, arena.allocator());
                try std.testing.expect(std.mem.indexOf(u8, text, "never-render-this-key") == null);
            };
        }
    };
    try std.testing.expectEqualStrings("never-render-this-key", form.key.text());
}

test "Sign-in lays every cell of its dialog on its own ground on every page, focus and size" {
    var caps: Caps = .{};
    var page: Self = .{ .caps = &caps };
    defer page.closeForm();
    const form = try page.ensureForm();
    _ = form.key.set("key", 3);
    try page.code.set("DRAWN-1234");
    try page.target.set("/synthetic store");
    const pages_ = [_]core.Page{ .account, .method, .api, .browser, .device, .{ .stopping = .method }, .{ .saving = .key }, .{ .failed = .{ .failure = .expired, .retry = .browser } }, .pending, .connected };
    const sizes = [_]vxfw.Size{ .{ .width = 140, .height = 40 }, .{ .width = 80, .height = 24 }, .{ .width = 46, .height = 30 }, .{ .width = 40, .height = 10 }, .{ .width = 39, .height = 24 }, .{ .width = 80, .height = 9 } };
    for ([_]bool{ false, true }) |unicode| for (pages_) |page_| {
        page.state.page = page_;
        caps.unicode = unicode;
        for (page.state.controls()) |focus| {
            page.state.focus = focus;
            for (sizes) |size| {
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                const a = arena.allocator();
                const drawn = try testingDraw(&page, a, size.width, size.height);
                var screen = try vaxis.Screen.init(a, .{ .cols = size.width, .rows = size.height, .x_pixel = 0, .y_pixel = 0 });
                const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = size.width, .height = size.height, .screen = &screen };
                try drawn.render(window, page.widget());
                const framed = drawn.buffer.len == 0;
                const laid = drawn.children[drawn.children.len - 1];
                const left: usize = if (framed) @intCast(laid.origin.col) else 0;
                const top: usize = if (framed) @intCast(laid.origin.row) else 0;
                const width: usize = if (framed) laid.surface.size.width else size.width;
                const height: usize = if (framed) laid.surface.size.height else size.height;
                for (top..top + height) |row| for (left..left + width) |col| {
                    const bg = screen.buf[row * size.width + col].style.bg;
                    try std.testing.expect(bg.eql(page.palette().ground.bg) or bg.eql(page.palette().selection.bg));
                };
            }
        }
    };
}

test "Sign-in draws its card and the cleared screen around it in the app's current skin and depth" {
    var caps: Caps = .{};
    var page: Self = .{ .caps = &caps };
    for ([_]?@import("overview_view.zig").Rgb{ null, .{ 0xf4, 0xef, 0xe2 } }) |background| for ([_]Caps.Depth{ .direct, .indexed }) |depth| {
        caps.background = background;
        caps.depth = depth;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const drawn = try testingDraw(&page, arena.allocator(), 80, 24);
        const ground = @import("widget_style.zig").of(caps, .{});
        try std.testing.expect(drawn.readCell(0, 0).style.bg.eql(ground.bg));
        const laid = drawn.children[1].surface;
        try std.testing.expect(laid.readCell(1, 1).style.bg.eql(ground.bg));
        try std.testing.expect(laid.readCell(0, 0).style.fg.eql(@import("widget_style.zig").frame(caps, .top_left, true).style.fg));
    };
}

test "Sign-in pending and uncertain API receipts survive replacement by a ChatGPT method without lending authority" {
    for ([_]bool{ false, true }) |uncertain| {
        var rig: BrowserRig = undefined;
        try rig.open();
        defer rig.close();
        const page = &rig.page;
        var activation = try testingActivation(page.init.?);
        activation.launch = .failed(.setup, error.HostRestartFailed);
        host_start.handoverFailed(&activation.launch.?, .{ .outcome = .{ .failed = .starting } });
        page.attempt = .key;
        page.state = .{ .page = .{ .saving = .key } };
        page.run.outcome = .{ .published = .{ .defaults = {}, .activation = activation, .connection = if (uncertain) .{ .unconfirmed = .{ .receipt = testingReceipt(), .cause = error.DirectorySyncFailed } } else .{ .committed = testingReceipt() } } };
        try page.settle(.{ .screen = &rig.ctx });
        try std.testing.expect(page.state.page == .pending and page.run.saved != null);
        try page.stageReceipt(null);
        try std.testing.expect(try page.freeze(.{ .account = .chatgpt }));
        page.state.page = .browser;
        try page.beginWithFault(&rig.ctx, .browser, .worker_start);
        try std.testing.expect(page.run.saved == null and page.state.page == .failed);
        var report: std.Io.Writer.Allocating = .init(rig.arena.allocator());
        try std.testing.expectError(if (uncertain) error.DirectorySyncFailed else error.HostRestartFailed, page.stopTo(&report.writer));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report.written(), "InjectedWorkerStartFailure"));
        if (uncertain) {
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report.written(), "DirectorySyncFailed"));
        } else try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report.written(), "Host handover:"));
    }
}

test "Sign-in API form setup retains inspect and map causes across recovery without replacing prior receipts" {
    for (std.enums.values(FormFault)) |fault| {
        var rig: BrowserRig = undefined;
        try rig.open();
        defer rig.close();
        const page = &rig.page;
        page.run.outcome = .{ .failed = .{ .cause = error.PriorOperationCause } };
        _ = try testingDraw(page, rig.ctx.alloc, 90, 28);
        try page.activateDrawnWithFault(&rig.ctx, .{ .choose = .api_key }, fault);
        const cause = if (fault == .inspect) error.InjectedConnectionInspectFailure else error.InjectedFormMapFailure;
        try std.testing.expect(page.state.page == .failed and page.state.page.failed.retry == .key);
        try std.testing.expect(page.form == null and page.task.thread == null and page.run.outcome.?.failed.cause == cause);
        try rig.send("\r");
        try std.testing.expect(page.state.page == .api and page.form != null and page.task.thread == null);
        var report: std.Io.Writer.Allocating = .init(rig.arena.allocator());
        try std.testing.expectError(error.PriorOperationCause, page.stopTo(&report.writer));
        for ([_][]const u8{ "PriorOperationCause", @errorName(cause) }) |name| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report.written(), name));
    }
}

test "Sign-in reuses the current working OpenAI source but only edits the revision shown" {
    const Hooks = struct {
        var activations: std.atomic.Value(u32) = .init(0);
        fn activate(init_: std.process.Init, _: selection.Intent, _: ?*const Cancellation) !Activation {
            _ = activations.fetchAdd(1, .monotonic);
            return testingActivation(init_);
        }
    };
    const Change = enum { label, source, gateway, unusable };
    for (std.enums.values(Change)) |change| for ([_]bool{ false, true }) |paste| {
        var rig: BrowserRig = undefined;
        try rig.open();
        defer rig.close();
        const page = &rig.page;
        Hooks.activations.store(0, .monotonic);
        page.activate = Hooks.activate;
        page.selectors.model = "custom-model";
        const store = try std.fs.path.join(rig.arena.allocator(), &.{ rig.env.get("HOME").?, "selected" });
        try page.target.set(store);
        var failure: @import("start_report.zig").Failure = undefined;
        const first = try host_start.editSavedConnection(page.init.?, store, provider_route.nameOf(.openai), .{ .standard_openai = "first-key" }, &failure);
        try rig.send("\t\r");
        try std.testing.expect(page.state.page == .api and page.form.?.value.openai.reusable);
        if (paste) try rig.send("replacement-key");
        const patch: host_start.ConnectionPatch = switch (change) {
            .label => .{ .label = "Another label" },
            .source => .{ .credential = .{ .pasted_key = "another-key" } },
            .gateway => .{ .base_url = "https://gateway.example/v1" },
            .unusable => .{ .credential = .{ .environment = "MISSING_KEY" } },
        };
        const other = try host_start.editSavedConnection(page.init.?, store, first.committed.name, .{ .edit = .{ .expected = first.committed.expected.entry, .patch = patch } }, &failure);
        page.state.focus = .connect;
        try rig.send("\r");
        try rig.wait(testingCompleted);
        try page.advance(&rig.ctx);
        const saved = try host_start.inspectSavedConnections(page.init.?, store, &failure);
        try std.testing.expectEqual(other.committed.expected.entry, saved.slice()[0].revision);
        const reusable = change == .label or change == .source;
        if (!paste and reusable) {
            try std.testing.expect(page.state.page == .connected and page.run.saved == null);
            try std.testing.expectEqual(@as(u32, 1), Hooks.activations.load(.monotonic));
            continue;
        }
        try std.testing.expect(page.task.thread == null and page.form == null and page.run.frozen == null and page.run.saved == null);
        try std.testing.expect(page.state.page == .failed and page.state.page.failed.failure == .superseded and page.state.page.failed.retry == .key);
        try std.testing.expectEqual(@as(u32, 0), Hooks.activations.load(.monotonic));
        try rig.send("\r");
        try std.testing.expect(page.state.page == .api and page.form != null);
        if (change == .gateway) try std.testing.expect(page.form.?.value.openai.revision == null) else try std.testing.expectEqual(other.committed.expected.entry, page.form.?.value.openai.revision.?);
        try std.testing.expectEqual(reusable, page.form.?.value.openai.reusable);
        var report: std.Io.Writer.Allocating = .init(rig.arena.allocator());
        try std.testing.expectError(error.ConnectionSuperseded, page.stopTo(&report.writer));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report.written(), "ConnectionSuperseded"));
        try std.testing.expectEqual(@as(u32, 0), Hooks.activations.load(.monotonic));
    };
}

test "Sign-in matching recheck keeps original uncertainty authority and never activates before confirmed durability" {
    const Hooks = struct {
        var activations: usize = 0;
        fn activate(init_: std.process.Init, _: selection.Intent, _: ?*const Cancellation) !Activation {
            activations += 1;
            return testingActivation(init_);
        }
    };
    for ([_]bool{ false, true }) |renamed| {
        var rig: BrowserRig = undefined;
        try rig.open();
        defer rig.close();
        const page = &rig.page;
        Hooks.activations = 0;
        page.activate = Hooks.activate;
        const form = try page.ensureForm();
        _ = form.model.set("custom-model", "custom-model".len);
        page.run.frozen = .{ .intent = .{ .store = "/selected-store", .provider = "openai", .model = form.model.text() }, .setup = .recheck };
        page.state.page = .{ .saving = .key };
        page.run.outcome = .{ .published = page.activatePublished(.{ .unconfirmed = .{ .receipt = testingReceipt(), .cause = error.DirectorySyncFailed } }) };
        try page.settle(.{ .screen = &rig.ctx });
        try std.testing.expect(page.state.page == .pending);
        try page.stageReceipt(null);
        try std.testing.expect(try page.freeze(.recheck));
        page.attempt = .recheck;
        page.state.page = .{ .saving = .recheck };
        const cause = if (renamed) error.InjectedCredentialDirectorySyncFailure else error.InjectedCredentialRenameFailure;
        page.run.outcome = if (renamed)
            .{ .published = page.activatePublished(.{ .unconfirmed = .{ .receipt = testingReceipt(), .cause = cause } }) }
        else
            .{ .failed = .{ .cause = cause } };
        try page.settle(.{ .screen = &rig.ctx });
        try std.testing.expectEqual(@as(usize, 0), Hooks.activations);
        try std.testing.expect(page.form.?.value == form and page.run.savedReceipt() != null);
        try std.testing.expectEqualStrings("custom-model", page.run.frozen.?.intent.model.?);
        if (renamed) {
            try std.testing.expect(page.state.page == .pending);
            try std.testing.expectEqual(cause, page.run.saved.?.connection.unconfirmed.cause);
        } else {
            try std.testing.expect(page.state.page == .failed);
            try std.testing.expectEqual(core.Attempt.recheck, page.state.page.failed.retry);
        }
        try std.testing.expect(try page.freeze(.recheck));
        var report: std.Io.Writer.Allocating = .init(rig.arena.allocator());
        try std.testing.expectError(error.DirectorySyncFailed, page.stopTo(&report.writer));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report.written(), "(DirectorySyncFailed)"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report.written(), @errorName(cause)));
        const count = report.written().len;
        try page.stopTo(&report.writer);
        try std.testing.expectEqual(count, report.written().len);
    }
}

test "Sign-in unknown API settings reach typed form failure instead of a guessed binding" {
    var rig: BrowserRig = undefined;
    try rig.open();
    defer rig.close();
    const page = &rig.page;
    const store = try std.fs.path.join(rig.arena.allocator(), &.{ rig.env.get("HOME").?, "store" });
    var directory = try std.Io.Dir.cwd().createDirPathOpen(page.init.?.io, store, .{ .permissions = .fromMode(0o700) });
    defer directory.close(page.init.?.io);
    const file = try directory.createFile(page.init.?.io, "host.json", .{ .permissions = .fromMode(0o600) });
    defer file.close(page.init.?.io);
    try file.writeStreamingAll(page.init.?.io, "{");
    try page.target.set(store);
    try rig.send("\t\r");
    try std.testing.expect(page.state.page == .failed and page.state.page.failed.retry == .key);
    try std.testing.expect(page.run.outcome.?.failed.cause == error.SettingsInvalid);
    try std.testing.expect(page.form == null and page.task.thread == null);
    var report: std.Io.Writer.Allocating = .init(rig.arena.allocator());
    try std.testing.expectError(error.SettingsInvalid, page.stopTo(&report.writer));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report.written(), "SettingsInvalid"));
}

test "Anthropic onboarding masks and cancels a key, retries a refused listing and rechecks the same named connection" {
    const Fixture = struct {
        fn discover(_: std.process.Init, _: []const u8, _: @import("connection_name.zig").Name, key: []const u8, _: *const std.atomic.Value(bool)) !protocol.Bounded(protocol.max_model_bytes) {
            if (!std.mem.eql(u8, key, "fixture-key")) return error.NoModels;
            var model: protocol.Bounded(protocol.max_model_bytes) = .{};
            try model.set("claude-fixture");
            return model;
        }
        var calls: usize = 0;
        fn activate(_: std.process.Init, intent: selection.Intent, _: ?*const Cancellation) !Activation {
            try std.testing.expectEqualStrings("anthropic", intent.provider.?);
            try std.testing.expectEqualStrings("claude-fixture", intent.model.?);
            calls += 1;
            if (calls == 1) return error.HostLaunchFailed;
            var answer: Activation = .{ .binding = .{}, .store = .{} };
            try answer.binding.provider.set(intent.provider.?);
            try answer.binding.model.set(intent.model.?);
            try answer.store.set(intent.store.?);
            return answer;
        }
    };
    var rig: BrowserRig = undefined;
    try rig.open();
    defer rig.close();
    const page = &rig.page;
    const home = rig.env.get("HOME").?;
    const store = try std.fs.path.join(rig.arena.allocator(), &.{ home, "selected" });
    try page.target.set(store);
    page.discover = Fixture.discover;
    page.activate = Fixture.activate;
    Fixture.calls = 0;
    try rig.send("\t\t\rdiscard-me");
    const text = try testingText(try testingDraw(page, rig.arena.allocator(), 90, 28), rig.arena.allocator());
    for ([_][]const u8{ "discard-me", "Base URL", "Model ID", "Request format" }) |hidden| try std.testing.expect(std.mem.indexOf(u8, text, hidden) == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "**********") != null);
    try rig.send("\x1b");
    try std.testing.expect(page.state.focus == .anthropic and page.form.?.value.key.text().len == 0);
    try rig.send("\r\r\r");
    try std.testing.expect(page.state.focus == .key and page.issue != null);
    try rig.send("refused\r\r");
    try rig.wait(testingCompleted);
    try page.advance(&rig.ctx);
    try std.testing.expect(page.state.page.failed.failure == .anthropic_listing);
    try std.testing.expectEqual(0, (try preferences.load(home)).provider.len);
    var failure: @import("start_report.zig").Failure = undefined;
    try std.testing.expectEqual(0, (try host_start.inspectSavedConnections(page.init.?, store, &failure)).len);
    try rig.send("\r\x1b[200~fixture-key\x1b[201~\r\r");
    try rig.wait(testingCompleted);
    try page.advance(&rig.ctx);
    try std.testing.expect(page.state.page == .pending);
    const revision = (try preferences.load(home)).defaults_revision;
    try rig.send("\r");
    try rig.wait(testingCompleted);
    try page.advance(&rig.ctx);
    try std.testing.expect(page.state.page == .connected);
    try std.testing.expectEqual(revision, (try preferences.load(home)).defaults_revision);
    try std.testing.expectEqual(2, Fixture.calls);
    const reopened = try preferences.load(home);
    try std.testing.expect(reopened.provider.eql("anthropic") and reopened.model.eql("claude-fixture"));
    try std.testing.expectEqual(1, (try host_start.inspectSavedConnections(page.init.?, store, &failure)).len);
    var report: std.Io.Writer.Allocating = .init(rig.arena.allocator());
    try std.testing.expectError(error.AnthropicListingFailed, page.stopTo(&report.writer));
    try std.testing.expect(std.mem.indexOf(u8, report.written(), "fixture-key") == null);
}

test "Anthropic onboarding cancels an in-flight listing before any publication" {
    const Fixture = struct {
        fn discover(init_: std.process.Init, _: []const u8, _: @import("connection_name.zig").Name, _: []const u8, stopped: *const std.atomic.Value(bool)) !protocol.Bounded(protocol.max_model_bytes) {
            const poll = @import("test_poll");
            try poll.waitUntil(init_.io, poll.after(init_.io, .fromSeconds(10)), stopped, poll.isSet);
            return error.Cancelled;
        }
    };
    var rig: BrowserRig = undefined;
    try rig.open();
    defer rig.close();
    rig.page.discover = Fixture.discover;
    const home = rig.env.get("HOME").?;
    try rig.page.target.set(try std.fs.path.join(rig.arena.allocator(), &.{ home, "new-store" }));
    try rig.send("\t\t\rfixture-key\r\r");
    try std.testing.expect(rig.page.state.page == .saving);
    try rig.send("\x1b");
    try rig.wait(testingCompleted);
    try rig.page.advance(&rig.ctx);
    try std.testing.expect(rig.page.state.page == .account);
    try std.testing.expectEqual(0, rig.page.form.?.value.key.text().len);
    try std.testing.expectEqual(0, (try preferences.load(home)).provider.len);
    try std.testing.expectError(error.FileNotFound, rig.tmp.dir.openDir(std.testing.io, "new-store", .{}));
}

test "Sign-in provider names remain complete in both choosers at narrow and wide sizes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]core.Entry{ .onboarding, .{ .add = .{ .named = true } } }) |entry| for ([_]u16{ 40, 46, 140 }) |width| {
        var page: Self = .{ .state = .init(entry) };
        const surface = try testingDraw(&page, arena.allocator(), width, 30);
        const text = try testingText(surface, arena.allocator());
        for ([_][]const u8{ "ChatGPT  ", "OpenAI API key  ", "Anthropic API key  ", "Custom connection  " }) |label| try std.testing.expect(std.mem.indexOf(u8, text, label) != null);
    };
}

test "Sign-in Anthropic accepts immediate text and paste before the first key field draw" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    var page: Self = .{};
    defer page.closeForm();
    _ = try testingDraw(&page, ctx.alloc, 46, 30);
    try page.activateDrawn(&ctx, .{ .choose = .anthropic });
    const text: vxfw.Event = .{ .key_press = .{ .codepoint = 'a', .text = "a" } };
    try page.widget().handleEvent(&ctx, text);
    try page.widget().handleEvent(&ctx, .paste_start);
    try page.widget().handleEvent(&ctx, text);
    try page.widget().handleEvent(&ctx, .paste_end);
    try std.testing.expectEqual(@as(usize, 2), page.form.?.value.editor(.key).text().len);
}

test "Sign-in Anthropic rejects a paste interrupted by focus loss or a changed field" {
    for ([_]bool{ false, true }) |blur| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        var page: Self = .{ .state = .{ .page = .api, .focus = .key, .destination = .anthropic } };
        defer page.closeForm();
        _ = try page.ensureForm();
        try testingSend(&page, &ctx, "\x1b[200~abc", 100, 30);
        if (blur) try page.widget().handleEvent(&ctx, .focus_out) else page.state.focus = .connect;
        try testingSend(&page, &ctx, "def\x1b[201~", 100, 30);
        try std.testing.expectEqual(@as(usize, 0), page.form.?.value.key.text().len);
        try std.testing.expect(page.paste == .none and page.task.thread == null);
        const screen = try testingText(try testingDraw(&page, ctx.alloc, 100, 30), ctx.alloc);
        try std.testing.expect(std.mem.indexOf(u8, screen, "Paste cancelled") != null);
    }
}

test "Sign-in hover preserves event consumption across layout" {
    var page: Self = .{};
    for ([_]bool{ true, false }) |consumed| {
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty, .consume_event = consumed };
        try page.widget().handleEvent(&ctx, .mouse_enter);
        try std.testing.expectEqual(consumed, ctx.consume_event);
        try page.widget().handleEvent(&ctx, .mouse_leave);
        try std.testing.expectEqual(consumed, ctx.consume_event);
    }
}

test "Sign-in keyboard can choose a visible provider before the highlight redraws" {
    const Owner = struct {
        opened: ?core.Named = null,
        fn named(raw: *anyopaque, _: *vxfw.EventContext, choice: core.Named) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.opened = choice;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]core.Entry{ .onboarding, .{ .add = .{ .named = true } } }) |entry| for ([_]u16{ 40, 140 }) |width| inline for (std.enums.values(core.Named)) |choice| {
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        var owner: Owner = .{};
        var page: Self = .{ .state = .init(entry), .userdata = &owner, .on_named = Owner.named };
        defer page.closeForm();
        _ = try testingDraw(&page, ctx.alloc, width, 30);
        const moves = std.mem.indexOfScalar(core.Control, page.state.controls(), @field(core.Control, @tagName(choice))).?;
        for (0..moves) |_| try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
        try page.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.enter } });
        if (entry == .add) {
            try std.testing.expectEqual(choice, owner.opened.?);
        } else {
            try std.testing.expect(page.state.current() == .api and page.state.destination == @field(core.ApiDestination, @tagName(choice)));
        }
    };
}

test "Sign-in method descriptions fit narrow terminals" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 40, 46 }) |width| {
        var page: Self = .{ .state = .{ .page = .method, .focus = .browser } };
        const surface = try testingDraw(&page, arena.allocator(), width, 30);
        const text = try testingText(surface, arena.allocator());
        for ([_][]const u8{ "This computer", "SSH or remote", "Unavailable" }) |description| try std.testing.expect(std.mem.indexOf(u8, text, description) != null);
    }
}

test "Sign-in guided key setup activates the chosen name and model and preserves every unrelated entry" {
    const Fixture = struct {
        const Saved = enum { none, standard, several, gateway, messages, keyless };
        const Choice = enum { openai, custom, reuse };
        var activated: ?Activation = null;
        var fail_restart: bool = false;

        fn activate(_: std.process.Init, intent: selection.Intent, apply_settings: ?*const Cancellation) !Activation {
            try std.testing.expect(apply_settings != null);
            var answer: Activation = .{ .binding = .{}, .store = .{} };
            try answer.binding.provider.set(intent.provider.?);
            try answer.binding.model.set(intent.model.?);
            try answer.store.set(intent.store.?);
            answer.launch = if (fail_restart) .failed(.setup, error.HostRestartFailed) else .{ .outcome = .{ .ready = .{ .facts = undefined, .adopted = true } } };
            activated = answer;
            return answer;
        }

        fn entries(alloc: std.mem.Allocator, bytes: []const u8) ![]std.json.Value {
            const doc = try std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{});
            return doc.object.get("connections").?.array.items;
        }

        fn find(items: []std.json.Value, name: []const u8) !std.json.Value {
            for (items) |item| if (std.mem.eql(u8, item.object.get("name").?.string, name)) return item;
            return error.MissingConnection;
        }
    };
    const standard = @import("provider_name.zig").api_base_url;
    const custom_base = "https://new.example/v1";
    for (std.enums.values(Fixture.Saved)) |prior| for (std.enums.values(Fixture.Choice)) |choice| {
        const editable = prior == .standard or prior == .several;
        if (choice == .reuse and !editable) continue;
        errdefer std.debug.print("guided {s} with {s}\n", .{ @tagName(choice), @tagName(prior) });
        var rig: BrowserRig = undefined;
        try rig.open();
        defer rig.close();
        const alloc = rig.arena.allocator();
        const page = &rig.page;
        const store = try std.fs.path.join(alloc, &.{ rig.env.get("HOME").?, "selected" });
        const path = try std.fs.path.join(alloc, &.{ store, "host.json" });
        try page.target.set(store);
        try rig.env.put("OLD_KEY", "old-key");
        var failure: @import("start_report.zig").Failure = undefined;
        const several = prior == .several;
        const Format = struct { family: []const u8, dialect: []const u8, web_search: bool };
        const formats = [_]Format{
            .{ .family = "messages", .dialect = "anthropic-messages/1", .web_search = false },
            .{ .family = "responses", .dialect = "openai-responses/2", .web_search = true },
        };
        const served: []const Format = switch (prior) {
            .messages => formats[0..1],
            .several => &formats,
            else => formats[1..],
        };
        const headers: []const struct { name: []const u8, from: struct { kind: []const u8, value: []const u8 } } = if (several)
            &.{.{ .name = "x-team", .from = .{ .kind = "literal", .value = "blue" } }}
        else
            &.{};
        const rules: []const struct { models: []const []const u8, family: []const u8 } = if (several) &.{.{ .models = &.{"chosen-*"}, .family = "responses" }} else &.{};
        const seed = try std.json.Stringify.valueAlloc(alloc, .{.{
            .name = if (prior == .none) "custom" else "openai",
            .label = "Keep my label",
            .base_url = if (prior == .gateway) "https://old.example/v1" else if (prior == .keyless) "http://localhost:42069/v1" else standard,
            .credential = try std.json.parseFromSliceLeaky(std.json.Value, alloc, if (prior == .keyless)
                \\{"kind":"none"}
            else if (several)
                \\{"kind":"key","placement":"x-api-key","source":{"kind":"env","name":"OLD_KEY"}}
            else
                \\{"kind":"key","placement":"bearer","source":{"kind":"env","name":"OLD_KEY"}}
            , .{}),
            .formats = served,
            .headers = headers,
            .refusals = &[_]std.json.Value{},
            .assign = rules,
            .models = .{ .list = if (prior == .messages) "anthropic" else "openai" },
        }}, .{});
        try host_start.savedEdit(page.init.?, store, "connections", seed, &failure);
        _ = try host_start.editSavedConnection(page.init.?, store, @import("connection_name.zig").Name.parse("sibling").?, .{ .add = .{
            .label = "Untouched",
            .base_url = "https://sibling.example/v1",
            .credential = .{ .environment = "OTHER_KEY" },
        } }, &failure);
        const before = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, alloc, .limited(1024 * 1024));
        const custom = choice == .custom;
        const edit = choice == .openai and editable;
        const name: []const u8 = if (custom) (if (prior == .none) "custom-2" else "custom") else switch (prior) {
            .gateway, .messages, .keyless => "openai-2",
            else => "openai",
        };
        Fixture.activated = null;
        Fixture.fail_restart = prior == .standard;
        page.activate = Fixture.activate;
        try rig.send(if (custom) "\t\t\t\r" else "\t\r");
        const text = try testingText(try testingDraw(page, alloc, 90, 28), alloc);
        try std.testing.expectEqual(custom, std.mem.indexOf(u8, text, "Base URL") != null);
        if (custom) try rig.send(custom_base ++ "\t");
        if (choice != .reuse) try rig.send("\x1b[200~new-key\x1b[201~");
        try rig.send("\tchosen-model\t\r");
        try rig.wait(testingCompleted);
        try page.advance(&rig.ctx);
        if (Fixture.fail_restart) {
            if (choice == .reuse) {
                try std.testing.expect(page.state.page == .failed and page.state.page.failed.failure == .host and page.state.page.failed.retry == .existing);
            } else {
                try std.testing.expect(page.state.page == .pending);
            }
            Fixture.fail_restart = false;
            Fixture.activated = null;
            try rig.send("\r");
            try rig.wait(testingCompleted);
            try page.advance(&rig.ctx);
        }
        try std.testing.expect(page.state.page == .connected);
        const active = Fixture.activated orelse return error.MissingActivation;
        try std.testing.expectEqualStrings(name, active.binding.provider.slice());
        try std.testing.expectEqualStrings("chosen-model", active.binding.model.slice());
        try std.testing.expectEqual(choice != .reuse, page.run.savedReceipt() != null);
        const after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, alloc, .limited(1024 * 1024));
        if (prior == .standard) {
            var report: std.Io.Writer.Allocating = .init(alloc);
            try std.testing.expectError(error.HostRestartFailed, page.stopTo(&report.writer));
        }
        if (choice == .reuse) {
            try std.testing.expectEqualStrings(before, after);
            continue;
        }
        const old = try Fixture.entries(alloc, before);
        const updated = try Fixture.entries(alloc, after);
        try std.testing.expectEqual(old.len + @as(usize, @intFromBool(!edit)), updated.len);
        const target = (try Fixture.find(updated, name)).object;
        const credential = target.get("credential").?;
        var key: api_key.Key = .{};
        defer key.wipe();
        try std.testing.expect(try api_key.read(credential.object.get("source").?.object.get("path").?.string, &key));
        try std.testing.expect(std.mem.eql(u8, "new-key", key.slice()));
        if (!edit) {
            try std.testing.expectEqualStrings(if (custom) "Custom" else "OpenAI", target.get("label").?.string);
            try std.testing.expectEqualStrings(if (custom) custom_base else standard, target.get("base_url").?.string);
            const format = target.get("formats").?.array.items[0].object;
            try std.testing.expectEqualStrings("openai-responses/2", format.get("dialect").?.string);
            try std.testing.expectEqual(!custom, format.get("web_search").?.bool);
        }
        for (old) |*entry| {
            const original = entry.object.get("name").?.string;
            if (edit and std.mem.eql(u8, original, name)) {
                const saved = entry.object.getPtr("credential").?;
                saved.object.getPtr("source").?.* = credential.object.get("source").?;
            }
            const expected = try std.json.Stringify.valueAlloc(alloc, entry.*, .{});
            try std.testing.expect(std.mem.indexOf(u8, after, expected) != null);
        }
    };
}
