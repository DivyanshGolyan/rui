# Rui architecture

This is the accepted V1 contract, not implementation evidence; it includes accepted behavior that is not yet implemented.
For runnable behavior and current limitations, see [README Status](README.md#status).
[VERIFICATION.md](VERIFICATION.md) owns required evidence.

## Supported guarantees

Rui supports Linux x86-64, Linux ARM64 and macOS Apple Silicon.
Recovery covers a terminated Rui process followed by restart on supported local storage.
After an OS crash or power loss the canonical Store has SQLite's ACID behavior for WAL with `synchronous=FULL` (see [Store durability](docs/contracts/store.md#store-durability)); Rui adds no further OS-crash, power-loss or storage-device guarantee.
Existing atomic publication, sync ordering, canonical-state validation and indeterminate-effect rules remain required; narrowing the recovery promise does not excuse a failing functional assertion.

Authorized commands execute with the user's privileges.
Permission checks authorize exact Actions, not a filesystem, network or credential sandbox.
Rui enforces its own allocation, population and accounting limits exactly.
External-process CPU, elapsed-time and termination safeguards are best effort under OS scheduling and I/O; they do not promise hard interruption, descendant containment or exact physical-memory limits.
Cleanup retains ownership until release is observed.

## Contract index

Read the owning contract and its required evidence for the subsystem you change:

- For shared terms and ownership boundaries, read [Owners and identities](#owners-and-identities).
- For Session naming, configuration, admission, or lost replies, read [Admission](docs/contracts/admission.md).
- For Conversation entries, settings, instructions, or skills, read [Conversation and settings](docs/contracts/conversation.md).
- For frozen model requests, provider history, authentication, or compaction, read [Model requests and provider context](docs/contracts/model-io.md).
- For tool permission, Exact Edit, Bash, retries, or crash recovery, read [Tools, execution, and recovery](docs/contracts/execution.md).
- For canonical transactions, Store formats, durability, or content representation, read [Store](docs/contracts/store.md).
- For stop, archive, interruption, or Turn outcomes, read [Session stops and outcomes](docs/contracts/sessions.md).
- For CLI grammar, defaults, capture, or command output, read [CLI operations](docs/contracts/cli.md).
- For sign-in screens, Session overview, composition, choices, or terminal cleanup, read [Session UI](docs/contracts/session-ui.md).
- For reports, pages, Activity, waits, or local transport, read [Inspection and local protocol](docs/contracts/inspection.md).
- For platforms, exclusive Host ownership, or shutdown, read [Host lifetime](docs/contracts/host.md).
- For capacity, memory, scratch, or selection progress, read [Resources](docs/contracts/resources.md).
- For optional stderr, diagnostic records, or export, read [Diagnostics](docs/contracts/diagnostics.md).
- For outstanding implementation choices, read [Remaining decisions](#remaining-decisions).

## Owners and identities

The explicitly started **Host** contains one owner:

| Owner | Responsibility |
| --- | --- |
| Session core | Conversations, model requests, tool authorization, execution and recovery. |

A canonical storage fault fences the whole Host.

```mermaid
flowchart TD
    clients["Direct clients"] --> core
    subgraph host["Host"]
        subgraph session["Session core"]
            core["Ordinary core API"]
            facts["SQLite facts and content"]
            loop["Execution loop"]
            core --- facts
            core --> loop
        end
    end
    loop --> effects["Provider / Bash / Edit"]
```

The **Host Store** contains canonical facts and content: the committed records that determine saved outcomes and recovery.
The **Storage Owner** exclusively accesses core tables. **Content References** identify complete immutable bytes with length/digest and bounded reads.
Credentials and diagnostics cannot determine semantic recovery.

| Term | Meaning |
| --- | --- |
| Local Owner | The server/Store owner. All admitted clients act for it; no per-client ACL, delegated Principal or exclusive Session ownership exists. |
| Caller / User / Agent | A Caller invokes APIs; User is the message role, whether person or agent; Agent is the model-driven decision-maker. These roles confer no additional authority. |
| Session / Session reference | One reusable linear conversation, Workspace and access scope. Its Store-allocated six-character ID addresses it within that Store. Sessions have no terminal outcome or persisted lifecycle phase. |
| Workspace | Working-directory context for relative tool paths, not a sandbox or allowed-path boundary. |
| Turn | Work from taking one or more queued User Messages for processing through a Final Answer or typed terminal outcome. At most one Turn is nonterminal per Session; callers need no Turn key. |
| Operation | One logical model request or Action. It owns its frozen inputs and execution/retry state; once resolved, it owns one immutable Resolution. |
| Attempt | One physical try of an Operation. An Attempt can become uncertain after custody loss; it is not another Operation. |
| Resolution | An Operation’s optional immutable final result. Semantic completion is independent of physical cleanup. |
| Seam | A plug-in point of the core, such as the Store, the provider, the tools or the client interface. Seams are not called sockets or ports. |
| Adapter | One implementation that fits a Seam, such as the SQLite Store or the OpenAI-key provider. The provider adapter fits the provider Seam. |

Each fact has one authority.
Each resident allocation has an owner, bounded population and release boundary.
Core drives Sessions.
Clients do not sequence internal transactions, dispatch or recovery.
Private driving interfaces use direct transactions and effect modules that own their resource lifetimes.
Native embedding and Cloudflare Durable Objects are design probes, not SDK, ABI or deployment commitments.
Abstractions require concrete consumers or invariants.

## Remaining decisions

Open implementation choices are limited to command/wire spelling, history defaults and content-range edges.
Current and Full report profiles are selected; their presentation details must preserve the closed report inventory.
Open issues hold unresolved decisions and research; this contract records accepted behavior.

Production implementation and live-provider qualification remain required by [Verification](VERIFICATION.md).
V1 excludes conversation branching, model/provider fallback, incompatible handoff, dynamic tools/MCP, generalized scheduling, multi-host coordination and application-state retention/migration.
Future fork creates a new Session with ancestry.
