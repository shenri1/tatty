/// Draws the screen with OpenGL: one rectangle per cell, in a single call.
module renderer;

import cdeps;
import font : Font;
import screen : Screen, defaultBg;
import std.stdio : stderr;
import std.string : toUpper;

// ---- OpenGL functions ----
// For each name in the list, the compiler declares a function pointer:
//     PFNGLCLEARPROC glClear;
private enum string[] glFunctions = [
    "glViewport", "glClearColor", "glClear", "glDrawArrays",
    "glCreateShader", "glShaderSource", "glCompileShader", "glGetShaderiv",
    "glGetShaderInfoLog", "glDeleteShader",
    "glCreateProgram", "glAttachShader", "glLinkProgram", "glGetProgramiv",
    "glUseProgram", "glGetUniformLocation", "glUniform2f",
    "glGenVertexArrays", "glBindVertexArray", "glGenBuffers", "glBindBuffer",
    "glBufferData", "glEnableVertexAttribArray", "glVertexAttribPointer",
    "glGenTextures", "glBindTexture", "glTexParameteri", "glTexImage2D",
    "glTexSubImage2D", "glPixelStorei",
];

static foreach (name; glFunctions)
    mixin("private __gshared PFN" ~ name.toUpper ~ "PROC " ~ name ~ ";");

private bool loadFunctions()
{
    static foreach (name; glFunctions)
    {
        mixin(name ~ " = cast(typeof(" ~ name ~ ")) SDL_GL_GetProcAddress(name.ptr);");
        if (mixin(name) is null)
            return false;
    }
    return true;
}

// ---- shaders: small programs that run on the GPU ----

// Runs once per vertex: converts pixels into OpenGL coordinates.
private immutable vertexSource = `#version 330 core
layout(location = 0) in vec2 position;
layout(location = 1) in vec2 uv;
layout(location = 2) in vec3 fg;
layout(location = 3) in vec3 bg;
uniform vec2 window;
out vec2 v_uv;
out vec3 v_fg;
out vec3 v_bg;
void main()
{
    gl_Position = vec4(position.x / window.x * 2.0 - 1.0,
                       1.0 - position.y / window.y * 2.0, 0.0, 1.0);
    v_uv = uv;
    v_fg = fg;
    v_bg = bg;
}
`;

// Runs once per pixel: mixes background and text by the glyph's coverage.
private immutable fragmentSource = `#version 330 core
in vec2 v_uv;
in vec3 v_fg;
in vec3 v_bg;
uniform sampler2D atlas;
out vec4 color;
void main()
{
    color = vec4(mix(v_bg, v_fg, texture(atlas, v_uv).r), 1.0);
}
`;

private struct Vertex
{
    float[2] position;
    float[2] uv;
    float[3] fg;
    float[3] bg;
}

private float[3] toRgb(uint color) pure nothrow @safe @nogc
{
    return [(color >> 16 & 255) / 255.0f,
            (color >> 8 & 255) / 255.0f,
            (color & 255) / 255.0f];
}

private enum atlasSize = 2048;   // square texture holding every glyph
private enum padding = 6;        // inner border of the window, in pixels

struct Renderer
{
    private uint program, vao, vbo, atlas;
    private int windowUniform;
    private int[dchar] slots;    // where each character lives in the atlas
    private ubyte[] bitmap;
    private Vertex[] vertices;

    /// How many columns and rows fit in a window.
    static void grid(int widthPx, int heightPx, const ref Font f,
                     out int cols, out int rows)
    {
        cols = (widthPx - 2 * padding) / f.width;
        rows = (heightPx - 2 * padding) / f.height;
        if (cols < 1) cols = 1;
        if (rows < 1) rows = 1;
    }

    bool setup()
    {
        if (!loadFunctions())
            return false;

        const vs = compile(GL_VERTEX_SHADER, vertexSource);
        const fs = compile(GL_FRAGMENT_SHADER, fragmentSource);
        if (vs == 0 || fs == 0)
            return false;

        program = glCreateProgram();
        glAttachShader(program, vs);
        glAttachShader(program, fs);
        glLinkProgram(program);
        glDeleteShader(vs);
        glDeleteShader(fs);
        int ok;
        glGetProgramiv(program, GL_LINK_STATUS, &ok);
        if (!ok)
            return false;
        windowUniform = glGetUniformLocation(program, "window");

        // The VAO describes the layout of the vertices stored in the VBO.
        glGenVertexArrays(1, &vao);
        glBindVertexArray(vao);
        glGenBuffers(1, &vbo);
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        attribute(0, 2, Vertex.position.offsetof);
        attribute(1, 2, Vertex.uv.offsetof);
        attribute(2, 3, Vertex.fg.offsetof);
        attribute(3, 3, Vertex.bg.offsetof);

        // Atlas: a single-channel texture, filled in as glyphs are needed.
        glGenTextures(1, &atlas);
        glBindTexture(GL_TEXTURE_2D, atlas);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, atlasSize, atlasSize, 0,
                     GL_RED, GL_UNSIGNED_BYTE, null);
        return true;
    }

    /// Call this when the font size changes.
    void clearGlyphs()
    {
        slots = null;
    }

    private uint compile(uint type, string source)
    {
        const shader = glCreateShader(type);
        const(char)* ptr = source.ptr;
        const length = cast(int) source.length;
        glShaderSource(shader, 1, &ptr, &length);
        glCompileShader(shader);

        int ok;
        glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
        if (ok)
            return shader;

        char[1024] log = 0;
        int n;
        glGetShaderInfoLog(shader, log.length, &n, log.ptr);
        stderr.writeln("shader error: ", log[0 .. n]);
        return 0;
    }

    private void attribute(uint index, int size, size_t offset)
    {
        glEnableVertexAttribArray(index);
        glVertexAttribPointer(index, size, GL_FLOAT, GL_FALSE,
                              Vertex.sizeof, cast(void*) offset);
    }

    /// Slot of the character in the atlas; rasterizes and uploads it the first time.
    private int slotFor(dchar ch, ref Font f)
    {
        if (auto p = ch in slots)
            return *p;

        const perRow = atlasSize / f.width;
        const capacity = perRow * (atlasSize / f.height);
        const slot = cast(int) slots.length;
        if (slot >= capacity)
            return ch == '?' ? 0 : slotFor('?', f);   // atlas is full

        bitmap.length = f.width * f.height;
        f.rasterize(ch, bitmap);
        glTexSubImage2D(GL_TEXTURE_2D, 0,
                        slot % perRow * f.width, slot / perRow * f.height,
                        f.width, f.height,
                        GL_RED, GL_UNSIGNED_BYTE, bitmap.ptr);
        slots[ch] = slot;
        return slot;
    }

    void draw(const ref Screen s, ref Font f, int widthPx, int heightPx)
    {
        // The two triangles of a rectangle, in coordinates from 0 to 1.
        static immutable int[2][6] corners =
            [[0, 0], [1, 0], [0, 1], [1, 0], [1, 1], [0, 1]];

        glBindTexture(GL_TEXTURE_2D, atlas);
        vertices.length = s.cols * s.rows * corners.length;
        const perRow = atlasSize / f.width;
        size_t v = 0;

        foreach (y; 0 .. s.rows)
        {
            foreach (x; 0 .. s.cols)
            {
                const c = s.cell(x, y);
                uint fg = c.fg, bg = c.bg;
                if (s.cursorVisible && x == s.x && y == s.y)
                {
                    fg = c.bg;             // block cursor: swapped colors
                    bg = c.fg;
                }
                const slot = slotFor(c.ch, f);
                const u = slot % perRow * f.width;
                const w = slot / perRow * f.height;

                foreach (corner; corners)
                {
                    const dx = corner[0] * f.width;
                    const dy = corner[1] * f.height;
                    vertices[v++] = Vertex(
                        [padding + x * f.width + dx, padding + y * f.height + dy],
                        [(u + dx) / cast(float) atlasSize,
                         (w + dy) / cast(float) atlasSize],
                        toRgb(fg), toRgb(bg));
                }
            }
        }

        const clear = toRgb(defaultBg);
        glViewport(0, 0, widthPx, heightPx);
        glClearColor(clear[0], clear[1], clear[2], 1.0f);
        glClear(GL_COLOR_BUFFER_BIT);

        glUseProgram(program);
        glUniform2f(windowUniform, widthPx, heightPx);
        glBindVertexArray(vao);
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        glBufferData(GL_ARRAY_BUFFER, vertices.length * Vertex.sizeof,
                     vertices.ptr, GL_STREAM_DRAW);
        glDrawArrays(GL_TRIANGLES, 0, cast(int) vertices.length);
    }
}
