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

Configuration carries no sender, so any client that reaches the Store may relabel any Session, as it may already reconfigure it.

Catalog effort support is source metadata, not account entitlement or live backend qualification.
The pinned `openai-responses/2` codec cannot encode a return to unspecified effort (D165).
There is no per-Message effort override, automatic downgrade or model substitution.
`persistent` is an effort, not a catalog fact: `model_catalog.persistent_reasoning_ids` names the models that accept it, and only codecs that carry it (`openai-responses/1` and `/2`; the ChatGPT plan endpoint behind `/3` refuses the item that starts it) admit it.
On the wire it is never a `reasoning.effort` value: the request's top level carries no effort, and a `configuration_update` input item at the Operation that starts it turns persistent reasoning on with the clock tool; the Operation that leaves it writes the next effort and removes the clock.

Rui checks a proposed model, connection or effort change against the selected history before saving it. A definite conflict leaves the settings unchanged. If a matching provider compaction is still producing the base, retry the change after it finishes with a new command key.
The Host checks the actual selection again before projecting pending Messages. A conflict or unverifiable activation holds that work with a visible reason. The saved settings and queued Messages remain intact. This decision supplies no evidence of a provider refusal.

There is no Turn-wide configuration copy, temporary override layer, cross-call lock or historical revision precondition.
A later message failure does not roll back configuration.
This boundary does not define when action permission policy changes take effect; authorization owns that.

## Skills

`.claude` roots, marketplaces, installation and package machinery are not read (rejected).
Normal defaults load `skill` even with no skills.
There is no `--skill` option or `/skill` command; there is no active-skill state, body pinning, retention exception, reinjection or baseline rewriting.
Catalog suggestions are never a frontend filesystem reader or persistent active-skill registry.

## AGENTS.md

Rui shows the model the AGENTS.md files that govern where it works, best effort, never by rewriting earlier history ([#2668](https://github.com/DivyanshGolyan/rui/issues/2668)).
History floors never drop an `agents_md` entry, so a captured file stays shown for the Session's life.

## Recording and rendering instruction updates

Operation admission and replay derive from canonical originating-update references and the initial baseline, never text equality or a queue/applied flag/receipt.

The provider adapter owns provider- and model-specific projection, provided the request preserves instruction authority.
No wire-block count or placement is a core guarantee.
With unchanged adapter rules reconstruction yields equivalent provider input; an adapter-rule change may alter rendering without changing authority, the Operation boundary or Conversation.
Provider cache layout never redefines canonical history.
Model-visible time/date/timezone/Workspace bind the adapter's immutable rendering for the Operation.
There is no automatic clock refresh or environment reconstruction on retry.

## Text and structured answers

Output Schema failures get no prose conversion, repair call, per-caller schema or reinterpretation under later settings.
