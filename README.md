# terminal

A small Wayland terminal emulator written from scratch in Zig. Zero dependencies, not even libc: the Wayland
client, keyboard layouts, font rendering and terminal emulation are all here, on top of Zig's standard library.

    zig build -Doptimize=safe
    zig-out/bin/terminal

Needs Linux, a Wayland compositor and Zig 0.17.1.

## What it does

- True colour, all underline styles, wide characters, combining marks, colour emoji
- Any installed TrueType or OpenType font, with fallback to others for missing characters
- Box drawing, blocks, braille and Powerline symbols drawn to fit the cell exactly
- 10,000 lines of scrollback, which wrap again when the window is resized
- Clipboard and primary selection, also for programs through OSC 52 (they can write, but not read)
- Mouse reporting, bracketed paste, focus events, synchronized output, kitty's keyboard protocol
- Keyboard layouts from the compositor, with shortcuts that also work in layouts without Latin letters
- Fractional scaling

## Keys

| | |
| --- | --- |
| Ctrl+Shift+C, Ctrl+Shift+V | copy, paste |
| Shift+Insert, middle click | paste the primary selection |
| Double and triple click | select a word, a line |
| Shift+drag | select while a program uses the mouse |
| Shift+PageUp, PageDown, Home, End | scroll back |
| Ctrl+plus, minus, 0 | font size |
| Ctrl+Shift+N | new window in the same directory |

## Configuration

`--font NAME` and `--size POINTS`. Everything else is in [src/config.zig](src/config.zig): edit it and rebuild.

## Source

| | |
| --- | --- |
| `App.zig` | event loop, shortcuts, mouse, clipboard |
| `wayland.zig` | window, input and clipboard over the Wayland socket |
| `Pty.zig` | runs the shell |
| `Parser.zig` | splits output into text and escape sequences |
| `Terminal.zig`, `Screen.zig` | what the sequences do; cells, scrollback, wrapping |
| `Renderer.zig` | draws the rows that changed |
| `Keymap.zig`, `input.zig` | XKB keymaps; what keys and the mouse send |
| `font/` | finding, reading and rasterizing fonts |

`unicode.zig` and `keysyms.txt` hold tables made from Unicode 16 and xkbcommon's list of symbols.

## Testing

    zig build test

## Not there yet

- Tabs and splits, search, clickable links, images
- Dead keys, compose and input methods
- Ligatures, flags and other emoji made of several characters, right-to-left text, `gvar` variable fonts
- Window decorations of its own: the compositor has to draw them, which GNOME does not
