/// What the terminal itself can do when a shortcut is pressed.
///
/// Shortcuts do not call code directly: they name a command, and the app
/// runs it. Stage 5 gives every command a name for the configuration file;
/// thanks to this table, that only adds names, not new code paths.
module commands;

import cdeps;

enum Command
{
    none,
    copy,
    paste,
    pastePrimary,
    search,
    unicodeInput,
    scrollPageUp,
    scrollPageDown,
    scrollToTop,
    scrollToBottom,
    previousPrompt,
    nextPrompt,
    copyLastOutput,
    openUrlHints,
    copyHints,
    newWindow,
}

/// Modifier keys as our own bits, independent of left and right.
enum Mods : ubyte
{
    none = 0,
    ctrl = 1,
    shift = 2,
    alt = 4,
    super_ = 8
}

/// SDL's modifier state to our bits.
ubyte modsOf(uint sdlMod) pure nothrow @safe @nogc
{
    ubyte m;
    if (sdlMod & MOD_CTRL)
        m |= Mods.ctrl;
    if (sdlMod & MOD_SHIFT)
        m |= Mods.shift;
    if (sdlMod & MOD_ALT)
        m |= Mods.alt;
    if (sdlMod & MOD_GUI)
        m |= Mods.super_;
    return m;
}

struct Binding
{
    uint key;
    ubyte mods;
    Command command;
}

private enum ubyte cs = Mods.ctrl | Mods.shift;

immutable Binding[] defaultBindings = [
    Binding('c', cs, Command.copy), Binding('v', cs, Command.paste),
    Binding(SDLK_INSERT, Mods.shift, Command.pastePrimary),
    Binding('f', cs, Command.search), Binding('u', cs, Command.unicodeInput),
    Binding(SDLK_PAGEUP, Mods.shift, Command.scrollPageUp),
    Binding(SDLK_PAGEDOWN, Mods.shift, Command.scrollPageDown),
    Binding(SDLK_HOME, Mods.shift, Command.scrollToTop),
    Binding(SDLK_END, Mods.shift, Command.scrollToBottom),
    Binding('z', cs, Command.previousPrompt),
    Binding('x', cs, Command.nextPrompt),
    Binding('g', cs, Command.copyLastOutput),
    Binding('e', cs, Command.openUrlHints),
    Binding('h', cs, Command.copyHints),
    Binding('n', cs, Command.newWindow),
];

/// The command bound to this key with exactly these modifiers.
Command lookup(const(Binding)[] bindings, uint key, ubyte mods) pure nothrow @safe @nogc
{
    foreach (ref b; bindings)
        if (b.key == key && b.mods == mods)
            return b.command;
    return Command.none;
}
