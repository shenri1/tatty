/// Mouse reports: how a program that asked for the mouse (vim, htop,
/// tmux, Zellij...) learns about clicks, drags and the wheel.
module mouse;

import std.conv : text;

/// Buttons as the protocol numbers them
enum Button : int
{
    left = 0,
    middle = 1,
    right = 2,
    none = 3,
    wheelUp = 64,
    wheelDown = 65
}

// Modifier bits added to the button number
enum : int
{
    reportShift = 4,
    reportAlt = 8,
    reportCtrl = 16
}

/// Encodes one event. `col` and `row` start at 0. `motion` marks a drag
/// or a move. `sgr` selects the modern format (CSI < b ; x ; y M), which
/// has no size limit and tells which button was released.
string mouseReport(Button button, int col, int row, bool press, bool motion, int modifiers, bool sgr) pure @safe
{
    int code = button + modifiers + (motion ? 32 : 0);
    if (sgr)
        return text("\x1b[<", code, ";", col + 1, ";", row + 1, press ? "M" : "m");

    // The old format: one byte per number, offset by 32, so positions
    // past 223 cannot be sent. Releases do not say which button.
    if (!press)
        code = Button.none + modifiers + (motion ? 32 : 0);
    if (col > 222 || row > 222)
        return null;
    return "\x1b[M" ~ cast(char)(32 + code) ~ cast(char)(33 + col) ~ cast(char)(33 + row);
}
