/// Finds monospace fonts and turns characters into pixels.
module font;

import boxdraw : drawBoxChar;
import cdeps;
import std.string : fromStringz, toStringz;
import width : charWidth;

bool isEmoji(dchar c) pure nothrow @safe @nogc
{
    if (c >= 0x1F000 && c <= 0x1FAFF)
        return true;
    return c >= 0x2300 && c <= 0x2BFF && charWidth(c) == 2;
}

/// In fontconfig's text patterns '-' starts a size and ':' and ','
/// separate fields, so a family such as "M+ 1m-Bold" needs escapes
private string escapeFamily(string family) pure @safe
{
    string s;
    foreach (char c; family)
    {
        if (c == '-' || c == ':' || c == ',' || c == '\\')
            s ~= '\\';
        s ~= c;
    }
    return s;
}

/// One glyph of a shaped run: which glyph, which character it came from
/// and where it goes, in 1/64 pixel from the start of the run.
struct Shaped
{
    uint glyph;
    uint cluster; // index of its (first) character in the run
    int x, y;
    int pen; // x without the glyph's own offset
}

/// The four styles a terminal needs.
enum Face : ubyte
{
    regular,
    bold,
    italic,
    boldItalic
}

struct Font
{
    int width; // size of one cell, in pixels
    int height;
    int underlineY; // where underlines go, from the top of the cell
    int lineThickness; // thickness of underlines and other lines

    private int baseline; // distance from the top to the baseline
    private int pixels; // the size asked for
    private FT_Library library;
    private FT_Face[4] faces;
    private bool[4] fakeBold, fakeItalic; // style missing: imitate it

    // Fallback fonts, for characters the main font does not have.
    private FcFontSet* fallbackSet; // candidates, best first
    private FT_Face[] fallbackFaces; // opened only when needed
    private int[dchar] fallbackFor; // character -> candidate (-1: none)
    private int[dchar] colorFallbackFor;

    private hb_font_t*[FT_Face] shapers;
    private hb_buffer_t* buffer;

    bool load(int sizeInPixels, string family = "monospace")
    {
        pixels = sizeInPixels;
        if (!FcInit() || FT_Init_FreeType(&library) != 0)
            return false;

        // fontconfig picks a for for each style
        static immutable styles = [
            "", ":weight=bold", ":slant=italic", ":weight=bold:slant=italic",
        ];
        const name = escapeFamily(family) ~ ":spacing=mono";
        string[4] ids; // file and index, to spot repeated fonts
        foreach (i, style; styles)
        {
            auto match = tatty_fc_match((name ~ style).toStringz);
            if (match is null)
                return false;
            scope (exit)
                FcPatternDestroy(match);
            faces[i] = open(match);
            if (faces[i] is null)
                return false;
            ids[i] = tatty_fc_file(match).fromStringz.idup ~ "#" ~ cast(char)(
                '0' + tatty_fc_index(match));
        }

        // When a style has no font of its own, fontconfig returns the
        // regular one; FreeType can then imitate bold and italic.
        fakeBold[Face.bold] = ids[Face.bold] == ids[Face.regular];
        fakeItalic[Face.italic] = ids[Face.italic] == ids[Face.regular];
        fakeBold[Face.boldItalic] = ids[Face.boldItalic] == ids[Face.italic];
        fakeItalic[Face.boldItalic] = ids[Face.boldItalic] == ids[Face.bold];

        fallbackSet = tatty_fc_sort(name.toStringz);
        if (fallbackSet !is null)
            fallbackFaces = new FT_Face[fallbackSet.nfont];

        buffer = hb_buffer_create();
        // FreeType uses units of 1/64 pixel; ">> 6" divides by 64.
        auto regular = faces[Face.regular];
        const m = regular.size.metrics;
        baseline = cast(int)((m.ascender + 63) >> 6);
        height = cast(int)((m.height + 63) >> 6);

        if (FT_Load_Char(regular, 'M', FONT_DEFAULT) != 0)
            return false;
        width = cast(int)(regular.glyph.advance.x >> 6);

        // Underline position and thickness come in font units.
        const scale = m.y_scale / 65_536.0;
        lineThickness = cast(int)(regular.underline_thickness * scale / 64 + 0.5);
        if (lineThickness < 1)
            lineThickness = 1;
        underlineY = baseline - cast(int)(regular.underline_position * scale / 64);
        if (underlineY + lineThickness > height)
            underlineY = height - lineThickness;

        return width > 0 && height > 0;
    }

    private FT_Face open(FcPattern* pattern)
    {
        FT_Face face;
        if (FT_New_Face(library, tatty_fc_file(pattern), tatty_fc_index(pattern), &face) != 0)
            return null;
        if (face.face_flags & FONT_IS_SCALABLE)
        {
            if (FT_Set_Pixel_Sizes(face, 0, pixels) == 0)
                return face;
        }
        else if (face.num_fixed_sizes > 0)
        {
            // Bitmap fonts (most color emoji fonts) come in fixed sizes:
            // take the smallest one that is big enough; it is scaled
            // down later. Without one, the biggest.
            int best = 0;
            foreach (i; 0 .. face.num_fixed_sizes)
            {
                const h = face.available_sizes[i].height;
                const bestH = face.available_sizes[best].height;
                if ((h >= pixels && (bestH < pixels || h < bestH)) || (bestH < pixels && h > bestH))
                    best = i;
            }
            if (FT_Select_Size(face, best) == 0)
                return face;
        }
        FT_Done_Face(face);
        return null;
    }

    /// The fallback font that has `ch`, or null. The answer is remembered,
    /// so each character is searched for only once.
    private FT_Face fallback(dchar ch, bool color)
    {
        auto memory = color ? &colorFallbackFor : &fallbackFor;
        if (auto known = ch in *memory)
            return *known < 0 ? null : fallbackFaces[*known];

        int found = -1;
        foreach (round; color ? [true, false] : [false])
        {
            foreach (i; 0 .. fallbackSet is null ? 0 : fallbackSet.nfont)
            {
                auto pattern = fallbackSet.fonts[i];
                if (round && !tatty_fc_is_color(pattern))
                    continue;
                if (!tatty_fc_has_char(pattern, ch))
                    continue;
                if (fallbackFaces[i] is null)
                    fallbackFaces[i] = open(pattern);
                if (fallbackFaces[i]!is null)
                {
                    found = i;
                    break;
                }
            }
            if (found >= 0)
                break;
        }
        (*memory)[ch] = found;
        return found < 0 ? null : fallbackFaces[found];
    }

    private hb_font_t* shaper(FT_Face face)
    {
        if (auto s = face in shapers)
            return *s;
        auto s = hb_ft_font_create_referenced(face);
        shapers[face] = s;
        return s;
    }

    /// The glyph the main font uses for ch on it own
    uint nominalGlyph(dchar ch, Face style)
    {
        return FT_Get_Char_Index(faces[style], ch);
    }

    /// Shapes a run of characters with the main font, as a whole, so the
    /// font can join or replace them: ligatures such as -> or != and
    /// contextual alternates. Only for characters the font has.
    Shaped[] shape(const(dchar)[] text, Face style)
    {
        hb_buffer_clear_contents(buffer);
        hb_buffer_add_utf32(buffer, cast(const(uint)*) text.ptr, cast(int) text.length,
            0, cast(int) text.length);
        hb_buffer_guess_segment_properties(buffer);
        hb_shape(shaper(faces[style]), buffer, null, 0);
        uint count;
        auto infos = hb_buffer_get_glyph_infos(buffer, &count);
        auto positions = hb_buffer_get_glyph_positions(buffer, &count);
        auto result = new Shaped[count];
        int pen = 0;
        foreach (i; 0 .. count)
        {
            result[i] = Shaped(infos[i].codepoint, infos[i].cluster,
                pen + positions[i].x_offset, positions[i].y_offset, pen);
            pen += positions[i].x_advance;
        }
        return result;
    }

    /// Draws shaped glyphs into a bitmap `cells` cells wide; `originX`
    /// (1/64 pixel) is where the bitmap starts in the run.
    void rasterizeShaped(const(Shaped)[] glyphs, int originX, Face style, int cells,
        ubyte[] coverage)
    {
        coverage[] = 0;
        auto face = faces[style];
        foreach (ref g; glyphs)
        {
            if (FT_Load_Glyph(face, g.glyph, FONT_DEFAULT) != 0)
                continue;
            if (fakeBold[style])
                FT_GlyphSlot_Embolden(face.glyph);
            if (fakeItalic[style])
                FT_GlyphSlot_Oblique(face.glyph);
            if (FT_Render_Glyph(face.glyph, FT_RENDER_MODE_NORMAL) != 0)
                continue;
            drawGray(face.glyph, 1, (g.x - originX) >> 6, g.y >> 6, coverage, cells);
        }
    }

    /// Draws `text` (a character, maybe followed by combining marks) into
    /// a bitmap `cells` cells wide and one cell tall. Gray glyphs go into
    /// `coverage` (one byte per pixel: 0 is empty, 255 is full). Returns
    /// true when the glyph has colors of its own (an emoji); it then goes
    /// into `color` instead, as RGBA (four bytes per pixel).
    bool rasterize(const(dchar)[] text, Face style, int cells, ubyte[] coverage, ubyte[] color)
    {
        coverage[] = 0;
        if (text.length == 0)
            return false;

        // Lines, blocks and Powerline arrows are drawn by code.
        if (text.length == 1 && cells == 1 && drawBoxChar(text[0], coverage, width,
                height, lineThickness))
            return false;

        // Emoji want a color font; U+FE0F asks for the emoji look of the
        // character before it.
        bool wantColor = isEmoji(text[0]);
        foreach (ch; text)
            if (ch == 0xFE0F)
                wantColor = true;

        // Chose the font by the first character
        auto face = faces[style];
        bool bold = fakeBold[style], italic = fakeItalic[style];
        if (wantColor || FT_Get_Char_Index(face, text[0]) == 0)
        {
            if (auto other = fallback(text[0], wantColor))
            {
                face = other;
                bold = style == Face.bold || style == Face.boldItalic;
                italic = style == Face.italic || style == Face.boldItalic;
            }
        }
        const colorFont = (face.face_flags & FONT_HAS_COLOR) != 0;

        hb_buffer_clear_contents(buffer);
        hb_buffer_add_utf32(buffer, cast(const(uint)*) text.ptr,
            cast(int) text.length, 0, cast(int) text.length);
        hb_buffer_guess_segment_properties(buffer);
        hb_shape(shaper(face), buffer, null, 0);
        uint count;
        auto infos = hb_buffer_get_glyph_infos(buffer, &count);
        auto positions = hb_buffer_get_glyph_positions(buffer, &count);

        const int flags = colorFont ? FONT_DEFAULT | FONT_COLOR : FONT_DEFAULT;
        bool colored = false;
        int pen = 0;
        foreach (i; 0 .. count)
        {
            if (FT_Load_Glyph(face, infos[i].codepoint, flags) != 0)
                continue;
            auto glyph = face.glyph;
            if (!colorFont)
            {
                if (bold)
                    FT_GlyphSlot_Embolden(glyph);
                if (italic)
                    FT_GlyphSlot_Oblique(glyph);
            }
            if (FT_Render_Glyph(glyph, FT_RENDER_MODE_NORMAL) != 0)
                continue;

            const dx = (pen + positions[i].x_offset) >> 6;
            const dy = positions[i].y_offset >> 6;
            if (glyph.bitmap.pixel_mode == FT_PIXEL_MODE_BGRA)
            {
                drawColor(glyph, cells, color);
                colored = true;
            }
            else
                drawGray(glyph, cells, dx, dy, coverage);
            pen += positions[i].x_advance;
        }
        return colored;
    }

    private void drawGray(FT_GlyphSlot glyph, int cells, int dx, int dy, ubyte[] target, int bitmapCells = 0)
    {
        const w = width * (bitmapCells ? bitmapCells : cells);
        const bmp = &glyph.bitmap;
        int left = glyph.bitmap_left + dx;
        if (cells > 1 && bmp.width < w && left + cast(int) bmp.width > w)
            left = (w - cast(int) bmp.width) / 2;
        foreach (int r; 0 .. cast(int) bmp.rows)
        {
            const py = baseline - glyph.bitmap_top - dy + r;
            if (py < 0 || py >= height)
                continue; // clip what falls outside

            foreach (int c; 0 .. cast(int) bmp.width)
            {
                const px = left + c;
                const v = bmp.buffer[r * bmp.pitch + c];
                // Keep the strongest value where marks overlap the letter.
                if (px >= 0 && px < w && target[py * w + px] < v)
                    target[py * w + px] = v;
            }
        }
    }

    /// Fits a color glyph (usually much bigger than a cell) into the
    /// cells, keeping its proportions, by averaging blocks of pixels.
    private void drawColor(FT_GlyphSlot glyph, int cells, ubyte[] target)
    {
        target[] = 0;
        const w = width * cells, h = height;
        const bmp = &glyph.bitmap;
        const bw = cast(int) bmp.width, bh = cast(int) bmp.rows;
        if (bw == 0 || bh == 0)
            return;
        const scale = (cast(float) w / bw < cast(float) h / bh) ? cast(float) w / bw : cast(
            float) h / bh;
        const ow = cast(int)(bw * scale), oh = cast(int)(bh * scale);
        const ox = (w - ow) / 2, oy = (h - oh) / 2;

        foreach (y; 0 .. oh)
            foreach (x; 0 .. ow)
            {
                // The source pixels that fall into this target pixel.
                const sx0 = cast(int)(x / scale), sx1 = cast(int)((x + 1) / scale);
                const sy0 = cast(int)(y / scale), sy1 = cast(int)((y + 1) / scale);
                uint b, g, r, a, n;
                foreach (sy; sy0 .. (sy1 > sy0 ? sy1 : sy0 + 1))
                    foreach (sx; sx0 .. (sx1 > sx0 ? sx1 : sx0 + 1))
                    {
                        if (sx >= bw || sy >= bh)
                            continue;
                        const p = bmp.buffer + sy * bmp.pitch + sx * 4;
                        b += p[0];
                        g += p[1];
                        r += p[2];
                        a += p[3];
                        n++;
                    }
                if (n == 0 || a == 0)
                    continue;
                const t = ((oy + y) * w + ox + x) * 4;
                target[t + 0] = cast(ubyte)(r * 255 / a);
                target[t + 1] = cast(ubyte)(g * 255 / a);
                target[t + 2] = cast(ubyte)(b * 255 / a);
                target[t + 3] = cast(ubyte)(a / n);
            }
    }

    void unload()
    {
        foreach (s; shapers)
            hb_font_destroy(s);
        shapers = null;
        if (buffer !is null)
            hb_buffer_destroy(buffer);
        buffer = null;
        foreach (ref face; faces)
        {
            if (face !is null)
                FT_Done_Face(face);
            face = null;
        }
        foreach (ref face; fallbackFaces)
        {
            if (face !is null)
                FT_Done_Face(face);
            face = null;
        }
        fallbackFaces = null;
        fallbackFor = null;
        colorFallbackFor = null;
        if (fallbackSet !is null)
            FcFontSetDestroy(fallbackSet);
        fallbackSet = null;
        if (library !is null)
            FT_Done_FreeType(library);
        library = null;
    }
}
