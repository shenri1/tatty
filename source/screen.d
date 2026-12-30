/// Terminal state: cell grids, cursor, modes and colors.
/// Receives actions from the parser and changes only itself.
module screen;

import parser : Action, Kind, Parser;
import std.conv : text, to;
import width : charWidth;
import settings : Theme;

struct Color
{
    uint value;

    static Color rgb(uint r, uint g, uint b) pure nothrow @safe @nogc
    {
        return Color(0x0100_0000 | (r & 255) << 16 | (g & 255) << 8 | (b & 255));
    }

    static Color indexed(int n) pure nothrow @safe @nogc
    {
        return Color(0x0200_0000 | (n & 255));
    }

    bool isDefault() const pure nothrow @safe @nogc
    {
        return value == 0;
    }

    bool isIndexed() const pure nothrow @safe @nogc
    {
        return value >> 24 == 2;
    }

    int index() const pure nothrow @safe @nogc
    {
        return value & 255;
    }

    uint rgbValue() const pure nothrow @safe @nogc
    {
        return value & 0xFF_FFFF;
    }
}

/// For now, the theme is Catppuccin Mocha
enum uint themeFg = 0xCDD6F4;
enum uint themeBg = 0x1E1E2E;
enum uint themeCursor = 0xF5E0DC;

private immutable uint[16] themeAnsi = [
    0x45475A, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xBAC2DE,
    0x585B70, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xA6ADC8,
];

/// The standard 256-color palette: 16 theme colors, a 6×6×6 cube, grays.
uint paletteEntry(const ref Theme theme, int n) pure nothrow @safe @nogc
{
    if (n < 16)
        return theme.ansi[n];
    if (n < 232)
    {
        static uint level(int v)
        {
            return v == 0 ? 0 : 55 + v * 40;
        }

        const i = n - 16;
        return level(i / 36) << 16 | level(i / 6 % 6) << 8 | level(i % 6);
    }
    const gray = 8 + (n - 232) * 10;
    return gray << 16 | gray << 8 | gray;
}

enum Attr : ushort
{
    bold = 1,
    dim = 2,
    italic = 4,
    blink = 8,
    inverse = 16,
    invisible = 32,
    strike = 64,
    overline = 128,
    wide = 256,
    wideTail = 512,
}

enum Underline : ubyte
{
    none,
    single,
    double_,
    curly,
    dotted,
    dashed
}

struct Cell
{
    dchar ch = ' ';
    Color fg, bg;
    Color underlineColor;
    ushort attrs;
    Underline underline;
    uint cluster;
    uint link;

    bool has(Attr a) const pure nothrow @safe @nogc
    {
        return (attrs & a) != 0;
    }
}

/// What the shell said about a line (OSC 133, "shell integration")
enum Mark : ubyte
{
    none,
    prompt
}

/// A desktop notification a program asked for.
struct Notification
{
    string title, body;
    ubyte urgency = 1;           // 0 low, 1 normal, 2 critical
    bool onlyUnfocused;          // only when the window has no focus
}

/// Where the output of the last command is, as line ids and columns
struct OutputRange
{
    ulong startId, endId;
    int startCol, endCol;
}

/// One row of text. Lines in the history drop their trailing blanks to
/// save memory, so `cells` may be shorter than the screen is wide
struct Line
{
    Cell[] cells;
    bool wrapped;
    Mark mark;
    short status = -1;
}

enum CursorShape : ubyte
{
    block,
    underline,
    bar
}

enum MouseMode : ubyte
{
    none,
    click,
    drag,
    motion
}

private int clampTo(int v, int lo, int hi) pure nothrow @safe @nogc
{
    return v < lo ? lo : v > hi ? hi : v;
}

/// What DECSC (ESC 7) saves and DECRC (ESC 8) restores
private struct SavedCursor
{
    int x, y;
    Cell pen;
    bool pendingWrap, originMode;
    bool[2] lineDrawing;
    int charset;
}

private dchar decGraphics(dchar c) pure nothrow @safe @nogc
{
    static immutable dchar[] table = [
        ' ', '◆', '▒', '␉', '␌', '␍', '␊', '°', '±', '␤',
        '␋', '┘', '┐', '┌', '└', '┼', '⎺', '⎻', '─', '⎼',
        '⎽', '├', '┤', '┴', '┬', '│', '≤', '≥', 'π', '≠', '£',
        '·',
    ];
    return c >= 0x5F && c <= 0x7E ? table[c - 0x5F] : c;
}

private bool isBlank(const ref Cell c) pure nothrow @safe @nogc
{
    return c == Cell.init;
}

struct Screen
{
    int cols, rows;
    int x, y; // cursor

    // Modes the rest of program reads, its a lot.
    bool cursorVisible = true;
    bool cursorBlink;
    CursorShape cursorShape;
    bool appCursor; // arrow keys in "application" mode
    bool appKeypad;
    bool bracketedPaste; // wrap pasted text in markers (?2004)
    bool focusReporting; // tell the program about focus (?1004)
    bool syncOutput; // the program is drawing: hold frames (?2026)
    bool altScreen; // the alternate grid is active
    bool alternateScroll = true; // wheel sends arrows on the alt grid (?1007)
    bool reverseVideo; // whole screen in inverse colors (?5)
    MouseMode mouseMode;
    bool mouseSgr; // mouse reports in SGR format (?1006)

    int modifyOtherKeys;
    private int[] keyFlagsMain, keyFlagsAlt;

    // Colors, which programs may change with OSC 4/10/11/12.
    uint[256] palette;
    uint defaultFg, defaultBg, cursorColor;
    private Theme theme; // what OSC 104 and 110-112 go back to

    string title = "tatty";
    bool titleChanged;
    bool bell;
    string response;
    string cwd;
    string cwdHost;

    string clipboardText;
    bool clipboardPending, clipboardPrimary;

    // Shell integration (OSC 133).
    OutputRange lastOutput; // the output of the last finished command
    bool haveLastOutput;
    bool commandFinished; // a command just ended; the app resets it
    bool commandStarted;         // a command just started; the app resets it
    short lastExitStatus = -1;   // of the command that ended last
    Notification[] notifications;  // waiting to be sent by the app
    private Notification[string] partialNotifications;  // OSC 99 in pieces
    private ulong promptId; // line of the latest prompt
    private bool havePrompt, running;
    private ulong outputStartId;
    private int outputStartCol;

    int cellWidth, cellHeight;

    bool[] dirty;
    bool allDirty = true;

    ulong pushedLines;

    // Long texts kept once and referenced by number from the cells.
    private dstring[] clusters; // a character plus combining marks
    private uint[dstring] clusterIds;
    private string[] links; // OSC 8 targets
    private uint[string] linkIds;

    private Line[] mainGrid, altGrid;
    private Line[] history; // ring buffer of old lines
    private size_t historyStart, historyCount;
    private ulong dropped; // lines that fell off the history

    private Cell pen; // now its cell not pen
    private bool pendingWrap; // wrote into the last column
    private bool originMode, autoWrap = true, insertMode, newLineMode;
    private int top, bottom;
    private bool[] tabs;
    private bool[2] lineDrawing;
    private int charset;
    private SavedCursor savedMain, savedAlt;
    private dchar lastPrinted = ' ';

    this(int cols, int rows, Theme theme = Theme.init, size_t historyLimit = 10_000) pure nothrow @safe
    {
        this.cols = cols;
        this.rows = rows;
        this.theme = theme;
        mainGrid = blankGrid(cols, rows);
        altGrid = blankGrid(cols, rows);
        history = new Line[historyLimit > 0 ? historyLimit : 1];
        dirty = new bool[rows];
        foreach (i, ref p; palette)
            p = paletteEntry(theme, cast(int) i);
        defaultFg = theme.foreground;
        defaultBg = theme.background;
        cursorColor = theme.cursor;
        bottom = rows - 1;
        resetTabs();
    }

    private static Line[] blankGrid(int cols, int rows) pure nothrow @safe
    {
        auto grid = new Line[rows];
        foreach (ref line; grid)
            line.cells = new Cell[cols];
        return grid;
    }

    private ref inout(Line[]) grid() inout return pure nothrow @safe @nogc
    {
        return altScreen ? altGrid : mainGrid;
    }

    ref inout(Cell) cell(int cx, int cy) inout pure nothrow @safe @nogc
    {
        return grid[cy].cells[cx];
    }

    // Lines are numbered from the oldest one in the history (index 0) to
    // the last row of the screen. On the alternate grid there is no history.  

    size_t historySize() const pure nothrow @safe @nogc
    {
        return altScreen ? 0 : historyCount;
    }

    size_t lineCount() const pure nothrow @safe @nogc
    {
        return historySize + rows;
    }

    ref const(Line) lineAt(size_t index) const return pure nothrow @safe @nogc
    {
        const h = historySize;
        if (index < h)
            return history[(historyStart + index) % history.length];
        return grid[index - h];
    }

    Cell cellAt(size_t index, int col) const pure nothrow @safe @nogc
    {
        const line = &lineAt(index);
        return col < line.cells.length ? line.cells[col] : Cell.init;
    }

    ulong idOf(size_t index) const pure nothrow @safe @nogc
    {
        return dropped + index;
    }

    long indexOf(ulong id) const pure nothrow @safe @nogc
    {
        if (id < dropped)
            return -1;
        const index = id - dropped;
        return index < lineCount ? cast(long) index : -1;
    }

    const(dchar)[] textOf(const ref Cell c) const pure nothrow @safe @nogc
    {
        return c.cluster ? clusters[c.cluster - 1] : null;
    }

    string linkOf(const ref Cell c) const pure nothrow @safe @nogc
    {
        return c.link ? links[c.link - 1] : null;
    }

    string line(int n) const pure @safe
    {
        string s;
        foreach (c; 0 .. cols)
        {
            const cl = cell(c, n);
            if (cl.has(Attr.wideTail))
                continue;
            s ~= cl.cluster ? text(clusters[cl.cluster - 1]) : text(cl.ch);
        }
        while (s.length > 0 && s[$ - 1] == ' ')
            s = s[0 .. $ - 1];
        return s;
    }

    /// Turns a color into 0xRRGGBB using current palette
    uint resolve(Color c, bool foreground) const pure nothrow @safe @nogc
    {
        if (c.isDefault)
            return foreground ? defaultFg : defaultBg;
        if (c.isIndexed)
            return palette[c.index];
        return c.rgbValue;
    }

    int keyFlags() const pure nothrow @safe @nogc
    {
        const stack = altScreen ? keyFlagsAlt : keyFlagsMain;
        return stack.length ? stack[$ - 1] : 0;
    }

    void clearDirty() pure nothrow @safe @nogc
    {
        dirty[] = false;
        allDirty = false;
    }

    private void touch(int row) pure nothrow @safe @nogc
    {
        dirty[row] = true;
    }

    void resize(int newCols, int newRows) pure nothrow @safe
    {
        auto alt = blankGrid(newCols, newRows);
        foreach (r; 0 .. newRows < rows ? newRows : rows)
            foreach (c; 0 .. newCols < cols ? newCols : cols)
                alt[r].cells[c] = altGrid[r].cells[c];
        altGrid = alt;

        if (altScreen)
            reflow(newCols, newRows, savedMain.x, savedMain.y);
        else
            reflow(newCols, newRows, x, y);

        cols = newCols;
        rows = newRows;
        x = clampTo(x, 0, cols - 1);
        y = clampTo(y, 0, rows - 1);
        foreach (s; [&savedMain, &savedAlt])
        {
            s.x = clampTo(s.x, 0, cols - 1);
            s.y = clampTo(s.y, 0, rows - 1);
        }
        top = 0;
        bottom = rows - 1;
        pendingWrap = false;
        dirty = new bool[rows];
        allDirty = true;
        resetTabs();
    }

    private void reflow(int newCols, int newRows, ref int cx, ref int cy) pure nothrow @safe
    {
        Line[] all;
        foreach (i; 0 .. historyCount)
            all ~= history[(historyStart + i) % history.length];
        int last = cy;
        foreach (r; cy + 1 .. rows)
            foreach (ref c; mainGrid[r].cells)
                if (!isBlank(c))
                {
                    last = r;
                    break;
                }
        all ~= mainGrid[0 .. last + 1];
        const cursorLine = cast(int) historyCount + cy;

        Cell[][] logical;
        Line[] heads;
        size_t cursorLogical, cursorOffset;
        Cell[] current;
        bool fresh = true; // the next line starts a logical line
        foreach (i, ref line; all)
        {
            if (fresh)
            {
                heads ~= line;
                fresh = false;
            }
            if (i == cursorLine)
            {
                cursorLogical = logical.length;
                cursorOffset = current.length + cx;
            }
            if (line.wrapped)
            {
                // A wrapped line was full: pad it back to the old width.
                current ~= line.cells;
                foreach (k; line.cells.length .. cols)
                    current ~= Cell.init;
            }
            else
            {
                current ~= trimmed(line.cells);
                logical ~= current;
                current = null;
                fresh = true;
            }
        }
        if (current.length)
            logical ~= current;
        if (logical.length <= cursorLogical)
            logical.length = cursorLogical + 1;
        heads.length = logical.length;

        // 3. Cut each one again at the new width.
        Line[] lines;
        int newCursorLine, newCursorX;
        foreach (li, cells; logical)
        {
            const startLine = cast(int) lines.length;
            size_t pos = 0;
            do
            {
                auto row = new Cell[newCols];
                size_t n = 0;
                while (n < newCols && pos < cells.length)
                {
                    if (cells[pos].has(Attr.wide) && n == newCols - 1 && newCols > 1)
                        break;
                    row[n++] = cells[pos++];
                }
                auto piece = Line(row, pos < cells.length);
                if (lines.length == startLine)
                {
                    piece.mark = heads[li].mark;
                    piece.status = heads[li].status;
                }
                lines ~= piece;
            }
            while (pos < cells.length);

            if (li == cursorLogical)
            {
                const off = cast(int) cursorOffset;
                newCursorLine = startLine + off / newCols;
                newCursorX = off % newCols;
                while (newCursorLine >= cast(int) lines.length)
                    lines ~= Line(new Cell[newCols], false);
            }
        }

        // 4. The last lines become the screen, the rest the history.
        const start = lines.length > newRows ? lines.length - newRows : 0;
        historyStart = 0;
        historyCount = 0;
        foreach (ref line; lines[0 .. start])
            pushHistory(line, false);
        mainGrid = lines[start .. $];
        while (mainGrid.length < newRows)
            mainGrid ~= Line(new Cell[newCols], false);
        cx = newCursorX;
        cy = newCursorLine - cast(int) start;
    }

    private static Cell[] trimmed(Cell[] cells) pure nothrow @safe @nogc
    {
        size_t n = cells.length;
        while (n > 0 && isBlank(cells[n - 1]))
            n--;
        return cells[0 .. n];
    }

    /// Adds a line to the history, dropping the oldest when it is full.
    /// Only the cells in use are kept.
    private void pushHistory(ref Line line, bool count = true) pure nothrow @safe
    {
        if (historyCount == history.length)
        {
            historyStart = (historyStart + 1) % history.length;
            historyCount--;
            dropped++;
        }
        auto slot = &history[(historyStart + historyCount) % history.length];
        slot.cells = trimmed(line.cells).dup;
        slot.wrapped = line.wrapped;
        slot.mark = line.mark;
        slot.status = line.status;
        historyCount++;
        if (count)
            pushedLines++;
    }

    void apply(const Action a) pure @safe
    {
        final switch (a.kind)
        {
        case Kind.none:
            break;
        case Kind.print:
            put(a.ch);
            break;
        case Kind.control:
            control(a.ch);
            break;
        case Kind.esc:
            escape(a);
            break;
        case Kind.csi:
            csi(a);
            break;
        case Kind.osc:
            osc(a.text);
            break;
        }
    }

    private void put(dchar ch) pure nothrow @safe
    {
        if (lineDrawing[charset])
            ch = decGraphics(ch);

        int w = charWidth(ch);
        if (w == 0)
        {
            attach(ch);
            return;
        }
        if (w == 2 && cols < 2)
            w = 1;

        if (pendingWrap && autoWrap)
        {
            grid[y].wrapped = true;
            x = 0;
            lineFeed();
        }
        pendingWrap = false;

        if (w == 2 && x == cols - 1)
        {
            if (autoWrap)
            {
                breakWide(y, x);
                cell(x, y) = blank();
                grid[y].wrapped = true;
                x = 0;
                lineFeed();
            }
            else
                x = cols - 2;
        }

        auto row = grid[y].cells;
        if (insertMode)
        { // rest to the right
            breakWide(y, cols - w);
            foreach_reverse (i; x + w .. cols)
                row[i] = row[i - w];
        }

        breakWide(y, x);
        if (w == 2)
            breakWide(y, x + 1);

        auto c = pen;
        c.ch = ch;
        if (w == 2)
        {
            c.attrs |= Attr.wide;
            auto tail = pen;
            tail.attrs |= Attr.wideTail;
            row[x + 1] = tail;
        }
        row[x] = c;
        touch(y);
        lastPrinted = ch;

        x += w;
        if (x >= cols)
        {
            x = cols - 1;
            pendingWrap = true; // wrap only when needed
        }
    }

    private void attach(dchar mark) pure nothrow @safe
    {
        int tx = pendingWrap ? x : x - 1;
        if (tx < 0)
            return;
        if (cell(tx, y).has(Attr.wideTail) && tx > 0)
            tx--;
        auto c = &cell(tx, y);
        dstring chars = c.cluster ? clusters[c.cluster - 1] : [c.ch].idup;
        chars ~= mark;
        c.cluster = clusterId(chars);
        touch(y);
    }

    private uint clusterId(dstring chars) pure nothrow @safe
    {
        if (auto id = chars in clusterIds)
            return *id;
        clusters ~= chars;
        const id = cast(uint) clusters.length;
        clusterIds[chars] = id;
        return id;
    }

    private void breakWide(int row, int col) pure nothrow @safe @nogc
    {
        if (col < 0 || col >= cols)
            return;
        auto cells = grid[row].cells;
        if (cells[col].has(Attr.wide) && col + 1 < cols)
        {
            cells[col] = blank();
            cells[col + 1] = blank();
        }
        else if (cells[col].has(Attr.wideTail) && col > 0)
        {
            cells[col - 1] = blank();
            cells[col] = blank();
        }
    }

    private void control(dchar c) pure nothrow @safe
    {
        switch (c)
        {
        case 0x07:
            bell = true;
            break;
        case '\b':
            moveTo(x - 1, y);
            break;
        case '\t':
            tab(1);
            break;
        case '\n', '\v', '\f':
            if (newLineMode)
                x = 0;
            lineFeed();
            break;
        case '\r':
            moveTo(0, y);
            break;
        case 0x0E:
            charset = 1;
            break;
        case 0x0F:
            charset = 0;
            break;
        default:
            break;
        }
    }

    private void moveTo(int nx, int ny) pure nothrow @safe @nogc
    {
        x = clampTo(nx, 0, cols - 1);
        y = clampTo(ny, 0, rows - 1);
        pendingWrap = false;
    }

    private void moveToOrigin(int nx, int ny) pure nothrow @safe @nogc
    {
        if (originMode)
            moveTo(nx, clampTo(ny + top, top, bottom));
        else
            moveTo(nx, ny);
    }

    private void moveVertical(int n) pure nothrow @safe @nogc
    {
        int ny = y + n;
        if (y >= top && y <= bottom)
            ny = clampTo(ny, top, bottom);
        moveTo(x, ny);
    }

    private void lineFeed() pure nothrow @safe
    {
        pendingWrap = false;
        if (y == bottom)
            scrollUp(top, bottom, 1);
        else if (y < rows - 1)
            y++;
    }

    private void reverseIndex() pure nothrow @safe @nogc
    {
        pendingWrap = false;
        if (y == top)
            scrollDown(top, bottom, 1);
        else if (y > 0)
            y--;
    }

    private void tab(int n) pure nothrow @safe @nogc
    {
        while (n-- > 0 && x < cols - 1)
        {
            x++;
            while (x < cols - 1 && !tabs[x])
                x++;
        }
        pendingWrap = false;
    }

    private void backTab(int n) pure nothrow @safe @nogc
    {
        while (n-- > 0 && x > 0)
        {
            x--;
            while (x > 0 && !tabs[x])
                x--;
        }
        pendingWrap = false;
    }

    private void resetTabs() pure nothrow @safe
    {
        tabs = new bool[cols];
        for (int i = 8; i < cols; i += 8)
            tabs[i] = true;
    }

    private void saveCursor() pure nothrow @safe @nogc
    {
        auto s = altScreen ? &savedAlt : &savedMain;
        *s = SavedCursor(x, y, pen, pendingWrap, originMode, lineDrawing, charset);
    }

    private void restoreCursor() pure nothrow @safe @nogc
    {
        auto s = altScreen ? savedAlt : savedMain;
        pen = s.pen;
        originMode = s.originMode;
        lineDrawing = s.lineDrawing;
        charset = s.charset;
        moveTo(s.x, s.y);
        pendingWrap = s.pendingWrap;
    }

    /// Empty cell using the current background color.
    private Cell blank() const pure nothrow @safe @nogc
    {
        Cell c;
        c.bg = pen.bg;
        return c;
    }

    private void eraseCells(int row, int c0, int c1) pure nothrow @safe @nogc
    {
        c0 = clampTo(c0, 0, cols);
        c1 = clampTo(c1, 0, cols);
        if (c0 >= c1)
            return;
        breakWide(row, c0);
        breakWide(row, c1 - 1);
        grid[row].cells[c0 .. c1] = blank();
        if (c1 == cols)
            grid[row].wrapped = false;
        touch(row);
        pendingWrap = false;
    }

    private void eraseRows(int r0, int r1) pure nothrow @safe @nogc
    {
        foreach (r; r0 .. r1)
        {
            grid[r].cells[] = blank();
            grid[r].wrapped = false;
            grid[r].mark = Mark.none;
            touch(r);
        }
        pendingWrap = false;
    }

    private void scrollUp(int from, int to, int n, bool feedHistory = true) pure nothrow @safe
    {
        n = clampTo(n, 0, to - from + 1);
        if (n == 0)
            return;
        auto g = grid;
        const keep = feedHistory && !altScreen && from == 0 && to == rows - 1;
        foreach (i; 0 .. n)
        {
            if (keep)
                pushHistory(g[from]);
            auto reused = g[from].cells;
            foreach (r; from .. to)
                g[r] = g[r + 1];
            g[to] = Line(reused, false);
        }
        eraseRows(to - n + 1, to + 1);
        allDirty = true;
    }

    private void scrollDown(int from, int to, int n) pure nothrow @safe @nogc
    {
        n = clampTo(n, 0, to - from + 1);
        if (n == 0)
            return;
        auto g = grid;
        foreach (i; 0 .. n)
        {
            auto reused = g[to].cells;
            foreach_reverse (r; from + 1 .. to + 1)
                g[r] = g[r - 1];
            g[from] = Line(reused, false);
        }
        eraseRows(from, from + n);
        allDirty = true;
    }

    private void switchScreen(bool alternate, bool clear, bool keepCursor) pure nothrow @safe @nogc
    {
        if (alternate == altScreen)
            return;
        if (keepCursor && alternate)
            saveCursor();
        altScreen = alternate;
        if (clear && alternate)
            eraseRows(0, rows);
        if (keepCursor && !alternate)
            restoreCursor();
        top = 0;
        bottom = rows - 1;
        allDirty = true;
    }

    private void escape(const Action a) pure nothrow @safe
    {
        if (a.intermediate == '(' || a.intermediate == ')')
        {
            lineDrawing[a.intermediate == '(' ? 0 : 1] = a.ch == '0';
            return;
        }
        if (a.intermediate == '#')
        {
            if (a.ch == '8')
            {
                Cell e;
                e.ch = 'E';
                foreach (ref line; grid)
                    line.cells[] = e;
                moveTo(0, 0);
                allDirty = true;
            }
            return;
        }
        if (a.intermediate)
            return;

        switch (a.ch)
        {
        case '7':
            saveCursor();
            break;
        case '8':
            restoreCursor();
            break;
        case 'D':
            lineFeed();
            break;
        case 'E':
            x = 0;
            lineFeed();
            break;
        case 'H':
            tabs[x] = true;
            break;
        case 'M':
            reverseIndex();
            break;
        case '=':
            appKeypad = true;
            break;
        case '>':
            appKeypad = false;
            break;
        case 'c':
            fullReset();
            break;
        default:
            break;
        }
    }

    private void fullReset() pure nothrow @safe
    {
        const cw = cellWidth, ch = cellHeight;
        const pushed = pushedLines;
        this = Screen(cols, rows);
        cellWidth = cw;
        cellHeight = ch;
        pushedLines = pushed;
        titleChanged = true;
    }

    private void csi(const Action a) pure @safe
    {
        if (a.prefix == '?')
            return privateCsi(a);
        if (a.prefix == '>')
            return queryCsi(a);
        if (a.prefix == '<' || a.prefix == '=')
            return keyboardCsi(a);
        if (a.prefix)
            return;

        if (a.intermediate == ' ' && a.ch == 'q')
        { // DECSCUSR: cursor shape
            const n = a.param(0, 0);
            cursorShape = n <= 2 ? CursorShape.block : n <= 4 ? CursorShape.underline
                : CursorShape.bar;
            cursorBlink = n == 0 || n % 2 == 1;
            return;
        }
        if (a.intermediate == '!' && a.ch == 'p')
        { // DECSTR: soft reset
            pen = Cell.init;
            originMode = insertMode = false;
            autoWrap = cursorVisible = true;
            top = 0;
            bottom = rows - 1;
            lineDrawing = [false, false];
            charset = 0;
            return;
        }
        if (a.intermediate == '$' && a.ch == 'p')
        { // DECRQM for ANSI modes
            const m = a.param(0, 0);
            const state = m == 4 ? (insertMode ? 1 : 2) : m == 20 ? (newLineMode ? 1 : 2) : 0;
            response ~= text("\x1b[", m, ";", state, "$y");
            return;
        }
        if (a.intermediate)
            return;

        const n = a.param(0, 1);

        switch (a.ch)
        {
        case 'A':
            moveVertical(-n);
            break;
        case 'B', 'e':
            moveVertical(n);
            break;
        case 'C', 'a':
            moveTo(x + n, y);
            break;
        case 'D':
            moveTo(x - n, y);
            break;
        case 'E':
            moveVertical(n);
            x = 0;
            break;
        case 'F':
            moveVertical(-n);
            x = 0;
            break;
        case 'G', '`':
            moveTo(n - 1, y);
            break;
        case 'd':
            moveToOrigin(x, n - 1);
            break;
        case 'H', 'f':
            moveToOrigin(a.param(1, 1) - 1, n - 1);
            break;
        case 'I':
            tab(n);
            break;
        case 'Z':
            backTab(n);
            break;

        case 'J': // erase in display
            switch (a.param(0, 0))
            {
            case 0:
                eraseCells(y, x, cols);
                eraseRows(y + 1, rows);
                break;
            case 1:
                eraseRows(0, y);
                eraseCells(y, 0, x + 1);
                break;
            case 2:
                eraseRows(0, rows);
                break;
            case 3: // the history too
                historyStart = historyCount = 0;
                allDirty = true;
                break;
            default:
                break;
            }
            break;

        case 'K': // erase in line
            switch (a.param(0, 0))
            {
            case 0:
                eraseCells(y, x, cols);
                break;
            case 1:
                eraseCells(y, 0, x + 1);
                break;
            case 2:
                eraseCells(y, 0, cols);
                break;
            default:
                break;
            }
            break;

        case 'X': // erase n cells
            eraseCells(y, x, x + clampTo(n, 1, cols - x));
            break;

        case '@':
            { // insert blanks
                const k = clampTo(n, 1, cols - x);
                auto row = grid[y].cells;
                breakWide(y, x);
                breakWide(y, cols - k);
                foreach_reverse (i; x + k .. cols)
                    row[i] = row[i - k];
                row[x .. x + k] = blank();
                touch(y);
                pendingWrap = false;
                break;
            }

        case 'P':
            { // delete characters
                const k = clampTo(n, 1, cols - x);
                auto row = grid[y].cells;
                breakWide(y, x);
                breakWide(y, x + k - 1);
                foreach (i; x .. cols - k)
                    row[i] = row[i + k];
                row[cols - k .. cols] = blank();
                touch(y);
                pendingWrap = false;
                break;
            }

        case 'L': // insert lines
            if (y >= top && y <= bottom)
            {
                scrollDown(y, bottom, n);
                x = 0;
            }
            break;

        case 'M': // delete lines
            if (y >= top && y <= bottom)
            {
                scrollUp(y, bottom, n, false);
                x = 0;
            }
            break;

        case 'S':
            scrollUp(top, bottom, n);
            break;
        case 'T':
            scrollDown(top, bottom, n);
            break;

        case 'b': // repeat the last character
            foreach (i; 0 .. clampTo(n, 1, cols * rows))
                put(lastPrinted);
            break;

        case 'r':
            { // scrolling region
                const t = a.param(0, 1) - 1;
                const b = a.param(1, rows) - 1;
                if (t < b && b < rows)
                {
                    top = t;
                    bottom = b;
                    moveToOrigin(0, 0);
                }
                break;
            }

        case 'g': // clear tab stops
            if (a.param(0, 0) == 0)
                tabs[x] = false;
            else if (a.param(0, 0) == 3)
                tabs[] = false;
            break;

        case 'h', 'l': // ANSI modes
            foreach (m; a.params[0 .. a.count])
            {
                if (m == 4)
                    insertMode = a.ch == 'h';
                else if (m == 20)
                    newLineMode = a.ch == 'h';
            }
            break;

        case 'm':
            sgr(a);
            break;
        case 's':
            saveCursor();
            break;
        case 'u':
            restoreCursor();
            break;

        case 'n': // the program wants to know
            if (a.param(0, 0) == 5)
                response ~= "\x1b[0n";
            else if (a.param(0, 0) == 6)
            {
                const row = originMode ? y - top : y;
                response ~= text("\x1b[", row + 1, ";", x + 1, "R");
            }
            break;

        case 'c': // "what terminal are you?"
            if (a.param(0, 0) == 0)
                response ~= "\x1b[?62;22c"; // VT220 with ANSI colors
            break;

        case 't': // window size reports
            switch (a.param(0, 0))
            {
            case 14:
                response ~= text("\x1b[4;", rows * cellHeight, ";", cols * cellWidth, "t");
                break;
            case 16:
                response ~= text("\x1b[6;", cellHeight, ";", cellWidth, "t");
                break;
            case 18:
                response ~= text("\x1b[8;", rows, ";", cols, "t");
                break;
            default:
                break;
            }
            break;
        default:
            break;
        }
    }

    private void privateCsi(const Action a) pure @safe
    {
        if (a.intermediate == '$' && a.ch == 'p')
        {
            const m = a.param(0, 0);
            response ~= text("\x1b[?", m, ";", modeState(m), "$y");
            return;
        }
        if (!a.intermediate && a.ch == 'u')
        {
            response ~= text("\x1b[?", keyFlags, "u");
            return;
        }
        if (a.intermediate || (a.ch != 'h' && a.ch != 'l'))
            return;
        const on = a.ch == 'h';
        foreach (m; a.params[0 .. a.count])
            setMode(m, on);
    }

    private void setMode(int mode, bool on) pure nothrow @safe @nogc
    {
        switch (mode)
        {
        case 1:
            appCursor = on;
            break;
        case 5:
            reverseVideo = on;
            allDirty = true;
            break;
        case 6:
            originMode = on;
            moveToOrigin(0, 0);
            break;
        case 7:
            autoWrap = on;
            break;
        case 12:
            cursorBlink = on;
            break;
        case 25:
            cursorVisible = on;
            break;
        case 47:
        case 1047:
            switchScreen(on, on, false);
            break;
        case 1048:
            if (on)
                saveCursor();
            else
                restoreCursor();
            break;
        case 1049:
            switchScreen(on, true, true);
            break;
        case 1000:
            mouseMode = on ? MouseMode.click : MouseMode.none;
            break;
        case 1002:
            mouseMode = on ? MouseMode.drag : MouseMode.none;
            break;
        case 1003:
            mouseMode = on ? MouseMode.motion : MouseMode.none;
            break;
        case 1006:
            mouseSgr = on;
            break;
        case 1004:
            focusReporting = on;
            break;
        case 1007:
            alternateScroll = on;
            break;
        case 2004:
            bracketedPaste = on;
            break;
        case 2026:
            syncOutput = on;
            break;
        default:
            break;
        }
    }

    /// For DECRQM: 1 = on, 2 = off, 0 = unknown mode.
    private int modeState(int mode) const pure nothrow @safe @nogc
    {
        bool on;
        switch (mode)
        {
        case 1:
            on = appCursor;
            break;
        case 5:
            on = reverseVideo;
            break;
        case 6:
            on = originMode;
            break;
        case 7:
            on = autoWrap;
            break;
        case 12:
            on = cursorBlink;
            break;
        case 25:
            on = cursorVisible;
            break;
        case 47, 1047, 1049:
            on = altScreen;
            break;
        case 1000:
            on = mouseMode == MouseMode.click;
            break;
        case 1002:
            on = mouseMode == MouseMode.drag;
            break;
        case 1003:
            on = mouseMode == MouseMode.motion;
            break;
        case 1006:
            on = mouseSgr;
            break;
        case 1004:
            on = focusReporting;
            break;
        case 1007:
            on = alternateScroll;
            break;
        case 2004:
            on = bracketedPaste;
            break;
        case 2026:
            on = syncOutput;
            break;
        default:
            return 0;
        }
        return on ? 1 : 2;
    }

    /// CSI > ... : questions about the terminal itself.
    private void queryCsi(const Action a) pure @safe
    {
        if (a.intermediate)
            return;
        switch (a.ch)
        {
        case 'c': // secondary device attributes
            response ~= "\x1b[>1;10;0c";
            break;
        case 'q': // XTVERSION: name and version
            response ~= "\x1bP>|tatty 0.3.0\x1b\\";
            break;
        case 'm': // xterm's modifyOtherKeys
            if (a.param(0, 0) == 4)
                modifyOtherKeys = a.count > 1 ? clampTo(a.params[1], 0, 2) : 0;
            break;
        case 'u':
            {
                auto stack = altScreen ? &keyFlagsAlt : &keyFlagsMain;
                if (stack.length >= 16) // keep the stack small
                    *stack = (*stack)[1 .. $];
                *stack ~= a.param(0, 0) & 31;
                break;
            }
        default:
            break;
        }
    }

    private void keyboardCsi(const Action a) pure nothrow @safe
    {
        if (a.ch != 'u' || a.intermediate)
            return;
        auto stack = altScreen ? &keyFlagsAlt : &keyFlagsMain;
        if (a.prefix == '<')
        {
            const n = a.param(0, 1);
            *stack = (*stack)[0 .. n >= stack.length ? 0 : stack.length - n];
            return;
        }
        const flags = a.param(0, 0) & 31;
        const mode = a.param(1, 1);
        if (stack.length == 0)
            *stack ~= 0;
        auto current = &(*stack)[$ - 1];
        if (mode == 1)
            *current = flags;
        else if (mode == 2)
            *current |= flags;
        else if (mode == 3)
            *current &= ~flags;
    }

    private void sgr(const Action a) pure nothrow @safe @nogc
    {
        if (a.count == 0)
        {
            resetPen();
            return;
        }
        for (int i = 0; i < a.count; i++)
        {
            const p = a.params[i];
            switch (p)
            {
            case 0:
                resetPen();
                break;
            case 1:
                pen.attrs |= Attr.bold;
                break;
            case 2:
                pen.attrs |= Attr.dim;
                break;
            case 3:
                pen.attrs |= Attr.italic;
                break;
            case 4: // 4 or 4:N
                if (i + 1 < a.count && a.colon[i + 1])
                {
                    pen.underline = cast(Underline) clampTo(a.params[i + 1], 0, 5);
                    i++;
                }
                else
                    pen.underline = Underline.single;
                break;
            case 5, 6:
                pen.attrs |= Attr.blink;
                break;
            case 7:
                pen.attrs |= Attr.inverse;
                break;
            case 8:
                pen.attrs |= Attr.invisible;
                break;
            case 9:
                pen.attrs |= Attr.strike;
                break;
            case 21:
                pen.underline = Underline.double_;
                break;
            case 22:
                pen.attrs &= ~(Attr.bold | Attr.dim);
                break;
            case 23:
                pen.attrs &= ~Attr.italic;
                break;
            case 24:
                pen.underline = Underline.none;
                break;
            case 25:
                pen.attrs &= ~Attr.blink;
                break;
            case 27:
                pen.attrs &= ~Attr.inverse;
                break;
            case 28:
                pen.attrs &= ~Attr.invisible;
                break;
            case 29:
                pen.attrs &= ~Attr.strike;
                break;
            case 30: .. case 37:
                pen.fg = Color.indexed(p - 30);
                break;
            case 38:
                i += extendedColor(a, i, pen.fg);
                break;
            case 39:
                pen.fg = Color.init;
                break;
            case 40: .. case 47:
                pen.bg = Color.indexed(p - 40);
                break;
            case 48:
                i += extendedColor(a, i, pen.bg);
                break;
            case 49:
                pen.bg = Color.init;
                break;
            case 53:
                pen.attrs |= Attr.overline;
                break;
            case 55:
                pen.attrs &= ~Attr.overline;
                break;
            case 58:
                i += extendedColor(a, i, pen.underlineColor);
                break;
            case 59:
                pen.underlineColor = Color.init;
                break;
            case 90: .. case 97:
                pen.fg = Color.indexed(p - 90 + 8);
                break;
            case 100: .. case 107:
                pen.bg = Color.indexed(p - 100 + 8);
                break;
            default:
                break;
            }
        }
    }

    private void resetPen() pure nothrow @safe @nogc
    {
        const link = pen.link;
        pen = Cell.init;
        pen.link = link;
    }

    /// 38;5;N (256 colors) or 38;2;R;G;B. Returns how many parameters it used.
    private static int extendedColor(const Action a, int i, ref Color target) pure nothrow @safe @nogc
    {
        if (i + 1 >= a.count)
            return 0;
        const kind = a.params[i + 1];
        if (kind == 5 && i + 2 < a.count)
        {
            target = Color.indexed(a.params[i + 2]);
            return 2;
        }
        if (kind == 2)
        {
            // The colon form may carry an empty "color space" field first.
            int j = i + 2;
            if (a.colon[i + 1] && i + 5 < a.count && a.colon[i + 5])
                j++;
            if (j + 2 < a.count)
            {
                target = Color.rgb(a.params[j], a.params[j + 1], a.params[j + 2]);
                return j + 2 - i;
            }
        }
        return a.count; // incomplete: ignore the rest
    }

    private void osc(const(char)[] s) pure @safe
    {
        size_t semi = 0;
        while (semi < s.length && s[semi] != ';')
            semi++;
        int number;
        try
            number = s[0 .. semi].to!int;
        catch (Exception)
            return;
        const rest = semi < s.length ? s[semi + 1 .. $] : "";

        switch (number)
        {
        case 0, 2: // window title
            title = rest.idup;
            titleChanged = true;
            break;
        case 4: // palette: 4;N;spec;N;spec...
            oscPalette(rest);
            allDirty = true;
            break;
        case 7: // working directory
            cwd = pathFromUrl(rest, cwdHost);
            break;
        case 8: // hyperlink: 8;params;URI
            oscLink(rest);
            break;
        case 9:
            // ConEmu uses "9;N;..." for other things (9;4 is a
            // progress bar, sent by systemd among others): skip those.
            if (!isConEmuCommand(rest))
                notify(Notification(null, rest.idup));
            break;
        case 10, 11, 12: // text, background, cursor
            oscDynamicColor(number, rest);
            allDirty = true;
            break;
        case 52: // copy to the clipboard
            oscClipboard(rest);
            break;
        case 104: // reset palette entries
            if (rest.length == 0)
                foreach (i, ref p; palette)
                    p = paletteEntry(theme, cast(int) i);
            else
                foreach (part; splitOn(rest, ';'))
                {
                    const n = toIndex(part);
                    if (n >= 0)
                        palette[n] = paletteEntry(theme, n);
                }
            allDirty = true;
            break;
        case 110:
            defaultFg = theme.foreground;
            allDirty = true;
            break;
        case 111:
            defaultBg = theme.background;
            allDirty = true;
            break;
        case 112:
            cursorColor = theme.cursor;
            break;
        case 777:
        {
            auto parts = splitOn(rest, ';');
            if (parts.length >= 2 && parts[0] == "notify")
            {
                import std.array : join;
                notify(Notification(parts[1].idup,
                                    parts.length > 2 ? parts[2 .. $].join(";").idup : null));
            }
            break;
        }
        case 99:
            oscNotification(rest);
            break;
        case 133:
            shellMark(rest);
            break;
        default:
            break;
        }
    }

    private void oscPalette(const(char)[] rest) pure @safe
    {
        auto parts = splitOn(rest, ';');
        for (size_t i = 0; i + 1 < parts.length; i += 2)
        {
            const n = toIndex(parts[i]);
            if (n < 0)
                continue;
            if (parts[i + 1] == "?")
                response ~= text("\x1b]4;", n, ";", colorSpec(palette[n]), "\x1b\\");
            else
            {
                uint c;
                if (parseColor(parts[i + 1], c))
                    palette[n] = c;
            }
        }
    }

    private void oscDynamicColor(int number, const(char)[] rest) pure @safe
    {
        // "11;?" asks; "11;#1e1e2e" sets. Several may follow: "10;?;?".
        foreach (part; splitOn(rest, ';'))
        {
            if (number > 12)
                break;
            uint* target = number == 10 ? &defaultFg : number == 11 ? &defaultBg : &cursorColor;
            if (part == "?")
                response ~= text("\x1b]", number, ";", colorSpec(*target), "\x1b\\");
            else
            {
                uint c;
                if (parseColor(part, c))
                    *target = c;
            }
            number++;
        }
    }

    private void oscLink(const(char)[] rest) pure nothrow @safe
    {
        size_t semi = 0;
        while (semi < rest.length && rest[semi] != ';')
            semi++;
        const uri = semi < rest.length ? rest[semi + 1 .. $] : "";
        if (uri.length == 0 || uri.length > 4096)
        {
            pen.link = 0;
            return;
        }
        if (auto id = uri in linkIds)
            pen.link = *id;
        else
        {
            links ~= uri.idup;
            pen.link = cast(uint) links.length;
            linkIds[links[$ - 1]] = pen.link;
        }
    }

    private void shellMark(const(char)[] rest) pure @safe
    {
        if (altScreen || rest.length == 0)
            return;
        switch (rest[0])
        {
        case 'A':
            grid[y].mark = Mark.prompt;
            grid[y].status = -1;
            promptId = idOf(historySize + y);
            havePrompt = true;
            running = false;
            touch(y);
            break;
        case 'C':
            outputStartId = idOf(historySize + y);
            outputStartCol = x;
            running = true;
            commandStarted = true;
            break;
        case 'D':
            // Without C no command ran (an empty Enter): nothing to note.
            if (!running)
                break;
            running = false;
            short status = -1;
            if (rest.length > 2 && rest[1] == ';')
            {
                try
                {
                    auto code = splitOn(rest[2 .. $], ';')[0].to!int;
                    status = cast(short)(code < 0 || code > 255 ? 255 : code);
                }
                catch (Exception)
                {
                }
            }
            const index = havePrompt ? indexOf(promptId) : -1;
            if (index >= 0)
            {
                lineRef(index).status = status;
                allDirty = true; // the prompt may be anywhere
            }
            lastExitStatus = status;
            lastOutput = OutputRange(outputStartId, idOf(historySize + y), outputStartCol, x);
            haveLastOutput = true;
            commandFinished = true;
            break;
        default:
            break;
        }
    }

    /// Queues a notification, cleaned up: control characters could do
    /// odd things in the notification service, and huge texts are cut.
    private void notify(Notification n) pure @safe
    {
        n.title = cleanText(n.title, 200);
        n.body = cleanText(n.body, 1000);
        if ((n.title.length || n.body.length) && notifications.length < 16)
            notifications ~= n;
    }

    private void oscNotification(const(char)[] rest) pure @safe
    {
        size_t semi = 0;
        while (semi < rest.length && rest[semi] != ';')
            semi++;
        const meta = rest[0 .. semi];
        const(char)[] payload = semi < rest.length ? rest[semi + 1 .. $] : "";

        string id = "0", part = "title";
        bool done = true, base64;
        Notification extra;
        foreach (kv; splitOn(meta, ':'))
        {
            if (kv.length < 2 || kv[1] != '=')
                continue;
            const v = kv[2 .. $];
            switch (kv[0])
            {
                case 'i': id = v.idup; break;
                case 'd': done = v != "0"; break;
                case 'p': part = v.idup; break;
                case 'e': base64 = v == "1"; break;
                case 'o': extra.onlyUnfocused = v != "always"; break;
                case 'u': extra.urgency = v == "0" ? 0 : v == "2" ? 2 : 1; break;
                default: break;
            }
        }
        if (part != "title" && part != "body")
            return;                    // queries and other parts: not supported
        if (base64)
        {
            import std.base64 : Base64;
            try
                payload = cast(const(char)[]) Base64.decode(payload);
            catch (Exception)
                return;
        }
        if (partialNotifications.length > 8 && id !in partialNotifications)
            return;                    // too many unfinished ones
        auto n = id in partialNotifications ? partialNotifications[id] : extra;
        if (meta.length)
        {
            n.urgency = extra.urgency;
            n.onlyUnfocused = extra.onlyUnfocused;
        }
        if (part == "title")
            n.title ~= payload.idup;
        else
            n.body ~= payload.idup;
        if (done)
        {
            partialNotifications.remove(id);
            notify(n);
        }
        else
            partialNotifications[id] = n;
    }
    
    /// Like lineAt, but the line can be changed.
    private ref Line lineRef(size_t index) return pure nothrow @safe @nogc
    {
        const h = historySize;
        if (index < h)
            return history[(historyStart + index) % history.length];
        return grid[index - h];
    }

    /// The index of the nearest prompt line before (`step` = -1) or after
    /// (+1) line `from`, or -1.
    long findPrompt(size_t from, int step) const pure nothrow @safe @nogc
    {
        long i = cast(long) from + step;
        for (; i >= 0 && i < cast(long) lineCount; i += step)
            if (lineAt(cast(size_t) i).mark == Mark.prompt)
                return i;
        return -1;
    }

    private void oscClipboard(const(char)[] rest) pure @safe
    {
        import std.base64 : Base64;

        size_t semi = 0;
        while (semi < rest.length && rest[semi] != ';')
            semi++;
        if (semi >= rest.length)
            return;
        const targets = rest[0 .. semi], data = rest[semi + 1 .. $];
        if (data == "?")
            return;
        try
        {
            // Bytes to text: .idup makes an immutable copy, which is
            // what a string is, without an unsafe cast.
            clipboardText = (cast(const(char)[]) Base64.decode(data)).idup;
        }
        catch (Exception)
            return;
        clipboardPrimary = targets.length > 0 && targets[0] == 'p';
        clipboardPending = true;
    }
}

private const(char)[][] splitOn(const(char)[] s, char sep) pure nothrow @safe
{
    const(char)[][] parts;
    size_t from = 0;
    foreach (i, c; s)
        if (c == sep)
        {
            parts ~= s[from .. i];
            from = i + 1;
        }
    parts ~= s[from .. $];
    return parts;
}

private int toIndex(const(char)[] s) pure nothrow @safe
{
    try
    {
        const n = s.to!int;
        return n >= 0 && n < 256 ? n : -1;
    }
    catch (Exception)
        return -1;
}

private string pathFromUrl(const(char)[] url, out string host) pure @safe
{
    import std.uri : decode;
    enum prefix = "file://";
    if (url.length < prefix.length || url[0 .. prefix.length] != prefix)
        return null;
    auto rest = url[prefix.length .. $];
    size_t slash = 0;
    while (slash < rest.length && rest[slash] != '/')
        slash++;
    host  = rest[0 ..  slash].idup;
    try
        return decode(rest[slash .. $].idup);
    catch (Exception)
        return null;
}

/// "4;1;50" (a number, then ';'): ConEmu's commands, not a message.
private bool isConEmuCommand(const(char)[] s) pure nothrow @safe @nogc
{
    size_t i = 0;
    while (i < s.length && s[i] >= '0' && s[i] <= '9')
        i++;
    return i > 0 && (i == s.length || s[i] == ';');
}

/// Without control characters and at most `max` characters long.
private string cleanText(string s, size_t max) pure @safe
{
    import std.utf : byDchar;
    string r;
    size_t n;
    foreach (dchar c; s.byDchar)
    {
        if (c < 0x20 || c == 0x7F || (c >= 0x80 && c < 0xA0))
            c = ' ';
        if (++n > max)
        {
            r ~= "…";
            break;
        }
        r ~= c;
    }
    return r;
}

/// The format terminals use to answer color questions: rgb:RRRR/GGGG/BBBB.
private string colorSpec(uint c) pure @safe
{
    import std.format : format;

    const r = c >> 16 & 255, g = c >> 8 & 255, b = c & 255;
    return format("rgb:%02x%02x/%02x%02x/%02x%02x", r, r, g, g, b, b);
}

/// Accepts "#RRGGBB" and "rgb:R/G/B" with 1 to 4 hex digits per part.
bool parseColor(const(char)[] s, out uint color) pure nothrow @safe
{
    static int hex(char c)
    {
        if (c >= '0' && c <= '9')
            return c - '0';
        if (c >= 'a' && c <= 'f')
            return c - 'a' + 10;
        if (c >= 'A' && c <= 'F')
            return c - 'A' + 10;
        return -1;
    }

    if (s.length == 7 && s[0] == '#')
    {
        uint v;
        foreach (c; s[1 .. $])
        {
            const h = hex(c);
            if (h < 0)
                return false;
            v = v << 4 | h;
        }
        color = v;
        return true;
    }

    if (s.length > 4 && s[0 .. 4] == "rgb:")
    {
        auto parts = splitOn(s[4 .. $], '/');
        if (parts.length != 3)
            return false;
        uint v;
        foreach (part; parts)
        {
            if (part.length < 1 || part.length > 4)
                return false;
            uint n;
            foreach (c; part)
            {
                const h = hex(c);
                if (h < 0)
                    return false;
                n = n << 4 | h;
            }
            // Scale 1-4 digits to 8 bits: "f" and "ffff" both mean 255.
            const max = (1u << (4 * part.length)) - 1;
            v = v << 8 | (n * 255 + max / 2) / max;
        }
        color = v;
        return true;
    }
    return false;
}
