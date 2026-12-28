# terminal

A small terminal emulator for Wayland and macOS, written from scratch in Zig. Zero dependencies, on Linux not even
libc: the Wayland client, keyboard layouts, font rendering and terminal emulation are all here, on top of Zig's standard library.

    zig build -Doptimize=safe
    zig-out/bin/terminal

Needs Zig 0.17.1, and either Linux with a Wayland compositor or macOS. On macOS the window comes from AppKit, called
from Zig through the Objective-C runtime.

## What it does

- True colour, all underline styles, wide characters, combining marks, colour emoji
- Any installed TrueType or OpenType font, with fallback to others for missing characters
- Box drawing, blocks, braille and Powerline symbols drawn to fit the cell exactly
- 10,000 lines of scrollback, which wrap again when the window is resized
- Pictures through kitty's graphics protocol, but not its animations
- Clipboard and primary selection, also for programs through OSC 52 (they can write, but not read)
- Mouse reporting, bracketed paste, focus events, synchronized output, kitty's keyboard protocol
- Keyboard layouts from the compositor, with shortcuts that also work in layouts without Latin letters
- Links, which open with `xdg-open`
- Tabs, with a bar that only shows when there are several
- Fractional scaling

## Keys

| | |
| --- | --- |
| Ctrl+Shift+C, Ctrl+Shift+V | copy, paste |
| Shift+Insert, middle click | paste the primary selection |
| Double and triple click | select a word, a line |
| Ctrl+click on a link | open it, also while a program uses the mouse |
| Shift+drag | select while a program uses the mouse |
| Shift+PageUp, PageDown, Home, End | scroll back |
| Ctrl+plus, minus, 0 | font size |
| Ctrl+Shift+T, Ctrl+Shift+W | open a tab in the same directory, close it |
| Ctrl+Tab, Ctrl+PageDown | next tab; previous with Ctrl+Shift+Tab, Ctrl+PageUp |
| Alt+1 to Alt+8, Alt+9 | go to a tab, to the last one |
| Click on a tab, on its cross | go to it, close it; middle click also closes |
| Ctrl+Shift+N | new window in the same directory |

On macOS these work too. The left option key is alt, and the right one types the further characters of a key.

| | |
| --- | --- |
| Cmd+C, Cmd+V | copy, paste |
| Cmd+plus, minus, 0 | font size |
| Cmd+T, Cmd+W, Cmd+N | open a tab, close it, new window |
| Cmd+1 to Cmd+8, Cmd+9 | go to a tab, to the last one |
| Cmd+Shift+[, Cmd+Shift+] | previous tab, next tab |

## Configuration

`--font NAME` and `--size POINTS`. Everything else is in [src/config.zig](src/config.zig): edit it and rebuild.

## Source

| | |
| --- | --- |
| `App.zig` | event loop, tabs, shortcuts, mouse, clipboard |
| `Tab.zig` | one shell with its terminal |
| `platform.zig` | what the windows of both systems have in common |
| `wayland.zig` | window, input and clipboard over the Wayland socket |
| `cocoa.zig` | the same on macOS, with AppKit |
| `Pty.zig` | runs the shell |
| `Parser.zig` | splits output into text and escape sequences |
| `Terminal.zig`, `Screen.zig` | what the sequences do; cells, scrollback, wrapping |
| `Link.zig` | finds addresses in the text |
| `Graphics.zig` | pictures, and where they are on the screen |
| `Renderer.zig` | draws the rows that changed |
| `Keymap.zig`, `input.zig` | XKB keymaps; what keys and the mouse send |
| `font/` | finding, reading and rasterizing fonts |

`unicode.zig` and `keysyms.txt` hold tables made from Unicode 16 and xkbcommon's list of symbols.

## Testing

    zig build test

## Not there yet

- Splits, search, links without a visible address (OSC 8), sixel images
- Dead keys, compose and input methods
- Ligatures, flags and other emoji made of several characters, right-to-left text, `gvar` variable fonts
- Window decorations of its own: the compositor has to draw them, which GNOME does not
