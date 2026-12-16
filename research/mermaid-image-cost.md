# Mermaid image costs in Rui

For [#4346](https://github.com/DivyanshGolyan/rui/issues/4346), budget conversion work, live Rui allocations, bytes written and outstanding uploaded pixels independently. A small source can produce a huge drawing. A cheap PNG can occupy a large texture. Rui can cap the requests it issues and the memory it owns. Only the terminal controls actual residency.

## Reference measurements

I used [Pele 1.13.0](https://github.com/obsidianmd/pele/tree/3a2f075ee0c3d914f0fad3545fc0f193693975ac) on the 522 strings in sorted `*-docs.json` files from the [pinned corpus](https://github.com/what1f/pele/tree/bb8937b55c1c48fb14b88cfc51284dd145e0e530/tests/corpus). Node 22.17.0 on M1 Pro, UTC, `Date.now` fixed to 2026-01-01 midnight UTC. These are nearest ranks across examples. Each column ranks each metric separately.

| Stage or output | Median | p95 | Max |
| --- | ---: | ---: | ---: |
| Parse, layout and SVG generation together (ms) | 0.059 | 0.265 | 1.338 |
| UTF-8 SVG (B) | 2,837 | 7,437 | 31,820 |
| SVG import and raster (ms) | 5.96 | 23.52 | 124.75 |
| PNG encoding (ms) | 0.91 | 3.41 | 6.39 |
| PNG (B) | 7,762 | 24,829 | 97,076 |
| Base64 payload (B) | 10,352 | 33,108 | 129,436 |
| One RGBA plane (B) | 251,264 | 1,009,600 | 1,267,200 |

The first two rows use the existing SVG run, two warm passes then five timed passes, median `hrtime` per fixture around `render(source).svg`, hashes checked outside the timer. There is no isolated parser or layout timing. I reran rasterization once per fixture and reproduced all recorded sizes and SVG hashes. Resolve Pele CSS variable defaults in three substitution passes, then use [resvg-js 2.6.2](https://www.npmjs.com/package/@resvg/resvg-js/v/2.6.2), white background, only Arial regular and bold, zoom `min(1,800/width,400/height)`. Time constructor through `render()` with `performance.now()`, then `asPng()` separately. This includes repeated font setup and excludes CSS substitution. Last five rows exclude the all-white Gantt example at index 6. Seventy of 521 scale below 75%. Check fidelity separately. Neither these single-pass samples nor the JS reference establish native timings or memory peaks.

For a reproducible stress case, render `flowchart TD` followed by a newline and 200 lines `A0-->A1` through `A199-->A200` joined by newlines without a trailing newline. I measured 2,194 input bytes, 91,162 SVG bytes and height 19,264, with a 4.59 ms median of three calls after one warmup on that shape. Fitting to 400 pixels leaves about 2% scale. A source limit alone misses both layout expansion and unreadable previews.

## Which bytes survive a frame?

- [Capabilities](../src/terminal.zig#L129-L159) require Kitty graphics and enough reported pixels for a positive cell width and height. [Upload](../src/TerminalApp.zig#L84-L93) checks Kitty alone. Gate diagram jobs on the stronger placement condition and a completed, visible block. Keep literal source available on failure, unsupported terminals or missing geometry, consistent with [bounded Markdown](https://github.com/DivyanshGolyan/rui/issues/324).
- [Overview](../src/Overview.zig#L1192-L1206) owns the [32-slot digest cache](../src/composer_thumbnails.zig#L8-L103). [SessionFrontend](../src/SessionFrontend.zig#L1523-L1577) takes draft positions first, then distinct feed digests. [FeedView](../src/FeedView.zig#L500-L535) can retain images without placements. The viewer borrows a draft handle or looks up a history digest. Reconciliation forgets departed IDs, reuses hits and can remember failed reads. Successful entries retain metadata and handles. The transient file bytes are freed after transmission. Slot count and the PNG `u16` axis checks alone give no useful aggregate pixel budget.
- [TerminalApp](../src/TerminalApp.zig#L9-L20) supplies a shared 4,096-byte writer. [Pinned Vaxis](https://github.com/DivyanshGolyan/libvaxis/blob/b45c520c9bad872a292b0b46c84de9ebe71e1159/src/Vaxis.zig#L1241-L1327) allocates the entire base64 string alongside the PNG and flushes each upload. For PNG length `P`, charge `P + B` transient bytes where `B = 4 ceil(P/3)`. The observed maximum costs 226,512 B before allocator overhead. Add the writer once. Chunking limits packet size only. For `B > 4096` add the first header and terminator plus 9 B per subsequent packet. Test `P = 3070..3072` explicitly. At exactly `B = 4096` the pinned branch emits `m=1` and skips the loop that emits the [required final chunk](https://github.com/kovidgoyal/kitty/blob/5c8d58c3e9c80d00175c467fdd2f0d49dcfc1ce2/docs/graphics-protocol.rst#L480-L489). This is a source finding, untested on a live terminal.
- [Vaxis redraw](https://github.com/DivyanshGolyan/libvaxis/blob/b45c520c9bad872a292b0b46c84de9ebe71e1159/src/Vaxis.zig#L574-L720) uses [clear and place commands](https://github.com/DivyanshGolyan/libvaxis/blob/b45c520c9bad872a292b0b46c84de9ebe71e1159/src/ctlseqs.zig) (`a=d`, `a=p` by ID). Repainting can resend placements without retransmitting pixels. Clipping saves no uploaded area. [Forget](https://github.com/DivyanshGolyan/libvaxis/blob/b45c520c9bad872a292b0b46c84de9ebe71e1159/src/Vaxis.zig#L1359-L1366) requests `d=I` and logs write failures. [Kitty deletion](https://github.com/kovidgoyal/kitty/blob/5c8d58c3e9c80d00175c467fdd2f0d49dcfc1ce2/docs/graphics-protocol.rst#L914-L927) distinguishes visible placement removal from data release subject to references including scrollback. [Quota eviction](https://github.com/kovidgoyal/kitty/blob/5c8d58c3e9c80d00175c467fdd2f0d49dcfc1ce2/docs/graphics-protocol.rst#L1196-L1205) can also invalidate a retained ID. Treat writes as requests, handle missing images with bounded retry or literal fallback.

## Budget model for the prototype

These are calculated scenarios and proposed controls, pending measurements on supported platforms.

| Raster | One plane `4wh` | Eight unique | 32 unique |
| --- | ---: | ---: | ---: |
| 800 × 400 | 1,280,000 B | 10,240,000 B | 40,960,000 B |
| 1600 × 800 | 5,120,000 B | 40,960,000 B | 163,840,000 B |

Count the full plane once per uploaded ID across all image kinds. Doubling both axes quadruples it. During replacement charge old and new until retirement. Eight previews crossing from 1× to 2× could overlap at 51,200,000 B. Reserve first, downscale or defer if full. Terminal decoding, GPU copies, caches and scrollback make this a proxy. No local counter bounds terminal RSS.

At an assumed effective 1 MiB/s, one p95 payload alone needs 31.6 ms. Eight such misses need 265 ms. Reuploading eight at 30 redraws/s would demand 7,945,920 B/s before framing. A cache hit removes that payload. Measure actual framed bytes, placement count, writer stalls and time to visible paint separately. Rate-limit bytes and bound pending output. A blocking flush can still stall input. Serialize complete image transfers with UI writes and keep conversion off the frame path.

Start with one active job and a bounded queue of visible keys. Charge retained source copies, queue entries, row metadata, negative results and any cached PNGs to a separate Rui byte cap. Reuse existing transcript storage where possible. For a serial job with source already charged, estimate additional peak as the maximum of these live sets only if prior scratch is actually released.

1. Parser and layout scratch plus SVG capacity. Limit source, nesting, labels, expanded nodes and edges, layout iterations and SVG growth before allocation. Charge actual allocator high water including abandoned arena capacity.
2. SVG plus raster scratch, font state and `4wh`. Check finite positive dimensions, both axes and checked area before constructing surfaces. Budget intermediate surfaces separately.
3. `4wh` plus encoder workspace and bounded PNG output. Reject overflow even on incompressible inputs.
4. `P + B` plus any output queue. Add concurrent jobs or overlapping stages instead of taking their maximum. Charge persistent fonts and writer once.

Deduplicate by source, renderer revision, theme, fonts and target pixel size. Track terminal generation separately. Coalesce resizes, cancel superseded jobs, discard stale completions before upload and release the ID on last consumer including the viewer. Preserve the scroll anchor. Bound work between cancellation polls. A deadline can reject late results but cannot interrupt an opaque synchronous call. Verify native allocator coverage, cancellation latency, cold and warm phase timings, repeated scroll and resize, mixed attachments, slow writers and terminal eviction before choosing hard numbers. Keep the stored block unchanged on every exit.
