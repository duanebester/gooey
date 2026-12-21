//! The VOPR's workloads by name. The soak runner imports this file without Gooey, so it
//! can reject an unknown `--app` before it spawns a single seed.

pub const Workload = enum {
    todo,
    drag_drop,
    virtual_list,
    splitter,
    actions,
    nested_overlay,
    text_area,
    images,
    file_dialog,
    jobs,
    jobs_main_thread,
    runtime_tree,
    openui_stream,
    dynamic_counters,
    retained_counters,
    animation,
    scroll_axes,
    chat,
    components,
    scoped_mounts,
    nested_overlay_a11y,
    text_area_native,
    mixed_pointer,
    text_edit_races,
};
