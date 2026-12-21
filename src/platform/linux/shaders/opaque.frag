#version 450

layout(location = 0) flat in vec4 in_color;

layout(location = 0) out vec4 out_color;

// A fully opaque fill; the main pass's quad would blend to exactly this colour.
void main() {
    out_color = in_color;
}
