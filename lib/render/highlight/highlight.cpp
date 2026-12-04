module telar.render.highlight;

import std;

namespace telar::render::highlight {

  // What a language colours. Each word list is sorted, for a binary search.
  struct Language {
    // Its fence names and file extensions, lowercase, separated by spaces.
    std::string_view names;
    std::span<const std::string_view> keywords;
    std::span<const std::string_view> types;
    std::span<const std::string_view> constants;
    std::string_view line_comment;
    std::string_view block_open;
    std::string_view block_close;
    // Quotes whose strings end at the line's end, and quotes whose strings may span lines.
    std::string_view quotes;
    std::string_view multiline_quotes;
    // Python's """ and ''' strings.
    bool triple_quotes = false;
    // A single-quoted string takes no escapes, as in the shell.
    bool literal_single = false;
    // Capitalized words are types, and words all in capitals constants.
    bool cased = false;
    // A `#` that starts a line opens a preprocessor directive, coloured as a keyword.
    bool directives = false;
    // Rust's 'a is a lifetime, not a character.
    bool lifetimes = false;
    // The line comment starts only a word, as `#` does in the shell and YAML.
    bool word_comments = false;
    // A word before `: ` is a key, coloured as a keyword; words may hold `-`.
    bool keys = false;
    // Ruby's :symbol is a constant.
    bool symbols = false;
    // Lua's [[long strings]].
    bool long_strings = false;
    // Each line is a diff's: added, removed or a header.
    bool diff = false;
  };

  namespace {

    using Words = std::span<const std::string_view>;

    constexpr auto c_keywords = std::to_array<std::string_view>({"alignas", "alignof", "asm", "auto", "break", "case", "catch", "class", "co_await", "co_return", "co_yield", "concept", "const", "const_cast", "consteval", "constexpr", "constinit", "continue", "decltype", "default", "delete", "do", "dynamic_cast", "else", "enum", "explicit", "export", "extern", "final", "for", "friend", "goto", "if", "import", "inline", "module", "mutable", "namespace", "new", "noexcept", "operator", "override", "private", "protected", "public", "register", "reinterpret_cast", "requires", "return", "sizeof", "static", "static_assert", "static_cast", "struct", "switch", "template", "this", "thread_local", "throw", "try", "typedef", "typeid", "typename", "union", "using", "virtual", "volatile", "while"});
    constexpr auto c_types = std::to_array<std::string_view>({"bool", "char", "char16_t", "char32_t", "char8_t", "double", "float", "int", "int16_t", "int32_t", "int64_t", "int8_t", "long", "ptrdiff_t", "short", "signed", "size_t", "uint16_t", "uint32_t", "uint64_t", "uint8_t", "unsigned", "void", "wchar_t"});
    constexpr auto c_constants = std::to_array<std::string_view>({"NULL", "false", "nullptr", "true"});

    constexpr auto rust_keywords = std::to_array<std::string_view>({"Self", "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "self", "static", "struct", "super", "trait", "type", "unsafe", "use", "where", "while", "yield"});
    constexpr auto rust_types = std::to_array<std::string_view>({"bool", "char", "f32", "f64", "i128", "i16", "i32", "i64", "i8", "isize", "str", "u128", "u16", "u32", "u64", "u8", "usize"});
    constexpr auto boolean_constants = std::to_array<std::string_view>({"false", "true"});

    constexpr auto go_keywords = std::to_array<std::string_view>({"break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for", "func", "go", "goto", "if", "import", "interface", "map", "package", "range", "return", "select", "struct", "switch", "type", "var"});
    constexpr auto go_types = std::to_array<std::string_view>({"any", "bool", "byte", "complex128", "complex64", "error", "float32", "float64", "int", "int16", "int32", "int64", "int8", "rune", "string", "uint", "uint16", "uint32", "uint64", "uint8", "uintptr"});
    constexpr auto go_constants = std::to_array<std::string_view>({"false", "iota", "nil", "true"});

    constexpr auto python_keywords = std::to_array<std::string_view>({"and", "as", "assert", "async", "await", "break", "case", "class", "continue", "def", "del", "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "match", "nonlocal", "not", "or", "pass", "raise", "return", "try", "while", "with", "yield"});
    constexpr auto python_types = std::to_array<std::string_view>({"bool", "bytes", "dict", "float", "frozenset", "int", "list", "object", "set", "str", "tuple", "type"});
    constexpr auto python_constants = std::to_array<std::string_view>({"False", "None", "True"});

    constexpr auto script_keywords = std::to_array<std::string_view>({"abstract", "as", "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "declare", "default", "delete", "do", "else", "enum", "export", "extends", "finally", "for", "from", "function", "get", "if", "implements", "import", "in", "instanceof", "interface", "keyof", "let", "namespace", "new", "of", "private", "protected", "public", "readonly", "return", "satisfies", "set", "static", "super", "switch", "this", "throw", "try", "type", "typeof", "var", "void", "while", "with", "yield"});
    constexpr auto script_types = std::to_array<std::string_view>({"any", "bigint", "boolean", "never", "number", "object", "string", "symbol", "unknown"});
    constexpr auto script_constants = std::to_array<std::string_view>({"Infinity", "NaN", "false", "null", "true", "undefined"});

    constexpr auto lua_keywords = std::to_array<std::string_view>({"and", "break", "do", "else", "elseif", "end", "for", "function", "goto", "if", "in", "local", "not", "or", "repeat", "return", "then", "until", "while"});
    constexpr auto lua_constants = std::to_array<std::string_view>({"false", "nil", "true"});

    constexpr auto shell_keywords = std::to_array<std::string_view>({"alias", "break", "case", "continue", "declare", "do", "done", "elif", "else", "esac", "exit", "export", "fi", "for", "function", "if", "in", "local", "readonly", "return", "select", "set", "source", "then", "time", "unset", "until", "while"});

    constexpr auto json_constants = std::to_array<std::string_view>({"false", "null", "true"});

    constexpr auto ruby_keywords = std::to_array<std::string_view>({"BEGIN", "END", "alias", "and", "begin", "break", "case", "class", "def", "defined", "do", "else", "elsif", "end", "ensure", "for", "if", "in", "module", "next", "not", "or", "redo", "rescue", "retry", "return", "self", "super", "then", "undef", "unless", "until", "when", "while", "yield"});
    constexpr auto ruby_constants = std::to_array<std::string_view>({"false", "nil", "true"});

    constexpr std::array languages{
        Language{.names = "c h cpp c++ cc cxx hpp hh hxx cppm ixx", .keywords = c_keywords, .types = c_types, .constants = c_constants, .line_comment = "//", .block_open = "/*", .block_close = "*/", .quotes = "\"'", .cased = true, .directives = true},
        Language{.names = "rust rs", .keywords = rust_keywords, .types = rust_types, .constants = boolean_constants, .line_comment = "//", .block_open = "/*", .block_close = "*/", .quotes = "'", .multiline_quotes = "\"", .cased = true, .lifetimes = true},
        Language{.names = "go golang", .keywords = go_keywords, .types = go_types, .constants = go_constants, .line_comment = "//", .block_open = "/*", .block_close = "*/", .quotes = "\"'", .multiline_quotes = "`", .cased = true},
        Language{.names = "python py python3 pyi", .keywords = python_keywords, .types = python_types, .constants = python_constants, .line_comment = "#", .quotes = "\"'", .triple_quotes = true, .cased = true},
        Language{.names = "javascript js jsx mjs cjs typescript ts tsx mts cts", .keywords = script_keywords, .types = script_types, .constants = script_constants, .line_comment = "//", .block_open = "/*", .block_close = "*/", .quotes = "\"'", .multiline_quotes = "`", .cased = true},
        Language{.names = "lua", .keywords = lua_keywords, .constants = lua_constants, .line_comment = "--", .block_open = "--[[", .block_close = "]]", .quotes = "\"'", .long_strings = true},
        Language{.names = "sh bash zsh shell ksh fish", .keywords = shell_keywords, .line_comment = "#", .multiline_quotes = "\"'", .literal_single = true, .word_comments = true},
        Language{.names = "json jsonc json5", .constants = json_constants, .line_comment = "//", .block_open = "/*", .block_close = "*/", .quotes = "\""},
        Language{.names = "yaml yml", .constants = json_constants, .line_comment = "#", .quotes = "\"'", .literal_single = true, .word_comments = true, .keys = true},
        Language{.names = "ruby rb rake gemspec", .keywords = ruby_keywords, .constants = ruby_constants, .line_comment = "#", .quotes = "\"'", .cased = true, .symbols = true},
        Language{.names = "diff patch", .diff = true},
    };

    constexpr bool sorted(Words words) {
      return std::ranges::is_sorted(words);
    }

    static_assert(std::ranges::all_of(languages, [](const Language& language) {
      return sorted(language.keywords) && sorted(language.types) && sorted(language.constants);
    }));

    constexpr bool digit(char byte) noexcept {
      return byte >= '0' && byte <= '9';
    }

    constexpr bool upper(char byte) noexcept {
      return byte >= 'A' && byte <= 'Z';
    }

    constexpr bool lower(char byte) noexcept {
      return byte >= 'a' && byte <= 'z';
    }

    // The first byte past ASCII.
    constexpr unsigned char ascii_end = 0x80;

    // Bytes past ASCII belong to words, so a token never ends inside a UTF-8 character.
    constexpr bool wordStart(char byte) noexcept {
      return upper(byte) || lower(byte) || byte == '_' || static_cast<unsigned char>(byte) >= ascii_end;
    }

    constexpr bool wordPart(char byte) noexcept {
      return wordStart(byte) || digit(byte);
    }

    constexpr bool blank(char byte) noexcept {
      return byte == ' ' || byte == '\t' || byte == '\n' || byte == '\r';
    }

    constexpr char lowered(char byte) noexcept {
      return upper(byte) ? static_cast<char>(byte - 'A' + 'a') : byte;
    }

    bool listed(Words words, std::string_view word) noexcept {
      return std::ranges::binary_search(words, word);
    }

  }

  const Language* language(std::string_view name) noexcept { // NOLINT(bugprone-exception-escape): substr is given offsets within the name, which cannot throw
    // A fence's first word, and of a file name its extension.
    constexpr std::size_t longest = 16;
    auto word = name.substr(0, name.find_first_of(" \t,{"));

    word = word.substr(word.find_last_of("./") + 1);
    if (word.empty() || word.size() > longest) {
      return nullptr;
    }

    for (const auto& language : languages) {
      for (auto rest = language.names; !rest.empty();) {
        const auto end = std::min(rest.find(' '), rest.size());

        if (std::ranges::equal(rest.substr(0, end), word, {}, {}, lowered)) {
          return &language;
        }

        rest.remove_prefix(std::min(end + 1, rest.size()));
      }
    }

    return nullptr;
  }

  Lexer::Lexer(const Language* language, std::string_view text) noexcept
      : language_(text.size() > max_text ? nullptr : language),
        text_(text) {}

  bool Lexer::next(Token& token) noexcept {
    if (has_pending_) {
      token = pending_;
      has_pending_ = false;
    } else if (at_ < text_.size()) {
      token = scan();
    } else {
      return false;
    }

    while (token.role == Role::plain && at_ < text_.size()) {
      const auto following = scan();

      if (following.role != Role::plain) {
        pending_ = following;
        has_pending_ = true;
        break;
      }

      token.end = following.end;
    }

    return true;
  }

  std::string_view Lexer::slice(std::size_t begin, std::size_t end) const noexcept { // NOLINT(bugprone-exception-escape): substr is given offsets within the text, which cannot throw
    return text_.substr(begin, end - begin);
  }

  bool Lexer::at(std::size_t index, std::string_view prefix) const noexcept {
    return !prefix.empty() && slice(index, text_.size()).starts_with(prefix);
  }

  std::size_t Lexer::lineEnd(std::size_t from) const noexcept {
    return std::min(text_.find('\n', from), text_.size());
  }

  std::size_t Lexer::closed(std::string_view close, std::size_t from) const noexcept {
    const auto found = text_.find(close, from);

    return found == std::string_view::npos ? text_.size() : found + close.size();
  }

  bool Lexer::lineStart(std::size_t index) const noexcept {
    while (index > 0 && (text_[index - 1] == ' ' || text_[index - 1] == '\t')) {
      --index;
    }

    return index == 0 || text_[index - 1] == '\n';
  }

  std::size_t Lexer::quoted(const Language& language, std::size_t begin, std::string_view close, bool multiline) const noexcept {
    const bool escapes = !(language.literal_single && close == "'");

    for (std::size_t index = begin; index < text_.size();) {
      if (escapes && text_[index] == '\\') {
        index += 2;
      } else if (at(index, close)) {
        return index + close.size();
      } else if (!multiline && text_[index] == '\n') {
        return index;
      } else {
        ++index;
      }
    }

    return text_.size();
  }

  Token Lexer::word(const Language& language, std::size_t begin) const noexcept {
    auto end = begin;

    while (end < text_.size() && (wordPart(text_[end]) || (language.keys && text_[end] == '-'))) {
      ++end;
    }

    return {.begin = begin, .end = end, .role = wordRole(language, begin, end)};
  }

  Role Lexer::wordRole(const Language& language, std::size_t begin, std::size_t end) const noexcept {
    const auto text = slice(begin, end);
    const auto after = end < text_.size() ? text_[end] : '\n';

    if (listed(language.keywords, text)) {
      return Role::keyword;
    }

    if (listed(language.types, text)) {
      return Role::type;
    }

    if (listed(language.constants, text)) {
      return Role::constant;
    }

    if (language.keys && after == ':' && (end + 1 == text_.size() || blank(text_[end + 1]))) {
      return Role::keyword;
    }

    if (after == '(') {
      return Role::function;
    }

    if (language.cased && !text.empty() && upper(text.front())) {
      return text.size() > 1 && std::ranges::none_of(text, lower) ? Role::constant : Role::type;
    }

    return Role::plain;
  }

  Token Lexer::scan() noexcept {
    const auto begin = at_;
    Token token{.begin = begin, .end = text_.size()};

    if (language_ != nullptr) {
      token = language_->diff ? diffLine(begin) : code(*language_, begin);
    }

    // Every token takes a byte at least, and none runs past the text.
    token.end = std::clamp(token.end, begin + 1, text_.size());
    at_ = token.end;
    return token;
  }

  Token Lexer::diffLine(std::size_t begin) const noexcept {
    const char byte = text_[begin];
    const auto line = slice(begin, lineEnd(begin));
    Token token{.begin = begin, .end = byte == '\n' ? begin + 1 : begin + line.size()};

    if (line.starts_with("+++") || line.starts_with("---") || line.starts_with("@@") || line.starts_with("diff ") || line.starts_with("index ")) {
      token.role = Role::meta;
    } else if (byte == '+') {
      token.role = Role::inserted;
    } else if (byte == '-') {
      token.role = Role::deleted;
    }

    return token;
  }

  Token Lexer::code(const Language& language, std::size_t begin) const noexcept {
    const char byte = text_[begin];

    if (at(begin, language.block_open)) {
      return {.begin = begin, .end = closed(language.block_close, begin + language.block_open.size()), .role = Role::comment};
    }

    if (at(begin, language.line_comment) && (!language.word_comments || begin == 0 || blank(text_[begin - 1]))) {
      return {.begin = begin, .end = lineEnd(begin), .role = Role::comment};
    }

    if (language.long_strings && at(begin, "[[")) {
      return {.begin = begin, .end = closed("]]", begin + 2), .role = Role::string};
    }

    if (language.triple_quotes && (at(begin, R"(""")") || at(begin, "'''"))) {
      return {.begin = begin, .end = quoted(language, begin + 3, slice(begin, begin + 3), true), .role = Role::string};
    }

    if (language.multiline_quotes.contains(byte)) {
      return {.begin = begin, .end = quoted(language, begin + 1, slice(begin, begin + 1), true), .role = Role::string};
    }

    if (language.quotes.contains(byte)) {
      const bool lifetime = language.lifetimes && byte == '\'' && begin + 2 < text_.size() && wordStart(text_[begin + 1]) && text_[begin + 2] != '\'';

      // A lifetime stays one plain byte.
      return lifetime ? Token{.begin = begin, .end = begin + 1} : Token{.begin = begin, .end = quoted(language, begin + 1, slice(begin, begin + 1), false), .role = Role::string};
    }

    if (language.directives && byte == '#' && lineStart(begin)) {
      return {.begin = begin, .end = word(language, begin + 1).end, .role = Role::keyword};
    }

    if (language.symbols && byte == ':' && begin + 1 < text_.size() && wordStart(text_[begin + 1])) {
      return {.begin = begin, .end = word(language, begin + 1).end, .role = Role::constant};
    }

    if (digit(byte)) {
      auto end = begin + 1;

      while (end < text_.size() && (wordPart(text_[end]) || text_[end] == '.')) {
        ++end;
      }

      return {.begin = begin, .end = end, .role = Role::number};
    }

    if (wordStart(byte)) {
      return word(language, begin);
    }

    return {.begin = begin, .end = begin + 1};
  }

}
