//! Defaults. There is no configuration file: edit this and rebuild.

pub const font_size = 12; // points
/// The first of these that is installed is used, unless --font names another.
pub const fonts = [_][]const u8{
    "jetbrains mono", "jetbrainsmono nerd font mono", "jetbrainsmono nfm", "fira code",
    "cascadia mono",  "dejavu sans mono",             "adwaita mono",      "liberation mono",
    "noto sans mono", "menlo",
};
/// Tried first, in this order, for characters which the font lacks.
pub const fallback_fonts = [_][]const u8{ "dejavu sans mono", "dejavu sans", "noto sans mono cjk jp", "freemono", "unifont", "menlo", "apple symbols", "hiragino sans gb" };
pub const emoji_fonts = [_][]const u8{ "noto color emoji", "apple color emoji" };

pub const columns = 100;
pub const rows = 30;
pub const padding = 4; // logical pixels
pub const tab_height = 24; // logical pixels, as macOS has it; more if the font needs it
pub const scrollback = 10_000; // lines
pub const lines_per_wheel_click = 3;

pub const background = 0x282C34;
pub const foreground = 0xFFFFFF;
pub const selection_background = 0x3E4F6B;

/// The first 16 colours; the other 240 are standard.
pub const palette = [16]u24{
    0x1D1F21, 0xCC6666, 0xB5BD68, 0xF0C674, 0x81A2BE, 0xB294BB, 0x8ABEB7, 0xC5C8C6,
    0x666666, 0xD54E53, 0xB9CA4A, 0xE7C547, 0x7AA6DA, 0xC397D8, 0x70C0B1, 0xEAEAEA,
};
