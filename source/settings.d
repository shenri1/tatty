/// Every value a user may want to change, in one place.
///
/// For now the values are the defaults written here. Stage 4 reads them
/// from a configuration file into this same struct, so the rest of the
/// program never needs to know where a value came from.
module settings;

/// Colors of the terminal. The default is the Catppuccin Mocha palette:
/// it is what the terminal looks like, not a theme collection.
struct Theme
{
    uint foreground = 0xCDD6F4;
    uint background = 0x1E1E2E;
    uint cursor = 0xF5E0DC;
    uint selection = 0x585B70;
    uint searchMatch = 0x5A4A2A; // search results
    uint searchCurrent = 0xA6743A; // the selected result
    uint[16] ansi = [
        0x45475A, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5,
        0xBAC2DE, 0x585B70, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7,
        0x94E2D5, 0xA6ADC8,
    ];
}


enum Ligatures { always, notUnderCursor, never }

struct Settings
{
    string fontFamily = "monospace";
    float fontSize = 12;
    Theme theme;
    size_t scrollback = 10_000;
    int wheelLines = 3;
    float backgroundOpacity = 1;
    float unfocusedDim = 0.12f;
    bool confirmMultilinePaste = true;
    Ligatures ligatures = Ligatures.notUnderCursor;
    bool notifications = true;           // programs may show desktop notifications
    int notifyCommandSeconds = 10;       // without focus: tell when a command this
                                         // long ends (needs the shell integration)

    /// Points to pixels. A point is 1/72 inch and the desktop counts
    /// 96 pixels per inch at 100% scale: 12 pt is 16 px.
    int fontPixels(float displayScale) const pure nothrow @safe @nogc
    {
        return cast(int)(fontSize * 96 / 72 * displayScale + 0.5f);
    }
}
