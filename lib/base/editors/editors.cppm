module;

export module telar.base.editors;

import std;

export {
  namespace telar::runtime {

    enum class EditorKind : std::uint8_t {
      neovim,
      vim,
      emacs,
      unsupported,
    };

    EditorKind identifyEditor(std::string_view path) noexcept;

  }
}
