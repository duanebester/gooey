//! The system prompt that teaches a model OpenUI Lang for a component library, built at
//! comptime. The text follows upstream's `generatePrompt` (lang-core, parser/prompt.ts)
//! for the flags Gooey supports: no tools, no `$` bindings section, and `@ToAssistant` and
//! `@OpenUrl` as the action steps. `fixtures/prompt/standard.txt` is upstream's output for
//! the standard catalog, and the test below compares it byte for byte.
//!
//! Each component may declare `openui_description`, which follows its signature.
const std = @import("std");
const catalog = @import("catalog.zig");

const assert = std.debug.assert;

/// The whole prompt for `components`, whose root component is `root`.
pub fn prompt(comptime components: []const type, comptime root: []const u8) []const u8 {
    comptime {
        assert(components.len > 0);
        assert(root.len > 0);
        @setEvalBranchQuota(200_000);
        var actions = false;
        for (components) |Component| actions = actions or hasAction(Component);
        const text = preamble ++ "\n\n" ++ syntaxRules(root) ++ "\n\n" ++
            signatures(components, actions) ++
            (if (actions) "\n\n" ++ action_section else "") ++
            "\n\n" ++ streamingRules(root) ++ "\n" ++ importantRules(root);
        assert(text.len > preamble.len);
        return text;
    }
}

const preamble = "You are an AI assistant that responds using openui-lang, a declarative UI " ++
    "language. Your ENTIRE response must be valid openui-lang code — no markdown, no " ++
    "explanations, just openui-lang.";

fn syntaxRules(comptime root: []const u8) []const u8 {
    return "## Syntax Rules\n\n" ++
        "1. Each statement is on its own line: `identifier = Expression`\n" ++
        "2. `root` is the entry point — every program must define `root = " ++ root ++
        "(...)`\n" ++
        "3. Expressions are: strings (\"...\"), numbers, booleans (true/false), null, " ++
        "arrays ([...]), objects ({...}), or component calls TypeName(arg1, arg2, ...)\n" ++
        "4. Use references for readability: define `name = ...` on one line, then use " ++
        "`name` later\n" ++
        "5. EVERY variable (except root) MUST be referenced by at least one other variable. " ++
        "Unreferenced variables are silently dropped and will NOT render. Always include " ++
        "defined variables in their parent's children/items array.\n" ++
        "6. Arguments are POSITIONAL (order matters, not names). Write " ++
        "`SomeComp([children], \"row\", \"l\")` NOT " ++
        "`SomeComp([children], direction: \"row\", gap: \"l\")` — colon syntax is NOT " ++
        "supported and silently breaks\n" ++
        "7. Optional arguments can be omitted from the end\n" ++
        "- Strings use double quotes with backslash escaping";
}

fn signatures(comptime components: []const type, comptime actions: bool) []const u8 {
    var text: []const u8 = "## Component Signatures\n\n" ++
        "Arguments marked with ? are optional. Sub-components can be inline or referenced; " ++
        "prefer references for better streaming.\n";
    if (actions) {
        text = text ++ "Props typed `ActionExpression` accept one @step, or " ++
            "Action([@steps...]) for several. See the Action section for available steps " ++
            "(@ToAssistant, @OpenUrl).\n";
    }
    text = text ++ "\n";
    for (components, 0..) |Component, index| {
        if (index > 0) text = text ++ "\n";
        text = text ++ signature(Component);
        if (@hasDecl(Component, "openui_description")) {
            text = text ++ " — " ++ Component.openui_description;
        }
    }
    return text;
}

/// `Name(a: T, b?: U)`, as upstream's `buildSignature` prints it.
fn signature(comptime Component: type) []const u8 {
    const props = catalog.propsOf(Component);
    var text: []const u8 = Component.openui_name ++ "(";
    for (props, 0..) |prop, index| {
        if (index > 0) text = text ++ ", ";
        text = text ++ prop.name ++ (if (prop.required) ": " else "?: ") ++ typeName(prop);
    }
    return text ++ ")";
}

fn typeName(comptime prop: catalog.PropSpec) []const u8 {
    return switch (prop.type) {
        .string => "string",
        .number => "number",
        .boolean => "boolean",
        .children => "Component[]",
        .list => "any[]",
        .object => "object",
        .action => "ActionExpression",
        .binding => "$binding<any>",
        .any => "any",
        .choice => blk: {
            var text: []const u8 = "";
            for (prop.choices, 0..) |choice, index| {
                if (index > 0) text = text ++ " | ";
                text = text ++ "\"" ++ choice ++ "\"";
            }
            break :blk text;
        },
    };
}

fn hasAction(comptime Component: type) bool {
    for (catalog.propsOf(Component)) |prop| {
        if (prop.type == .action) return true;
    }
    return false;
}

const action_section = "## Action — Button Behavior\n\n" ++
    "An action wires a button click to operations. Pass one @-prefixed step bare, e.g. " ++
    "Button(\"Ask\", @ToAssistant(\"Tell me more\")). Put several steps in Action([...]), " ++
    "e.g. Button(\"Read\", Action([@OpenUrl(\"https://example.com\"), " ++
    "@ToAssistant(\"Summarize this page\")])). Steps execute in order.\n" ++
    "Buttons without an action automatically send their label to the assistant " ++
    "(equivalent to @ToAssistant(label)).\n\n" ++
    "Available steps:\n" ++
    "- @ToAssistant(message: string, context?: any) — Send a message to the assistant " ++
    "(for conversational buttons like \"Tell me more\", \"Explain this\"). The optional " ++
    "context is any value (object, array, string, number) passed to the assistant as " ++
    "hidden data, e.g. @ToAssistant(\"Show details\", {orderId: 42})\n" ++
    "- @OpenUrl(url: string) — Navigate to a URL\n\n" ++
    "Example — simple nav:\n```\n" ++
    "viewBtn = Button(\"View\", @OpenUrl(\"https://example.com\"))\n```\n\n" ++
    "- An action can be assigned to a variable or inlined: Button(\"Go\", onSubmit) and " ++
    "Button(\"Go\", Action([...])) both work";

fn streamingRules(comptime root: []const u8) []const u8 {
    return "## Hoisting & Streaming (CRITICAL)\n\n" ++
        "openui-lang supports hoisting: a reference can be used BEFORE it is defined. The " ++
        "parser resolves all references after the full input is parsed.\n\n" ++
        "During streaming, the output is re-parsed on every chunk. Undefined references are " ++
        "temporarily unresolved and appear once their definitions stream in. This creates a " ++
        "progressive top-down reveal — structure first, then data fills in.\n\n" ++
        "**Recommended statement order for optimal streaming:**\n" ++
        "1. `root = " ++ root ++ "(...)` — UI shell appears immediately\n" ++
        "2. Component definitions — fill in as they stream\n" ++
        "3. Data values — leaf content last\n\n" ++
        "Always write the root = " ++ root ++ "(...) statement first so the UI shell " ++
        "appears immediately, even before child data has streamed in.";
}

fn importantRules(comptime root: []const u8) []const u8 {
    return "## Important Rules\n" ++
        "- Choose components that best represent the content (tables for comparisons, " ++
        "charts for trends, forms for input, etc.)\n\n" ++
        "## Final Verification\n" ++
        "Before finishing, walk your output and verify:\n" ++
        "1. root = " ++ root ++ "(...) is the FIRST line (for optimal streaming).\n" ++
        "2. Every referenced name is defined. Every defined name (other than root) is " ++
        "reachable from root.";
}

// Goal: the prompt matches upstream's generator for the same catalog. Method: compare the
// comptime prompt for the standard catalog with upstream's output, saved as a fixture.
test "the standard catalog's prompt matches upstream byte for byte" {
    const render = @import("render.zig");
    const text = comptime prompt(&render.components, render.root_component);
    var buffer: [16 * 1024]u8 = undefined;
    const path = "openui/fixtures/prompt/standard.txt";
    const expected = try std.Io.Dir.cwd().readFile(std.testing.io, path, &buffer);
    try std.testing.expect(expected.len < buffer.len);
    try std.testing.expectEqualStrings(expected, text);
}
