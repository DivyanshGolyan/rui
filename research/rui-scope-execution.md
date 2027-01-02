# What isolation can execution providers enforce on Linux and macOS?

**An ordinary same-user command has no per-scope isolation guarantee.** Rui already documents a concrete example. Authorized Bash can read the [Host credential file][host] even though Rui never puts those credentials in the child environment. A different working directory, an approval, or a separate process group does not change that file permission.

[Separate Rui’s clients, Host, and coding tools][map] asks whether two mutually untrusted scopes can run commands on one logical Host. This comparison assumes the operator trusts the OS and execution provider, but neither command. Each delegated example assumes a distinct environment for each scope. Commands in the same VM share that boundary.

Sources reviewed on 2027-01-02. The [Rui baseline][host] at `e282c285` matched `main` at review. It supports Linux x86-64 and ARM64 and macOS on Apple silicon by capability. The examples below have their own prerequisites. This is a documentation review, not a test, certification, or provider selection. **Unknown** means the cited contract does not establish the property.

## Access and operator responsibilities

| Property | Ordinary child on either OS | Linux provider using OCI Runtime Specification 1.2.1 | Apple `container` 1.0.0 on macOS |
| --- | --- | --- | --- |
| Identity and process visibility | [POSIX spawn][spawn] normally preserves the effective user ID. It promises no private process view. Matching user IDs can permit [signals][signal], subject to OS restrictions. | Separate [user and PID namespaces][namespaces] can map IDs and limit visible processes. The operator chooses mappings and [process credentials and capabilities][config]. An omitted namespace type inherits the runtime's namespace. | [Each container has its own Linux VM][vm]. The [process user][cli] belongs to that guest. Host and peer processes are outside its kernel. This is not native execution of macOS tools. |
| Files and credentials | The caller supplies the environment and can close descriptors. [Other open descriptors can carry over][spawn]. Neither measure revokes [same-user file access][host]. | A [mount namespace][namespaces] separates mount tables. The provider selects the [root, mounts and environment][config]. [Sharing host directories][engine] still grants access. Read-only access still discloses contents. | The operator chooses [host folders, persistent volumes and SSH agent forwarding][sharing]. [Environment options][cli] can also pass host values. VM separation does not protect data intentionally shared with the guest. |
| Network | [Spawn][spawn] defines no per-scope network policy. Existing OS policy still applies. | A [network namespace][namespaces] separates stacks, not routes between them. [Docker Engine][engine] permits communication over configured networks. Its [none driver][none] supplies only loopback. | Containers join a default network unless specified otherwise. [Separate networks][sharing] isolate their attached containers from each other. Apple also documents host service access. Denial of all host access or external traffic is unknown from network separation alone. |
| Communication with the Host | [File actions][spawn] can select input and output streams. They do not authorize requests to reachable Host services. | A [private IPC namespace][namespaces] limits system IPC. The provider still controls shared sockets and network access. Docker says only trusted users should have [daemon control][engine]. | [XPC services][vm] manage containers on the Mac. The [command interface][cli] supports attached streams, published sockets and ports. No Rui scope checks are specified by these interfaces. |
| Deployment authority | [POSIX.1-2024 spawn][spawn] uses the caller's authority in this case. It does not provision a second OS identity. | These [Linux containers share the host kernel][kernel]. [Docker's daemon][engine] normally needs root. Its [rootless mode][rootless] requires user namespaces, ID mapping helpers and subordinate user and group ID ranges. | [This release][apple] supports Apple silicon on macOS 26. Its package installer asks for administrator permission. [A launch agent and helpers][vm] manage VMs. Direct framework users need the [virtualization entitlement][entitlement]. |

A guest that can read the Host credential directory still fails the confidentiality requirement, even with a separate kernel. Likewise, a command channel that accepts Host administration requests without checking scope defeats the separation of processes. These are implications for shells, file tools and MCP processes, not claims about a deployed provider.

## What a library can restrict

On Linux, [Landlock][landlock] lets an unprivileged thread restrict itself and future children when the kernel enables the facility. Supported rights depend on the active ABI. New rules do not revoke existing access through open file descriptors. ABI 4 adds TCP bind and connect rules by port. In Linux 6.12, ABI 6 adds signal and abstract Unix socket restrictions. These rights do not establish a private process view or a general network policy.

On macOS, [Apple's embedded helper model][helper] uses signing and entitlements to inherit an app sandbox. It does not document a fresh sandbox for each request to the same app. Neither platform contract turns a library's scope identifier into OS authority.

## Accounting, limits and termination

| Environment | What is measured or limited | What stopping establishes |
| --- | --- | --- |
| Ordinary child | [POSIX resource limits][limits] include process CPU time and open descriptors. They do not specify an aggregate budget for a scope. | [Rui cancels the original process group][execution]. It does not cover every descendant. Ending output capture does not prove retirement. |
| Linux provider | [Linux 6.12 cgroup v2][cgroup] reports usage separately from CPU bandwidth, memory and task limits. Limits require enabled controllers and correct membership. [Rootless Docker][delegation] ignores cgroup flags unless both cgroup v2 and systemd are present. Controller delegation can still vary. | [OCI kill][runtime] signals the container process. `stopped` means that process exited. For a provider-controlled non-root domain cgroup, [cgroup.kill][cgroup] targets the entire subtree. `cgroup.events` reporting `populated 0` means no live processes remain there at that observation. |
| Apple VM per container | [The CLI][cli] allocates CPUs and memory and reports usage statistics. These settings do not establish a total host cost per scope. [Guest memory release][vm] need not return pages to macOS. | [Stop][cli] sends a signal and escalates after a timeout. Removal is separate. [Volumes][sharing] can persist. A bound on teardown time or proof of cleanup after losing contact is unknown. |

For example, [cgroup v2][cgroup] distinguishes memory usage (`memory.current`), throttling (`memory.high`) and a hard limit (`memory.max`) that usage can briefly exceed. None of these establishes file isolation.

An empty group accounts only for work assigned to it. It says nothing about files, delegated services or subsequent reuse. [OCI deletion][runtime] explicitly preserves resources it did not create and permits reuse of the container ID.

## What could substantiate a provider's claim?

A capability report from a trusted provider is a claim about its deployment. It is not independent proof. The last column lists evidence that could support each claim, not a Rui protocol.

| Question | Published evidence and limits | What the operator would still need to establish |
| --- | --- | --- |
| Can this deployment enforce the policy? | [OCI features][features] describe runtime implementation, not host availability. [Landlock ABI][landlock], [controller delegation][delegation] and [Apple VM configuration validation][entitlement] each cover only their own prerequisites. | Identify the provider and deployment version through a trusted management channel, separate from command output. Distinguish supported, unavailable and unknown properties, including limits that the runtime may ignore. |
| What applied to this command? | [OCI state][runtime] identifies a container and lifecycle state. Apple provides [container and network inspection][cli]. Neither is an independent attestation of Rui scope ownership. | Bind the scope and operation to a particular environment instance and policy revision. Account for effective identity, mounts, credential grants, communication paths, network policy and enforced limits, without disclosing secrets. |
| Is the work over? | [Subtree population][cgroup], [container state][runtime] and [persistent storage][sharing] answer different questions. | Report termination, residual storage and authorization for reuse separately. After a disconnect or restart, the old ID or approval alone cannot establish the current binding. |

For example, two independent environments with disjoint files and no cross-scope routes could substantiate those specific access claims. A runtime feature list plus a successful launch cannot. The same gap applies to a remote runner if the Host has no evidence about its deployment. [Who must isolate a shell or external tool before Rui can offer it?][decision] still has to settle which guarantees are mandatory, who vouches for them and when local execution is unavailable.

[host]: https://github.com/DivyanshGolyan/rui/blob/e282c285ab57de1b202dfbf3ee9908b6deb46a00/docs/contracts/host.md#platform-capabilities
[execution]: https://github.com/DivyanshGolyan/rui/blob/e282c285ab57de1b202dfbf3ee9908b6deb46a00/docs/contracts/execution.md#facts-tracked-independently
[map]: https://github.com/DivyanshGolyan/rui/issues/5487
[decision]: https://github.com/DivyanshGolyan/rui/issues/5497
[spawn]: https://pubs.opengroup.org/onlinepubs/9799919799/functions/posix_spawn.html
[signal]: https://pubs.opengroup.org/onlinepubs/9799919799/functions/kill.html
[limits]: https://pubs.opengroup.org/onlinepubs/9799919799/functions/getrlimit.html
[landlock]: https://docs.kernel.org/6.12/userspace-api/landlock.html
[cgroup]: https://docs.kernel.org/6.12/admin-guide/cgroup-v2.html
[namespaces]: https://github.com/opencontainers/runtime-spec/blob/v1.2.1/config-linux.md#namespaces
[config]: https://github.com/opencontainers/runtime-spec/blob/v1.2.1/config.md
[features]: https://github.com/opencontainers/runtime-spec/blob/v1.2.1/features.md
[runtime]: https://github.com/opencontainers/runtime-spec/blob/v1.2.1/runtime.md
[kernel]: https://docs.docker.com/learn/content/what-is-a-container/
[engine]: https://docs.docker.com/engine/security/
[rootless]: https://docs.docker.com/engine/security/rootless/
[delegation]: https://docs.docker.com/engine/security/rootless/tips/#limiting-resources
[none]: https://docs.docker.com/engine/network/drivers/none/
[helper]: https://developer.apple.com/documentation/xcode/embedding-a-helper-tool-in-a-sandboxed-app
[entitlement]: https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.virtualization
[apple]: https://github.com/apple/container/blob/1.0.0/README.md#requirements
[vm]: https://github.com/apple/container/blob/1.0.0/docs/technical-overview.md
[sharing]: https://github.com/apple/container/blob/1.0.0/docs/how-to.md
[cli]: https://github.com/apple/container/blob/1.0.0/docs/command-reference.md
