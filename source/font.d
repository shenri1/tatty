/// Finds monospace fonts and turns characters into pixels.
module font;

import boxdraw : drawBoxChar;
import cdeps;
import std.string : fromStringz, toStringz;

/// The four styles a terminal needs.
enum Face : ubyte { regular, bold, italic, boldItalic }

struct Font {
    int width;              // size of one cell, in pixels
    int height;
    int underlineY;         // where underlines go, from the top of the cell
    int lineThickness;      // thickness of underlines and other lines

    private int baseline;   // distance from the top to the baseline
    private int pixels;     // the size asked for
    private FT_Library library;
    private FT_Face[4] faces;
    private bool[4] fakeBold, fakeItalic;   // style missing: imitate it

    // Fallback fonts, for characters the main font does not have.
    private FcFontSet* fallbackSet;         // candidates, best first
    private FT_Face[] fallbackFaces;        // opened only when needed
    private int[dchar] fallbackFor;         // character -> candidate (-1: none)

    bool load(int sizeInPixels) {
        pixels = sizeInPixels;
        if (!FcInit() || FT_Init_FreeType(&library) != 0)
            return false;

        // fontconfig picks the system's monospace font for each style.
        static immutable patterns = [
            "monospace", "monospace:weight=bold",
            "monospace:slant=italic", "monospace:weight=bold:slant=italic",
        ];
        string[4] ids;      // file and index, to spot repeated fonts
        foreach (i, pattern; patterns) {
            auto match = tatty_fc_match(pattern.toStringz);
            if (match is null)
                return false;
            scope (exit) FcPatternDestroy(match);
            faces[i] = open(match);
            if (faces[i] is null)
                return false;
            ids[i] = tatty_fc_file(match).fromStringz.idup ~ "#"
                   ~ cast(char)('0' + tatty_fc_index(match));
        }

        // When a style has no font of its own, fontconfig returns the
        // regular one; FreeType can then imitate bold and italic.
        fakeBold[Face.bold] = ids[Face.bold] == ids[Face.regular];
        fakeItalic[Face.italic] = ids[Face.italic] == ids[Face.regular];
        fakeBold[Face.boldItalic] = ids[Face.boldItalic] == ids[Face.italic];
        fakeItalic[Face.boldItalic] = ids[Face.boldItalic] == ids[Face.bold];

        fallbackSet = tatty_fc_sort("monospace");
        if (fallbackSet !is null)
            fallbackFaces = new FT_Face[fallbackSet.nfont];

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

    private FT_Face open(FcPattern* pattern) {
        FT_Face face;
        if (FT_New_Face(library, tatty_fc_file(pattern), tatty_fc_index(pattern), &face) != 0)
            return null;
        if (FT_Set_Pixel_Sizes(face, 0, pixels) != 0) {
            FT_Done_Face(face);
            return null;
        }
        return face;
    }

    /// The fallback font that has `ch`, or null. The answer is remembered,
    /// so each character is searched for only once.
    private FT_Face fallback(dchar ch) {
        if (auto known = ch in fallbackFor)
            return *known < 0 ? null : fallbackFaces[*known];

        int found = -1;
        foreach (i; 0 .. fallbackSet is null ? 0 : fallbackSet.nfont) {
            auto pattern = fallbackSet.fonts[i];
            // Color fonts (emoji) need another kind of drawing: stage 1.
            if (tatty_fc_is_color(pattern) || !tatty_fc_has_char(pattern, ch))
                continue;
            if (fallbackFaces[i] is null)
                fallbackFaces[i] = open(pattern);
            if (fallbackFaces[i] !is null) {
                found = i;
                break;
            }
        }
        fallbackFor[ch] = found;
        return found < 0 ? null : fallbackFaces[found];
    }

    /// Draws the character into a bitmap `cells` cells wide and one cell
    /// tall (one byte per pixel: 0 is empty, 255 is full).
    bool rasterize(const(dchar)[] text, Face style, int cells, ubyte[] coverage, ubyte[] color) {
        coverage[] = 0;

        // Lines, blocks and Powerline arrows are drawn by code.
        if (text.length == 1 && cells == 1 && drawBoxChar(text[0], coverage, width, height, lineThickness))
            return false;

        // Combining marks are drawn at the same spot as the base letter:
        // their shapes are designed to sit on top of the previous one.
        foreach (ch; text)
            drawOne(ch, style, cells, coverage);
        return false;
    }

    private void drawOne(dchar ch, Face style, int cells, ubyte[] target) {
        const w = width * cells;
        auto face = faces[style];
        bool bold = fakeBold[style], italic = fakeItalic[style];
        if (FT_Get_Char_Index(face, ch) == 0) {
            // Missing in the main font: try the fallbacks. They rarely
            // come in every style, so bold and italic are imitated.
            if (auto other = fallback(ch)) {
                face = other;
                bold = style == Face.bold || style == Face.boldItalic;
                italic = style == Face.italic || style == Face.boldItalic;
            }
        }

        if (FT_Load_Char(face, ch, FONT_DEFAULT) != 0)
            return;
        auto glyph = face.glyph;
        if (bold)
            FT_GlyphSlot_Embolden(glyph);
        if (italic)
            FT_GlyphSlot_Oblique(glyph);
        if (FT_Render_Glyph(glyph, FT_RENDER_MODE_NORMAL) != 0)
            return;

        const bmp = &glyph.bitmap;
        int left = glyph.bitmap_left;
        if (cells > 1 && bmp.width < w && left + cast(int) bmp.width > w)
            left = (w - cast(int) bmp.width) / 2;
        foreach (int r; 0 .. cast(int) bmp.rows) {
            const py = baseline - glyph.bitmap_top + r;
            if (py < 0 || py >= height)
                continue;                     // clip what falls outside

            foreach (int c; 0 .. cast(int) bmp.width) {
                const px = left + c;
                const v = bmp.buffer[r * bmp.pitch + c];
                // Keep the strongest value where marks overlap the letter.
                if (px >= 0 && px < w && target[py * w + px] < v)
                    target[py * w + px] = v;
            }
        }
    }

    void unload() {
        foreach (ref face; faces) {
            if (face !is null)
                FT_Done_Face(face);
            face = null;
        }
        foreach (ref face; fallbackFaces) {
            if (face !is null)
                FT_Done_Face(face);
            face = null;
        }
        fallbackFaces = null;
        fallbackFor = null;
        if (fallbackSet !is null)
            FcFontSetDestroy(fallbackSet);
        fallbackSet = null;
        if (library !is null)
            FT_Done_FreeType(library);
        library = null;
    }
}
