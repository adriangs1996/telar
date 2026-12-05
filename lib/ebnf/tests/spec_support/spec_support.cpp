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

module telar.ebnf.tests.spec_support;

import telar.ebnf.matcher;

namespace spec_support {
  auto readSpec(std::string_view name) -> std::string {
    auto file = std::ifstream{std::string{EBNF_SPECS_DIR} + "/" + std::string{name} + ".ebnf", std::ios::binary};
    if (!file) {
      throw std::runtime_error("Missing spec " + std::string{name});
    }
    return {std::istreambuf_iterator<char>{file}, std::istreambuf_iterator<char>{}};
  }

  auto spec(std::string_view name) -> const ebnf::command_spec& {
    static std::map<std::string, std::unique_ptr<ebnf::command_spec>, std::less<>> compiled;
    auto found = compiled.find(name);
    if (found == compiled.end()) {
      found = compiled.emplace(std::string{name}, std::make_unique<ebnf::command_spec>(ebnf::command_spec::compile(readSpec(name)))).first;
    }
    return *found->second;
  }

  auto SpecTest::texts(std::string_view name, const words& line, std::string_view partial) -> std::vector<std::string> {
    const auto result = spec(name).complete(line, partial, *scratch_, out_);
    EXPECT_EQ(result.status, ebnf::match_status::valid);
    std::vector<std::string> shown;
    for (std::size_t index = 0; index < result.count; ++index) {
      const auto& candidate = out_[index];
      shown.push_back((candidate.kind == ebnf::candidate_kind::provider ? "@" : "") + std::string{candidate.prefix} + std::string{candidate.text});
    }
    return shown;
  }

  auto SpecTest::description(std::string_view name, const words& line, std::string_view text) -> std::string {
    const auto result = spec(name).complete(line, text, *scratch_, out_);
    for (std::size_t index = 0; index < result.count; ++index) {
      if (out_[index].text == text) {
        return std::string{out_[index].description};
      }
    }
    return {};
  }

  auto SpecTest::firstInvalid(std::string_view name, const words& line) -> std::int64_t {
    const auto result = spec(name).check(line, *scratch_);
    EXPECT_NE(result.status, ebnf::match_status::unknown);
    return result.status == ebnf::match_status::invalid ? std::int64_t{result.word} : -1;
  }

  auto SpecTest::contains(const std::vector<std::string>& shown, std::string_view expected) -> bool {
    return std::ranges::find(shown, expected) != shown.end();
  }
}
