# Host memory trial

The [results](results.md) and [interactive explanation](index.html) describe a local trial on September 15, 2026.
The [original scripts and instructions](https://github.com/DivyanshGolyan/rui/tree/3a3ff28d24c8092bdb7a1507277fd9248ae7778e/research/memory-trial) used Zig 0.16 on macOS and CLI commands that Rui no longer accepts.

The trial used eight execution slots and one Session.
A local fixture held one provider request open, then returned 100,000 ASCII answer bytes.
The driver read the saved answer and checked that custody and scratch usage had returned to zero before measuring retained idle memory.
The trial did not measure graceful shutdown.

## Interpret the results

- Never add heap bytes, SQLite counters and footprint: they overlap. Requested bytes, allocator size classes, virtual reservations and resident pages are different quantities.
- Allocation backtraces establish origin; semantic ownership and release conditions require owning code. Compiler type layout reveals inline fields; union variants overlap.
- Observe cleanup separately from footprint reduction: an allocator or library may retain memory after an object is freed.
- This workload does not qualify 1,000 requests, TLS, history growth, repeated churn or Linux. Keep unanswered ownership questions explicit.

## Recorded chart provenance

`recorded-heap.json` preserves the native heap summary rows (not payloads) from retained-idle logged3 with the raw report SHA-256. `heap-groups.json` groups those rows in order: `instantiateVariable` → thread-local; `sqlite` → SQLite; `CRYPTO_` → OpenSSL; `Curl_` or `thrdpool` → curl; `c_allocator_impl` → Zig allocator; everything else → other. The grouped sum equals 1,315,968 bytes. These categories describe allocation origin, not exclusive semantic ownership. The HTML is a fixed explanation of that recorded sample; it is not a live dashboard.
