//! The widgets the file manager's panels (Get Info, the progress window,
//! alerts) are built from: WayStep's toolkit widgets (toolkit.widgets) on
//! the file manager's windows.

const toolkit = @import("toolkit");
const widgets = toolkit.widgets;
const display = @import("display.zig");

pub const Ui = widgets.Ui(display.Frame);
pub const Rect = widgets.Rect;
pub const Rgb = widgets.Rgb;
pub const Id = widgets.Id;
pub const Event = widgets.Event;
pub const fit = widgets.fit;
