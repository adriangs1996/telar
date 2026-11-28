// Images attached to a pane's prompt: the clipboard image captured into the shelf, the markers
// the prompt shows for them, and the modal that shows one. The shelf and its catalog belong to
// the window that shows them; the session's state is the image it stages on its machine for an
// agent there.
export module telar.gui.features.terminal.attachments;

export import :catalog;
export import :capture;
export import :presentation;
export import :staging;
