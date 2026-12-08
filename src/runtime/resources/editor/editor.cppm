export module telar.runtime.resources.editor;

// What the editor offers the other resources: where it provisions a Neovim (provision), the
// editor panes asked for while it prepares them (opening) and what it prepared (prepared).
export import :provision;
export import :opening;
export import :prepared;
