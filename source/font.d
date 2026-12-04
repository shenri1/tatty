/// Finds monospace fonts and turns characters into pixels.
module font;

import cdeps;
import std.process : execute;
import std.string : toStringz;

/// The four styles a terminal needs.
enum Face : ubyte { regular, bold, italic, boldItalic }

struct Font {
    int width;              // size of one cell, in pixels
    int height;
    int underlineY;         // where underlines go, from the top of the cell
    int lineThickness;      // thickness of underlines and other lines

    private int baseline;   // distance from the top to the baseline
    private FT_Library library;
    private FT_Face[4] faces;
    private bool[4] fakeBold, fakeItalic;   // style missing: imitate it

    bool load(int sizeInPixels) {
        if (FT_Init_FreeType(&library) != 0)
            return false;

        // fontconfig picks the system's monospace font for each style.
        static immutable patterns = [
            "monospace", "monospace:weight=bold",
            "monospace:slant=italic", "monospace:weight=bold:slant=italic",
        ];
        string[4] files;
        foreach (i, pattern; patterns) {
            const r = execute(["fc-match", "--format=%{file}", pattern]);
            if (r.status != 0 || r.output.length == 0)
                return false;
            files[i] = r.output;
        }

        foreach (i; 0 .. 4) {
            if (FT_New_Face(library, files[i].toStringz, 0, &faces[i]) != 0)
                return false;
            if (FT_Set_Pixel_Sizes(faces[i], 0, sizeInPixels) != 0)
                return false;
        }

        // When a style has no file of its own, fontconfig returns the
        // regular one; FreeType can then imitate bold and italic.
        fakeBold[Face.bold] = files[Face.bold] == files[Face.regular];
        fakeItalic[Face.italic] = files[Face.italic] == files[Face.regular];
        fakeBold[Face.boldItalic] = files[Face.boldItalic] == files[Face.italic];
        fakeItalic[Face.boldItalic] = files[Face.boldItalic] == files[Face.bold];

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

    /// Draws the character into a bitmap `cells` cells wide and one cell
    /// tall (one byte per pixel: 0 is empty, 255 is full).
    void rasterize(dchar ch, Face style, int cells, ubyte[] target) {
        target[] = 0;
        auto face = faces[style];
        if (FT_Load_Char(face, ch, FONT_DEFAULT) != 0)
            return;
        auto glyph = face.glyph;
        if (fakeBold[style])
            FT_GlyphSlot_Embolden(glyph);
        if (fakeItalic[style])
            FT_GlyphSlot_Oblique(glyph);
        if (FT_Render_Glyph(glyph, FT_RENDER_MODE_NORMAL) != 0)
            return;

        const bmp = &glyph.bitmap;
        const w = width * cells;
        foreach (int r; 0 .. cast(int) bmp.rows) {
            const py = baseline - glyph.bitmap_top + r;
            if (py < 0 || py >= height)
                continue;                     // clip what falls outside

            foreach (int c; 0 .. cast(int) bmp.width) {
                const px = glyph.bitmap_left + c;
                if (px >= 0 && px < w)
                    target[py * w + px] = bmp.buffer[r * bmp.pitch + c];
            }
        }
    }

    void unload() {
        foreach (ref face; faces) {
            if (face !is null)
                FT_Done_Face(face);
            face = null;
        }
        if (library !is null)
            FT_Done_FreeType(library);
        library = null;
    }
}
