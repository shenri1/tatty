/// Finds a monospace font and turns characters into pixels.
module font;

import cdeps;
import std.process : execute;
import std.string : toStringz;

struct Font
{
    int width;     // size of one cell, in pixels
    int height;

    private int baseline;          // distance from the top to the baseline
    private FT_Library library;
    private FT_Face face;

    bool load(int sizeInPixels)
    {
        // fontconfig knows the system's preferred monospace font.
        const r = execute(["fc-match", "--format=%{file}", "monospace"]);
        if (r.status != 0 || r.output.length == 0)
            return false;

        if (FT_Init_FreeType(&library) != 0)
            return false;
        if (FT_New_Face(library, r.output.toStringz, 0, &face) != 0)
            return false;
        if (FT_Set_Pixel_Sizes(face, 0, sizeInPixels) != 0)
            return false;

        // FreeType uses units of 1/64 pixel; ">> 6" divides by 64.
        const m = face.size.metrics;
        baseline = cast(int)((m.ascender + 63) >> 6);
        height = cast(int)((m.height + 63) >> 6);

        if (FT_Load_Char(face, 'M', FONT_RENDER) != 0)
            return false;
        width = cast(int)(face.glyph.advance.x >> 6);

        return width > 0 && height > 0;
    }

    /// Draws the character into a cell-sized bitmap
    /// (one byte per pixel: 0 is empty, 255 is full).
    void rasterize(dchar ch, ubyte[] target)
    {
        target[] = 0;
        if (FT_Load_Char(face, ch, FONT_RENDER) != 0)
            return;

        const glyph = face.glyph;
        const bmp = &glyph.bitmap;

        foreach (int r; 0 .. cast(int) bmp.rows)
        {
            const py = baseline - glyph.bitmap_top + r;
            if (py < 0 || py >= height)
                continue;                     // clip what falls outside the cell

            foreach (int c; 0 .. cast(int) bmp.width)
            {
                const px = glyph.bitmap_left + c;
                if (px >= 0 && px < width)
                    target[py * width + px] = bmp.buffer[r * bmp.pitch + c];
            }
        }
    }

    void unload()
    {
        if (face !is null)
            FT_Done_Face(face);
        if (library !is null)
            FT_Done_FreeType(library);
        face = null;
        library = null;
    }
}
