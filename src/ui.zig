//! The widgets the pages are built from: WayStep's toolkit widgets
//! (toolkit.widgets) on the control centre's window.

const toolkit = @import("toolkit");
const widgets = toolkit.widgets;
const Window = @import("window.zig");

pub const Ui = widgets.Ui(Window.Frame);
pub const Rect = widgets.Rect;
pub const Rgb = widgets.Rgb;
pub const Id = widgets.Id;
pub const Event = widgets.Event;
pub const fit = widgets.fit;
pub const scroller_width = widgets.scroller_width;
