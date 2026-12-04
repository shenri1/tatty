/// Terminal state: cell grids, cursor, modes and colors.
/// Receives actions from the parser and changes only itself.
module screen;

import parser : Action, Kind, Parser;
import std.conv : text, to;

struct Color {
    uint value;

    static Color rgb(uint r, uint g, uint b) pure nothrow @safe @nogc {
        return Color(0x0100_0000 | (r & 255) << 16 | (g & 255) << 8 | (b & 255));
    }

    static Color indexed(int n) pure nothrow @safe @nogc {
        return Color(0x0200_0000 | (n & 255));
    }

    bool isDefault() const pure nothrow @safe @nogc { return value == 0; }
    bool isIndexed() const pure nothrow @safe @nogc { return value >> 24 == 2; }
    int index() const pure nothrow @safe @nogc { return value & 255; }
    uint rgbValue() const pure nothrow @safe @nogc { return value & 0xFF_FFFF; }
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
uint defaultPaletteEntry(int n) pure nothrow @safe @nogc {
    if (n < 16)
        return themeAnsi[n];
    if (n < 232){
        static uint level(int v) { return v == 0 ? 0 : 55 + v * 40; }
        const i = n - 16;
        return level(i / 36) << 16 | level(i / 6 % 6) << 8 | level(i % 6);
    }
    const gray = 8 + (n - 232) * 10;
    return gray << 16 | gray << 8 | gray;
}

enum Attr : ushort {
    bold = 1, dim = 2, italic = 4, blink = 8, inverse = 16, invisible = 32, strike = 64, overline = 128,
}

enum Underline : ubyte { none, single, double_, curly, dotted, dashed }

struct Cell {
    dchar ch = ' ';
    Color fg, bg;
    Color underlineColor;
    ushort attrs;
    Underline underline;

    bool has(Attr a) const pure nothrow @safe @nogc { return (attrs & a) != 0; }
}

enum CursorShape : ubyte { block, underline, bar }

enum MouseMode : ubyte { none, click, drag, motion }

private int clampTo(int v, int lo, int hi) pure nothrow @safe @nogc {
    return v < lo ? lo : v > hi ? hi : v;
}

/// What DECSC (ESC 7) saves and DECRC (ESC 8) restores
private struct SavedCursor {
    int x, y;
    Cell pen;
    bool pendingWrap, originMode;
    bool[2] lineDrawing;
    int charset;
}

private dchar decGraphics(dchar c) pure nothrow @safe @nogc
{
    static immutable dchar[] table = [
        ' ', '◆', '▒', '␉', '␌', '␍', '␊', '°',
        '±', '␤', '␋', '┘', '┐', '┌', '└', '┼',
        '⎺', '⎻', '─', '⎼', '⎽', '├', '┤', '┴',
        '┬', '│', '≤', '≥', 'π', '≠', '£', '·',
    ];
    return c >= 0x5F && c <= 0x7E ? table[c - 0x5F] : c;
}

struct Screen {
    int cols, rows;
    Cell[] cells;                // visible grid, row after row
    private Cell[] otherCells;
    int x, y;                    // cursor

    // Modes the rest of program reads, its a lot.
    bool cursorVisible = true;
    bool cursorBlink;
    CursorShape cursorShape;
    bool appCursor;             // arrow keys in "application" mode
    bool appKeypad;
    bool bracketedPaste;        // wrap pasted text in markers (?2004)
    bool focusReporting;        // tell the program about focus (?1004)
    bool syncOutput;            // the program is drawing: hold frames (?2026)
    bool altScreen;             // the alternate grid is active
    bool reverseVideo;          // whole screen in inverse colors (?5)
    MouseMode mouseMode;
    bool mouseSgr;              // mouse reports in SGR format (?1006)

    // Colors, which programs may change with OSC 4/10/11/12.
    uint[256] palette;
    uint defaultFg = themeFg, defaultBg = themeBg, cursorColor = themeCursor;

    string title = "tatty";
    bool titleChanged;
    bool bell;
    string response;

    // Pixel sizes, filled in by the app, for programs that ask
    int cellWidth, cellHeight;

    private Cell pen;            // now its cell not pen
    private bool pendingWrap;    // wrote into the last column
    private bool originMode, autoWrap = true, insertMode, newLineMode;
    private int top, bottom; 
    private bool[] tabs;
    private bool[2] lineDrawing;
    private int charset;
    private SavedCursor savedMain, savedAlt;
    private dchar lastPrinted = ' ';

    this(int cols, int rows) pure nothrow @safe {
        this.cols = cols;
        this.rows = rows;
        cells = new Cell[cols * rows];
        otherCells = new Cell[cols * rows];
        foreach (i, ref p; palette)
            p = defaultPaletteEntry(cast(int) i);
        bottom = rows - 1;
        resetTabs();
    }

    ref inout(Cell) cell(int cx, int cy) inout pure nothrow @safe @nogc {
        return cells[cy * cols + cx];
    }

    /// Turns a color into 0xRRGGBB using current palette
    uint resolve(Color c, bool foreground) const pure nothrow @safe @nogc {
        if (c.isDefault)
            return foreground ? defaultFg : defaultBg;
        if (c.isIndexed)
            return palette[c.index];
        return c.rgbValue;
    }    
    
    /// Text of one row without trailing spaces (handy in tests).
    string line(int n) const pure @safe {
        string s;
        foreach (c; 0 .. cols)
            s ~= text(cell(c, n).ch);
        while (s.length > 0 && s[$ - 1] == ' ')
            s = s[0 .. $ - 1];
        return s;
    }

    void resize(int newCols, int newRows) pure nothrow @safe {
        // On the main grid, rows that no longer fit are dropped from the
        // top, so the cursor's row stays visible.
        const skip = !altScreen && y >= newRows ? y - newRows + 1 : 0;
        cells = copyGrid(cells, newCols, newRows, skip);
        otherCells = copyGrid(otherCells, newCols, newRows, 0);
        cols = newCols;
        rows = newRows;
        x = clampTo(x, 0, cols - 1);
        y = clampTo(y - skip, 0, rows - 1);
        top = 0;
        bottom = rows - 1;
        pendingWrap = false;
        resetTabs();
        foreach (s; [&savedMain, &savedAlt]) {
            s.x = clampTo(s.x, 0, cols - 1);
            s.y = clampTo(s.y, 0, rows - 1);
        }
    }

    private Cell[] copyGrid(const Cell[] old, int newCols, int newRows, int skip) const pure nothrow @safe {
        auto fresh = new Cell[newCols * newRows];
        for (int r = 0; r < newRows && r + skip < rows; r++)
            for (int c = 0; c < newCols && c < cols; c++)
                fresh[r * newCols + c] = old[(r + skip) * cols + c];
        return fresh; 
    } 
    
    void apply(const Action a) pure @safe {
        final switch (a.kind) {
            case Kind.none:    break;
            case Kind.print:   put(a.ch); break;
            case Kind.control: control(a.ch); break;
            case Kind.esc:     escape(a); break;
            case Kind.csi:     csi(a); break;
            case Kind.osc:     osc(a.text); break;
        }
    }

   
    private void put(dchar ch) pure nothrow @safe @nogc {
        if (lineDrawing[charset])
            ch = decGraphics(ch);
    
        if (pendingWrap && autoWrap) {
            x = 0;
            lineFeed();
        }

        pendingWrap = false;

        if (insertMode) {               // rest to the right
            const start = y * cols + x, end = (y + 1) * cols;
            foreach_reverse (i; start + 1 .. end)
                cells[i] = cells[i - 1];
        }

        Cell c = pen;
        c.ch = ch;
        cell(x, y) = c;
        lastPrinted = ch;

        if (x == cols - 1)
            pendingWrap = true;
        else
            x++;
    }

    private void control(dchar c) pure nothrow @safe @nogc {
        switch (c) {
            case 0x07:             bell = true; break;
            case '\b':             moveTo(x - 1, y); break;
            case '\t':             tab(1); break;
            case '\n', '\v', '\f':
                if (newLineMode)
                    x = 0;
                lineFeed();
                break;
            case '\r':             moveTo(0, y); break;
            case 0x0E:             charset = 1; break;
            case 0x0F:             charset = 0; break;
            default:               break;
        }
    }

    private void moveTo(int nx, int ny) pure nothrow @safe @nogc {
        x = clampTo(nx, 0, cols - 1);
        y = clampTo(ny, 0, rows - 1);
        pendingWrap = false;
    }

    private void moveToOrigin(int nx, int ny) pure nothrow @safe @nogc {
        if (originMode)
            moveTo(nx, clampTo(ny + top, top, bottom));
        else
            moveTo(nx, ny);
    }
    
    private void moveVertical(int n) pure nothrow @safe @nogc {
        int ny = y + n;
        if (y >= top && y <= bottom)
            ny = clampTo(ny, top, bottom);
        moveTo(x, ny);
    }
    
    private void lineFeed() pure nothrow @safe @nogc {
        pendingWrap = false;
        if (y == bottom)
            scrollUp(top, bottom, 1);
        else if (y < rows - 1)
            y++;
    }

    private void reverseIndex() pure nothrow @safe @nogc {
        pendingWrap = false;
        if (y == top)
            scrollDown(top, bottom, 1);
        else if (y > 0)
            y--;
    }

    private void tab(int n) pure nothrow @safe @nogc {
        while (n-- > 0 && x < cols - 1){
            x++;
            while (x < cols - 1 && !tabs[x])
                x++;
        }
        pendingWrap = false;
    }

    private void backTab(int n) pure nothrow @safe @nogc {
        while (n-- > 0 && x > 0 ){
            x--;
            while (x < 0 && !tabs[x])
                x++;
        }
        pendingWrap = false;
    }

    private void resetTabs() pure nothrow @safe {
        tabs = new bool[cols];
        for (int i = 8; i < cols; i+=8)
            tabs[i] = true;
    }

    private void saveCursor() pure nothrow @safe @nogc {
        auto s = altScreen ? &savedAlt : &savedMain;
        *s = SavedCursor(x, y, pen, pendingWrap, originMode, lineDrawing, charset);
    }
    
    private void restoreCursor() pure nothrow @safe @nogc {
        auto s = altScreen ? savedAlt : savedMain;
        pen = s.pen;
        originMode = s.originMode;
        lineDrawing = s.lineDrawing;
        charset = s.charset;
        moveTo(s.x, s.y);
        pendingWrap = s.pendingWrap;
    }

    /// Empty cell using the current background color.
    private Cell blank() const pure nothrow @safe @nogc {
        Cell c;
        c.bg = pen.bg;
        return c;
    }

    /// Erases positions from `from` up to (not including) `to`.
    private void erase(int from, int to) pure nothrow @safe @nogc {
        if (from < to)
            cells[from .. to] = blank();
        pendingWrap = false;
    }

    private void scrollUp(int from, int to, int n) pure nothrow @safe @nogc {
        n = clampTo(n, 0, to - from + 1);
        foreach_reverse (r; from .. to - n + 1)
            cells[r * cols .. (r + 1) * cols] = cells[(r + n) * cols .. (r + n + 1) * cols];
        erase((to - n + 1) * cols, (to + 1) * cols);
    }

    private void scrollDown(int from, int to, int n) pure nothrow @safe @nogc {
        n = clampTo(n, 0, to - from + 1);
        foreach_reverse (r; from + n .. to + 1)
            cells[r * cols .. (r + 1) * cols] = cells[(r - n) * cols .. (r - n + 1) * cols];
        erase(from * cols, (from + n) * cols);
    }

    private void switchScreen(bool alternate, bool clear, bool keepCursor) pure nothrow @safe @nogc {
        if (alternate == altScreen)
            return;
        if (keepCursor && alternate)
            saveCursor();
        auto t = cells;
        cells = otherCells;
        otherCells = t;
        altScreen = alternate;
        if (clear && alternate)
            cells[] = blank();
        if (keepCursor && !alternate)
            restoreCursor();
        top = 0;
        bottom = rows - 1;
    }

    private void escape(const Action a) pure nothrow @safe {
    if (a.intermediate == '(' || a.intermediate == ')') {
           // Designate G0 or G1: '0' is line drawing, anything else ASCII.
           lineDrawing[a.intermediate == '(' ? 0 : 1] = a.ch == '0';
           return;
       }
       if (a.intermediate == '#') {
           if (a.ch == '8') {                       // DECALN: fill with 'E'
               Cell e;
               e.ch = 'E';
               cells[] = e;
               moveTo(0, 0);
           }
           return;
       }
       if (a.intermediate)
           return;

       switch (a.ch) {
           case '7': saveCursor(); break;
           case '8': restoreCursor(); break;
           case 'D': lineFeed(); break;
           case 'E': x = 0; lineFeed(); break;
           case 'H': tabs[x] = true; break;
           case 'M': reverseIndex(); break;
           case '=': appKeypad = true; break;
           case '>': appKeypad = false; break;
           case 'c': fullReset(); break;
           default:  break;
       }
    }

    private void fullReset() pure nothrow @safe {
        const cw = cellWidth, ch = cellHeight;
        this = Screen(cols, rows);
        cellWidth = ch;
        cellHeight = cw;
        titleChanged = true;
    }

    private void csi(const Action a) pure @safe {
        if (a.prefix == '?')
            return privateCsi(a);
        if (a.prefix == '>')
            return queryCsi(a);
        if (a.prefix)
            return;
    
        if (a.intermediate == ' ' && a.ch == 'q') {  // DECSCUSR: cursor shape
            const n = a.param(0, 0);
            cursorShape = n <= 2 ? CursorShape.block
                        : n <= 4 ? CursorShape.underline : CursorShape.bar;
            cursorBlink = n == 0 || n % 2 == 1;
            return;
        }
        if (a.intermediate == '!' && a.ch == 'p') {  // DECSTR: soft reset
            pen = Cell.init;
            originMode = insertMode = false;
            autoWrap = cursorVisible = true;
            top = 0;
            bottom = rows - 1;
            lineDrawing = [false, false];
            charset = 0;
            return;
        }
        if (a.intermediate == '$' && a.ch == 'p') { // DECRQM for ANSI modes
            const m = a.param(0, 0);
            const state = m == 4 ? (insertMode ? 1 : 2)
                        : m == 20 ? (newLineMode ? 1 : 2) : 0;
            response ~= text("\x1b[", m, ";", state, "$y");
            return;
        }
        if (a.intermediate)
            return;
    
        const n = a.param(0, 1);
        const pos = y * cols + x;                  // cursor position
        const start = y * cols;                    // start of the row
        const end = start + cols;                  // end of the row
    
        switch (a.ch) {
            case 'A':      moveVertical(-n); break;
            case 'B', 'e': moveVertical(n); break;
            case 'C', 'a': moveTo(x + n, y); break;
            case 'D':      moveTo(x - n, y); break;
            case 'E':      moveVertical(n); x = 0; break;
            case 'F':      moveVertical(-n); x = 0; break;
            case 'G', '`': moveTo(n - 1, y); break;
            case 'd':      moveToOrigin(x, n - 1); break;
            case 'H', 'f': moveToOrigin(a.param(1, 1) - 1, n - 1); break;
            case 'I':      tab(n); break;
            case 'Z':      backTab(n); break;
    
            case 'J':                              // erase in display
                switch (a.param(0, 0)) {
                    case 0: erase(pos, cast(int) cells.length); break;
                    case 1: erase(0, pos + 1); break;
                    case 2: erase(0, cast(int) cells.length); break;
                    default: break;                // 3: scrollback (stage 1)
                }
                break;
    
            case 'K':                              // erase in line
                switch (a.param(0, 0)) {
                    case 0: erase(pos, end); break;
                    case 1: erase(start, pos + 1); break;
                    case 2: erase(start, end); break;
                    default: break;
                }
                break;
    
            case 'X':                              // erase n cells
                erase(pos, pos + clampTo(n, 1, end - pos));
                break;
    
            case '@': {                              // insert blanks
                const k = clampTo(n, 1, end - pos);
                foreach_reverse (i; pos + k .. end)
                    cells[i] = cells[i - k];
                erase(pos, pos + k);
                break;
            }
    
            case 'P': {                              // delete characters
                const k = clampTo(n, 1, end - pos);
                foreach (i; pos .. end - k)
                    cells[i] = cells[i + k];
                erase(end - k, end);
                break;
            }
    
            case 'L':                              // insert lines
                if (y >= top && y <= bottom) {
                    scrollDown(y, bottom, n);
                    x = 0;
                }
                break;
    
            case 'M':                              // delete lines
                if (y >= top && y <= bottom) {
                    scrollUp(y, bottom, n);
                    x = 0;
                }
                break;
    
            case 'S': scrollUp(top, bottom, n); break;
            case 'T': scrollDown(top, bottom, n); break;
    
            case 'b':                              // repeat the last character
                foreach (i; 0 .. clampTo(n, 1, cols * rows))
                    put(lastPrinted);
                break;
    
            case 'r': {                             // scrolling region
                const t = a.param(0, 1) - 1;
                const b = a.param(1, rows) - 1;
                if (t < b && b < rows) {
                    top = t;
                    bottom = b;
                    moveToOrigin(0, 0);
                }
                break;
            }
    
            case 'g':                              // clear tab stops
                if (a.param(0, 0) == 0)
                    tabs[x] = false;
                else if (a.param(0, 0) == 3)
                    tabs[] = false;
                break;
    
            case 'h', 'l':                         // ANSI modes
                foreach (m; a.params[0 .. a.count]) {
                    if (m == 4)
                        insertMode = a.ch == 'h';
                    else if (m == 20)
                        newLineMode = a.ch == 'h';
                }
                break;
    
            case 'm': sgr(a); break;
            case 's': saveCursor(); break;
            case 'u': restoreCursor(); break;
    
            case 'n':                              // the program wants to know
                if (a.param(0, 0) == 5)
                    response ~= "\x1b[0n";
                else if (a.param(0, 0) == 6) {
                    const row = originMode ? y - top : y;
                    response ~= text("\x1b[", row + 1, ";", x + 1, "R");
                }
                break;
    
            case 'c':                              // "what terminal are you?"
                if (a.param(0, 0) == 0)
                    response ~= "\x1b[?62;22c";    // VT220 with ANSI colors
                break;
    
            case 't':                              // window size reports
                switch (a.param(0, 0)) {
                    case 14:
                        response ~= text("\x1b[4;", rows * cellHeight, ";",
                                         cols * cellWidth, "t");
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
        default: break;
        }
    }

    private void privateCsi(const Action a) pure @safe {
        if (a.intermediate == '$' && a.ch == 'p') {
            const m = a.param(0, 0);
            const state = modeState(m);
            response ~= text("\x1b[?", m, ";", state, "$y");
            return;
        }
        if (a.intermediate || (a.ch != 'h' && a.ch != 'l'))
            return;
        const on = a.ch == 'h';
        foreach (m; a.params[0 .. a.count])
            setMode(m, on);
    }

    private void setMode(int mode, bool on) pure nothrow @safe @nogc {
            switch (mode) {
                case 1:    appCursor = on; break;
                case 5:    reverseVideo = on; break;
                case 6:    originMode = on; moveToOrigin(0, 0); break;
                case 7:    autoWrap = on; break;
                case 12:   cursorBlink = on; break;
                case 25:   cursorVisible = on; break;
                case 47:
                case 1047: switchScreen(on, on, false); break;
                case 1048: if (on) saveCursor(); else restoreCursor(); break;
                case 1049: switchScreen(on, true, true); break;
                case 1000: mouseMode = on ? MouseMode.click : MouseMode.none; break;
                case 1002: mouseMode = on ? MouseMode.drag : MouseMode.none; break;
                case 1003: mouseMode = on ? MouseMode.motion : MouseMode.none; break;
                case 1006: mouseSgr = on; break;
                case 1004: focusReporting = on; break;
                case 2004: bracketedPaste = on; break;
                case 2026: syncOutput = on; break;
                default:   break;
            }
        }
    
        /// For DECRQM: 1 = on, 2 = off, 0 = unknown mode.
    private int modeState(int mode) const pure nothrow @safe @nogc {
        bool on;
        switch (mode) {
            case 1:    on = appCursor; break;
            case 5:    on = reverseVideo; break;
            case 6:    on = originMode; break;
            case 7:    on = autoWrap; break;
            case 12:   on = cursorBlink; break;
            case 25:   on = cursorVisible; break;
            case 47, 1047, 1049: on = altScreen; break;
            case 1000: on = mouseMode == MouseMode.click; break;
            case 1002: on = mouseMode == MouseMode.drag; break;
            case 1003: on = mouseMode == MouseMode.motion; break;
            case 1006: on = mouseSgr; break;
            case 1004: on = focusReporting; break;
            case 2004: on = bracketedPaste; break;
            case 2026: on = syncOutput; break;
            default:   return 0;
        }
        return on ? 1 : 2;
    }
    
    /// CSI > ... : questions about the terminal itself.
    private void queryCsi(const Action a) pure @safe {
        if (a.intermediate)
            return;
        if (a.ch == 'c')                           // secondary device attributes
            response ~= "\x1b[>1;10;0c";
        else if (a.ch == 'q')                      // XTVERSION: name and version
            response ~= "\x1bP>|tatty 0.2.0\x1b\\";
    }    

        
    private void sgr(const Action a) pure nothrow @safe @nogc {
    if (a.count == 0) {
          pen = Cell.init;
          return;
    }
      for (int i = 0; i < a.count; i++) {
          const p = a.params[i];
          switch (p) {
              case 0:  pen = Cell.init; break;
              case 1:  pen.attrs |= Attr.bold; break;
              case 2:  pen.attrs |= Attr.dim; break;
              case 3:  pen.attrs |= Attr.italic; break;
              case 4:                                // 4 or 4:N
                  if (i + 1 < a.count && a.colon[i + 1]) {
                      pen.underline = cast(Underline) clampTo(a.params[i + 1], 0, 5);
                      i++;
                  }
                  else
                      pen.underline = Underline.single;
                  break;
              case 5, 6: pen.attrs |= Attr.blink; break;
              case 7:  pen.attrs |= Attr.inverse; break;
              case 8:  pen.attrs |= Attr.invisible; break;
              case 9:  pen.attrs |= Attr.strike; break;
              case 21: pen.underline = Underline.double_; break;
              case 22: pen.attrs &= ~(Attr.bold | Attr.dim); break;
              case 23: pen.attrs &= ~Attr.italic; break;
              case 24: pen.underline = Underline.none; break;
              case 25: pen.attrs &= ~Attr.blink; break;
              case 27: pen.attrs &= ~Attr.inverse; break;
              case 28: pen.attrs &= ~Attr.invisible; break;
              case 29: pen.attrs &= ~Attr.strike; break;
              case 30: .. case 37: pen.fg = Color.indexed(p - 30); break;
              case 38: i += extendedColor(a, i, pen.fg); break;
              case 39: pen.fg = Color.init; break;
              case 40: .. case 47: pen.bg = Color.indexed(p - 40); break;
              case 48: i += extendedColor(a, i, pen.bg); break;
              case 49: pen.bg = Color.init; break;
              case 53: pen.attrs |= Attr.overline; break;
              case 55: pen.attrs &= ~Attr.overline; break;
              case 58: i += extendedColor(a, i, pen.underlineColor); break;
              case 59: pen.underlineColor = Color.init; break;
              case 90: .. case 97: pen.fg = Color.indexed(p - 90 + 8); break;
              case 100: .. case 107: pen.bg = Color.indexed(p - 100 + 8); break;
              default: break;
            }
        }
    }

    /// 38;5;N (256 colors) or 38;2;R;G;B. Returns how many parameters it used.
    private static int extendedColor(const Action a, int i, ref Color target) pure nothrow @safe @nogc {
        if (i + 1 >= a.count)
                return 0;
            const kind = a.params[i + 1];
            if (kind == 5 && i + 2 < a.count) {
                target = Color.indexed(a.params[i + 2]);
                return 2;
            }
            if (kind == 2) {
                // The colon form may carry an empty "color space" field first.
                int j = i + 2;
                if (a.colon[i + 1] && i + 5 < a.count && a.colon[i + 5])
                    j++;
                if (j + 2 < a.count) {
                    target = Color.rgb(a.params[j], a.params[j + 1], a.params[j + 2]);
                    return j + 2 - i;
                }
            }
        return a.count;          // incomplete: ignore the rest
    }

    private void osc(const(char)[] s) pure @safe {
            size_t semi = 0;
            while (semi < s.length && s[semi] != ';')
                semi++;
            int number;
            try
                number = s[0 .. semi].to!int;
            catch (Exception)
                return;
            const rest = semi < s.length ? s[semi + 1 .. $] : "";
    
            switch (number) {
                case 0, 2:                             // window title
                    title = rest.idup;
                    titleChanged = true;
                    break;
                case 4:                                // palette: 4;N;spec;N;spec...
                    oscPalette(rest);
                    break;
                case 10, 11, 12:                       // text, background, cursor
                    oscDynamicColor(number, rest);
                    break;
                case 104:                              // reset palette entries
                    if (rest.length == 0)
                        foreach (i, ref p; palette)
                            p = defaultPaletteEntry(cast(int) i);
                    else
                        foreach (part; splitOn(rest, ';')) {
                            const n = toIndex(part);
                            if (n >= 0)
                                palette[n] = defaultPaletteEntry(n);
                        }
                    break;
                case 110: defaultFg = themeFg; break;
                case 111: defaultBg = themeBg; break;
                case 112: cursorColor = themeCursor; break;
                default:  break;
            }
        }
    
        private void oscPalette(const(char)[] rest) pure @safe {
            auto parts = splitOn(rest, ';');
            for (size_t i = 0; i + 1 < parts.length; i += 2) {
                const n = toIndex(parts[i]);
                if (n < 0)
                    continue;
                if (parts[i + 1] == "?")
                    response ~= text("\x1b]4;", n, ";", colorSpec(palette[n]), "\x1b\\");
                else {
                    uint c;
                    if (parseColor(parts[i + 1], c))
                        palette[n] = c;
                }
            }
        }
    
        private void oscDynamicColor(int number, const(char)[] rest) pure @safe {
            // "11;?" asks; "11;#1e1e2e" sets. Several may follow: "10;?;?".
            foreach (part; splitOn(rest, ';')) {
                if (number > 12)
                    break;
                uint* target = number == 10 ? &defaultFg
                             : number == 11 ? &defaultBg : &cursorColor;
                if (part == "?")
                    response ~= text("\x1b]", number, ";", colorSpec(*target), "\x1b\\");
                else {
                    uint c;
                    if (parseColor(part, c))
                        *target = c;
                }
                number++;
            }
        }
        
    private const(char)[][] splitOn(const(char)[] s, char sep) pure nothrow @safe {
        const(char)[][] parts;
        size_t from = 0;
        foreach (i, c; s)
            if (c == sep) {
                parts ~= s[from .. i];
                from = i + 1;
            }
        parts ~= s[from .. $];
        return parts;
    }
    
    private int toIndex(const(char)[] s) pure nothrow @safe {
        try {
            const n = s.to!int;
            return n >= 0 && n < 256 ? n : -1;
        }
        catch (Exception)
            return -1;
    }
    
    /// The format terminals use to answer color questions: rgb:RRRR/GGGG/BBBB.
    private string colorSpec(uint c) pure @safe {
        import std.format : format;
        const r = c >> 16 & 255, g = c >> 8 & 255, b = c & 255;
        return format("rgb:%02x%02x/%02x%02x/%02x%02x", r, r, g, g, b, b);
    }
    
    /// Accepts "#RRGGBB" and "rgb:R/G/B" with 1 to 4 hex digits per part.
    bool parseColor(const(char)[] s, out uint color) pure nothrow @safe {
        static int hex(char c) {
            if (c >= '0' && c <= '9') return c - '0';
            if (c >= 'a' && c <= 'f') return c - 'a' + 10;
            if (c >= 'A' && c <= 'F') return c - 'A' + 10;
            return -1;
        }
    
        if (s.length == 7 && s[0] == '#') {
            uint v;
            foreach (c; s[1 .. $]) {
                const h = hex(c);
                if (h < 0)
                    return false;
                v = v << 4 | h;
            }
            color = v;
            return true;
        }
    
        if (s.length > 4 && s[0 .. 4] == "rgb:") {
            auto parts = splitOn(s[4 .. $], '/');
            if (parts.length != 3)
                return false;
            uint v;
            foreach (part; parts) {
                if (part.length < 1 || part.length > 4)
                    return false;
                uint n;
                foreach (c; part) {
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
}

version (unittest) {
    private void feed(ref Screen s, string bytes) pure @safe {
        Parser p;
        foreach (char c; bytes)
            s.apply(p.feed(c));
    }
}

unittest {
    auto s = Screen(5, 3);
    s.feed("abcde");
    assert(s.x == 4 && s.y == 0);        // has not wrapped yet
    s.feed("f");
    assert(s.line(0) == "abcde" && s.line(1) == "f");
}

unittest {// scrolling
    auto s = Screen(5, 2);
    s.feed("one\r\ntwo\r\nthree");
    assert(s.line(0) == "two" && s.line(1) == "three");
}

unittest { // scrolling region: only rows 2 and 3 move
    auto s = Screen(5, 4);
    s.feed("a\r\nb\r\nc\r\nd\x1b[2;3r\x1b[3;1H\nX");
    assert(s.line(0) == "a" && s.line(1) == "c" && s.line(2) == "X" && s.line(3) == "d");
}

unittest { // insert and delete lines inside the region
    auto s = Screen(5, 4);
    s.feed("a\r\nb\r\nc\r\nd\x1b[2;1H\x1b[L");
    assert(s.line(1) == "" && s.line(2) == "b" && s.line(3) == "c");
    s.feed("\x1b[2M");
    assert(s.line(1) == "c" && s.line(2) == "" && s.line(3) == "");
}

unittest { // alternate screen keeps the main one intact
    auto s = Screen(10, 2);
    s.feed("shell$\x1b[?1049h\x1b[Hvim");
    assert(s.altScreen && s.line(0) == "vim");
    s.feed("\x1b[?1049l");
    assert(!s.altScreen && s.line(0) == "shell$" && s.x == 6);
}

unittest { // positioning and erasing
    auto s = Screen(10, 3);
    s.feed("abcdef\x1b[1;3H\x1b[K");
    assert(s.line(0) == "ab");
}

unittest { // inserting and deleting characters
    auto s = Screen(10, 1);
    s.feed("abcd\x1b[1;2H\x1b[2@");
    assert(s.line(0) == "a  bcd");
    s.feed("\x1b[3P");
    assert(s.line(0) == "acd");
}

unittest { // tab stops
    auto s = Screen(20, 1);
    s.feed("a\tb\x1b[3g\x1b[1;4H\x1bH\r\tc");
    assert(s.line(0) == "a  c    b");
}

unittest { // DEC line drawing: ESC ( 0 turns "lqk" into a box top
    auto s = Screen(5, 1);
    s.feed("\x1b(0lqk\x1b(Bq");
    assert(s.line(0) == "┌─┐q");
}

unittest { // attributes and colors, including the colon forms
    auto s = Screen(10, 1);
    s.feed("\x1b[1;3;4:3;58:2::1:2:3;31mA\x1b[38;2;1;2;3mB\x1b[38;5;196mC\x1b[0mD");
    const a = s.cell(0, 0);
    assert(a.has(Attr.bold) && a.has(Attr.italic) && a.underline == Underline.curly);
    assert(a.underlineColor == Color.rgb(1, 2, 3) && a.fg == Color.indexed(1));
    assert(s.resolve(s.cell(1, 0).fg, true) == 0x010203);
    assert(s.resolve(s.cell(2, 0).fg, true) == 0xFF0000);
    assert(s.cell(3, 0).fg.isDefault && s.cell(3, 0).attrs == 0);
}

unittest { // questions: cursor position, mode state, background color
    auto s = Screen(10, 5);
    s.feed("\x1b[3;4H\x1b[6n\x1b[?2026$p\x1b]11;?\x07");
    assert(s.response == "\x1b[3;4R\x1b[?2026;2$y\x1b]11;rgb:1e1e/1e1e/2e2e\x1b\\");
}

unittest { // title and palette changes
    auto s = Screen(10, 1);
    s.feed("\x1b]2;my title\x07\x1b]4;1;#102030\x07\x1b[31mX");
    assert(s.title == "my title" && s.titleChanged);
    assert(s.resolve(s.cell(0, 0).fg, true) == 0x102030);
}

unittest { // resizing keeps the cursor's row
    auto s = Screen(10, 3);
    s.feed("one\r\ntwo\r\nthree");
    s.resize(6, 2);
    assert(s.line(0) == "two" && s.line(1) == "three");
    assert(s.y == 1);
}

unittest { // huge parameters and tiny screens must not overflow
    auto s = Screen(1, 1);
    s.feed("ab\x1b[999999C\x1b[999999@\x1b[999999P\x1b[999999X\x1bM\x1b[999;999Hz");
    s.feed("\x1b[999L\x1b[999M\x1b[999S\x1b[999T\x1b[999b\x1b[5;1r\x1b[?6h\x1b[99B");
    assert(s.cols == 1);
}