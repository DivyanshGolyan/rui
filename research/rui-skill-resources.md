# Which skill and resource behaviors do MCP and Agent Skills actually specify?

A readable `SKILL.md` is not proof that a server publishes a skill. Under the [Skills extension][beta], the evidence is an entry from `skills/list` or `skills/get`. The skill identity pairs the Host-assigned server identifier with the full `SKILL.md` URI. A plain resource read is still just a read.

Sources checked January 2, 2027. This compares specifications and public Rui decisions, not live providers or conformance tests. Links to Beta sections use the normative repository text.

## Which rules apply?

| Source | Status and scope |
| --- | --- |
| [Agent Skills format][format] at `83021e2` | A package convention independent of MCP. The [client guide][guide] gives implementation examples, not a required tool or slash syntax. |
| [MCP 2026-07-28][base] | Latest [released revision][release] at access. Servers must implement [discovery][discover]. Resources, prompts and tools are separate optional capabilities. Each request carries [metadata][basic] including the version and client capabilities. |
| [Skills over MCP v0.1.0][tag] at [`26f41b5`][tagtext] | The [proposal is Final][sep], but the [official extension index][index] lists Skills as **Beta**. It is optional, can change and targets MCP 2026-07-28 or later. The [Beta text][beta] at `1556add` matches the tag and delegates package rules to Agent Skills. GitHub marks this tag as a prerelease. |
| [Draft Resources][draft] | The draft explicitly includes template changes in resource list notifications. The [released text][resources] says resources. Do not count on template-only changes producing a notice under that wording. |

### Package, prompt, resource or tool?

- A [package][format] has a root `SKILL.md` with YAML frontmatter and Markdown instructions. `name` matches the directory, uses 1 to 64 lowercase letters, digits or hyphens, and allows no leading, trailing or doubled hyphen. `description` has 1 to 1,024 characters. `scripts/`, `references/` and `assets/` are optional. References start at the skill root. The format describes disclosure in stages: metadata, full instructions, then supporting files as needed. Its reference validator checks frontmatter and names, not origin or permission. `allowed-tools` is experimental.
- An MCP [prompt][prompts] is a server-authored message template intended for user selection. `prompts/list` describes names and arguments. `prompts/get` returns messages, potentially including resources. Slash commands are an example, not the protocol.
- A [resource][resources] is URI-addressed data. An application chooses how to expose it. A `file:` URI need not denote a physical file, much less one on the client device.
- An MCP [tool][tools] describes a callable function through `tools/list`. `tools/call` invokes it. A result can embed content or return a `resource_link` that never appears in `resources/list`. Neither makes the link a skill. A Host can give its model a reader without the server publishing a tool by that name. The [Agent Skills guide][guide] illustrates both file reads and dedicated tools.

## What a base-only peer can do

With `resources`, the server must answer `resources/list`. Its catalog can be empty and can vary with authorization. `resources/templates/list` describes URI patterns, not every instance. With `completions`, [completion/complete][completion] can suggest prompt and resource-template arguments. A client can read a known permitted URI without first finding it in a list. Without `resources`, a tools-only result does not guarantee a read service. [Resources][resources] and [tool results][tools] define no skill lookup, manifest or requirement to expose local files.

[Pagination][pages] covers resource, template, prompt and tool lists. The server chooses page sizes. Pass each non-null `nextCursor` back unchanged as `cursor`, even an empty string. A missing cursor ends that enumeration. [resources/read][resources] takes a URI and can return multiple text or base64 blob items, or request more input. It has no standard content cursor, offset or range. Paging a long result for the model is a separate Host concern.

[Subscriptions][listen] use `subscriptions/listen`. With `resources.listChanged`, `notifications.resourcesListChanged` requests catalog notices. With `resources.subscribe`, `notifications.resourceSubscriptions` requests updates for specific URIs. Check the acknowledged subset. An update identifies a URI, not new content. A file notice does not supply a new skill entry. Read again for bytes. Reconnect requires a new subscription. Neither the [base filters][listen] nor [Beta][beta] defines a skill-catalog watch.

[Cache rules][cache] require `ttlMs` and `cacheScope` on complete discovery, list and resource-read results. Beta requires both on its three methods. TTL is a freshness hint, not a polling schedule or proof of integrity. A relevant notice invalidates the cached result immediately. Keep private responses within one authorization context and distinguish request parameters, including page cursors. Do not cache interim input requests or results of multi-round-trip retries.

## Four cases with the optional extension

These examples assume both peers opt in. In [server/discover][discover], the server must declare `resources` and `extensions["io.modelcontextprotocol/skills"]`. Even `{}` for that extension requires `skills/list` and `skills/get`. Only `directoryRead: true` permits `resources/directory/read`. Without the declaration, a client uses base capabilities, not speculative extension calls. A base-only client sees ordinary resources. See [Beta capability negotiation][beta].

1. **Listed skill.** Server A lists `skill://team/review/SKILL.md`. One [entry][entries] contains the full frontmatter as JSON and `resources`. `skills/list` uses opaque cursors, but a single entry never spans pages. No second lookup is needed. Read `SKILL.md` via `resources/read` when loading. The name `review` must match the directory, but names can repeat even on A. Disambiguate by path and Host-assigned origin, never `serverInfo.name`. Server B's identical URI is unrelated. Preserve both origin and URI in model access, approvals, caches and any materialized paths. Do not silently shadow a local skill.
2. **First seen in a tool result.** A tool on A points to `skill://team/triage/SKILL.md`. The link supplies a candidate, not an entry. Applying the [explicit reference rule][mapping] to this link, a successful [skills/get][get] on A confirms that exact URI. It returns the same entry shape without pagination, not the Markdown body. A must answer for every skill it serves. Even a finished [skills/list][list] can intentionally omit skills or be empty. The Host must support lookup by URI alone within that origin. After compaction, the pair still suffices for a fresh lookup, not for recovering historical bytes.
3. **Ordinary link.** `docs://team/notes.md` can remain a [readable resource][resources]. A Markdown type, `SKILL.md` suffix, parsed frontmatter or `skill:` prefix alone cannot establish publication. [Beta mapping][mapping] recommends `skill://` but allows other schemes. The authority in `skill://team/...` is not a network destination and must not be resolved. The [IANA scheme registry][iana] had no `skill` entry at access. Registration would not identify a provider either.
4. **Missing supporting file.** The [relative path][read] `references/checks.md` resolves under `skill://team/review/`. For a fixed manifest, a request for an omitted file is a [verification failure][verify]. Do not read it as part of that skill or present it as included, even if a [directory listing][directory] now shows it. If listed but no longer served, the read fails. Refresh with `skills/get` or relist, then compare the file set. Directory reads page through direct children with cursors. They do not extend approval or guarantee the same snapshot as the entry.

### What failure establishes

[Beta errors][errors] and [base resource errors][resources] specify how to report absence, not the converse. On a valid request, a specific not-found response to `skills/get` means this server does not serve that **skill** at that URI. The resource might still exist. A missing `resources/read` target concerns that **file**, not the whole package. Both use `-32602`. Directory reads use it for either missing or not a directory. [Malformed metadata][basic] and [bad cursors][pages] can also produce it. The number alone cannot distinguish these cases.

A server must not report a missing resource with empty `contents`. Clients should recognize legacy `-32002`, which this revision forbids servers to emit. An unsupported method, denied access, timeout, `-32603`, incomplete list or verification failure does not establish absence. These are conclusions about one request and origin, not global availability. See [base errors][basic] and [verification][verify].

## What loading adds beyond reading

The following obligations are conditional on adopting [Beta][beta]. They are not generic consequences of opening Markdown.

- **Verify on demand.** A [fixed entry][entries] lists every file once, including `SKILL.md`, with URI, raw byte size and SHA-256 digest. Hosts must support up to 512 files and 16 MiB total per skill. Fetch no file ahead of need. [Verify][verify] size and digest before using the file, including before exposing a page. Compare the fetched YAML with every frontmatter field. Reject mismatches. The server supplied both digest and data, so a match establishes consistency, not trust.
- **Handle dynamic content separately.** The other valid `resources` value is `"dynamic"`. Missing or malformed `resources` prevents loading. Dynamic skills still require frontmatter comparison but lack file integrity and reusable content approval. Hosts may decline them. Without [directory support][directory], Beta offers no general way to enumerate their files.
- **Distinguish inspection from loading.** A [generic read][read] grants no approval. A Host that loads the skill into model context must hold its entry at least until those instructions leave context. [Verification][verify] applies throughout that period. Beta does not say how to interpret a compacted summary. A [nested `SKILL.md`][nested] is supporting text unless separately activated with fresh explicit consent.
- **Keep authority separate.** [Beta security rules][security] require untrusted input handling and model-visible origin. Loading may require approval by Host policy. Local execution caused by the skill requires explicit per-skill approval. Frontmatter cannot expand permissions automatically. Ignore `allowed-tools` absent a specific approved grant. Bind model reads to the origin. A cross-origin read requires explicit approval for that call naming both servers.
- **Recheck persisted approval.** [Persisted grants][security] bind to every URI and digest. A changed set revokes approval. The Host must ask again before loading or executing. Disk caches must stay outside local skill discovery and retain remote provenance after restart or disconnect. Use immutable Host-only writes or reverify bytes on each access.

## Rui baseline and open questions

At [the charting revision][rui], also `main` when checked, a person's `/review` can name a saved Session skill. An unknown name stays literal. Peer text does not load it. The default `skill` tool exists without a persistent active mode. See [reference parsing][parser], [Session lookup][lookup] and the [skills contract][contract].

[Choose the MCP compatibility promise for the Rui Host][policy] targets only the latest release, with optional features decided separately. [Choose which MCP primitives Rui should consume][target] calls for shared discovery and paged model reads, silent catalog refresh and explicit Session watches that wake with notices only. In that target, a person selecting `/docs:review` requests a prompt from `docs`. Its result becomes the person's message. The model cannot invoke it autonomously. This is distinct from `/review`, a model reading a file or a tool executing code. These are prior agreements, not evidence that Rui ships the target or has adopted Skills Beta.

[How should people and models find and read skills and other resources?][next] still needs to settle:

- Which provider guarantees does Rui require for skill discovery versus ordinary readable documents? Does Rui adopt Beta and its loading obligations?
- What does a person see when names collide? What can the model discover with no bundled tools, and what role remains for `skill`?
- How do pages, provenance, approval and the held entry survive compaction or a changed provider without treating new bytes as an old read?

[format]: https://github.com/agentskills/agentskills/blob/83021e2be457a9b6679148719c1f6074f0ad975e/docs/specification.mdx
[guide]: https://github.com/agentskills/agentskills/blob/83021e2be457a9b6679148719c1f6074f0ad975e/docs/client-implementation/adding-skills-support.mdx
[base]: https://modelcontextprotocol.io/specification/2026-07-28
[release]: https://github.com/modelcontextprotocol/modelcontextprotocol/releases/tag/2026-07-28
[discover]: https://modelcontextprotocol.io/specification/2026-07-28/server/discover
[tag]: https://github.com/modelcontextprotocol/ext-skills/releases/tag/v0.1.0
[tagtext]: https://github.com/modelcontextprotocol/ext-skills/blob/26f41b51fca69fecaf93c8a5a72f8ea37355101d/specification/beta/skills.mdx
[sep]: https://modelcontextprotocol.io/extensions/skills/overview
[index]: https://github.com/modelcontextprotocol/modelcontextprotocol/blob/b01915d4bbce59b39f65a36a89282f40e72921a4/docs/extensions/overview.mdx
[beta]: https://github.com/modelcontextprotocol/ext-skills/blob/1556add740cef9fb4322ee084f6ecaa4574fdece/specification/beta/skills.mdx
[draft]: https://github.com/modelcontextprotocol/modelcontextprotocol/blob/b01915d4bbce59b39f65a36a89282f40e72921a4/docs/specification/draft/server/resources.mdx
[resources]: https://modelcontextprotocol.io/specification/2026-07-28/server/resources
[prompts]: https://modelcontextprotocol.io/specification/2026-07-28/server/prompts
[tools]: https://modelcontextprotocol.io/specification/2026-07-28/server/tools
[completion]: https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/completion
[pages]: https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/pagination
[listen]: https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/subscriptions
[cache]: https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/caching
[entries]: https://github.com/modelcontextprotocol/ext-skills/blob/1556add740cef9fb4322ee084f6ecaa4574fdece/specification/beta/skills.mdx#L139-L247
[get]: https://github.com/modelcontextprotocol/ext-skills/blob/1556add740cef9fb4322ee084f6ecaa4574fdece/specification/beta/skills.mdx#L358-L460
[list]: https://github.com/modelcontextprotocol/ext-skills/blob/1556add740cef9fb4322ee084f6ecaa4574fdece/specification/beta/skills.mdx#L249-L355
[nested]: https://github.com/modelcontextprotocol/ext-skills/blob/1556add740cef9fb4322ee084f6ecaa4574fdece/specification/beta/skills.mdx#L131-L137
[mapping]: https://github.com/modelcontextprotocol/ext-skills/blob/1556add740cef9fb4322ee084f6ecaa4574fdece/specification/beta/skills.mdx#L80-L129
[iana]: https://www.iana.org/assignments/uri-schemes/uri-schemes.xhtml
[directory]: https://github.com/modelcontextprotocol/ext-skills/blob/1556add740cef9fb4322ee084f6ecaa4574fdece/specification/beta/skills.mdx#L514-L621
[errors]: https://github.com/modelcontextprotocol/ext-skills/blob/1556add740cef9fb4322ee084f6ecaa4574fdece/specification/beta/skills.mdx#L872-L911
[basic]: https://modelcontextprotocol.io/specification/2026-07-28/basic
[verify]: https://github.com/modelcontextprotocol/ext-skills/blob/1556add740cef9fb4322ee084f6ecaa4574fdece/specification/beta/skills.mdx#L476-L512
[read]: https://github.com/modelcontextprotocol/ext-skills/blob/1556add740cef9fb4322ee084f6ecaa4574fdece/specification/beta/skills.mdx#L462-L474
[security]: https://github.com/modelcontextprotocol/ext-skills/blob/1556add740cef9fb4322ee084f6ecaa4574fdece/specification/beta/skills.mdx#L921-L966
[rui]: https://github.com/DivyanshGolyan/rui/tree/e282c285ab57de1b202dfbf3ee9908b6deb46a00
[parser]: https://github.com/DivyanshGolyan/rui/blob/e282c285ab57de1b202dfbf3ee9908b6deb46a00/src/skill_reference.zig#L24-L36
[lookup]: https://github.com/DivyanshGolyan/rui/blob/e282c285ab57de1b202dfbf3ee9908b6deb46a00/docs/contracts/session-ui.md#L173
[contract]: https://github.com/DivyanshGolyan/rui/blob/e282c285ab57de1b202dfbf3ee9908b6deb46a00/docs/contracts/conversation.md#skills
[policy]: https://github.com/DivyanshGolyan/rui/issues/4651#issuecomment-7888795357
[target]: https://github.com/DivyanshGolyan/rui/issues/4654#issuecomment-7889012418
[next]: https://github.com/DivyanshGolyan/rui/issues/5500
