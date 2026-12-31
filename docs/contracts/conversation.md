# Conversation and Session settings

A Session holds a conversation with a model.
You need no tools or project directory to exchange Messages, compact the conversation or continue after a Host restart.
The selected Store holds the conversation.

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
The Host can offer no tools.
Omitting the tool selection uses the available defaults.
An explicit empty selection stays empty when the catalog changes.
An app's own tool declarations are separate.
A model request freezes its [tool offer](execution.md#authorizing-exact-actions).

Configuration carries no sender, so any client that reaches the Store may relabel any Session, as it may already reconfigure it.

The CLI, `start_agent` and presets take their effort words from `model_catalog.ReasoningEffort`.
The agent schema describes syntax across all possible children. A direct `spec.effort` requests that effort or fails creation if unsupported. A null value selects the default, like CLI `--reasoning-effort default`.
Only an omitted effort consults `spec.preferences.reasoning_effort`. An incompatible preference falls back to the normal creation default.

`start_agent` requires a model in `spec` or a named preset.
Explicit fields override the preset and omitted settings use independent defaults.
The child's selected connection supplies its catalog and available protocols.

For both attached and standalone agents, the creator's current tools and permission mode bound the initial grant.
Rui limits default tools to that grant and refuses explicit requests outside it.
The child defaults to `ask` unless a permitted preference or setting selects `bypass`.
Later edits can narrow or restore the child's selection within its first revision's limits.
Changing the creator's settings leaves those limits unchanged.

Attachment controls Stop and delivery of the child's final answer.
A standalone agent keeps its answer in its own Session unless it sends a Message.

`provider_route.Protocols.creation` selects the creation codec. The codec defines the wire representation and reports what it can encode.
The Store uses `model_capability.admitsReasoningEffort` to check the selected model and codec. On updates `model_effort.Selection.canChangeTo` also protects session-fixed choices.
Catalog effort support is source metadata, not account entitlement or live backend qualification.
The pinned `openai-responses/2` codec cannot encode a return to unspecified effort (D165).
There is no per-Message effort override, automatic downgrade or model substitution.
A Session can change between adjustable efforts. A session-fixed effort can only be selected at creation. Updates compare the saved effective effort with the merged model and effort, including resets and connection changes.
`persistent` is session-fixed. `model_catalog.persistent_reasoning_ids` names the models that accept it.
For new Persistent Sessions, the OpenAI API key and both ChatGPT sign-ins use `reasoning.effort` set to `disabled` and a local `clock.curr_time` tool.
A mode that requires an unavailable clock fails before the provider request.
The deadline is 24 hours after the Turn starts. Compaction does not reset it. Replaying a recorded clock call uses the saved answer.
The Session keeps its original protocol. Older histories retain their hosted clock and `configuration_update` items.

There is no Turn-wide configuration copy, temporary override layer, cross-call lock or historical revision precondition.
A later message failure does not roll back configuration.
This boundary does not define when action permission policy changes take effect; authorization owns that.

## Instructions and older conversations

A Message does not trigger a search for repository instructions or skills.
Rui preserves catalog instructions, `skill` and `agents_md` entries already in the history with their original positions and compaction rules.
It never reopens those files to continue the conversation.
New [shell setup](execution.md#shell-operations) can return `AGENTS.md` guidance as ordinary tool output.
That text follows the same compaction rules as other tool results.

## Recording and rendering instruction updates

Operation admission and replay derive from canonical originating-update references and the initial baseline, never text equality or a queue/applied flag/receipt.

The provider adapter owns provider- and model-specific projection, provided the request preserves instruction authority.
No wire-block count or placement is a core guarantee.
With unchanged adapter rules reconstruction yields equivalent provider input; an adapter-rule change may alter rendering without changing authority, the Operation boundary or Conversation.
Provider cache layout never redefines canonical history.
Retries use the saved Operation's context without reconstructing the caller's environment or working directory.

## Text and structured answers

Output Schema failures get no prose conversion, repair call, per-caller schema or reinterpretation under later settings.
