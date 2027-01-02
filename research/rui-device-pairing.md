# Direct device pairing and reconnection

[Mutual TLS 1.3][tls] and [SSH v2][ssh] can both authenticate the endpoints of an encrypted stream over a route the operator supplies. With mutual TLS, the operator manages certificate issuance and trust roots. With SSH, the operator manages a trusted Host key and a list of allowed device keys. Neither decides which Rui Sessions a device can see.

Evidence for [Which established protocols fit direct device pairing and reconnection?][question]. Sources checked January 2, 2027. At [the charting revision][baseline], the TypeScript client starts a child Host and uses its local socket. The comparison below assumes a separate Host. The client and Host terminate the channel themselves over a reachable TCP connection. Neither deployment needs a public hostname, account service, relay, or discovery service. These are integration possibilities, not shipped behavior or a protocol choice.

## Capability matrix

| Question | TLS 1.3 with mutual X.509 authentication ([RFC 9846][tls]) | SSH v2 with public keys |
| --- | --- | --- |
| What does the operator provision? | A private certification authority (CA), trusted roots, and certificates for the Host and each device. The server must [require and verify a client certificate][verify]. Client authentication is optional in TLS itself. | A Host key known to the client and a separately authorized key per device. [Host key verification][hostkeys] and [client authentication][pubkey] are separate. The server checks the key and signature for the requested user. A shared username alone does not identify the device. |
| How does a device enroll? | Certificates can be provisioned separately. An optional HTTPS service, [Enrollment over Secure Transport (EST)][est], supports [initial trust verification][bootstrap], certificate requests, and [pending administrator approval with HTTP 202][pending]. It needs its own trust and issuance policy. | [SSH][hostkeys] permits a local database of trusted Host keys. The administrator can authorize a device key out of band. [Public-key authentication][pubkey] checks an existing authorization. It does not create one. |
| Can the address change? | [OpenSSL][expected] checks an expected DNS name or IP address. [Node][node] separates the connection address from the expected server name. A stable private name can survive a route change. An IP-only certificate must match the expected IP. | The client can compare the presented Host key with the saved key independently of the dial address. OpenSSH's [HostKeyAlias][alias] illustrates separate lookup and connection names. |
| What carries Rui messages? | [TLS][tls] protects an ordered byte stream. The endpoints still need application framing. | [SSH channels][channel] carry data. A named subsystem is a separate request from shell or command execution. An embedded server can handle that request without offering a system login or forwarding. |
| What changes on rotation? | [EST re-enrollment][renew] supports renewal and rekeying. A replacement Host certificate can retain the trusted issuer and expected name. [Issuer and serial][serial] identify a certificate, not a device across renewals. | Device key replacement changes the server's authorization list. OpenSSH's [UpdateHostKeys][rotate] can distribute replacement Host keys over an already trusted connection under specific conditions. That extension is not assumed for the libraries below. |
| What does reconnection prove? | A fresh mutual handshake checks certificates. [Resumption][resume] does not request a fresh client certificate in the main handshake. Post-handshake authentication is separate and requires client support. OpenSSL [restores the previous verification result][restored]. It can also [suppress new TLS 1.3 tickets][tickets]. | A new connection under the [base SSH protocols][ssh] authenticates again. [Rekeying][rekey] keeps the existing connection identifier. Opening another [channel][channel] on that connection is not a new device login. |
| What does withdrawing one credential do? | [Certificate revocation lists][crl] apply to certificate checks and have a publication interval. They do not close existing connections. Stopping ticket issuance is distinct from invalidating outstanding tickets. | Removing a key from the allowed set affects the next [authentication check][pubkey]. Closing a [channel][close] and [disconnecting the transport][disconnect] are separate actions. Other channels can share that transport. |

## Interfaces and limits

| Runtime | TLS | SSH |
| --- | --- | --- |
| Native C APIs | OpenSSL 3.5 [verification flags][verify] include `SSL_VERIFY_PEER` and `SSL_VERIFY_FAIL_IF_NO_PEER_CERT` for the server. The client can set the [expected identity][expected] with `SSL_set1_host`. | libssh 0.12.0 API docs cover [server key retrieval][serverkey], [client public-key authentication][clientauth], and [server callbacks][callbacks]. The server distinguishes a key offer from a verified signature and handles [subsystem requests][subsystem] separately. |
| TypeScript on Node.js | [Node.js 24.12.0 `tls.connect`][node] accepts `ca`, `cert`, `key`, and `servername`. [Type declarations][nodetypes] cover the connection options. | [`ssh2` 1.17.0][ssh2] exposes `privateKey`, `hostVerifier`, and `subsys` with [separate declarations][sshtypes]. Without `hostVerifier` the client accepts the presented Host key automatically. |

The versions above identify the documentation. They are not patch recommendations. [OpenSSL][roadmap] and [Node.js][schedule] publish support schedules. [libssh][libssh] reports a 0.12.2 release. The `ssh2` API reference does not establish a maintenance window. This review did not verify EST bindings, mobile key storage, browser support, or interoperability. No pairing or network experiment ran.

[RFC 8628][compare] shows a headless device displaying a verification address and code alongside a QR shortcut for a camera. The operator still confirms the device and approves or denies the request. This is a presentation precedent only. The OAuth flow needs an authorization server and does not establish the direct channel. [EST][bootstrap] describes manual trust verification. [SSH][hostkeys] assumes a way to establish trust in a Host key. Neither specifies a Rui invitation format or what a scan authorizes.

## What remains for Rui

These are implications for [How is a device paired to a Host and authorized for the intended scope?][decision], not additional protocol guarantees.

- **First contact.** Who approves the device, and how does the operator verify both endpoints? Session data needs both an authenticated connection and a current grant for the intended scope. A canceled, pending, or failed enrollment supplies no grant. Permission to use a scope does not imply permission to enroll another device.
- **Return after a move.** The same Host at a new address can satisfy the saved identity check. Rui still needs to decide whether a trusted name and issuer suffice to identify one Host across certificate changes. A different identity at a familiar address cannot inherit trust from the address. A client that missed a Host key or trust root change needs an explicit recovery policy.
- **Withdrawal.** To withdraw a device rather than one certificate or key, the Host needs a current scope decision covering every credential for that device. That decision must gate Session traffic even on a resumed connection. [TLS early data][early] is not proof of current permission. Immediate withdrawal also requires stopping delivery and further actions on existing streams. The cutoff for in-flight work remains open.
- **Offline peers.** An offline device cannot receive a removal notice. The Host can deny its next request without waiting for acknowledgment. Neither transport erases data already delivered or restores a Rui Session after a disconnect. The application still owns what the returning client may read or retry.

[question]: https://github.com/DivyanshGolyan/rui/issues/5494
[decision]: https://github.com/DivyanshGolyan/rui/issues/5510
[baseline]: https://github.com/DivyanshGolyan/rui/blob/e282c285ab57de1b202dfbf3ee9908b6deb46a00/clients/ts/README.md
[tls]: https://www.rfc-editor.org/rfc/rfc9846.html#section-1
[resume]: https://www.rfc-editor.org/rfc/rfc9846.html#section-4.4.2
[early]: https://www.rfc-editor.org/rfc/rfc9846.html#section-2.3
[est]: https://www.rfc-editor.org/info/rfc7030/
[bootstrap]: https://www.rfc-editor.org/rfc/rfc7030.html#section-4.1.1
[pending]: https://www.rfc-editor.org/rfc/rfc7030.html#section-4.2.3
[renew]: https://www.rfc-editor.org/rfc/rfc7030.html#section-4.2.2
[serial]: https://www.rfc-editor.org/rfc/rfc5280.html#section-4.1.2.2
[crl]: https://www.rfc-editor.org/rfc/rfc5280.html#section-3.3
[verify]: https://docs.openssl.org/3.5/man3/SSL_CTX_set_verify/
[expected]: https://docs.openssl.org/3.5/man3/SSL_set1_host/
[restored]: https://docs.openssl.org/3.5/man3/SSL_get_verify_result/
[tickets]: https://docs.openssl.org/3.5/man3/SSL_CTX_set_num_tickets/
[roadmap]: https://www.openssl-library.org/roadmap/index.html
[node]: https://nodejs.org/download/release/v24.12.0/docs/api/tls.html#tlsconnectoptions-callback
[nodetypes]: https://raw.githubusercontent.com/DefinitelyTyped/DefinitelyTyped/master/types/node/tls.d.ts
[schedule]: https://raw.githubusercontent.com/nodejs/Release/main/schedule.json
[ssh]: https://www.rfc-editor.org/rfc/rfc4251.html#section-1
[hostkeys]: https://www.rfc-editor.org/rfc/rfc4251.html#section-4.1
[pubkey]: https://www.rfc-editor.org/rfc/rfc4252.html#section-7
[close]: https://www.rfc-editor.org/rfc/rfc4254.html#section-5.3
[channel]: https://www.rfc-editor.org/rfc/rfc4254.html#section-6.5
[rekey]: https://www.rfc-editor.org/rfc/rfc4253.html#section-9
[disconnect]: https://www.rfc-editor.org/rfc/rfc4253.html#section-11.1
[alias]: https://man.openbsd.org/ssh_config#HostKeyAlias
[rotate]: https://man.openbsd.org/ssh_config#UpdateHostKeys
[libssh]: https://www.libssh.org/
[serverkey]: https://api.libssh.org/stable/group__libssh__session.html
[clientauth]: https://api.libssh.org/stable/group__libssh__auth.html
[callbacks]: https://api.libssh.org/stable/group__libssh__callbacks.html
[subsystem]: https://api.libssh.org/stable/structssh__channel__callbacks__struct.html
[ssh2]: https://raw.githubusercontent.com/mscdex/ssh2/v1.17.0/README.md
[sshtypes]: https://raw.githubusercontent.com/DefinitelyTyped/DefinitelyTyped/master/types/ssh2/index.d.ts
[compare]: https://www.rfc-editor.org/rfc/rfc8628.html#section-3.3.1
