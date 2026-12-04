# Conversation, settings, and skills

## Accepted contract

### Conversation and current settings

#### Conversation entries and pending messages

**Conversation** is the immutable ordered history of User text, assistant text, Tool Calls, Tool Results and System Instructions.
No edit, deletion or compaction rewrites it.
An admitted Message and its Conversation entry are distinct: **projection** appends the admitted message to the history, and admission can precede it.

A background Action's final input uses the same queue as Messages, with Host-recorded Action provenance and a reference to its sole Resolution.
Session stop and per-Action stop win over their selected background Actions: their Resolutions are recorded exactly once but admitted as no input and start no Turn.
A final input admitted before the stop stays admitted.
An unsettled owed stop from an attached parent has stop authority before the child's `session_stop` row exists.
One stopped predicate governs Action eligibility, final input admission, pending input selection and Tool Call continuation, and never changes an in-flight request.
Host death ends an unresolved background Action with one final Resolution, delivered exactly once unless a saved stop suppresses it.
Execution is never resumed or retried.

Selection at an input boundary is one transaction through the observed cutoff; late selection cannot overwrite a saved stop, and input beyond the cutoff stays queued.
A selected message's binding is final, with no automatic requeue.
Stop or cancellation may instead exclude unselected input and supply cancellation without inventing a Turn.
A retry first binds to a fresh Turn whose settings were selected at model admission.
The Conversation keeps the original Messages and tool results, and the failed Turn keeps its recorded outcome.

**Queue invariant:** eligible queued input, or a completely settled Tool Call group awaiting continuation, makes a resumable Session runnable; no additional message is needed.
Eligible input is admitted, unselected and not excluded by stop or cancellation.
Runnable state is derived, never stored as a Session phase, wake receipt or per-Session worker.
Core discovers work from committed facts, so lost notifications cannot lose work.
Enforced by the runnable-discovery tests in `src/store/sqlite_tests/model_admission.zig`.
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
Omission never clears a field.
Settings are plain data captured per invocation; each Session evolves independently and sharing a settings object creates no shared entity.
Revisions add no provider capabilities.

Tool names stay exactly as MCP servers supply them, with no inferred server namespace (D120).
A spec naming a tool absent from the catalog is refused `mcp_server_unavailable` if any configured MCP server contributes no tools, otherwise `unknown_tool`; the advisory message names the first unknown tool and, deliberately not as an ownership claim, every empty server that might provide it (D241).
Creating Messages and `start_agent` follow the same decision.
Only the code is durable; the advisory message is derived from the current Host's catalog, including on replay.

A Label-only revision adds no Conversation entry and changes no model input.
Configuration carries no sender, so any client that reaches the Store may relabel any Session, as it may already reconfigure it.

Codex **Reasoning Effort** is an explicitly stated, nullable persistent Session setting (D111) with a closed grammar owned by `codec_abi.Effort`.
For a catalog-listed model an explicit value is accepted only when its entry advertises it; an unlisted model passes any value in the grammar (D229).
`none` is a literal effort, not a reset.
Catalog-only values such as `ultra` neither expand the grammar nor trigger a fallback.
Catalog support is source metadata, not account entitlement or live backend qualification.
A saved personal effort sent as a creation preference applies only when effort is omitted and accepted for the model; an explicit effort is never downgraded.
The pinned `openai-responses/2` codec cannot encode a return to unspecified effort, so a reset that would clear an assigned value rejects atomically as `unsupported_reasoning_effort` (D165).
For a pre-D111 Session with null settings the configuration owner carries forward its latest Operation's frozen effort; it infers no catalog or product default.
Each model Operation (including compaction and continuation) freezes its resolved effort.
Replacement Attempts and reopened views use that stored value, never later settings or catalog policy.
Persisted values outside the grammar are corruption.
There is no per-Message override, automatic downgrade or model substitution.

New requests select one committed revision; there is no Turn-wide configuration copy, temporary override layer, cross-call lock or historical revision precondition.
Configuration and later messages may interleave with other clients, and a later message failure does not roll back configuration.
Queued messages capture no model settings at admission: at the next assistant-response input boundary they use the effective context selected for that request.
A configuration committed before that boundary applies to the queued message; one committed after affects only later requests, never an admitted Operation or its replacement Attempts.
This boundary does not define when action permission policy changes take effect; authorization owns that.

#### Skills

A **Skill Catalog** is a Session's sorted list of skill names, descriptions and absolute `SKILL.md` paths.
Discovery reads only the repository's and the Host user's `.agents/skills` roots, before any Session is created.
`.claude` roots, marketplaces, installation and package machinery are not read (rejected).
Discovery reads no sibling resources and runs no script.
Pinned LibYAML validates the whole frontmatter.
Vendor and unknown optional fields are ignored, including `disable-model-invocation` even when true.
Overlong descriptions stay discoverable: only the catalog metadata is shortened.
The initial nonempty Catalog appends an immutable catalog-origin System Instruction before any model Operation; an empty Catalog is captured durably but adds none.
Normal defaults offer and load `skill` even with no skills; an explicit restricted tool set stays authoritative.

A Message invokes skills by text: each `/name` naming a skill in the recipient's catalog binds it once, at first use, through one Host step (`session_skills.bind`) before its Store transaction.
There is no `skills` wire field, `--skill` option or `/skill` command; there is no active-skill state, body pinning, retention exception, reinjection or baseline rewriting.
The Message keeps its typed text once; each bound skill is saved after it (`message_skill`) with its complete raw `SKILL.md` read at send.
The Turn that takes the Message projects each as its own Conversation entry (kind `skill`) after the Message's entry.
Ctrl-P recall and Activity read the typed text.
An unreadable or oversized bound skill refuses a client's or peer's Message and fails a `message_agent` or `start_agent` call with nothing sent or started.
An owed child ending cannot be refused, so it is delivered without skills.
Skill entries are host inputs: compaction keeps them verbatim like the Message, and a history floor (D217) drops each with its Message's drop unit.
Catalog suggestions are metadata-only reads with copied query scope, never a frontend filesystem reader or persistent active-skill registry.
Invocation reads the advertised path anew and returns the complete raw `SKILL.md` as ordinary immutable conversation content, with no added authority, tools or permissions.

`/reload-skills` and `session configure --reload-skills` rescan both roots without admitting a Message, changing the configuration revision or starting model work.
The reload appends one ordinary System Instruction with only the added, removed and changed entries; body-only edits are a no-op reload, but a later invocation reads the new bytes.
Failed scans preserve the previous Catalog and never fabricate removals.
File capture happens outside the Store writer, and captured bytes and any delta commit atomically with their originating command or tool settlement.
Matching keyed replay returns its saved outcome before filesystem capture, and admitted Operations and replacement Attempts use frozen history, never a rescan.

Bounds fail explicitly rather than truncating semantic input: `SKILL.md` 1 MiB, YAML frontmatter 64 KiB, 4096 direct children per root, 4096 winning Catalog entries, 64 MiB encoded metadata.
Malformed metadata is not a valid candidate, but I/O, UTF-8 path and resource-limit failures abort discovery.
Each nonzero catalog snapshot must have its exact same-position System Instruction; missing, mismatched or private provenance fences rather than repairing history.
Only the empty initial snapshot uses position zero without one.

Enforced by the `skills` tests in `src/skills.zig` and `src/store/tests/skills.zig`, and the `inline skills` tests in `src/session_skills.zig`.

#### AGENTS.md

Rui shows the model the AGENTS.md files that govern where it works, best effort, never by rewriting earlier history ([#2668](https://github.com/DivyanshGolyan/rui/issues/2668)).
A directory's chain is every `AGENTS.md` from the repository root (the nearest ancestor holding a `.git` directory or file) down to that directory, root first; with no repository it is the directory's own file.
A capture belongs to the Session.
Message doors read the recipient's Workspace chain in the same Host step that binds skills.
A Bash call reads the chains of the places its command names, after the command exits, at most 256 KiB and 100 ms per touch; its settlement commits the new files with its unchanged result or not at all.
Files past the limits wait for the next touch.
The reload door (`/reload-skills` and the `skill` tool's reload) re-reads every captured directory: a changed file comes back, a removed one comes back as a notice that its instructions no longer apply, and an unreadable one keeps its earlier text.
Unchanged files are not charged to the 256 KiB limit.
The Store alone decides whether a file is new, inside the writer, so doors racing outside it never capture the same text twice; earlier entries never change, and a later entry for a directory replaces the earlier one.
The next assistant-response request of any kind, compaction aside, projects every pending capture as its own Conversation entry (kind `agents_md`) ahead of the request's Messages.
History floors never drop an `agents_md` entry, so a captured file stays shown for the Session's life.
The frame paragraph in `model_instructions.txt` gives the files' scope and precedence and asks the model to read any AGENTS.md Rui has not shown.

Enforced by the `agents md` tests in `src/agents_md.zig` and `src/store/tests/agents_md.zig`, and the bash path tests in `src/bash_paths.zig`.

#### Recording and rendering instruction updates

Every admitted explicit instruction update appends an immutable System Instruction, including reversals and fresh equal values (A→B→A records B and the second A; A→A is an update).
Matching replay adds nothing; omitting instructions creates no update.
The configuration revision and its instruction entry commit atomically.
Operation admission and replay derive from canonical originating-update references and the initial baseline, never text equality or a queue/applied flag/receipt.

At admission core freezes the canonical boundary and effective instructions for the Operation; the provider adapter owns provider- and model-specific projection, provided the request preserves instruction authority.
No wire-block count or placement is a core guarantee.
With unchanged adapter rules reconstruction yields equivalent provider input; an adapter-rule change may alter rendering without changing authority, the Operation boundary or Conversation.
Provider cache layout never redefines canonical history.
Model-visible time/date/timezone/Workspace bind the adapter's immutable rendering for the Operation.
There is no automatic clock refresh or environment reconstruction on retry.

#### Text and structured answers

An optional persistent **Output Schema** selects a model-generated structured Final Answer; absence selects text.
The producing request freezes it, the adapter validates the response in the bounded path, and callers receive that value without reinterpretation.
Unsupported schemas, refusal, incomplete generation and invalid output fail explicitly: no prose conversion, repair call, per-caller schema or reinterpretation under later settings.
