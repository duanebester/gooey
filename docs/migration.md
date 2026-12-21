# Counter to Fieldnotes

Run `zig build <step>` from this checkout. Each example adds one decision about what the
app keeps between frames. Follow the links to the complete apps.

1. [Counter](../src/examples/counter.zig) (`run-counter`): change the step, then increment.
   Follow `cx.on` to `State.setStep`. The handler changes state and render reads it back.
2. [Form](../src/examples/accessible_form.zig) (`run-accessible-form`): choose a contact
   method and experience level. Compare the two handlers below with `TextInput.bind`.
3. [List](../src/examples/virtual_list_example.zig) (`run-virtual-list`): jump to a row.
   `MessageRow.height` measures at the available width. The app keeps the messages and
   passes the keyed list ID to `scrollTo`, rather than keeping a pointer to a rendered row.
4. [Jobs](../src/examples/background.zig) (`run-background`): start and cancel a fetch.
   Follow `startFetch` through `onChunk` and `onFetched`. The worker posts results;
   the UI handlers update state. Keep the job ID until completion, even after cancellation.
5. [Fieldnotes](../src/examples/chat.zig) (`run-chat`): send a message, switch rooms while
   the recorded reply streams, then return. The worker posts offsets into immutable data.
   `owner` keeps the one live reply with its sender even when `selected` changes.

## Bound text

Replace `draft: []const u8 = ""` with `draft: gooey.TextBuffer(256) = .{}`. Choose the byte
capacity to fit the matching `limits.text` budget. Pass `draft.binding(cx)` instead of `&draft`
to `TextInput`, `SearchInput`, `TextArea`, `CodeEditor` and `Combobox.query`. Read `draft.text()`
and use `draft.set(value)` or `draft.clear()` instead of assigning a slice.

Fieldnotes keeps one buffer per room. Switching rooms changes the input key and binding. The
old draft survives without a snapshot. Keep the modal flag in state too. The keyed `Select`
manages its own menu, and `Effects` requests focus or scrolling from a handler.

## Choice controls

For fixed labels and one root method, delete the per-option handler array and loop. Replace
the separate labels and callbacks with `components.choices` from `gooey-components`.
These are the two child values in the form's respective sections:

```zig
Select{
    .key = "experience",
    .options = components.choices(&State.experience_options, State.selectExperience),
    .selected = self.experience_level,
    .accessible_name = "Experience level",
},
RadioGroup{
    .key = "contact-method",
    .options = components.choices(&labels, State.setContact),
    .selected = @backingInt(self.contact_method),
    .label = "Preferred Contact Method",
},
```

`selectExperience` takes a `u32` position. `setContact` takes `enum { email, phone, mail }`
with one label per tag in declaration order. Either method can take `*gooey.Effects` last.
Both controls read `selected: ?usize` as a zero-based position or `null`. `@backingInt`
works here because the tags start at zero and are consecutive. Map sparse tags to positions
explicitly. Keep `Select` within 1,024 options and give `RadioGroup` 1 to 256 options.

## Runtime options

Use `.each` for runtime rows, different callbacks or entity targets. Keep equal-length
label and handler slices valid through rendering. Here a two-room picker stores a stable
room number and derives the displayed position after a reorder:

```zig
const assert = @import("std").debug.assert;
const gooey = @import("gooey");
const components = @import("gooey-components");

pub const App = gooey.App(State, render, .{
    .title = "Rooms",
    .width = 440,
    .height = 300,
    .limits = .standard,
});
pub const main = App.main;

const State = struct {
    rooms: [2]u32 = .{ 0, 1 },
    revision: u64 = 0,
    selected: u32 = 0,

    pub fn reverse(self: *State) void {
        assert(self.rooms[0] != self.rooms[1]);
        assert(self.revision < @import("std").math.maxInt(u64));
        self.rooms = .{ self.rooms[1], self.rooms[0] };
        self.revision += 1;
    }

    pub fn choose(self: *State, room: u32) void {
        assert(room < self.rooms.len);
        self.selected = room;
    }
};

fn render(cx: *gooey.Cx) void {
    const state = cx.state(State);
    const names = [_][]const u8{ "Summit", "North" };
    var labels: [2][]const u8 = undefined;
    var handlers: [2]gooey.Handler = undefined;
    var selected: ?usize = null;
    for (state.rooms, 0..) |room, position| {
        assert(room < names.len);
        labels[position] = names[room];
        handlers[position] = cx.on(State.choose, .{ .arg = room });
        if (room == state.selected) selected = position;
    }
    assert(selected != null);
    cx.render(gooey.ui.box(.{}, .{
        components.Select{
            .key = "room",
            .accessible_name = "Room",
            .options = .{ .each = .{
                .labels = &labels,
                .handlers = &handlers,
                .revision = state.revision,
            } },
            .selected = selected,
        },
        components.Button{ .label = "Reverse", .on_click = cx.on(State.reverse, .{}) },
    }));
}
```

Change `revision` when the mapping changes, including insertion, removal, reorder or a new
target under the same label. Leave it alone for an ordinary redraw or selection change.
That lets a press survive a redraw without letting its release activate a replacement row.
If a target can disappear, check its stable ID is still live in the handler.

## Size the busiest frame and replay it

Use [OpenUI's budget examples](../openui/README.md#stream-a-reply) for one reply or two
visible together. In Debug or ReleaseSafe, cycle Cmd/Ctrl+Shift+I to **Resources**. Exercise
the longest list, open overlays and drain results. Compare frame, live pool and drain peaks
with capacity. `Try` checks one proposed override (25% above peak, cutting by at most half)
against declared demand. Apply it in source, rebuild and repeat the same interactions.
[Inspector details](../readme.md#debugging-and-logging).

On all three desktop platforms, `zig build test-chat` checks state and parsing. The
[native comparison](chat-comparison.md) covers the full six-step Fieldnotes session.
On macOS or Linux, run the [headless draft checks](simulation.md) and VOPR workloads:

```sh
zig build simulate-chat
zig build vopr -- --app nested_overlay 6 --require-coverage
zig build vopr -- --app openui_stream 1 --require-coverage
```

The two VOPR commands check individual models. To reproduce a soak failure,
use its recorded revision, workload and seed without imposing the fixed coverage minima.
See [Testing and CI](../readme.md#testing-and-ci).
