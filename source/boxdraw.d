/// Draws box lines, blocks and Powerline separators by code
///
/// Fonts draw these characters slightly differently and seldom fill the
/// cell exactly, which leaves gaps between rows. Drawn here, they always
/// touch the cell edges, so boxes and prompts join up without seams

module boxdraw;

import std.math : abs, sqrt;

// if ch is one of the characters, this func draws
bool isBoxChar(dchar ch) pure nothrow @safe @nogc
{
    return (ch >= 0x2500 && ch <= 0x259F) || (ch >= 0xE0B0 && ch <= 0xE0B7);
}

// t stands for thickness (sassy boy!)
bool drawBoxChar(dchar ch, ubyte[] bitmap, int w, int h, int t) pure nothrow @safe
{
    if (!isBoxChar(ch))
        return false;
    bitmap[] = 0;
    auto c = Canvas(bitmap, w, h, t < 1 ? 1 : t);

    if (ch >= 0xE0B0)
        c.powerline(ch);
    else if (ch >= 0x2580)
        c.block(ch);
    else if (ch >= 0x256D && ch <= 0x2570)
        c.arc(ch);
    else if (ch >= 0x2571 && ch <= 0x2573)
        c.diagonal(ch);
    else
        c.lines(lineTable[ch - 0x2500]);
    // Dashed lines (U+2504 and others) are drawn solid, then cut by dashes().
    c.dashes(ch);
    return true;
}

// One entry per character from U+2500 to U+257F (the arcs and diagonals
// are handled apart). Four digits: up, right, down, left.
// 0 = no line, 1 = light, 2 = heavy, 3 = double.
private immutable string[128] lineTable = [
    "0101", "0202", "1010", "2020", "0101", "0202", "1010", "2020", // 2500
    "0101", "0202", "1010", "2020", "0110",
    "0210", "0120", "0220", // 2508
    "0011", "0012", "0021", "0022", "1100", "1200",
    "2100", "2200", // 2510
    "1001", "1002", "2001", "2002", "1110", "1210", "2110",
    "1120", // 2518
    "2120", "2210", "1220", "2220", "1011", "1012", "2011", "1021", // 2520
    "2021", "2012", "1022", "2022", "0111",
    "0112", "0211", "0212", // 2528
    "0121", "0122", "0221", "0222", "1101", "1102",
    "1201", "1202", // 2530
    "2101", "2102", "2201", "2202", "1111", "1112", "1211",
    "1212", // 2538
    "2111", "1121", "2121", "2112", "2211", "1122", "1221", "2212", // 2540
    "1222", "2122", "2221", "2222", "0101",
    "0202", "1010", "2020", // 2548
    "0303", "3030", "0310", "0130", "0330", "0013",
    "0031", "0033", // 2550
    "1300", "3100", "3300", "1003", "3001", "3003", "1310",
    "3130", // 2558
    "3330", "1013", "3031", "3033", "0313", "0131", "0333", "1303", // 2560
    "3101", "3303", "1313", "3131", "3333",
    "0000", "0000", "0000", // 2568
    "0000", "0000", "0000", "0000", "0001", "1000",
    "0100", "0010", // 2570
    "0002", "2000", "0200", "0020", "0201", "1020", "0102", "2010", // 2578
    /*I fucking hated write this */
];

/// lets draw!!!!!!!!!!!!
private struct Canvas
{
pure nothrow @safe: //this applies to everything below

    ubyte[] bitmap;
    int w, h, t;

    // sets a pixel to at leats the value's value
    void set(int x, int y, int value = 255)
    {
        if (x < 0 || y < 0 || x >= w || y >= h)
            return;
        auto p = &bitmap[y * w + x];
        if (*p < value)
            *p = cast(ubyte)(value > 255 ? 255 : value);
    }

    // fills the rectangle from (x0, y0) up to (x1, y1)
    void fill(int x0, int y0, int x1, int y1, int value = 255)
    {
        foreach (y; y0 .. y1)
            foreach (x; x0 .. x1)
                set(x, y, value);
    }

    /// Empties the rectangle from (x0, y0) up to (x1, y1), not inclusive.
    void clear(int x0, int y0, int x1, int y1)
    {
        foreach (y; y0 < 0 ? 0 : y0 .. y1 > h ? h : y1)
            foreach (x; x0 < 0 ? 0 : x0 .. x1 > w ? w : x1)
                bitmap[y * w + x] = 0;
    }

    void shape(scope bool delegate(float x, float y) pure nothrow @safe inside)
    {
        foreach (y; 0 .. h)
            foreach (x; 0 .. w)
            {
                int hits;
                foreach (sy; 0 .. 4)
                    foreach (sx; 0 .. 4)
                        if (inside(x + (sx + 0.5f) / 4, y + (sy + 0.5f) / 4))
                            hits++;
                if (hits)
                    set(x, y, hits * 255 / 16);
            }
    }

    void lines(string spec)
    {
        const up = spec[0] - '0', right = spec[1] - '0';
        const down = spec[2] - '0', left = spec[3] - '0';
        const cx = w / 2, cy = h / 2;

        // Half the width of the thickest vertical and horizontal lines:
        // the arms overlap the centre by that much, so corners close
        const vHalf = half(up > down ? up : down);
        const hHalf = half(right > left ? right : left);

        if (up)
            vertical(up, 0, cy + hHalf + 1);
        if (down)
            vertical(down, cy - hHalf, h);
        if (left)
            horizontal(left, 0, cx + vHalf + 1);
        if (right)
            horizontal(right, cx - vHalf, w);

        // Double lines were drawn as one thick band. Now the channel
        // between their two strokes is cut out. Where two double arms
        // meet, their channels meet too, so ╔ ╬ ╠ get proper corners
        // instead of strokes crossing each other
        const g = t / 2 + 1; // half the channel
        const vDouble = up == 3 || down == 3, hDouble = left == 3 || right == 3;
        const vSingle = !vDouble && (up || down), hSingle = !hDouble && (left || right);
        // Edges of a single vertical or horizontal stroke through the centre.
        const vw = thickness(up > down ? up : down), hw = thickness(right > left ? right : left);
        const vLeft = cx - vw / 2, vRight = vLeft + vw;
        const hTop = cy - hw / 2, hBottom = hTop + hw;
        if (left == 3)
            clear(0, cy - g, vSingle ? vLeft : cx + g, cy + g);
        if (right == 3)
            clear(vSingle ? vRight : cx - g, cy - g, w, cy + g);
        if (up == 3)
            clear(cx - g, 0, cx + g, hSingle ? hTop : cy + g);
        if (down == 3)
            clear(cx - g, hSingle ? hBottom : cy - g, cx + g, h);
    }

    /// Cuts gaps into the dashed lines: 2, 3 or 4 dashes per cell. Half of
    /// each gap sits at each end of a dash, so dashes in neighbouring
    /// cells keep the same rhythm.
    void dashes(dchar ch)
    {
        int n;
        bool upright;
        switch (ch)
        {
        case 0x2504, 0x2505:
            n = 3;
            break; // ┄ ┅
        case 0x2506, 0x2507:
            n = 3;
            upright = true;
            break; // ┆ ┇
        case 0x2508, 0x2509:
            n = 4;
            break; // ┈ ┉
        case 0x250A, 0x250B:
            n = 4;
            upright = true;
            break; // ┊ ┋
        case 0x254C, 0x254D:
            n = 2;
            break; // ╌ ╍
        case 0x254E, 0x254F:
            n = 2;
            upright = true;
            break; // ╎ ╏
        default:
            return;
        }
        const length = upright ? h : w;
        int gap = length / n / 3;
        if (gap < 1)
            gap = 1;
        foreach (i; 0 .. n)
        {
            const a = i * length / n, b = (i + 1) * length / n;
            const before = gap / 2, after = gap - gap / 2;
            if (upright)
            {
                clear(0, a, w, a + before);
                clear(0, b - after, w, b);
            }
            else
            {
                clear(a, 0, a + before, h);
                clear(b - after, 0, b, h);
            }
        }
    }

    int thickness(int weight)
    {
        return weight == 2 ? t * 2 + 1 : t;
    }

    int half(int weight)
    {
        return weight == 3 ? t + t / 2 + 1 : thickness(weight) / 2;
    }

    void horizontal(int weight, int x0, int x1)
    {
        const cy = h / 2;
        if (weight == 3)
        {
            fill(x0, cy - half(3), x1, cy + half(3));
            return;
        }
        const th = thickness(weight);
        fill(x0, cy - th / 2, x1, cy - th / 2 + th);
    }

    void vertical(int weight, int y0, int y1)
    {
        const cx = w / 2;
        if (weight == 3)
        {
            fill(cx - half(3), y0, cx + half(3), y1);
            return;
        }
        const th = thickness(weight);
        fill(cx - th / 2, y0, cx - th / 2 + th, y1);
    }

    void arc(dchar ch)
    {
        const cx = w / 2 + 0.5f, cy = h / 2 + 0.5f;
        const r = (w < h ? w : h) / 2.0f;
        const goesRight = ch == 0x256D || ch == 0x2570;
        const goesDown = ch == 0x256D || ch == 0x256E;
        const ox = cx + (goesRight ? r : -r);
        const oy = cy + (goesDown ? r : -r);
        const ht = t / 2.0f;

        shape((float x, float y) {
            // Only the quarter between the two arms
            if ((goesRight ? x > ox : x < ox) || (goesDown ? y > oy : y < oy))
                return false;
            const d = sqrt((x - ox) * (x - ox) + (y - oy) * (y - oy));
            return abs(d - r) <= ht;
        });

        // Straight bits from the arc to the cell edges
        const th = t;
        const lineY = cast(int) cy - th / 2 - (th % 2 == 0 ? 0 : 0);
        const lineX = cast(int) cx - th / 2;
        if (goesRight)
            fill(cast(int) ox, lineY, w, lineY + th);
        else
            fill(0, lineY, cast(int)(ox + 0.5f), lineY + th);
        if (goesDown)
            fill(lineX, cast(int) oy, lineX + th, h);
        else
            fill(lineX, 0, lineX + th, cast(int)(oy + 0.5f));
    }

    void diagonal(dchar ch)
    {
        const len = sqrt(cast(float)(w * w + h * h));
        const ht = t / 2.0f + 0.25f;
        const rising = ch == 0x2571 || ch == 0x2573; // ╱
        const falling = ch == 0x2572 || ch == 0x2573; // ╲
        shape((float x, float y) {
            // Distance from (x, y) to each corner-to-corner line.
            if (rising && abs(h * x + w * y - w * h) / len <= ht)
                return true;
            if (falling && abs(h * x - w * y) / len <= ht)
                return true;
            return false;
        });
    }

    void block(dchar ch)
    {
        const cx = w / 2, cy = h / 2;
        int eighthW(int n)
        {
            return (w * n + 4) / 8;
        }

        int eighthH(int n)
        {
            return (h * n + 4) / 8;
        }

        switch (ch)
        {
        case 0x2580:
            fill(0, 0, w, cy);
            break; // ▀
        case 0x2581: .. case 0x2588: // ▁ to █
            fill(0, h - eighthH(ch - 0x2580), w, h);
            break;
        case 0x2589: .. case 0x258F: // ▉ to ▏
            fill(0, 0, eighthW(0x2590 - ch), h);
            break;
        case 0x2590:
            fill(cx, 0, w, h);
            break; // ▐
        case 0x2591:
            fill(0, 0, w, h, 64);
            break; // ░
        case 0x2592:
            fill(0, 0, w, h, 128);
            break; // ▒
        case 0x2593:
            fill(0, 0, w, h, 192);
            break; // ▓
        case 0x2594:
            fill(0, 0, w, eighthH(1));
            break; // ▔
        case 0x2595:
            fill(w - eighthW(1), 0, w, h);
            break; // ▕
        default: // quadrants
            static immutable ubyte[10] quads = [
                0b0010, 0b0001, 0b1000, 0b1011, 0b1001, 0b1110, 0b1101, 0b0100,
                0b0110, 0b0111
            ];
            const q = quads[ch - 0x2596];
            if (q & 0b1000)
                fill(0, 0, cx, cy);
            if (q & 0b0100)
                fill(cx, 0, w, cy);
            if (q & 0b0010)
                fill(0, cy, cx, h);
            if (q & 0b0001)
                fill(cx, cy, w, h);
            break;
        }
    }

    void powerline(dchar ch)
    {
        const fw = cast(float) w, fh = cast(float) h, mid = h / 2.0f;
        const ht = t / 2.0f + 0.25f;
        const pointsRight = ch == 0xE0B0 || ch == 0xE0B1 || ch == 0xE0B4 || ch == 0xE0B5;
        const solid = ch % 2 == 0;
        const round = ch >= 0xE0B4;

        shape((float x, float y) {
            const px = pointsRight ? x : fw - x;
            const ny = abs(y - mid) / mid; // 0 in the middle, 1 at the edges
            if (!round)
            {
                const edge = fw * (1 - ny); // the triangle's right edge
                if (solid)
                    return px <= edge;
                // Thin arrow: close to the edge, measured across it.
                const slope = fw / mid;
                return abs(px - edge) / sqrt(1 + slope * slope) <= ht;
            }
            // Half circle (an ellipse squeezed into the cell).
            const ex = px / fw, ey = (y - mid) / mid;
            const d = sqrt(ex * ex + ey * ey);
            if (solid)
                return d <= 1;
            return abs(d - 1) * (fw < mid ? fw : mid) <= ht;
        });
    }
}
