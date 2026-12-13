# Fieldnotes compatibility

## Phase 5H repeated the combined workflow on macOS only

On 2026-12-13, [the comparison](chat-comparison.md) ran Wave 1 (`f11260ad`) and merged
5B + 5E (`50b6eaa1`) with Zig 0.17.1 on an M2 Max. These checks cover the chat app itself.

| Host or target | Evidence for both revisions |
| --- | --- |
| macOS 26.6.2 arm64, Metal | Native worker and window, queued input, 16 matching capture pairs |
| macOS headless | Startup guard counts and initial redraw ticks, no presentation |
| Windows x86-64 | Debug cross-builds only, Vulkan and DX11 |
| Linux x86-64 | Wayland CPU cross-build blocked by missing libraries. Chat excludes EVE. |
| Web and iOS | No dedicated chat target or run |

Keep editing and Discard returned focus to the input. Backdrop dismissal kept the draft
and left nothing focused. North's draft and history survived Summit's completion. Scrolling
up held the same rows and pixels while the third reply arrived. Queued events bypass OS
input delivery. These checks say nothing about hardware input, IME, speech or cancellation.

Repeat the Windows compile check from each checkout, substituting `dx11` for `vulkan`:

```sh
zig build chat -Dtarget=x86_64-windows -Dwindows-renderer=vulkan --prefix vulkan
```

On this Mac, `zig build chat -Dtarget=x86_64-linux-gnu -Dlinux-backend=wayland_cpu
-Dskip-shader-compile=true` could not find the target Wayland client and cursor, FreeType,
HarfBuzz, Fontconfig, PNG or D-Bus libraries. Neither revision reached a Linux run.

## Phase 5G recorded the original workflow

**The [chat replay](chat-baseline.md) ran on macOS 26.6.2 at `4ad6da15`.** It used Metal and
a real worker with simulated Gooey events. Both dismissal paths kept the draft. Keep editing
restored input focus, but a backdrop click left nothing focused. Rows 990–996 stayed anchored
through completion. Switching to North preserved its draft while the late reply went to Summit.

Windows x86-64 cross-compiled only. Linux chat was not built. Web and iOS have no chat target.
The replay did not exercise physical input, IME, screen readers or cancellation.

## Evidence from individual examples at `3ef41444`

The table covers separate controls and subsystems, not the combined chat workflow.

| Workflow | macOS | Linux (Wayland) | Windows | Web (WebGPU) | iOS¹ |
| --- | --- | --- | --- | --- | --- |
| Picker / modal focus | N picker, S both | S | C | N picker, C both | ? |
| Draft editing / IME | N, S | N, S | T IME, C | C | ? |
| Virtual scrolling | S | S | C | C | ? |
| Streamed OpenUI reply | S, C demo | S | ? | ? | ? |
| Background jobs | T, S | T, S | C | C, X workers | ? |
| Accessibility | N, S | S tree, X bridge | T UIA, C | C, partial ARIA | X VoiceOver |

- **N** means someone interacted with an earlier example through the OS or browser. The
  reports below name the exact subset. None was repeated on this revision.
- **T** means focused automated tests, such as worker cancellation or a platform bridge.
  **S** means simulated input or rendered-frame checks on that host, without a live UI.
- **C** means the corresponding example compiled. **X** means the named capability is absent.
  **?** means no matching evidence here. A missing build target does not imply incompatibility.

¹ [iOS is experimental](../readme.md#ios-in-progress). UIKit has marked-text support, but
neither the CI runs nor the local checks below exercised an iOS simulator or device.

## Earlier interactions cover individual controls

Read the original reports with `gh pr view 219`, `gh pr view 216` and `gh pr view 252`.

- macOS: PR #219 (`d3232b31`) used VoiceOver in `accessible-form`. Tab to Experience level,
  Space, Down twice, Enter, reopen, Down, Up, Escape. VoiceOver read the selected option and
  returned to the combobox. `git show -s df7d0679` also records real VoiceOver presses.
- Web: PR #216 (`0a6eaafe`) drove `accessible-form` in headless Chrome with SwiftShader and
  custom build wiring. After Down, Down, a burst of Enter, Tab, Tab, Enter left the menu
  closed in four runs. This tested browser event batching, not a modal or screen reader.
- macOS and Linux: PR #252 (`b5266bbc`) composed Japanese in Full Name, moved to Email and
  typed again with Kotoeri and GNOME/IBus Anthy. The new field started clean. Repeat with
  Return and with a click during composition. Check the original field too: the current
  [core test](../src/testing/goldens/core_checks.zig) commits outstanding composition to
  the old field, while an input method can first clear marked text itself. Wayland needs
  `zwp_text_input_v3`. These observations do not cover replacing a draft in the same field.

## Reproduce the baseline with Zig 0.17.1

Wave 2 PR #340, run `49028036584` (head `37e40206`), and the push run `49031494834`
on `3ef41444` passed. Both revisions have tree `59cc6235`. Inspect the individual jobs:

```sh
gh run view 49028036584
gh run view 49031494834
git rev-parse '37e40206^{tree}' '3ef41444^{tree}'
```

The [CI workflow](../.github/workflows/ci.yml) and [build targets](../build.zig) differ by host:

- macOS ran `zig build test` and built all examples in Debug. Linux ran `zig build test`
  and `zig build vopr-gate` with `-Dskip-shader-compile=true` and built Wayland examples.
  Both test suites drive `accessible-form` through the core, inspect roles and announcements,
  and run [real worker tests](../src/testing/goldens/jobs_checks.zig) without a GUI.
- Windows ran `zig build test-windows -Dwindows-renderer=dx11` and
  `zig build -Doptimize=ReleaseSafe -Dwindows-renderer=dx11`, then the same checks for
  `vulkan`. [Backend tests](../src/windows_tests.zig) cover IME flags, UTF-16 conversion
  and UI Automation (UIA) on a real window. They do not run the example goldens or VOPR.
- Web CI built only `zig build wasm wasm-counter` (todo and counter). The additional local
  builds below each passed on macOS 26.6.2 arm64 at `3ef41444`. Each `wasm-example` replaces
  `zig-out/web/example`; inspect it before building the next. No browser ran in these checks.

```sh
zig build wasm-background
for name in nested_overlay text_area virtual_list_example accessible_form; do
    zig build wasm-example -Dwasm-example=src/examples/$name.zig || exit 1
done
```

At `3ef41444`, `zig build vopr-gate` passed all 16 workloads at 12,000 steps each. The table
records that revision's observations. For the current jobs gate, run
`zig build vopr -- --app jobs 2 --require-coverage`. Seed 1 does not exercise the
[required cross-job cancellation](../src/testing/vopr_coverage.zig).

| Replay | What the local simulation exercised |
| --- | --- |
| `nested_overlay 6` | Two focus returns and one blocked activation behind the modal |
| `text_area 26` | 62 IME updates, 106 commits, 10 cancels and six commits on blur |
| `virtual_list 284` | Reached row 999 of 1,000, checked both ends and two jumps |
| `openui_stream 1` | 513 partial frames, 23 document comparisons and 13 ordered plans |
| `jobs 1` | 16 interrupting cancels and 72 stale cancels after slot reuse |
| `jobs_main_thread 1` | 48 deferred and 25 batched runs on the host, not in a browser |

## Remaining checks for the chat workflow

1. Protect drafts. Start with `zig build run-nested-overlay` and `zig build run-text-area`.
   In chat, compose text, switch conversations, dismiss the modal and switch back. Check
   which draft received the commit, focus restoration and that Enter never sends behind
   the modal. Prioritize Windows IME and browser composition, then repeat on Mac and Wayland.
2. Test the interaction between scrolling, replies and cancellation. Compare `run-virtual-list`,
   `run-background` and `run-openui-demo` with `zig build` (the last target is macOS only).
   Linux simulates the stream; Windows and web lack the standalone OpenUI demo. Once chat
   supports cancellation, scroll up, cancel, switch and restart. Check the visible row stays put
   and late chunks or button presses cannot affect the new reply. On [web](../src/core/jobs.zig)
   jobs run to completion on the main thread. Sleep returns immediately, so Fetch cannot
   demonstrate native pacing or interruption there.
3. Check spoken focus and reply announcements with `zig build run-accessible-form` as a control.
   Try VoiceOver, Narrator or NVDA, and a browser reader. Inspect `#gooey-a11y-root` separately:
   the [web bridge](accessibility.md#platform-bridges) omits field values and set positions.
   Linux has no AT-SPI bridge, so core tree assertions cannot establish Orca support.

Record the chat revision, OS, renderer or browser, input method or reader, steps and observed
result before replacing any proxy evidence with a chat result.
