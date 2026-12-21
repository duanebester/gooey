# App-owned text buffers

`TextBuffer(N)` reserves N bytes inline. The owner sets the lifetime: use root state for a
form, one buffer per room for chat, or an entity for a removable document. Retained state
works too, but releasing that state releases the draft. Do not move a mounted buffer or
replace its enclosing state by assignment. Use `set` and `clear`, which advance its revision.
For buffers larger than 50 KiB including the header, use `.{}` and `set` during `on_init`
instead of returning the buffer by value from `init`. Supply valid UTF-8. `set` keeps the
longest whole-scalar prefix that fits. A full field refuses further insertions without
evicting text. An app replacement clamps selection to scalar boundaries and drops undo and
composition on synchronization.

## Only a live owner can receive edits

`binding(cx)` checks the entire buffer against root storage, an entity slot or a retained slot,
and records that slot's generation in the binding. The root lives as long as the store. Every
access through a binding first compares the recorded generation with the slot's current one,
so a binding kept after its owner is released, removed or recycled cannot reach the next
owner's draft at the same address: `live()` turns false, reads and writes panic, and mounting
it panics with the key and frame. Take a new binding every build. Marking an entity removed
blocks edits immediately, even before the drain returns its slot. The generation and state
arrays stay allocated throughout the event loop, and slot generations stop with a panic rather
than wrap. Each edit borrows storage on the main thread, moves the tail in place and updates
the length and revision. No app callback runs inside the splice. Each buffer accepts one editor
per build.

Components that keep their own state beside the editor compare the binding's identity each
build. When a `Combobox` or `SearchInput` sees another document, it drops its pending work and
advances a version that its handlers carry, so a handler from the displayed frame cannot act
on the new document.

The frame owns its accessibility strings and paint records before presentation. A synchronous
IME query borrows live bytes only until the next mutation or tick. It returns no document for
a retired owner or an app replacement awaiting synchronization. Rebinding the same key advances
the handler generation and starts a new IME revision range. While a flip is pending, events
for the previous generation cannot reach the new document. A sweep erases history, edit records
and preedit through their high-water marks before returning the slot. It never clears the draft.

## The editor needs no document mirror

On arm64 each draft costs N bytes plus a 40-byte header, rounded up to 8-byte alignment.
Each mounted pool reserves `count_max` slots with `bytes_max` history bytes, `undo_depth_max`
24-byte edits and `preedit_bytes_max` composition bytes per slot, plus engine and slab metadata.
Removing the mirror saves `count_max × bytes_max` reserved payload bytes per pool. Resident
savings depend on pages touched: a full 128 KiB mirror touches 128 KiB of payload, an untouched
reservation need not be resident. The application budgets its persistent buffers separately.

The edit path allocates nothing. A mount checks at most 16 pools and four retained size classes.
Budget `count_max` for the union of keys in consecutive builds. A frame sweeps each slot once
and rebuilds the index once if it releases any slots. In the worst case each surviving key
probes the entire index. Each queued edit can move up to N contiguous document bytes,
plus history maintenance and clearing a shortened tail. History may compact once per evicted
edit, bounded by `undo_depth_max`. The event queue bounds edits per drain. No document-sized
stack temporary is needed for editing or remounting, including on the 1 MiB WASM stack.

## Copy cost in isolation

A Zig 0.17.1 ReleaseFast microbenchmark on an M2 Max compared direct edits (D) with the same
edit plus full write-back (B), or copy-in on remount. These are warm-buffer measurements,
excluding owner checks, history, tail clearing, IME, layout and rendering. Maxima are observed
samples, not latency guarantees. Each case alternated order for 10,000 samples after 500 warmups
and checked the resulting bytes outside timing. The large paste was 4 KiB; the small one was
16 bytes. Undo moved the tail back. Short-field medians used batches of 128 fields.

| Operation | 128 KiB bytes D/B | Median µs D/B | Max µs D/B | 32 B bytes D/B | Median ns D/B |
|---|---:|---:|---:|---:|---:|
| Append | 1 / 131074 | <0.042 / 1.67 | 0.042 / 10.79 | 1 / 34 | 2.28 / 5.86 |
| Middle insert | 65537 / 196610 | 1.17 / 2.63 | 27.13 / 10.71 | 17 / 50 | 6.51 / 11.07 |
| Paste | 69632 / 204800 | 1.08 / 2.63 | 1.54 / 9.00 | 32 / 80 | 6.51 / 10.09 |
| Undo | 65536 / 196608 | 1.00 / 2.67 | 6.83 / 8.50 | 16 / 48 | 6.84 / 6.84 |
| Remount | 0 / 131072 | <0.042 / 1.63 | 0.083 / 8.67 | 0 / 32 | 1.95 / 5.21 |
