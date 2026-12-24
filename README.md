# tatty

A light terminal emulator for Linux, written in [D](https://dlang.org). It
draws with the GPU (OpenGL 3.3, through SDL 3) and sleeps when nothing is
happening.

> **Status:** early, but usable day to day. Font, colors and shortcuts are
> still fixed in the code; a configuration file is planned.

## Features

- **Full-screen programs:** vim, htop, less and tmux
- **Text:** true color, bold, italic, curly and colored underlines, fallback
  fonts, color emoji, wide characters and combining accents
- **Seamless lines:** box drawing, blocks and Powerline separators are drawn by
  code, so they always join
- **History:** 10,000 lines, search, and lines that rewrap when the window
  changes size
- **Mouse:** select by character, word, line or rectangle; click links; programs
  can use the mouse too
- **Clipboard:** copy and paste, primary selection, copying from programs, even
  over SSH (OSC 52), and a warning before a paste that could run commands
- **Keyboard:** the kitty keyboard protocol, modifyOtherKeys, input methods and
  characters by Unicode code

There are no tabs or splits: use tmux or Zellij for those.

## Building

On Fedora:

```sh
sudo dnf install ldc gcc pkgconf-pkg-config SDL3-devel freetype-devel \
                 fontconfig-devel harfbuzz-devel mesa-libGL-devel \
                 google-noto-color-emoji-fonts
git clone https://github.com/shenri1/tatty
cd tatty
sh build.sh
./tatty
```

On other systems, install the LDC compiler and the development files of SDL 3,
FreeType, fontconfig, HarfBuzz and OpenGL.

## Shortcuts

| Keys | Action |
|---|---|
| Ctrl+Shift+C, Ctrl+Shift+V | Copy, paste |
| Shift+Insert | Paste the primary selection |
| Ctrl+Shift+F | Search the history (Enter: older, Shift+Enter: newer, Esc: close) |
| Shift+PageUp, Shift+PageDown | Scroll one page |
| Shift+Home, Shift+End | Go to the oldest line, back to the end |
| Ctrl+Shift+U | Type a character by its code: `1f600`, then Enter |

| Mouse | Action |
|---|---|
| Double click, triple click | Select a word, a line |
| Ctrl+Alt+drag | Select a rectangle |
| Middle click | Paste what was selected last |
| Drop a file | Paste its path |
| Ctrl+click | Open a link |
| Shift+drag | Select text while a program is using the mouse |

## Font and icons

tatty uses the system's `monospace` font. To see which one that is:

```sh
fc-match monospace
```

Prompts such as Starship and oh-my-posh need a
[Nerd Font](https://www.nerdfonts.com) installed for their icons. To choose the
font, set it as `monospace` in `~/.config/fontconfig/fonts.conf`:

```xml
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "fonts.dtd">
<fontconfig>
  <alias>
    <family>monospace</family>
    <prefer><family>CaskaydiaCove Nerd Font</family></prefer>
  </alias>
</fontconfig>
```

## Known limits

- Emoji made of several parts (flags, families, skin tones) show up in pieces.
- On Wayland, the warning before pasting several lines may need `zenity`
  installed. Without it, that paste is refused.
- The cursor does not blink.

## Roadmap

1. Shell integration, keyboard hints, ligatures, notifications
2. Images in the terminal, text of other sizes, compressed history
3. Configuration file and themes
4. Configurable shortcuts
5. Packages, desktop entry and icon

## License

[MIT](LICENSE)
