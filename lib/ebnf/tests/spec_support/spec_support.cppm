module;
#include <algorithm>
#include <array>
#include <cstdint>
#include <fstream>
#include <gtest/gtest.h>
#include <iterator>
#include <map>
#include <memory>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>

export module telar.ebnf.tests.spec_support;

import telar.ebnf.matcher;

export namespace spec_support {

  using words = std::vector<std::string_view>;

  auto readSpec(std::string_view name) -> std::string;

  // Each spec compiled once for the whole test run.
  auto spec(std::string_view name) -> const ebnf::command_spec&;

  class SpecTest : public testing::Test {
  protected:
    std::unique_ptr<ebnf::match_scratch> scratch_ = std::make_unique<ebnf::match_scratch>();
    std::array<ebnf::candidate, 512> out_{};

    // What Tab offers after `line` for the `partial` word: literals as their text, providers
    // as @name.
    auto texts(std::string_view name, const words& line, std::string_view partial) -> std::vector<std::string>;

    // The description Tab shows for `text` after `line`, or empty.
    auto description(std::string_view name, const words& line, std::string_view text) -> std::string;

    // The first word the spec rejects in `line`, or -1 when it accepts the line.
    auto firstInvalid(std::string_view name, const words& line) -> std::int64_t;

    static auto contains(const std::vector<std::string>& shown, std::string_view expected) -> bool;
  };

}
