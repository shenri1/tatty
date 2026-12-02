/// Terminal state: cell grid, cursor and colors.
/// Receives actions from the parser and changes only itself.
module screen;

import parser : Action, Kind, Parser;
import std.conv : text;

enum uint defaultFg = 0xCDD6F4;
enum uint defaultBg = 0x1E1E2E;

/// The 16 ANSI colors (Catppuccin Mocha theme).
private immutable uint[16] palette = [
    0x45475A, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xBAC2DE,
    0x585B70, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xA6ADC8,
];

/// Converts an index of the 256-color palette to 0xRRGGBB.
uint color256(int n) pure nothrow @safe @nogc
{
    if (n < 0 || n > 255)
        return defaultFg;
    if (n < 16)
        return palette[n];
    if (n < 232)                                  // 6×6×6 cube
    {
        static uint level(int v) { return v == 0 ? 0 : 55 + v * 40; }
        const i = n - 16;
        return level(i / 36) << 16 | level(i / 6 % 6) << 8 | level(i % 6);
    }
    const gray = 8 + (n - 232) * 10;              // grayscale ramp
    return gray << 16 | gray << 8 | gray;
}

struct Cell
{
    dchar ch = ' ';
    uint fg = defaultFg;
    uint bg = defaultBg;
}

/// The "pen": colors used for whatever is written next.
private struct Pen
{
    uint fg = defaultFg;
    uint bg = defaultBg;
    bool inverse;
}

private int clampTo(int v, int lo, int hi) pure nothrow @safe @nogc
{
    return v < lo ? lo : v > hi ? hi : v;
}

struct Screen
{
    int cols, rows;
    Cell[] cells;                // row after row
    int x, y;                    // cursor
    bool cursorVisible = true;
    bool appCursor;              // arrow keys in "application" mode
    string response;             // what must be sent back to the program

    private bool pendingWrap;    // wrote into the last column
    private Pen pen;
    private int savedX, savedY;

    this(int cols, int rows) pure nothrow @safe
    {
        this.cols = cols;
        this.rows = rows;
        cells = new Cell[cols * rows];
    }

    ref inout(Cell) cell(int cx, int cy) inout pure nothrow @safe @nogc
    {
        return cells[cy * cols + cx];
    }

    /// Text of one row without trailing spaces (handy in tests).
    string line(int n) const pure @safe
    {
        string s;
        foreach (c; 0 .. cols)
            s ~= text(cell(c, n).ch);
        while (s.length > 0 && s[$ - 1] == ' ')
            s = s[0 .. $ - 1];
        return s;
    }

    void resize(int newCols, int newRows) pure nothrow @safe
    {
        auto fresh = Screen(newCols, newRows);
        // When shrinking in height, drop rows from the top, not the cursor's.
        const skip = y >= newRows ? y - newRows + 1 : 0;

        for (int r = 0; r < newRows && r + skip < rows; r++)
            for (int c = 0; c < newCols && c < cols; c++)
                fresh.cell(c, r) = cell(c, r + skip);

        cells = fresh.cells;
        cols = newCols;
        rows = newRows;
        x = clampTo(x, 0, cols - 1);
        y = clampTo(y - skip, 0, rows - 1);
        pendingWrap = false;
    }

    void apply(const Action a) pure @safe
    {
        final switch (a.kind)
        {
            case Kind.none:    break;
            case Kind.print:   put(a.ch); break;
            case Kind.control: control(a.ch); break;
            case Kind.esc:     escape(a); break;
            case Kind.csi:     csi(a); break;
        }
    }

    private void put(dchar ch) pure nothrow @safe @nogc
    {
        // The line only wraps when the next character arrives.
        if (pendingWrap)
        {
            x = 0;
            lineFeed();
        }
        const fg = pen.inverse ? pen.bg : pen.fg;
        const bg = pen.inverse ? pen.fg : pen.bg;
        cell(x, y) = Cell(ch, fg, bg);

        if (x == cols - 1)
            pendingWrap = true;
        else
            x++;
    }

    private void control(dchar c) pure nothrow @safe @nogc
    {
        switch (c)
        {
            case '\b':             moveTo(x - 1, y); break;
            case '\t':             moveTo((x / 8 + 1) * 8, y); break;
            case '\n', '\v', '\f': lineFeed(); break;
            case '\r':             moveTo(0, y); break;
            default:               break;
        }
    }

    private void moveTo(int nx, int ny) pure nothrow @safe @nogc
    {
        x = clampTo(nx, 0, cols - 1);
        y = clampTo(ny, 0, rows - 1);
        pendingWrap = false;
    }

    private void lineFeed() pure nothrow @safe @nogc
    {
        pendingWrap = false;
        if (y < rows - 1)
            y++;
        else
            scrollUp();
    }

    /// Empty cell using the current background color.
    private Cell blank() const pure nothrow @safe @nogc
    {
        return Cell(' ', pen.fg, pen.bg);
    }

    /// Erases positions from `from` up to (not including) `to`.
    private void erase(int from, int to) pure nothrow @safe @nogc
    {
        cells[from .. to] = blank();
        pendingWrap = false;
    }

    private void scrollUp() pure nothrow @safe @nogc
    {
        // Copy a whole row at a time: much faster than cell by cell.
        foreach (r; 1 .. rows)
            cells[(r - 1) * cols .. r * cols] = cells[r * cols .. (r + 1) * cols];
        erase((rows - 1) * cols, rows * cols);
    }

    private void scrollDown() pure nothrow @safe @nogc
    {
        foreach_reverse (r; 1 .. rows)
            cells[r * cols .. (r + 1) * cols] = cells[(r - 1) * cols .. r * cols];
        erase(0, cols);
    }

    private void saveCursor() pure nothrow @safe @nogc
    {
        savedX = x;
        savedY = y;
    }

    private void escape(const Action a) pure nothrow @safe
    {
        if (a.intermediate)
            return;
        switch (a.ch)
        {
            case '7': saveCursor(); break;
            case '8': moveTo(savedX, savedY); break;
            case 'D': lineFeed(); break;
            case 'E': x = 0; lineFeed(); break;
            case 'M':                              // up; at the top, scroll
                if (y == 0)
                    scrollDown();
                else
                    moveTo(x, y - 1);
                break;
            case 'c': this = Screen(cols, rows); break;
            default:  break;
        }
    }

    private void csi(const Action a) pure @safe
    {
        if (a.intermediate)
            return;

        if (a.prefix == '?')                       // private modes
        {
            if (a.ch != 'h' && a.ch != 'l')
                return;
            const on = a.ch == 'h';
            foreach (mode; a.params[0 .. a.count])
            {
                if (mode == 1)
                    appCursor = on;
                else if (mode == 25)
                    cursorVisible = on;
            }
            return;
        }
        if (a.prefix)
            return;

        const n = a.param(0, 1);
        const pos = y * cols + x;                  // cursor position
        const start = y * cols;                    // start of the row
        const end = start + cols;                  // end of the row

        switch (a.ch)
        {
            case 'A':      moveTo(x, y - n); break;
            case 'B', 'e': moveTo(x, y + n); break;
            case 'C', 'a': moveTo(x + n, y); break;
            case 'D':      moveTo(x - n, y); break;
            case 'E':      moveTo(0, y + n); break;
            case 'F':      moveTo(0, y - n); break;
            case 'G', '`': moveTo(n - 1, y); break;
            case 'd':      moveTo(x, n - 1); break;
            case 'H', 'f': moveTo(a.param(1, 1) - 1, n - 1); break;

            case 'J':                              // erase in display
                switch (a.param(0, 0))
                {
                    case 0: erase(pos, cast(int) cells.length); break;
                    case 1: erase(0, pos + 1); break;
                    case 2: erase(0, cast(int) cells.length); break;
                    default: break;
                }
                break;

            case 'K':                              // erase in line
                switch (a.param(0, 0))
                {
                    case 0: erase(pos, end); break;
                    case 1: erase(start, pos + 1); break;
                    case 2: erase(start, end); break;
                    default: break;
                }
                break;

            case 'X':                              // erase n cells
                erase(pos, pos + clampTo(n, 1, end - pos));
                break;

            case '@':                              // insert blanks
            {
                const k = clampTo(n, 1, end - pos);
                foreach_reverse (i; pos + k .. end)
                    cells[i] = cells[i - k];
                erase(pos, pos + k);
                break;
            }

            case 'P':                              // delete characters
            {
                const k = clampTo(n, 1, end - pos);
                foreach (i; pos .. end - k)
                    cells[i] = cells[i + k];
                erase(end - k, end);
                break;
            }

            case 'm': sgr(a); break;
            case 's': saveCursor(); break;
            case 'u': moveTo(savedX, savedY); break;

            case 'n':                              // the program wants to know
                if (a.param(0, 0) == 5)
                    response ~= "\x1b[0n";
                else if (a.param(0, 0) == 6)
                    response ~= text("\x1b[", y + 1, ";", x + 1, "R");
                break;

            case 'c':                              // "what terminal are you?"
                if (a.param(0, 0) == 0)
                    response ~= "\x1b[?6c";
                break;

            default: break;
        }
    }

    /// CSI ... m (SGR): changes the pen colors.
    private void sgr(const Action a) pure nothrow @safe @nogc
    {
        if (a.count == 0)
        {
            pen = Pen.init;
            return;
        }
        for (int i = 0; i < a.count; i++)
        {
            const p = a.params[i];
            switch (p)
            {
                case 0:  pen = Pen.init; break;
                case 7:  pen.inverse = true; break;
                case 27: pen.inverse = false; break;
                case 30: .. case 37: pen.fg = palette[p - 30]; break;
                case 38: i += extendedColor(a, i, pen.fg); break;
                case 39: pen.fg = defaultFg; break;
                case 40: .. case 47: pen.bg = palette[p - 40]; break;
                case 48: i += extendedColor(a, i, pen.bg); break;
                case 49: pen.bg = defaultBg; break;
                case 90: .. case 97: pen.fg = palette[p - 90 + 8]; break;
                case 100: .. case 107: pen.bg = palette[p - 100 + 8]; break;
                default: break;
            }
        }
    }

    /// 38;5;N (256 colors) or 38;2;R;G;B. Returns how many parameters it used.
    private static int extendedColor(const Action a, int i, ref uint target)
        pure nothrow @safe @nogc
    {
        if (i + 2 < a.count && a.params[i + 1] == 5)
        {
            target = color256(a.params[i + 2]);
            return 2;
        }
        if (i + 4 < a.count && a.params[i + 1] == 2)
        {
            target = (a.params[i + 2] & 255) << 16
                   | (a.params[i + 3] & 255) << 8
                   | (a.params[i + 4] & 255);
            return 4;
        }
        return a.count;          // incomplete: ignore the rest
    }
}

// ---------------- tests ----------------

version (unittest)
{
    private void feed(ref Screen s, string bytes) pure @safe
    {
        Parser p;
        foreach (char c; bytes)
            s.apply(p.feed(c));
    }
}

unittest // writing and wrapping
{
    auto s = Screen(5, 3);
    s.feed("abcde");
    assert(s.x == 4 && s.y == 0);        // has not wrapped yet
    s.feed("f");
    assert(s.line(0) == "abcde" && s.line(1) == "f");
}

unittest // scrolling
{
    auto s = Screen(5, 2);
    s.feed("one\r\ntwo\r\nthree");
    assert(s.line(0) == "two" && s.line(1) == "three");
}

unittest // at the top, ESC M pushes everything down
{
    auto s = Screen(5, 3);
    s.feed("one\r\ntwo\x1b[1;1H\x1bM");
    assert(s.line(0) == "" && s.line(1) == "one" && s.line(2) == "two");
}

unittest // positioning and erasing
{
    auto s = Screen(10, 3);
    s.feed("abcdef\x1b[1;3H\x1b[K");
    assert(s.line(0) == "ab");
}

unittest // inserting and deleting characters
{
    auto s = Screen(10, 1);
    s.feed("abcd\x1b[1;2H\x1b[2@");
    assert(s.line(0) == "a  bcd");
    s.feed("\x1b[3P");
    assert(s.line(0) == "acd");
}

unittest // colors
{
    auto s = Screen(10, 1);
    s.feed("\x1b[31mA\x1b[38;2;1;2;3mB\x1b[38;5;196mC\x1b[0mD");
    assert(s.cell(0, 0).fg == palette[1]);
    assert(s.cell(1, 0).fg == 0x010203);
    assert(s.cell(2, 0).fg == 0xFF0000);
    assert(s.cell(3, 0).fg == defaultFg);
}

unittest // cursor position report
{
    auto s = Screen(10, 5);
    s.feed("\x1b[3;4H\x1b[6n");
    assert(s.response == "\x1b[3;4R");
}

unittest // resizing keeps the cursor's row
{
    auto s = Screen(10, 3);
    s.feed("one\r\ntwo\r\nthree");
    s.resize(6, 2);
    assert(s.line(0) == "two" && s.line(1) == "three");
    assert(s.y == 1);
}

unittest // huge parameters and tiny screens must not overflow
{
    auto s = Screen(1, 1);
    s.feed("ab\x1b[999999C\x1b[999999@\x1b[999999P\x1b[999999X\x1bM\x1b[999;999Hz");
    assert(s.line(0) == "z");
}
