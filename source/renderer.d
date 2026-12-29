/// Draws the screen with OpenGL, in a single draw call per frame.
///
/// Everything is a textured rectangle: backgrounds and lines use a solid
/// white patch of the atlas, characters use their glyph. A color with
/// transparency is applied on top, and blending mixes it with what was
/// drawn before. So the order matters: backgrounds, then characters,
/// then underlines, then the cursor and the overlays.
/// The vertices of each row are kept between frames and rebuilt only when
/// that row changed: typing a letter rebuilds one row, not the screen.
module renderer;

import boxdraw : isBoxChar;
import cdeps;
import font : Face, Font, Shaped, isEmoji;
import screen : Attr, Cell, CursorShape, Mark, Screen, Underline;
import settings : Ligatures;
import std.math : PI, abs, sin;
import std.stdio : stderr;
import std.string : toUpper;
import width : charWidth;

// For each name in the list, the compiler declares a function pointer:
//     PFNGLCLEARPROC glClear;
private enum string[] glFunctions = [
    "glViewport", "glClearColor", "glClear", "glDrawArrays", "glEnable",
    "glBlendFuncSeparate", "glActiveTexture", "glCreateShader", "glShaderSource",
    "glCompileShader", "glGetShaderiv", "glGetShaderInfoLog", "glDeleteShader",
    "glCreateProgram", "glAttachShader", "glLinkProgram", "glGetProgramiv",
    "glUseProgram", "glGetUniformLocation",
    "glUniform2f", "glUniform1i", "glGenVertexArrays",
    "glBindVertexArray", "glGenBuffers", "glBindBuffer", "glBufferData",
    "glEnableVertexAttribArray", "glVertexAttribPointer", "glGenTextures",
    "glBindTexture", "glTexParameteri", "glTexImage2D", "glTexSubImage2D",
    "glPixelStorei",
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

// Runs once per vertex: converts pixels into OpenGL coordinates.
private immutable vertexSource = `#version 330 core
layout(location = 0) in vec2 position;
layout(location = 1) in vec2 uv;
layout(location = 2) in vec4 color;
layout(location = 3) in float colored;
uniform vec2 window;
out vec2 v_uv;
out vec4 v_color;
out float v_colored;
void main() {
    gl_Position = vec4(position.x / window.x * 2.0 - 1.0,
                       1.0 - position.y / window.y * 2.0, 0.0, 1.0);
    v_uv = uv;
    v_color = color;
    v_colored = colored;
} `;

// Runs once per pixel. Normal glyphs: the gray atlas says how much of the
// pixel is covered, and the color comes from the vertex. Color glyphs
// (emoji) bring their own colors from the second atlas.
private immutable fragmentSource = `#version 330 core
in vec2 v_uv;
in vec4 v_color;
in float v_colored;
uniform sampler2D atlas;
uniform sampler2D colorAtlas;
out vec4 color;
void main() {
    if (v_colored > 0.5)
    {
        vec4 t = texture(colorAtlas, v_uv);
        color = vec4(t.rgb, t.a * v_color.a);
    } else
        color = vec4(v_color.rgb, v_color.a * texture(atlas, v_uv).r);
} `;

private struct Vertex
{
    float[2] position;
    float[2] uv;
    float[4] color;
    float colored = 0;
}

private float[4] toRgba(uint color, float alpha = 1) pure nothrow @safe @nogc
{
    return [
        (color >> 16 & 255) / 255.0f, (color >> 8 & 255) / 255.0f, (color & 255) / 255.0f,
        alpha
    ];
}

/// Halfway between two colors: used for dim (faint) text.
private uint blend(uint a, uint b) pure nothrow @safe @nogc
{
    return ((a >> 16 & 255) + (b >> 16 & 255)) / 2 << 16 | (
        (a >> 8 & 255) + (b >> 8 & 255)) / 2 << 8 | ((a & 255) + (b & 255)) / 2;
}

/// Private Use Area: where Nerd Font icons live. They are often wider
/// than one cell, so they may spill into an empty neighbour. Powerline
/// separators (E0A0-E0D7) are the exception: they must fit one cell.
private bool isIcon(dchar c) pure nothrow @safe @nogc
{
    if (c >= 0xE0A0 && c <= 0xE0D7)
        return false;
    return (c >= 0xE000 && c <= 0xF8FF) || c >= 0xF0000;
}

enum padding = 6;
private enum atlasSize = 2048;
private enum colorAtlasSize = 1024;

private enum : uint
{
    solidKey = 0x20_0000, // fully covered: rectangles and lines
    curlyKey,
    dottedKey,
    dashedKey,
    clusterKey = 0x100_0000, // + cluster number: text with combining marks
}

struct Highlight
{
    ulong startId; // line ids (see Screen.idOf)
    int startCol;
    ulong endId;
    int endCol; // inclusive
    bool rectangular; // a block of columns instead of running text
    uint color;
    bool underlineOnly; // just underline it (hovered links)

    bool contains(ulong id, int col) const pure nothrow @safe @nogc
    {
        if (id < startId || id > endId)
            return false;
        if (rectangular)
        {
            const lo = startCol < endCol ? startCol : endCol;
            const hi = startCol < endCol ? endCol : startCol;
            return col >= lo && col <= hi;
        }
        if (id == startId && col < startCol)
            return false;
        if (id == endId && col > endCol)
            return false;
        return true;
    }
}

struct Label
{
    ulong id;
    int col;
    string text;
}

struct Overlay
{
    uint version_;
    int scroll; // lines scrolled back into the history
    Highlight[] highlights;
    string bar; // a text bar at the bottom (search), or null
    string preedit; // text being composed by an input method
    Label[] labels; // drawn over the text (hints)
    float dim = 0; // darken the whole window (0 = not at all)
    float opacity = 1; // background opacity (1 = solid)
}

/// Where the scrollbar is, in pixels. Shared with the mouse code.
struct ScrollbarGeometry
{
    bool visible;
    int x, width; // the column it occupies
    int trackTop, trackHeight;
    int thumbTop, thumbHeight;
}

ScrollbarGeometry scrollbar(const ref Screen s, int scroll, int widthPx, int heightPx) pure nothrow @safe @nogc
{
    ScrollbarGeometry g;
    const total = s.lineCount;
    if (s.historySize == 0 || scroll <= 0)
        return g;
    g.visible = true;
    g.width = padding - 2;
    g.x = widthPx - g.width - 1;
    g.trackTop = padding;
    g.trackHeight = heightPx - 2 * padding;
    g.thumbHeight = cast(int)(cast(long) g.trackHeight * s.rows / total);
    if (g.thumbHeight < 16)
        g.thumbHeight = 16;
    const topIndex = total - s.rows - scroll;
    g.thumbTop = g.trackTop + cast(int)(
        cast(long)(g.trackHeight - g.thumbHeight) * topIndex / (total - s.rows));
    return g;
}

private struct Glyph
{
    int slot = -1; // first slot in its atlas
    bool colored;
}

/// The cached vertices of one row on the screen.
private struct Row
{
    bool valid;
    ulong id; // the line shown when it was built
    Vertex[] backgrounds, glyphs, decorations;
}

struct Renderer
{
    Ligatures ligatures = Ligatures.notUnderCursor;
    private uint program, vao, vbo, atlas, colorAtlas;
    private int windowUniform;
    private Glyph[ulong] glyphCache;
    private Glyph[string] ligatureCache; // groups of shaped glyphs
    private int[] ligatureSlot; // per column of the row being built
    private int nextSlot, nextColorSlot;
    private bool atlasFull;
    private ubyte[] coverage, rgba;
    private Row[] rowCache;
    private uint overlayVersion = uint.max;
    private int lastCursorRow = -1;
    private Vertex[] frame, extras;

    /// How many columns and rows fit in a window.
    static void grid(int widthPx, int heightPx, const ref Font f, out int cols, out int rows)
    {
        cols = (widthPx - 2 * padding) / f.width;
        rows = (heightPx - 2 * padding) / f.height;
        if (cols < 1)
            cols = 1;
        if (rows < 1)
            rows = 1;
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
        glUseProgram(program);
        glUniform1i(glGetUniformLocation(program, "atlas"), 0); // unit 0
        glUniform1i(glGetUniformLocation(program, "colorAtlas"), 1); // unit 1

        // The VAO describes the layout of the vertices stored in the VBO.
        glGenVertexArrays(1, &vao);
        glBindVertexArray(vao);
        glGenBuffers(1, &vbo);
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        attribute(0, 2, Vertex.position.offsetof);
        attribute(1, 2, Vertex.uv.offsetof);
        attribute(2, 4, Vertex.color.offsetof);
        attribute(3, 1, Vertex.colored.offsetof);

        // Two atlases: gray glyphs (one byte per pixel) and color ones.
        glActiveTexture(GL_TEXTURE0);
        atlas = makeTexture(atlasSize, GL_R8, GL_RED);
        glActiveTexture(GL_TEXTURE1);
        colorAtlas = makeTexture(colorAtlasSize, GL_RGBA8, GL_RGBA);
        glActiveTexture(GL_TEXTURE0);

        // Blending: new color * alpha + what is already there * (1 - alpha).
        // The alpha channel itself adds up, so a see-through background
        // stays see-through where nothing is drawn over it.
        glEnable(GL_BLEND);
        glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
        return true;
    }

    private uint makeTexture(int size, int internal, int format)
    {
        uint texture;
        glGenTextures(1, &texture);
        glBindTexture(GL_TEXTURE_2D, texture);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
        glTexImage2D(GL_TEXTURE_2D, 0, internal, size, size, 0, format, GL_UNSIGNED_BYTE, null);
        return texture;
    }

    void clearGlyphs()
    {
        ligatureCache = null;
        glyphCache = null;
        nextSlot = nextColorSlot = 0;
        invalidate();
    }

    void invalidate()
    {
        foreach (ref row; rowCache)
            row.valid = false;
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
        glVertexAttribPointer(index, size, GL_FLOAT, GL_FALSE, Vertex.sizeof, cast(void*) offset);
    }

    private int allocate(ref int next, int size, int cells, const ref Font f)
    {
        const perRow = size / f.width;
        const capacity = perRow * (size / f.height);
        if (next % perRow + cells > perRow)
            next += perRow - next % perRow;
        if (next + cells > capacity)
        {
            atlasFull = true;
            return -1;
        }
        const slot = next;
        next += cells;
        return slot;
    }

    /// The glyph for `key`, drawn and uploaded the first time.
    private Glyph glyphFor(uint key, const(dchar)[] text, Face style, int cells, ref Font f)
    {
        const id = key | cast(ulong) style << 32 | cast(ulong) cells << 40;
        if (auto g = id in glyphCache)
            return *g;

        const w = f.width * cells, h = f.height;
        coverage.length = w * h;
        rgba.length = w * h * 4;
        Glyph g;
        if (key >= solidKey && key < clusterKey)
            drawSpecial(key, w, h, f);
        else
            g.colored = f.rasterize(text, style, cells, coverage, rgba);

        if (g.colored)
        {
            g.slot = allocate(nextColorSlot, colorAtlasSize, cells, f);
            if (g.slot < 0)
                return g;
            const perRow = colorAtlasSize / f.width;
            glActiveTexture(GL_TEXTURE1);
            glBindTexture(GL_TEXTURE_2D, colorAtlas);
            glTexSubImage2D(GL_TEXTURE_2D, 0, g.slot % perRow * f.width,
                g.slot / perRow * f.height, w, h, GL_RGBA, GL_UNSIGNED_BYTE, rgba.ptr);
            glActiveTexture(GL_TEXTURE0);
        }
        else
        {
            g.slot = allocate(nextSlot, atlasSize, cells, f);
            if (g.slot < 0)
                return g;
            const perRow = atlasSize / f.width;
            glBindTexture(GL_TEXTURE_2D, atlas);
            glTexSubImage2D(GL_TEXTURE_2D, 0, g.slot % perRow * f.width,
                g.slot / perRow * f.height, w, h, GL_RED, GL_UNSIGNED_BYTE, coverage.ptr);
        }
        glyphCache[id] = g;
        return g;
    }

    /// Bitmaps drawn by code: a solid patch and the fancy underlines.
    private void drawSpecial(uint key, int w, int h, const ref Font f)
    {
        coverage[] = 0;
        const t = f.lineThickness;
        const y0 = f.underlineY;

        void dot(int px, int py, ubyte value = 255)
        {
            if (px >= 0 && px < w && py >= 0 && py < h && coverage[py * w + px] < value)
                coverage[py * w + px] = value;
        }

        switch (key)
        {
        case solidKey:
            coverage[] = 255;
            break;

        case curlyKey:
            {
                const amplitude = t + 1.0;
                const mid = y0 - amplitude / 2 + t / 2.0;
                foreach (px; 0 .. w)
                {
                    const yc = mid + amplitude * sin(2 * PI * (px + 0.5) / w);
                    foreach (py; 0 .. h)
                    {
                        const d = abs(py + 0.5 - yc) - (t - 1) / 2.0;
                        if (d < 1)
                            dot(px, py, cast(ubyte)(255 * (d <= 0 ? 1 : 1 - d)));
                    }
                }
                break;
            }

        case dottedKey: // dots as wide as the line
            foreach (px; 0 .. w)
                if (px / t % 2 == 0)
                    foreach (py; y0 .. y0 + t)
                        dot(px, py);
            break;

        case dashedKey: // two dashes per cell
            foreach (px; 0 .. w)
                if (px * 4 / w % 2 == 0)
                    foreach (py; y0 .. y0 + t)
                        dot(px, py);
            break;

        default:
            break;
        }
    }

    private void quad(ref Vertex[] list, float x, float y, float w, float h, Glyph g,
        int cells, uint color, const ref Font f, bool stretch, float alpha = 1)
    {
        if (g.slot < 0)
            return;
        const size = g.colored ? colorAtlasSize : atlasSize;
        const perRow = size / f.width;
        float u0 = g.slot % perRow * f.width, v0 = g.slot / perRow * f.height;
        float u1 = u0 + cells * f.width, v1 = v0 + f.height;
        if (stretch)
        {
            // A solid patch: sample its middle, whatever the size drawn.
            u0 = u1 = u0 + f.width / 2.0f;
            v0 = v1 = v0 + f.height / 2.0f;
        }
        const s = 1.0f / size;
        const c = toRgba(color, alpha);
        const k = g.colored ? 1.0f : 0.0f;
        list ~= [
            Vertex([x, y], [u0 * s, v0 * s], c, k),
            Vertex([x + w, y], [u1 * s, v0 * s], c, k),
            Vertex([x, y + h], [u0 * s, v1 * s], c, k),
            Vertex([x + w, y], [u1 * s, v0 * s], c, k),
            Vertex([x + w, y + h], [u1 * s, v1 * s], c, k),
            Vertex([x, y + h], [u0 * s, v1 * s], c, k),
        ];
    }

    /// A filled rectangle in pixels.
    private void rect(ref Vertex[] list, float x, float y, float w, float h,
        uint color, ref Font f, float alpha = 1)
    {
        quad(list, x, y, w, h, glyphFor(solidKey, null, Face.regular, 1, f), 1,
            color, f, true, alpha);
    }

    /// One character (or cluster) in a cell.
    private void glyphAt(ref Vertex[] list, float px, float py, dchar ch,
        const(dchar)[] text, uint key, Face style, int cells, uint color, ref Font f)
    {
        dchar[1] single = [ch];
        const g = glyphFor(key, text.length ? text : single[], style, cells, f);
        quad(list, px, py, f.width * cells, f.height, g, cells, color, f, false);
    }

    void draw(ref Screen s, ref Font f, int widthPx, int heightPx, bool focused, const ref Overlay o)
    {
        atlasFull = false;
        build(s, f, widthPx, heightPx, focused, o);
        if (atlasFull)
        {
            clearGlyphs();
            atlasFull = false;
            build(s, f, widthPx, heightPx, focused, o);
        }
        s.clearDirty();

        const clear = s.reverseVideo ? s.defaultFg : s.defaultBg;
        const c = toRgba(clear);
        glViewport(0, 0, widthPx, heightPx);
        glClearColor(c[0] * o.opacity, c[1] * o.opacity, c[2] * o.opacity, o.opacity);
        glClear(GL_COLOR_BUFFER_BIT);

        frame.length = 0;
        frame.assumeSafeAppend();
        foreach (ref row; rowCache)
            frame ~= row.backgrounds;
        foreach (ref row; rowCache)
            frame ~= row.glyphs;
        foreach (ref row; rowCache)
            frame ~= row.decorations;
        frame ~= extras;

        glUseProgram(program);
        glUniform2f(windowUniform, widthPx, heightPx);
        glBindVertexArray(vao);
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, colorAtlas);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, atlas);
        glBufferData(GL_ARRAY_BUFFER, frame.length * Vertex.sizeof, frame.ptr, GL_STREAM_DRAW);
        glDrawArrays(GL_TRIANGLES, 0, cast(int) frame.length);
    }

    private void build(ref Screen s, ref Font f, int widthPx, int heightPx,
        bool focused, const ref Overlay o)
    {
        if (rowCache.length != s.rows || s.allDirty || o.version_ != overlayVersion)
        {
            rowCache.length = s.rows;
            invalidate();
            overlayVersion = o.version_;
        }

        const total = s.lineCount;
        const scroll = o.scroll;
        const topIndex = total - s.rows - scroll;
        const cursorRow = scroll == 0 && s.cursorVisible ? s.y : -1;

        // The cursor's old and new rows must be rebuilt.
        if (lastCursorRow >= 0 && lastCursorRow < s.rows)
            rowCache[lastCursorRow].valid = false;
        if (cursorRow >= 0)
            rowCache[cursorRow].valid = false;
        lastCursorRow = cursorRow;

        foreach (r; 0 .. s.rows)
        {
            const index = topIndex + r;
            const id = s.idOf(index);
            // Rows of the live screen can change; history rows cannot.
            const gridRow = cast(long) index - cast(long) s.historySize;
            auto row = &rowCache[r];
            if (row.valid && row.id == id && !(gridRow >= 0 && s.dirty[cast(size_t) gridRow]))
                continue;
            buildRow(*row, s, f, r, index, id, r == cursorRow, focused, o);
            row.id = id;
            row.valid = true;
        }

        extras.length = 0;
        extras.assumeSafeAppend();
        if (cursorRow >= 0)
            drawCursor(s, f, padding + s.x * f.width, padding + cursorRow * f.height, focused);
        drawPreedit(s, f, cursorRow, o);
        foreach (ref l; o.labels)
        {
            const index = s.indexOf(l.id);
            const r = index - cast(long) topIndex;
            if (index >= 0 && r >= 0 && r < s.rows)
                drawText(s, f, l.text, l.col, cast(int) r, s.defaultBg, s.palette[3], false);
        }
        drawBar(s, f, o);
        const sb = scrollbar(s, scroll, widthPx, heightPx);
        if (sb.visible)
        {
            rect(extras, sb.x, sb.trackTop, sb.width, sb.trackHeight, s.defaultFg, f, 0.15f);
            rect(extras, sb.x, sb.thumbTop, sb.width, sb.thumbHeight, s.defaultFg, f, 0.6f);
        }
        if (o.dim > 0)
            rect(extras, 0, 0, widthPx, heightPx, 0x000000, f, o.dim);
    }

    private void buildRow(ref Row row, const ref Screen s, ref Font f, int r,
        size_t index, ulong id, bool cursorHere, bool focused, const ref Overlay o)
    {
        row.backgrounds.length = 0;
        row.glyphs.length = 0;
        row.decorations.length = 0;
        // Reuse the memory of the previous build instead of allocating.
        row.backgrounds.assumeSafeAppend();
        row.glyphs.assumeSafeAppend();
        row.decorations.assumeSafeAppend();

        // Only the highlights that touch this line matter here.
        const(Highlight)[] here;
        foreach (ref h; o.highlights)
            if (id >= h.startId && id <= h.endId)
                here ~= h;

        const clear = s.reverseVideo ? s.defaultFg : s.defaultBg;
        const w = f.width, h = f.height, t = f.lineThickness;
        const py = padding + r * h;
        findLigatures(s, f, index, cursorHere ? s.x : -1);

        // A prompt line gets a small bar in the left margin: green when
        // its command succeeded, red when it failed, gray while unknown.
        const line = &s.lineAt(index);
        if (line.mark == Mark.prompt)
        {
            const color = line.status == 0 ? s.palette[2] : line.status > 0
                ? s.palette[1] : s.palette[8];
            rect(row.backgrounds, 1, py, padding / 2, h, color, f);
        }

        foreach (x; 0 .. s.cols)
        {
            const c = s.cellAt(index, x);
            const px = padding + x * w;

            // 1. Colors, after inverse, reverse video and dim.
            uint fg = s.resolve(c.fg, true);
            uint bg = s.resolve(c.bg, false);
            if (c.has(Attr.inverse) != s.reverseVideo)
            {
                const tmp = fg;
                fg = bg;
                bg = tmp;
            }
            if (c.has(Attr.dim))
                fg = blend(fg, bg);

            bool underlineHighlight;
            foreach (ref hl; here)
                if (hl.contains(id, x))
                {
                    if (hl.underlineOnly)
                        underlineHighlight = true;
                    else
                        bg = hl.color;
                }

            if (cursorHere && x == s.x && focused && s.cursorShape == CursorShape.block)
            {
                fg = bg; // text in the cursor's hole
                bg = s.cursorColor;
            }

            // 2. Background, only where it differs from the window's.
            if (bg != clear)
                rect(row.backgrounds, px, py, w, h, bg, f);

            // 3. The character itself. The right half of a wide
            //    character is drawn by its left half.
            if (c.has(Attr.wideTail))
                continue;
            const text = s.textOf(c);
            if ((c.ch != ' ' || text.length) && !c.has(Attr.invisible))
            {
                const style = cast(Face)((c.has(Attr.bold) ? 1 : 0) + (c.has(Attr.italic) ? 2 : 0));
                int cells = c.has(Attr.wide) ? 2 : 1;
                if (isIcon(c.ch) && x + 1 < s.cols && s.cellAt(index, x + 1)
                    .ch == ' ' && !s.cellAt(index, x + 1).has(Attr.wideTail))
                    cells = 2;
                const key = c.cluster ? clusterKey + c.cluster : c.ch;
                if (ligatureSlot[x] >= 0) // one slice of a ligature
                    quad(row.glyphs, px, py, w, h, Glyph(ligatureSlot[x]), 1, fg, f, false);
                else
                    glyphAt(row.glyphs, px, py, c.ch, text, key, style, cells, fg, f);
            }
            
            // 4. Lines: underline, strikethrough, overline.
            const cw = c.has(Attr.wide) ? 2 * w : w;
            const ul = c.underlineColor.isDefault ? fg : s.resolve(c.underlineColor, true);
            Underline style = c.underline;
            if (underlineHighlight && style == Underline.none)
                style = Underline.single;
            final switch (style)
            {
            case Underline.none:
                break;
            case Underline.single:
                rect(row.decorations, px, py + f.underlineY, cw, t, ul, f);
                break;
            case Underline.double_:
                rect(row.decorations, px, py + f.underlineY, cw, t, ul, f);
                rect(row.decorations, px, py + f.underlineY - 2 * t, cw, t, ul, f);
                break;
            case Underline.curly:
                decoration(row.decorations, curlyKey, px, py, c, ul, f);
                break;
            case Underline.dotted:
                decoration(row.decorations, dottedKey, px, py, c, ul, f);
                break;
            case Underline.dashed:
                decoration(row.decorations, dashedKey, px, py, c, ul, f);
                break;
            }
            if (c.has(Attr.strike))
                rect(row.decorations, px, py + h / 2, cw, t, fg, f);
            if (c.has(Attr.overline))
                rect(row.decorations, px, py, cw, t, fg, f);
        }
    }

    private static Face styleOf(const ref Cell c) pure nothrow @safe @nogc
    {
        return cast(Face)((c.has(Attr.bold) ? 1 : 0) + (c.has(Attr.italic) ? 2 : 0));
    }

    /// Whether the cell can be part of a shaped run.
    private static bool shapeable(const ref Cell c, ref Font f, Face style)
    {
        if (c.has(Attr.wide) || c.has(Attr.wideTail) || c.has(Attr.invisible) || c.cluster)
            return false;
        const ch = c.ch;
        if (ch <= ' ' || isBoxChar(ch) || isIcon(ch) || isEmoji(ch))
            return false;
        return f.nominalGlyph(ch, style) != 0;
    }

    private void findLigatures(const ref Screen s, ref Font f, size_t index, int cursorCol)
    {
        ligatureSlot.length = s.cols;
        ligatureSlot[] = -1;
        if (ligatures == Ligatures.never)
            return;
        int x = 0;
        while (x < s.cols)
        {
            const c = s.cellAt(index, x);
            const style = styleOf(c);
            if (!shapeable(c, f, style))
            {
                x++;
                continue;
            }
            int end = x + 1;
            while (end < s.cols)
            {
                const n = s.cellAt(index, end);
                if (styleOf(n) != style || !shapeable(n, f, style))
                    break;
                end++;
            }
            // Under the cursor the characters are shown as typed.
            const atCursor = cursorCol >= x && cursorCol < end;
            if (end - x >= 2 && !(atCursor && ligatures == Ligatures.notUnderCursor))
                shapeRun(s, f, index, x, end, style);
            x = end;
        }
    }

    private void shapeRun(const ref Screen s, ref Font f, size_t index, int from, int to,
        Face style)
    {
        const n = to - from;
        auto text = new dchar[n];
        foreach (i; 0 .. n)
            text[i] = s.cellAt(index, from + i).ch;
        const glyphs = f.shape(text, style);

        // A character changed when no glyph has it as its cluster (it was
        // merged into another one) or when its glyph is not its usual one.
        auto changed = new bool[n];
        changed[] = true;
        foreach (ref g; glyphs)
            if (g.cluster < n && g.glyph == f.nominalGlyph(text[g.cluster], style))
                changed[g.cluster] = false;
        foreach (ref g; glyphs) // a cluster with extra glyphs
            if (g.cluster < n && g.glyph != f.nominalGlyph(text[g.cluster], style))
                changed[g.cluster] = true;

        int a = 0;
        while (a < n)
        {
            if (!changed[a])
            {
                a++;
                continue;
            }
            int b = a + 1;
            while (b < n && changed[b])
                b++;
            const slot = ligatureGroup(f, glyphs, a, b, style);
            if (slot >= 0)
                foreach (k; a .. b)
                    ligatureSlot[from + k] = slot + (k - a);
            a = b;
        }
    }
    /// The atlas slot of the group of characters a..b (b exclusive),
    /// drawn the first time it is seen.
    private int ligatureGroup(ref Font f, const(Shaped)[] all, int a, int b, Face style)
    {
        const(Shaped)[] part;
        foreach (ref g; all)
            if (g.cluster >= a && g.cluster < b)
                part ~= g;
        if (part.length == 0)
            return -1;
        const origin = part[0].pen;
        const cells = b - a;

        // The key: style, size and each glyph with its place in the group.
        char[] key;
        key ~= cast(char)('0' + style);
        key ~= cast(char)('0' + cells);
        foreach (ref g; part)
        {
            import std.conv : to;

            key ~= g.glyph.to!string ~ "@" ~ (g.x - origin).to!string ~ "," ~ g.y.to!string ~ ";";
        }
        if (auto known = key in ligatureCache)
            return known.slot;

        coverage.length = f.width * cells * f.height;
        f.rasterizeShaped(part, origin, style, cells, coverage);
        Glyph g;
        g.slot = allocate(nextSlot, atlasSize, cells, f);
        if (g.slot < 0)
            return -1;
        const perRow = atlasSize / f.width;
        glBindTexture(GL_TEXTURE_2D, atlas);
        glTexSubImage2D(GL_TEXTURE_2D, 0, g.slot % perRow * f.width,
            g.slot / perRow * f.height, f.width * cells, f.height,
            GL_RED, GL_UNSIGNED_BYTE, coverage.ptr);
        ligatureCache[key.idup] = g;
        return g.slot;
    }

    /// Underlines drawn as a cell-sized pattern, repeated for wide cells.
    private void decoration(ref Vertex[] list, uint key, int px, int py,
        const ref Cell c, uint color, ref Font f)
    {
        const g = glyphFor(key, null, Face.regular, 1, f);
        quad(list, px, py, f.width, f.height, g, 1, color, f, false);
        if (c.has(Attr.wide))
            quad(list, px + f.width, py, f.width, f.height, g, 1, color, f, false);
    }

    private void drawCursor(const ref Screen s, ref Font f, int px, int py, bool focused)
    {
        const w = s.cell(s.x, s.y).has(Attr.wide) ? 2 * f.width : f.width;
        const h = f.height;
        const t = f.lineThickness < 2 ? 2 : f.lineThickness;
        const color = s.cursorColor;
        if (!focused)
        {
            // Without focus: an empty box, whatever the shape.
            rect(extras, px, py, w, 1, color, f);
            rect(extras, px, py + h - 1, w, 1, color, f);
            rect(extras, px, py, 1, h, color, f);
            rect(extras, px + w - 1, py, 1, h, color, f);
        }
        else if (s.cursorShape == CursorShape.underline)
            rect(extras, px, py + h - t, w, t, color, f);
        else if (s.cursorShape == CursorShape.bar)
            rect(extras, px, py, t, h, color, f);
    }

    /// Text from an input method that is not final yet, at the cursor.
    private void drawPreedit(const ref Screen s, ref Font f, int cursorRow, const ref Overlay o)
    {
        if (o.preedit.length == 0 || cursorRow < 0)
            return;
        drawText(s, f, o.preedit, s.x, cursorRow, s.defaultBg, s.defaultFg, true);
    }

    /// The bar at the bottom, used by the search.
    private void drawBar(const ref Screen s, ref Font f, const ref Overlay o)
    {
        if (o.bar is null)
            return;
        const row = s.rows - 1;
        rect(extras, padding, padding + row * f.height, s.cols * f.width,
            f.height, s.palette[4], f);
        drawText(s, f, o.bar, 0, row, s.defaultBg, s.palette[4], false);
    }

    /// Plain text over the terminal, one cell per character.
    private void drawText(const ref Screen s, ref Font f, string text, int col,
        int row, uint fg, uint bg, bool underline)
    {
        const py = padding + row * f.height;
        foreach (dchar ch; text)
        {
            const cells = charWidth(ch) == 2 ? 2 : 1;
            if (col + cells > s.cols)
                break;
            const px = padding + col * f.width;
            rect(extras, px, py, cells * f.width, f.height, bg, f);
            glyphAt(extras, px, py, ch, null, ch, Face.regular, cells, fg, f);
            if (underline)
                rect(extras, px, py + f.underlineY, cells * f.width, f.lineThickness, fg, f);
            col += cells;
        }
    }
}
