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

export module telar.ebnf.tests.parser_assertions;

import telar.ebnf.parser;
import telar.ebnf.lexer;

export namespace ebnf {
  constexpr auto tokenKindName(token_kind kind) -> std::string_view {
    switch (kind) {
    case token_kind::Identifier:
      return "Identifier";
    case token_kind::Number:
      return "Number";
    case token_kind::String:
      return "String";
    case token_kind::Equal:
      return "Equal";
    case token_kind::Semicolon:
      return "Semicolon";
    case token_kind::Pipe:
      return "Pipe";
    case token_kind::Comma:
      return "Comma";
    case token_kind::LParen:
      return "LParen";
    case token_kind::RParen:
      return "RParen";
    case token_kind::LBracket:
      return "LBracket";
    case token_kind::RBracket:
      return "RBracket";
    case token_kind::LBrace:
      return "LBrace";
    case token_kind::RBrace:
      return "RBrace";
    case token_kind::Question:
      return "Question";
    case token_kind::Plus:
      return "Plus";
    case token_kind::Aster:
      return "Aster";
    case token_kind::Minus:
      return "Minus";
    case token_kind::Dot:
      return "Dot";
    case token_kind::Dynamic:
      return "Dynamic";
    case token_kind::Colon:
      return "Colon";
    case token_kind::Tilde:
      return "Tilde";
    case token_kind::End:
      return "End";
    }

    return "Unknown";
  }

  constexpr auto nodeKindName(node_kind kind) -> std::string_view {
    switch (kind) {
    case node_kind::Root:
      return "Root";
    case node_kind::Reference:
      return "Reference";
    case node_kind::Literal:
      return "Literal";
    case node_kind::Alternative:
      return "Alternative";
    case node_kind::Concatenation:
      return "Concatenation";
    case node_kind::Optional:
      return "Optional";
    case node_kind::ZeroOrMore:
      return "ZeroOrMore";
    case node_kind::OneOrMore:
      return "OneOrMore";
    case node_kind::Exception:
      return "Exception";
    case node_kind::Rule:
      return "Rule";
    case node_kind::Dynamic:
      return "Dynamic";
    case node_kind::Description:
      return "Description";
    case node_kind::Glue:
      return "Glue";
    }

    return "Unknown";
  }

  void PrintTo(token_kind kind, std::ostream* out);

  void PrintTo(node_kind kind, std::ostream* out);

  void PrintTo(const token& token, std::ostream* out);
}

export namespace parser_testing {
  enum class DiagnosticColor : uint8_t {
    Expected,
    Actual,
  };

  auto colorsEnabled() -> bool;

  auto diagnosticLine(std::string_view text, DiagnosticColor color, bool enabled = colorsEnabled()) -> std::string;

  auto tokenIs(const ebnf::token& actual, ebnf::token_kind expected) -> testing::AssertionResult;

  auto childCount(ebnf::syntax_tree& tree, ebnf::node_handle parent) -> std::size_t;

  auto nthChild(ebnf::syntax_tree& tree, ebnf::node_handle parent, std::size_t n) -> ebnf::node_handle;

  template <typename T>
  [[tbc::generic]] auto nextTokenIs(ebnf::parser<T>& parser, ebnf::token_kind expected) -> testing::AssertionResult {
    try {
      return tokenIs(parser.peek(), expected);
    } catch (const std::exception& error) {
      return testing::AssertionFailure()
             << diagnosticLine("Expected next token: " + testing::PrintToString(expected), DiagnosticColor::Expected)
             << '\n'
             << diagnosticLine(std::string("Actual: peek() threw an exception: ") + error.what(), DiagnosticColor::Actual);
    } catch (...) {
      return testing::AssertionFailure()
             << diagnosticLine("Expected next token: " + testing::PrintToString(expected), DiagnosticColor::Expected)
             << '\n'
             << diagnosticLine("Actual: peek() threw a non-standard exception", DiagnosticColor::Actual);
    }
  }
}
