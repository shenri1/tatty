/// Text selected with the mouse: by character, word or line, as running
/// text or as rectangle of columns
module selection;

import renderer : Highlight;
import screen : Attr, Screen;
import std.conv : text;

enum SelectBy
{
    chars,
    words,
    lines
}

/// Characters that count as part of a word, besides letters and digits.
private immutable wordExtras = "-./_~?&=%+#:@";

private bool isWordChar(dchar c) pure nothrow @safe @nogc
{
    import std.uni : isAlphaNum;

    if (c > 0x7F)
        return true;
    if (isAlphaNum(c))
        return true;
    foreach (e; wordExtras)
        if (c == e)
            return true;
    return false;
}

struct Selection
{
    bool active; // there is something selected
    bool dragging; // the mouse button is still down
    bool rectangular; // a block of columns (Ctrl+Alt + drag)
    SelectBy by;

    // Where the drag started and where it is now, as line ids (they stay
    // with the text while it scrolls) and columns.
    private ulong anchorId, headId;
    private int anchorCol, headCol;

    void start(const ref Screen s, size_t index, int col, SelectBy by, bool rectangular) pure nothrow @safe @nogc
    {
        active = true;
        dragging = true;
        this.by = by;
        this.rectangular = rectangular;
        anchorId = headId = s.idOf(index);
        anchorCol = headCol = col;
    }

    void extend(const ref Screen s, size_t index, int col) pure nothrow @safe @nogc
    {
        headId = s.idOf(index);
        headCol = col;
    }

    void clear() pure nothrow @safe @nogc
    {
        active = dragging = false;
    }

    /// The selected range, in order, grown to whole words or lines.
    Highlight range(const ref Screen s, uint color) const pure nothrow @safe @nogc
    {
        Highlight h;
        h.color = color;
        h.rectangular = rectangular;
        const anchorFirst = anchorId < headId || (anchorId == headId && anchorCol <= headCol);
        h.startId = anchorFirst ? anchorId : headId;
        h.startCol = anchorFirst ? anchorCol : headCol;
        h.endId = anchorFirst ? headId : anchorId;
        h.endCol = anchorFirst ? headCol : anchorCol;
        if (rectangular)
        {
            h.startCol = anchorCol;
            h.endCol = headCol;
            return h;
        }

        final switch (by)
        {
        case SelectBy.chars:
            break;
        case SelectBy.words:
            h.startCol = wordEdge(s, h.startId, h.startCol, -1);
            h.endCol = wordEdge(s, h.endId, h.endCol, +1);
            break;
        case SelectBy.lines:
            h.startCol = 0;
            h.endCol = s.cols - 1;
            break;
        }
        return h;
    }

    /// Walks from `col` in direction `step` while the characters belong
    /// to the same word; returns the last column of the word.
    private static int wordEdge(const ref Screen s, ulong id, int col, int step) pure nothrow @safe @nogc
    {
        const index = s.indexOf(id);
        if (index < 0)
            return col;
        if (!isWordChar(s.cellAt(index, col).ch))
            return col;
        while (true)
        {
            int next = col + step;
            if (next < 0 || next >= s.cols)
                break;
            const c = s.cellAt(index, next);
            if (c.has(Attr.wideTail))
            {
                col = next; // half of a wide character: go on
                continue;
            }
            if (!isWordChar(c.ch))
                break;
            col = next;
        }
        return col;
    }

    /// The selected text. Lines that were wrapped by the terminal are
    /// joined back; real line breaks become '\n'.
    string text(const ref Screen s) const pure @safe
    {
        if (!active)
            return null;
        const h = range(s, 0);
        const first = s.indexOf(h.startId), last = s.indexOf(h.endId);
        if (first < 0 || last < 0)
            return null;

        string result;
        foreach (index; first .. last + 1)
        {
            int c0 = 0, c1 = s.cols - 1;
            if (rectangular)
            {
                c0 = h.startCol < h.endCol ? h.startCol : h.endCol;
                c1 = h.startCol < h.endCol ? h.endCol : h.startCol;
            }
            else
            {
                if (index == first)
                    c0 = h.startCol;
                if (index == last)
                    c1 = h.endCol;
            }

            string line;
            foreach (col; c0 .. c1 + 1)
            {
                const c = s.cellAt(index, col);
                if (c.has(Attr.wideTail))
                    continue;
                const chars = s.textOf(c);
                line ~= chars.length ? .text(chars) : .text(c.ch);
            }

            const wrapped = s.lineAt(index).wrapped && !rectangular;
            if (!wrapped || index == last)
                while (line.length && line[$ - 1] == ' ')
                    line = line[0 .. $ - 1]; // trailing blanks are noise
            result ~= line;
            if (index != last && !wrapped)
                result ~= '\n';
        }
        return result;
    }
}
