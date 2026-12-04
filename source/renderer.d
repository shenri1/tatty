/// Draws the screen with OpenGL, in a single draw call per frame.
///
/// Everything is a textured rectangle: backgrounds and lines use a solid
/// white patch of the atlas, characters use their glyph. A color with
/// transparency is applied on top, and blending mixes it with what was
/// drawn before. So the order matters: backgrounds, then characters,
/// then underlines and the cursor.
module renderer;

import cdeps;
import font : Face, Font;
import screen : Attr, Cell, CursorShape, Screen, Underline;
import std.math : PI, abs, sin;
import std.stdio : stderr;
import std.string : toUpper;

// For each name in the list, the compiler declares a function pointer:
//     PFNGLCLEARPROC glClear;
private enum string[] glFunctions = [
    "glViewport", "glClearColor", "glClear", "glDrawArrays", "glEnable",
    "glBlendFunc",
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

private bool loadFunctions() {
    static foreach (name; glFunctions) {
        mixin(name ~ " = cast(typeof(" ~ name ~ ")) SDL_GL_GetProcAddress(name.ptr);");
        if (mixin(name) is null)
            return false;
    }
    return true;
}

// Runs once per vertex: converts pixels into OpenGL coordinates.
private immutable vertexSource = `#version 330 core
layout(location = 0) in vec2 position;
layout(location = 1) in vec2 uv;
layout(location = 2) in vec4 color;
uniform vec2 window;
out vec2 v_uv;
out vec4 v_color;
void main() {
    gl_Position = vec4(position.x / window.x * 2.0 - 1.0,
                       1.0 - position.y / window.y * 2.0, 0.0, 1.0);
    v_uv = uv;
    v_color = color;
}
`;

// Runs once per pixel: the atlas says how much of the pixel is covered.
private immutable fragmentSource = `#version 330 core
in vec2 v_uv;
in vec4 v_color;
uniform sampler2D atlas;
out vec4 color;
void main() {
    color = vec4(v_color.rgb, v_color.a * texture(atlas, v_uv).r);
}
`;

private struct Vertex {
    float[2] position;
    float[2] uv;
    float[4] color;
}

private float[4] toRgba(uint color) pure nothrow @safe @nogc {
    return [(color >> 16 & 255) / 255.0f, (color >> 8 & 255) / 255.0f,
            (color & 255) / 255.0f, 1.0f];
}

/// Halfway between two colors: used for dim (faint) text.
private uint blend(uint a, uint b) pure nothrow @safe @nogc {
    return ((a >> 16 & 255) + (b >> 16 & 255)) / 2 << 16
         | ((a >> 8 & 255) + (b >> 8 & 255)) / 2 << 8
         | ((a & 255) + (b & 255)) / 2;
}

/// Private Use Area: where Nerd Font icons live. They are often wider
/// than one cell, so they may spill into an empty neighbour. Powerline
/// separators (E0A0-E0D7) are the exception: they must fit one cell.
private bool isIcon(dchar c) pure nothrow @safe @nogc {
    if (c >= 0xE0A0 && c <= 0xE0D7)
        return false;
    return (c >= 0xE000 && c <= 0xF8FF) || c >= 0xF0000;
}

private enum atlasSize = 2048;   // square texture holding every glyph
private enum padding = 6;        // inner border of the window, in pixels

// Atlas entries that are not characters. Unicode ends at 0x10FFFF.
private enum : uint {
    solidKey = 0x20_0000,        // fully covered: rectangles and lines
    curlyKey, dottedKey, dashedKey,
}

struct Renderer {
    private uint program, vao, vbo, atlas;
    private int windowUniform;
    private int[ulong] slots;    // where each glyph lives in the atlas
    private int nextSlot;
    private bool atlasFull;
    private ubyte[] bitmap;
    private Vertex[] backgrounds, glyphs, decorations;

    /// How many columns and rows fit in a window.
    static void grid(int widthPx, int heightPx, const ref Font f, out int cols, out int rows) {
        cols = (widthPx - 2 * padding) / f.width;
        rows = (heightPx - 2 * padding) / f.height;
        if (cols < 1) cols = 1;
        if (rows < 1) rows = 1;
    }

    bool setup() {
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
        attribute(2, 4, Vertex.color.offsetof);

        // Atlas: a single-channel texture, filled in as glyphs are needed.
        glGenTextures(1, &atlas);
        glBindTexture(GL_TEXTURE_2D, atlas);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, atlasSize, atlasSize, 0,
                     GL_RED, GL_UNSIGNED_BYTE, null);

        // Blending: new color * alpha + what is already there * (1 - alpha).
        glEnable(GL_BLEND);
        glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
        return true;
    }

    /// Call this when the font changes.
    void clearGlyphs() {
        slots = null;
        nextSlot = 0;
    }

    private uint compile(uint type, string source) {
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

    private void attribute(uint index, int size, size_t offset) {
        glEnableVertexAttribArray(index);
        glVertexAttribPointer(index, size, GL_FLOAT, GL_FALSE, Vertex.sizeof, cast(void*) offset);
    }

    /// Slot of a glyph `cells` cells wide; draws and uploads it the first
    /// time. Returns -1 when the atlas is full.
    private int slotFor(uint key, Face style, int cells, ref Font f) {
        const id = key | cast(ulong) style << 32 | cast(ulong) cells << 40;
        if (auto p = id in slots)
            return *p;

        const perRow = atlasSize / f.width;
        const capacity = perRow * (atlasSize / f.height);
        if (nextSlot % perRow + cells > perRow)
            nextSlot += perRow - nextSlot % perRow;
        if (nextSlot + cells > capacity) {
            atlasFull = true;
            return -1;
        }
        const slot = nextSlot;
        nextSlot += cells;

        const w = f.width * cells, h = f.height;
        bitmap.length = w * h;
        if (key < solidKey)
            f.rasterize(cast(dchar) key, style, cells, bitmap);
        else
            drawSpecial(key, w, h, f);

        glTexSubImage2D(GL_TEXTURE_2D, 0,
                        slot % perRow * f.width, slot / perRow * f.height,
                        w, h, GL_RED, GL_UNSIGNED_BYTE, bitmap.ptr);
        slots[id] = slot;
        return slot;
    }

    /// Bitmaps drawn by code: a solid patch and the fancy underlines.
    private void drawSpecial(uint key, int w, int h, const ref Font f) {
        bitmap[] = 0;
        const t = f.lineThickness;
        const y0 = f.underlineY;

        void dot(int px, int py, ubyte value = 255) {
            if (px >= 0 && px < w && py >= 0 && py < h && bitmap[py * w + px] < value)
                bitmap[py * w + px] = value;
        }

        switch (key) {
            case solidKey:
                bitmap[] = 255;
                break;

            case curlyKey: {
                const amplitude = t + 1.0;
                const mid = y0 - amplitude / 2 + t / 2.0;
                foreach (px; 0 .. w) {
                    const yc = mid + amplitude * sin(2 * PI * (px + 0.5) / w);
                    foreach (py; 0 .. h) {
                        const d = abs(py + 0.5 - yc) - (t - 1) / 2.0;
                        if (d < 1)
                            dot(px, py, cast(ubyte)(255 * (d <= 0 ? 1 : 1 - d)));
                    }
                }
                break;
            }

            case dottedKey:                      // dots as wide as the line
                foreach (px; 0 .. w)
                    if (px / t % 2 == 0)
                        foreach (py; y0 .. y0 + t)
                            dot(px, py);
                break;

            case dashedKey:                      // two dashes per cell
                foreach (px; 0 .. w)
                    if (px * 4 / w % 2 == 0)
                        foreach (py; y0 .. y0 + t)
                            dot(px, py);
                break;

            default:
                break;
        }
    }

    private void quad(ref Vertex[] list, float x, float y, float w, float h, int slot, int cells, uint color, const ref Font f, bool stretch) {
        if (slot < 0)
            return;
        const perRow = atlasSize / f.width;
        float u0 = slot % perRow * f.width, v0 = slot / perRow * f.height;
        float u1 = u0 + cells * f.width, v1 = v0 + f.height;
        if (stretch) {
            // A solid patch: sample its middle, whatever the size drawn.
            u0 = u1 = u0 + f.width / 2.0f;
            v0 = v1 = v0 + f.height / 2.0f;
        }
        const s = 1.0f / atlasSize;
        const c = toRgba(color);
        list ~= [
            Vertex([x, y], [u0 * s, v0 * s], c),
            Vertex([x + w, y], [u1 * s, v0 * s], c),
            Vertex([x, y + h], [u0 * s, v1 * s], c),
            Vertex([x + w, y], [u1 * s, v0 * s], c),
            Vertex([x + w, y + h], [u1 * s, v1 * s], c),
            Vertex([x, y + h], [u0 * s, v1 * s], c),
        ];
    }

    /// A filled rectangle in pixels.
    private void rect(ref Vertex[] list, float x, float y, float w, float h, uint color, ref Font f) {
        quad(list, x, y, w, h, slotFor(solidKey, Face.regular, 1, f), 1,
             color, f, true);
    }

    void draw(const ref Screen s, ref Font f, int widthPx, int heightPx, bool focused) {
        glBindTexture(GL_TEXTURE_2D, atlas);
        atlasFull = false;
        build(s, f, focused);
        if (atlasFull) {
            // Too many different glyphs: start the atlas over and retry.
            clearGlyphs();
            atlasFull = false;
            build(s, f, focused);
        }

        uint clear = s.reverseVideo ? s.defaultFg : s.defaultBg;
        const c = toRgba(clear);
        glViewport(0, 0, widthPx, heightPx);
        glClearColor(c[0], c[1], c[2], 1.0f);
        glClear(GL_COLOR_BUFFER_BIT);

        // One buffer, three parts in order: backgrounds, glyphs, lines.
        const total = backgrounds.length + glyphs.length + decorations.length;
        backgrounds ~= glyphs;
        backgrounds ~= decorations;

        glUseProgram(program);
        glUniform2f(windowUniform, widthPx, heightPx);
        glBindVertexArray(vao);
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        glBufferData(GL_ARRAY_BUFFER, total * Vertex.sizeof,
                     backgrounds.ptr, GL_STREAM_DRAW);
        glDrawArrays(GL_TRIANGLES, 0, cast(int) total);
    }

    private void build(const ref Screen s, ref Font f, bool focused) {
        backgrounds.length = 0;
        glyphs.length = 0;
        decorations.length = 0;
        // Reuse the memory of the previous frame instead of allocating.
        backgrounds.assumeSafeAppend();
        glyphs.assumeSafeAppend();
        decorations.assumeSafeAppend();

        const clear = s.reverseVideo ? s.defaultFg : s.defaultBg;
        const w = f.width, h = f.height, t = f.lineThickness;

        foreach (y; 0 .. s.rows) {
            foreach (x; 0 .. s.cols) {
                const c = s.cell(x, y);
                const px = padding + x * w, py = padding + y * h;

                // 1. Colors, after inverse, reverse video and dim.
                uint fg = s.resolve(c.fg, true);
                uint bg = s.resolve(c.bg, false);
                if (c.has(Attr.inverse) != s.reverseVideo) {
                    const tmp = fg;
                    fg = bg;
                    bg = tmp;
                }
                if (c.has(Attr.dim))
                    fg = blend(fg, bg);

                const cursorHere = s.cursorVisible && x == s.x && y == s.y;
                if (cursorHere && focused && s.cursorShape == CursorShape.block) {
                    fg = bg;                       // text in the cursor's hole
                    bg = s.cursorColor;
                }

                // 2. Background, only where it differs from the window's.
                if (bg != clear)
                    rect(backgrounds, px, py, w, h, bg, f);

                // 3. The character itself.
                if (c.ch != ' ' && !c.has(Attr.invisible)) {
                    const style = cast(Face)((c.has(Attr.bold) ? 1 : 0)
                                           + (c.has(Attr.italic) ? 2 : 0));
                    int cells = 1;
                    if (isIcon(c.ch) && x + 1 < s.cols && s.cell(x + 1, y).ch == ' ')
                        cells = 2;
                    const slot = slotFor(c.ch, style, cells, f);
                    quad(glyphs, px, py, w * cells, h, slot, cells, fg, f, false);
                }

                // 4. Lines: underline, strikethrough, overline.
                const ul = c.underlineColor.isDefault ? fg : s.resolve(c.underlineColor, true);
                final switch (c.underline) {
                    case Underline.none:
                        break;
                    case Underline.single:
                        rect(decorations, px, py + f.underlineY, w, t, ul, f);
                        break;
                    case Underline.double_:
                        rect(decorations, px, py + f.underlineY, w, t, ul, f);
                        rect(decorations, px, py + f.underlineY - 2 * t, w, t, ul, f);
                        break;
                    case Underline.curly:
                        quad(decorations, px, py, w, h,
                             slotFor(curlyKey, Face.regular, 1, f), 1, ul, f, false);
                        break;
                    case Underline.dotted:
                        quad(decorations, px, py, w, h,
                             slotFor(dottedKey, Face.regular, 1, f), 1, ul, f, false);
                        break;
                    case Underline.dashed:
                        quad(decorations, px, py, w, h,
                             slotFor(dashedKey, Face.regular, 1, f), 1, ul, f, false);
                        break;
                }
                if (c.has(Attr.strike))
                    rect(decorations, px, py + h / 2, w, t, fg, f);
                if (c.has(Attr.overline))
                    rect(decorations, px, py, w, t, fg, f);

                // 5. Cursors that are not a filled block.
                if (cursorHere)
                    drawCursor(s, f, px, py, focused);
            }
        }
    }

    private void drawCursor(const ref Screen s, ref Font f, int px, int py, bool focused) {
        const w = f.width, h = f.height;
        const t = f.lineThickness < 2 ? 2 : f.lineThickness;
        const color = s.cursorColor;
        if (!focused) {
            // Without focus: an empty box, whatever the shape.
            rect(decorations, px, py, w, 1, color, f);
            rect(decorations, px, py + h - 1, w, 1, color, f);
            rect(decorations, px, py, 1, h, color, f);
            rect(decorations, px + w - 1, py, 1, h, color, f);
        }
        else if (s.cursorShape == CursorShape.underline)
            rect(decorations, px, py + h - t, w, t, color, f);
        else if (s.cursorShape == CursorShape.bar)
            rect(decorations, px, py, t, h, color, f);
    }
}
