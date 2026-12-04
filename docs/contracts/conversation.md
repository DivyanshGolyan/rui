# Conversation, settings, and skills

Code and tests own the Conversation, Session settings and skills; this file keeps only decisions, platform facts and rules no check enforces yet.

## Conversation entries and pending messages

**Conversation** is the immutable ordered history of User text, assistant text, Tool Calls, Tool Results and System Instructions.
No edit, deletion or compaction rewrites it.
An admitted Message and its Conversation entry are distinct: **projection** appends the admitted message to the history, and admission can precede it.

Runnable state is derived, never stored as a Session phase, wake receipt or per-Session worker.
Eligible candidates are admitted eventually under sustained competition per [capacity and selection progress](resources.md#capacity-and-selection-progress); there is no public cross-Session winner order or per-wait bound.

No model-created conversational Input Request exists; permission decisions are control facts, not messages.

## Selecting current settings

A **Session Context Revision** records persistent configuration from sparse caller updates; its storage representation is private.
Permission Mode applies at child Action admission, when core authorizes the action.
Resource limits apply at their owning execution or resource scope, and Host settings at Host startup, outside Session configuration.

No separate settings store or applied-state machinery exists.
Settings are plain data captured per invocation; each Session evolves independently and sharing a settings object creates no shared entity.
Revisions add no provider capabilities.

Only the missing-tool code is durable; the advisory message is derived from the current Host's catalog, including on replay.

Configuration carries no sender, so any client that reaches the Store may relabel any Session, as it may already reconfigure it.

Catalog effort support is source metadata, not account entitlement or live backend qualification.
The pinned `openai-responses/2` codec cannot encode a return to unspecified effort (D165).
There is no per-Message effort override, automatic downgrade or model substitution.

There is no Turn-wide configuration copy, temporary override layer, cross-call lock or historical revision precondition.
A later message failure does not roll back configuration.
This boundary does not define when action permission policy changes take effect; authorization owns that.

## Skills

`.claude` roots, marketplaces, installation and package machinery are not read (rejected).
Discovery reads no sibling resources and runs no script.
Normal defaults offer and load `skill` even with no skills; an explicit restricted tool set stays authoritative.
There is no `--skill` option or `/skill` command; there is no active-skill state, body pinning, retention exception, reinjection or baseline rewriting.
An unreadable or oversized bound skill fails a `message_agent` or `start_agent` call with nothing sent or started.
Catalog suggestions are never a frontend filesystem reader or persistent active-skill registry.

## AGENTS.md

Rui shows the model the AGENTS.md files that govern where it works, best effort, never by rewriting earlier history ([#2668](https://github.com/DivyanshGolyan/rui/issues/2668)).
On reload an unreadable captured file keeps its earlier text.
Unchanged files are not charged to the 256 KiB limit.
History floors never drop an `agents_md` entry, so a captured file stays shown for the Session's life.

## Recording and rendering instruction updates

A fresh equal instruction value is an update and records an entry (A→A).
Matching replay adds nothing.
The configuration revision and its instruction entry commit atomically.
Operation admission and replay derive from canonical originating-update references and the initial baseline, never text equality or a queue/applied flag/receipt.

The provider adapter owns provider- and model-specific projection, provided the request preserves instruction authority.
No wire-block count or placement is a core guarantee.
With unchanged adapter rules reconstruction yields equivalent provider input; an adapter-rule change may alter rendering without changing authority, the Operation boundary or Conversation.
Provider cache layout never redefines canonical history.
Model-visible time/date/timezone/Workspace bind the adapter's immutable rendering for the Operation.
There is no automatic clock refresh or environment reconstruction on retry.

## Text and structured answers

Output Schema failures get no prose conversion, repair call, per-caller schema or reinterpretation under later settings.
