import std;
import telar.render.highlight;
import telar.testing;

namespace {

  using namespace telar::render::highlight;

  void check(bool condition, std::string_view what, std::source_location where = std::source_location::current()) {
    telar::testing::expect(condition, what, where);
  }

  struct Piece {
    std::string text;
    Role role;
  };

  // The tokens of text in a language, checked to cover it in order.
  std::vector<Piece> pieces(std::string_view name, std::string_view text) {
    Lexer lexer{language(name), text};
    std::vector<Piece> found;
    Token token;
    std::size_t covered = 0;

    while (lexer.next(token)) {
      check(token.begin == covered && token.end > token.begin && token.end <= text.size(), "tokens cover the text in order");
      covered = token.end;
      found.push_back({.text = std::string{text.substr(token.begin, token.end - token.begin)}, .role = token.role});
    }

    check(covered == text.size(), "tokens cover the whole text");
    return found;
  }

  bool has(const std::vector<Piece>& found, std::string_view text, Role role) {
    return std::ranges::any_of(found, [&](const Piece& piece) {
      return piece.text == text && piece.role == role;
    });
  }

  void names() {
    check(language("cpp") != nullptr && language("cpp") == language("C++"), "a fence names C++ in any case");
    check(language("rust title=main.rs") == language("rs"), "a fence's first word names its language");
    check(language("ring.hpp") == language("cpp") && language("src/main.rs") == language("rust"), "a file name's extension names its language");
    for (const auto* name : {"c", "go", "python", "js", "ts", "lua", "bash", "json", "yaml", "ruby", "diff"}) {
      check(language(name) != nullptr, std::format("{} is known", name));
    }

    check(language("suggestion") == nullptr && language("") == nullptr && language("text") == nullptr, "unknown names stay plain");
    check(language(std::string(4096, 'c')) == nullptr, "a long name is unknown");
  }

  void roles() {
    const auto cpp = pieces("cpp", "#include <vector>\nint main() {\n  // done\n  const auto* s = \"a\\\"b\"; /* x */\n  return MAX_SIZE + Ring{} + 0x1F + nullptr;\n}\n");

    check(has(cpp, "#include", Role::keyword), "a directive is a keyword");
    check(has(cpp, "int", Role::type) && has(cpp, "Ring", Role::type), "builtin and capitalized types");
    check(has(cpp, "main", Role::function), "a call or definition is a function");
    check(has(cpp, "// done", Role::comment) && has(cpp, "/* x */", Role::comment), "line and block comments");
    check(has(cpp, "\"a\\\"b\"", Role::string), "an escaped quote stays in its string");
    check(has(cpp, "return", Role::keyword) && has(cpp, "const", Role::keyword), "keywords");
    check(has(cpp, "MAX_SIZE", Role::constant) && has(cpp, "nullptr", Role::constant), "constants");
    check(has(cpp, "0x1F", Role::number), "numbers");

    const auto rust = pieces("rust", "fn f<'a>(x: &'a str) -> char { 'x' }");

    check(has(rust, "fn", Role::keyword) && has(rust, "str", Role::type) && has(rust, "'x'", Role::string), "rust");
    check(!std::ranges::any_of(rust, [](const Piece& piece) {
      return piece.role == Role::string && piece.text.starts_with("'a");
    }),
        "a lifetime is not a string");

    const auto python = pieces("python", "def f():\n    \"\"\"doc\n    more\"\"\"\n    return None  # why\n");

    check(has(python, "def", Role::keyword) && has(python, "\"\"\"doc\n    more\"\"\"", Role::string) && has(python, "None", Role::constant) && has(python, "# why", Role::comment), "python");

    const auto shell = pieces("bash", "if [ -n x ]; then echo a#b 'a\\' # note\nfi\n");

    check(has(shell, "if", Role::keyword) && has(shell, "'a\\'", Role::string) && has(shell, "# note", Role::comment), "shell: no escape in single quotes");
    check(std::ranges::none_of(shell, [](const Piece& piece) {
      return piece.role == Role::comment && piece.text.starts_with("#b");
    }),
        "a # inside a word starts no comment");

    const auto lua = pieces("lua", "local s = [[long]] --[[ block ]] -- line\n");

    check(has(lua, "local", Role::keyword) && has(lua, "[[long]]", Role::string) && has(lua, "--[[ block ]]", Role::comment) && has(lua, "-- line", Role::comment), "lua");

    const auto yaml = pieces("yaml", "runs-on: ubuntu # os\nenabled: true\n");

    check(has(yaml, "runs-on", Role::keyword) && has(yaml, "true", Role::constant) && has(yaml, "# os", Role::comment), "yaml");

    const auto json = pieces("json", R"({"a": [1.5, true, null]})");

    check(has(json, "\"a\"", Role::string) && has(json, "1.5", Role::number) && has(json, "null", Role::constant), "json");
    check(has(pieces("go", "x := `a\nb`"), "`a\nb`", Role::string), "go's raw string spans lines");
    check(has(pieces("ts", "const x: number = `t`;"), "number", Role::type), "typescript");
    check(has(pieces("ruby", "def f = :sym"), ":sym", Role::constant), "ruby symbol");

    const auto diff = pieces("diff", "@@ -1 +1 @@\n-old\n+new\n same\n");

    check(has(diff, "@@ -1 +1 @@", Role::meta) && has(diff, "-old", Role::deleted) && has(diff, "+new", Role::inserted), "diff lines");
  }

  // Untrusted text: unknown and oversized text is one plain token, and any bytes lex in bounded
  // time with every token on a UTF-8 character.
  void bounds() {
    const auto plain = pieces("nope", "int x = 1;");

    check(plain.size() == 1 && plain.front().role == Role::plain, "an unknown language is one plain token");

    const std::string large(max_text + 1, 'x');

    check(pieces("cpp", large).size() == 1, "a text past max_text is one plain token");
    check(pieces("cpp", "\"open").back().role == Role::string && pieces("cpp", "/* open").back().role == Role::comment, "unterminated strings and comments end with the text");
    check(pieces("cpp", "\"a\\").back().role == Role::string, "an escape at the end stays in the text");

    std::minstd_rand random{7};
    const std::string_view alphabet = "\"'`#/*-+[]:\\\n ab1_\xc3\xa9";

    for (int round = 0; round < 200; ++round) {
      std::string text;

      for (int index = 0; index < 64; ++index) {
        text += alphabet[random() % alphabet.size()];
      }

      for (const auto* name : {"cpp", "rust", "go", "python", "ts", "lua", "sh", "json", "yaml", "ruby", "diff"}) {
        Lexer lexer{language(name), text};
        Token token;
        std::size_t covered = 0;
        std::size_t count = 0;

        while (lexer.next(token) && ++count <= text.size()) {
          const bool boundary = token.begin == covered && token.end > token.begin && token.end <= text.size();

          check(boundary, "random text: tokens cover it in order");
          if (!boundary) {
            return;
          }

          covered = token.end;
        }

        check(covered == text.size() && count <= text.size(), "random text: covered in at most a token a byte");
      }
    }

    const auto accented = pieces("cpp", "caf\xc3\xa9 = \"\xc3\xa9\";");

    for (const auto& piece : accented) {
      check((static_cast<unsigned char>(piece.text.front()) & 0xc0) != 0x80, "no token starts inside a character");
    }
  }

  const telar::testing::Case case_names{"render.highlight_names", names};
  const telar::testing::Case case_roles{"render.highlight_roles", roles};
  const telar::testing::Case case_bounds{"render.highlight_bounds", bounds};

}
