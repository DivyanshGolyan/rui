# Conversation, settings, and skills

[Architecture](../../ARCHITECTURE.md) owns shared guarantees, terminology, and the source map.
[Verification](../../VERIFICATION.md) owns global evidence rules and gates.

## Accepted contract

### Conversation and current settings

#### Conversation entries and pending messages

**Conversation** is the immutable ordered history of User text, assistant text, Tool Calls, Tool Results and System Instructions.
No edit, deletion or compaction rewrites it.
An admitted Message and its Conversation entry are distinct: **projection** appends the admitted message to the history, and admission can precede it.

Message and retry admissions share one order within their Session. A Message supplies content. A retry identifies a failed Turn whose saved Conversation the Host will use for a fresh model request.
A background Action's final input uses the same queue, with Host-recorded Action provenance and a reference to its sole Resolution.
Session stop and per-Action stop win over their selected background Actions: their stopped Resolutions are recorded exactly once but admitted as no input and start no Turn. A final input admitted before the stop stays admitted.
An unsettled owed stop from an attached parent already has stop authority before the child's `session_stop` row exists; one stopped predicate governs Action eligibility, final input admission, pending input selection and Tool Call continuation, and never changes an in-flight request.
Host death ends an unresolved background Action with a final Resolution, delivered exactly once unless a saved stop suppresses it. Execution is never resumed or retried.

During active work, later admissions wait for the next input boundary without changing Conversation or a frozen model request.
At a boundary, one transaction selects all eligible pending messages through the observed cutoff, binds them to the Turn, appends their entries and admits the next model Operation; late selection cannot overwrite a saved stop, and input beyond the cutoff stays queued.
When a retry is first, the scheduler binds it to a fresh Turn and admits its first Operation atomically. The Turn uses the settings selected at model admission. If it compacts first, it continues to the requested response. A later Message waits for the next eligible input boundary. The Conversation retains the original Messages and tool results, and the failed Turn retains its recorded outcome.
A selected message's binding is final, with no automatic requeue.
Stop or cancellation may instead exclude unselected input and supply cancellation without inventing a Turn.

**Queue invariant:** eligible queued input, or a completely settled Tool Call group awaiting continuation, makes a resumable Session runnable; no additional message is needed.
Eligible input is admitted, unselected and not excluded by stop or cancellation.
Runnable state is derived, never stored as a Session phase, wake receipt or per-Session worker.
Core discovers work from committed facts after admission, boundaries, settlement, prerequisite changes and restart, so lost notifications cannot lose work.
Eligible candidates are admitted eventually under sustained competition per [capacity and selection progress](resources.md#capacity-and-selection-progress); there is no public cross-Session winner order or per-wait bound.
A blocked prerequisite leaves input queued; an admitted Operation failure settles selected input through its Turn.

Compaction leaves pending messages alone.
No model-created conversational Input Request exists; permission decisions are control facts, not messages.

#### Selecting current settings

A **Session Context Revision** records persistent configuration from sparse caller updates; its storage representation is private.
Revisions do not apply uniformly:

| Setting | Selection boundary |
| --- | --- |
| Model inputs | Model Operation admission. |
| Permission Mode | Child Action admission, when core authorizes the action. |
| Resource limits | The owning execution or resource scope. |
| Host settings | Host startup, outside Session configuration. |
| Label | Presentation only; takes effect at commit and no Operation freezes it. |

No separate settings store or applied-state machinery exists.
Session identity, Workspace/access scope and provider binding are fixed under [configuration admission](admission.md#naming-and-configuring-a-session) (a connection may switch within its wire format); other settings are mutable.
Omission never clears a field (defaults: `src/configuration_defaults.zig`).
Settings are plain data captured per invocation; each Session evolves independently and sharing a settings object creates no shared entity.
Revisions add no provider capabilities.

Tool names stay exactly as MCP servers supply them, with no inferred server namespace (D120).
At Host startup an unreachable server keeps its saved tool copies; a configured server with no records contributes none (D147).
A spec naming a tool absent from the catalog is refused `mcp_server_unavailable` if any configured MCP server contributes no tools, otherwise `unknown_tool`; the advisory `message` names the first unknown tool in canonical order and, deliberately not as an ownership claim, every empty server that might provide it (D241).
The same decision applies to creating Messages and `start_agent` (which returns a failed tool result naming `spec.tools`).
Only the code is durable; the advisory message is derived from the current Host's catalog, including on replay.
An admitted MCP call that cannot reach its server returns `mcp_server_unavailable` as a tool result (A-D116).

A Label-only revision adds no Conversation entry and changes no model input.
`--label ""` clears it, the one spelling that can never be a Label.
A Session can label itself from Bash with `--store "$RUI_STORE" --session "$RUI_ADDRESS"`, and its collaboration context names that command.
Configuration carries no sender, so any client that reaches the Store may relabel any Session, as it may already reconfigure it.

Codex **Reasoning Effort** is an explicitly stated, nullable persistent Session setting (D111) with a closed grammar (`codec_abi.Effort`).
For a catalog-listed model an explicit value is accepted only when its entry advertises it; an unlisted model passes any value in the grammar (D229).
`none` is a literal effort, not a reset. Catalog-only values such as `ultra` neither expand the grammar nor trigger a fallback.
Catalog support is source metadata, not account entitlement or live backend qualification.
The Host default is `low` when supported, else the model's lowest listed effort, else null.
A saved personal effort sent as a creation preference applies only when effort is omitted and accepted for the model; an explicit effort is never downgraded.
On an existing Session omission preserves the saved effort, and explicit null requests the Host default.
The pinned `openai-responses/2` codec cannot encode a return to unspecified effort, so a reset that would clear an assigned value rejects atomically as `unsupported_reasoning_effort` (D165).
Current inspection reports the effective `reasoning_effort` and the saved nullable `reasoning_effort_override`.
For a pre-D111 Session with null settings the configuration owner carries forward its latest Operation's frozen effort; it infers no catalog or product default.
Each model Operation (including compaction and continuation) freezes the resolved effort, its configured-choice source, the previous same-Binding effective effort and override, and whether its request emits an effort update; replacement Attempts and reopened views use the stored value, never later settings or catalog policy.
Persisted values outside the grammar are corruption.
There is no per-Message override, automatic downgrade or model substitution.

New requests select one committed revision; there is no Turn-wide configuration copy, temporary override layer, cross-call lock or historical revision precondition.
Configuration and later messages may interleave with other clients, and a later message failure does not roll back configuration.
Queued messages capture no model settings at admission: at the next assistant-response input boundary they use the effective context selected for that request, so a configuration committed before that boundary applies to the queued message and one committed after affects only later requests, never an admitted Operation or its replacement Attempts.
This boundary does not define when action permission policy changes take effect; authorization owns that.

#### Skills

A **Skill Catalog** is a Session's sorted list of skill names, descriptions and absolute `SKILL.md` paths.
The shared Host capture owner discovers only `<repository>/.agents/skills` and the Host user's `~/.agents/skills` before any Session is created (direct API, initial Message and `start_agent` alike); no `.claude` roots, marketplace, installation or package machinery participates.
A valid repository skill wins a same-name home skill; within a root the bytewise-smallest valid directory name wins a repeated declared name.
The declared name, not the directory or symlink spelling, is the catalog and invocation identity.
Pinned LibYAML validates the whole frontmatter; required `name` and nonempty `description` follow the Agent Skills format, except that overlong descriptions stay discoverable: catalog descriptions over 1,024 code points shorten to 1,023 plus `…`, changing only catalog metadata.
Unknown optional or vendor fields are ignored, including `disable-model-invocation` even when true and tool/permission metadata.
Discovery reads no sibling resources and runs no script.
Broken paths and missing roots are absent; other I/O failures fail the whole capture.
The initial nonempty Catalog appends an immutable catalog-origin System Instruction before any model Operation; an empty Catalog is captured durably but adds none.
Normal defaults offer and load `skill` even with no skills; an explicit restricted tool set stays authoritative.

The model `skill` tool accepts `invoke` with a name, or `reload` without one.
A Message invokes skills by text: each `/name` at a word boundary that names a skill in the recipient's catalog binds it once, at first use; any other `/word` (`/tmp/x`, `/month`) stays prose.
Every Message door binds the same way through one Host step (`session_skills.bind`) before its Store transaction: client and peer `message`, `message_agent`, `start_agent` (against the new Session's initial catalog) and an attached child's ending answer.
There is no `skills` wire field, `--skill` option or `/skill` command.
The Message keeps its typed text once, and each bound skill is saved after it (`message_skill`) with its complete raw `SKILL.md` read at send. The Turn that takes the Message projects each as its own Conversation entry (kind `skill`) after the Message's entry; Ctrl-P recall and Activity read the typed text.
An unreadable bound skill refuses a client's or peer's Message (`skill_file_unavailable`, `skill_file_too_large`, `skill_text_invalid`; a Message's skills total at most 1 MiB), fails a `message_agent` or `start_agent` call with nothing sent or started, and leaves an owed child ending, which cannot be refused, delivered without skills.
Skill entries are host inputs: compaction keeps them verbatim like the Message, and a history floor (D217) drops each with its Message's drop unit.
Catalog suggestions (`skill_suggestions`) are bounded metadata-only reads with copied query scope, never a frontend filesystem reader or persistent active-skill registry; `skill_completion.match` and `.order` own ranking, independent of catalog traversal.
Invocation reads the advertised path anew and returns the complete raw `SKILL.md` as ordinary immutable conversation content, with no added authority, tools or permissions; sibling resources stay reachable through the Session's existing tools and permissions.
There is no active-skill state, body pinning, retention exception, reinjection or baseline rewriting.

`/reload-skills` and `session configure --reload-skills` rescan both roots without admitting a Message, changing the configuration revision or starting model work; the model tool's reload settles its ordinary Tool Result in the existing Turn.
Both compare the captured candidate against the latest durable Catalog inside the settlement transaction and append one ordinary System Instruction with only added, removed and changed entries (name, description or winning path). Body-only edits are a no-op reload, but a later invocation reads the new bytes.
Failed scans preserve the previous Catalog and never fabricate removals.
File capture happens outside the Store writer; captured bytes, catalog metadata and any delta commit atomically with their originating command or tool settlement.
Matching keyed replay returns its saved outcome before filesystem capture, and admitted Operations and replacement Attempts use frozen history, never a rescan.

Bounds fail explicitly rather than truncating semantic input: `SKILL.md` 1 MiB, YAML frontmatter 64 KiB, 4096 direct children per root, 4096 winning Catalog entries, 64 MiB encoded metadata.
Malformed metadata is not a valid candidate, but I/O, UTF-8 path and resource-limit failures abort discovery.
Each nonzero catalog snapshot must have its exact same-position System Instruction; missing, mismatched or private provenance fences rather than repairing history. Only the empty initial snapshot uses position zero without one.

#### AGENTS.md

Rui shows the model the AGENTS.md files that govern where it works, best effort, never by rewriting earlier history ([#2668](https://github.com/DivyanshGolyan/rui/issues/2668)).
A directory's chain is every `AGENTS.md` from the repository root (the nearest ancestor holding a `.git` directory or file) down to that directory, root first; with no repository it is the directory's own file (`agents_md.unshown`, which asks the Store about exactly the directories it visits and never opens a file the Session already captured).
A capture belongs to the Session, and two doors bring files.
Every Message door reads the recipient's Workspace chain in the same Host step that binds skills (`session_skills`), and the Message's transaction appends each new file to the Session's captures (`agents_md_capture`, keyed by Session and sequence and found by the governed directory).
A Bash call reads the chains of the places its command names (`bash_paths.scan`: words containing `/` or starting with `~` or `.`, the text after a word's last `=`, less variables, globs and URLs, at most 32), a file counting as its directory.
It scans at launch, reads after the command exits so places it made count, at least one file and then at most 256 KiB within 100 ms, so every touch makes progress, and its settlement commits the new files with its unchanged result or not at all; files past the limits, or lost with a rolled-back settlement, wait for the next touch.
A captured file is not re-read on later touches. The reload door (`/reload-skills` and the `skill` tool's reload, `session_skills.capture`) re-reads every captured directory (`agents_md.changed`): a file whose text changed comes back, a removed one comes back as a notice that its instructions no longer apply, an unreadable one keeps its earlier text, and the reload's transaction appends them as new captures with its outcome; unchanged files are not charged to the 256 KiB limit, and the first changed file is always taken.
The Store alone decides whether a file is new (`agents_md.admits`: no capture of its directory, or the latest holds other text), inside the writer, so doors racing outside it never capture the same text twice; earlier entries never change, and a later entry for a directory replaces the earlier one.
The next assistant-response request of any kind, compaction aside, projects every pending capture as its own Conversation entry (kind `agents_md`, naming its capture), ahead of the request's Messages, in Codex's wording: `# AGENTS.md instructions for <dir>` and the file's text inside `<INSTRUCTIONS>` tags. Pending is derived from the highest projected sequence, as pending System Instructions are.
A file over 64 KiB or not UTF-8 is captured as a notice naming its size and asking the model to read it with Bash; an unreadable file is skipped.
History floors never drop an `agents_md` entry, so a captured file stays shown for the Session's life; Activity has an `agents_md` row for each; the frame paragraph in `model_instructions.txt` gives the files' scope and precedence and asks the model to read any AGENTS.md Rui has not shown.

#### Recording and rendering instruction updates

Every admitted explicit instruction update appends an immutable System Instruction, including reversals and fresh equal values (A→B→A records B and the second A; A→A is an update).
Matching replay adds nothing; omitting instructions creates no update.
The configuration revision and its instruction entry commit atomically.
Operation admission and replay derive from canonical originating-update references and the initial baseline, including compaction-covered entries, never text equality or a queue/applied flag/receipt.

At admission core freezes the canonical boundary and effective instructions for the Operation; the provider adapter owns provider- and model-specific projection (one wire block per entry, coalescing or lowering) provided the request preserves instruction authority. No wire-block count or placement is a core guarantee.
With unchanged adapter rules reconstruction yields equivalent provider input; an adapter-rule change may alter rendering without changing authority, the Operation boundary or Conversation. Provider cache layout never redefines canonical history.
Model-visible time/date/timezone/Workspace bind the adapter's immutable rendering for the Operation; tool observations belong to results. There is no automatic clock refresh or environment reconstruction on retry.

#### Text and structured answers

An optional persistent **Output Schema** selects a model-generated structured Final Answer; absence selects text.
The producing request freezes it, the adapter validates the response in the bounded path, and callers receive that value without reinterpretation.
Unsupported schemas, refusal, incomplete generation and invalid output fail explicitly: no prose conversion, repair call, per-caller schema or reinterpretation under later settings.

## Required evidence

### Skills

`skills-integration` uses an isolated Workspace and HOME and a deterministic loopback model endpoint that records incoming bytes before replying; it checks native public readers and actual provider inputs, not direct Store edits or terminal excerpts.
`zig build yaml-linux-compile` compiles the pinned libyaml as strict C99 against Linux glibc headers for x86-64 and ARM64; removing `yamlLibrary` must fail at libyaml's `strdup` declaration, not witness setup.
Focused `skills ` tests, Store tests (content imports, `content_import` and `before_commit` rollback, catalog provenance), reload fault tests, archive-composition tests and the adapter lifecycle test own the cases.
Populated format-56/wire-9 and format-58/wire-10 SQLite fixtures upgrade through the production Store; the MySQL migrations run when a live test server is configured.
Negative controls revert each boundary fix and must fail its owner assertion, not fixture setup.
These are synthetic local evidence, not live provider, remote filesystem or power-loss qualification.

#### Host settings defaults

The functional-core domain matrix compares omitted, explicit and null settings against independently recorded base values; Store tests cover defaulted child authority and keyed replay after parent or catalog changes; CLI, TUI and TypeScript creation run against SQLite and live MySQL. A reverting mutation must fail the relevant default assertion.

#### Parent creation (D178)

Focused `configure parent` Store tests, the Host test for inherited in-memory Bash environment, and the unchanged `start_agent`, Store entry-point round-budget and Current report dependency-depth tests run on SQLite and live MySQL; the create path keeps the ordinary four-round budget.
Mutating the shared tool narrowing refusal must fail both creation and `start_agent`.
`MCP parent creation narrows configured intent and saves no derived offer at either door` crosses native creation and `start_agent`; replacing the shared parent intent source with the latest frozen Operation offer fails it and the existing unloaded-MCP `start_agent` test.
`openapi` focused tests cover generated examples, including the create-only relation.
