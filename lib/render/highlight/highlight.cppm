export module telar.render.highlight;

import std;

// Colours a document's fenced code by its language, for the clients that draw it: one linear
// pass over a block's text that allocates nothing and runs nothing the text says. A language it
// does not know, or a block past max_text, stays one plain run.
// shortcut: a lexer driven by tables, not a grammar: C++ raw strings, JS regex literals and
// template `${}`, Lua long brackets, Ruby `%w[]` and `=begin`, and shell `$variables` show plain;
// move a language to a grammar when reviews show it miscoloured.
export namespace telar::render::highlight {

  // Limit render.max_highlight_bytes: past this many bytes a block is not coloured, so what a
  // client makes of each token stays bounded by the text.
  inline constexpr std::size_t max_text = std::size_t{64} * 1024;

  enum class Role : std::uint8_t {
    plain,
    keyword,
    type,
    function,
    string,
    number,
    constant,
    comment,
    // A diff's added and removed lines, and its headers.
    inserted,
    deleted,
    meta,
  };

  struct Language;

  // The language a fence's info string ("cpp", "Rust title=x") or a file name or extension
  // ("ring.hpp", "rs") names; null for one it does not know.
  [[nodiscard]] const Language* language(std::string_view name) noexcept;

  // Bytes [begin, end) of the text, in one role.
  struct Token {
    std::size_t begin = 0;
    std::size_t end = 0;
    Role role = Role::plain;
  };

  // The tokens of a text, in order and covering every byte; neighbouring plain bytes are one
  // token. Every token starts and ends on a UTF-8 character, as the text does.
  class Lexer {
  public:
    // A null language gives the whole text as one plain token, as does a text past max_text.
    Lexer(const Language* language, std::string_view text) noexcept;

    [[nodiscard]] bool next(Token& token) noexcept;

  private:
    [[nodiscard]] Token scan() noexcept;
    // A diff's line; and a token of any other language's text.
    [[nodiscard]] Token diffLine(std::size_t begin) const noexcept;
    [[nodiscard]] Token code(const Language& language, std::size_t begin) const noexcept;
    [[nodiscard]] Token word(const Language& language, std::size_t begin) const noexcept;
    [[nodiscard]] Role wordRole(const Language& language, std::size_t begin, std::size_t end) const noexcept;
    [[nodiscard]] std::size_t quoted(const Language& language, std::size_t begin, std::string_view close, bool multiline) const noexcept;
    // Where the line that holds `from` ends, and where the first `close` from `from` ends: the
    // text's end when there is none.
    [[nodiscard]] std::size_t lineEnd(std::size_t from) const noexcept;
    [[nodiscard]] std::size_t closed(std::string_view close, std::size_t from) const noexcept;
    [[nodiscard]] std::string_view slice(std::size_t begin, std::size_t end) const noexcept;
    [[nodiscard]] bool at(std::size_t index, std::string_view prefix) const noexcept;
    [[nodiscard]] bool lineStart(std::size_t index) const noexcept;

    const Language* language_;
    std::string_view text_;
    std::size_t at_ = 0;
    // A token scanned past a plain run, which the next call gives.
    Token pending_;
    bool has_pending_ = false;
  };

}
