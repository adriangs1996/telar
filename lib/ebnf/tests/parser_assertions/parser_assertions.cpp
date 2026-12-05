module;
#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <gtest/gtest.h>
#include <optional>
#include <ostream>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

module telar.ebnf.tests.parser_assertions;

import telar.ebnf.parser;
import telar.ebnf.lexer;

namespace ebnf {
  void PrintTo(token_kind kind, std::ostream* out) {
    *out << "TokenKind::" << tokenKindName(kind);
  }

  void PrintTo(node_kind kind, std::ostream* out) {
    *out << "NodeKind::" << nodeKindName(kind);
  }

  void PrintTo(const token& token, std::ostream* out) {
    PrintTo(token.kind, out);
    *out << " with text " << testing::PrintToString(token.text);
  }
}

namespace parser_testing {
  auto colorsEnabled() -> bool {
    if (std::getenv("NO_COLOR") != nullptr) {
      return false;
    }

    const auto mode = GTEST_FLAG_GET(color);

    if (mode == "yes" || mode == "true" || mode == "t" || mode == "1") {
      return true;
    }

    if (mode != "auto") {
      return false;
    }

    const auto* term = std::getenv("TERM");

    return term != nullptr && std::string_view(term) != "dumb" && testing::internal::posix::IsATTY(testing::internal::posix::FileNo(stdout)) != 0;
  }

  auto diagnosticLine(std::string_view text, DiagnosticColor color, bool enabled) -> std::string {
    if (!enabled) {
      return std::string(text);
    }

    const auto prefix = color == DiagnosticColor::Expected ? "\x1b[32m" : "\x1b[31m";

    return std::string(prefix) + std::string(text) + "\x1b[0m";
  }

  auto tokenIs(const ebnf::token& actual, ebnf::token_kind expected) -> testing::AssertionResult {
    if (actual.kind == expected) {
      return testing::AssertionSuccess();
    }

    return testing::AssertionFailure()
           << diagnosticLine("Expected next token: " + testing::PrintToString(expected), DiagnosticColor::Expected)
           << '\n'
           << diagnosticLine("Actual next token: " + testing::PrintToString(actual), DiagnosticColor::Actual);
  }

  auto childCount(ebnf::syntax_tree& tree, ebnf::node_handle parent) -> std::size_t {
    std::size_t count = 0;
    auto child = tree.getFirstChild(parent);

    while (child != ebnf::none_handle) {
      count++;
      child = tree.getFirstSibling(child);
    }

    return count;
  }

  auto nthChild(ebnf::syntax_tree& tree, ebnf::node_handle parent, std::size_t n) -> ebnf::node_handle {
    auto child = tree.getFirstChild(parent);

    for (std::size_t i = 0; i < n && child != ebnf::none_handle; i++) {
      child = tree.getFirstSibling(child);
    }

    return child;
  }
}
