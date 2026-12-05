module;
#include <clang/AST/ASTConsumer.h>
#include <clang/ASTMatchers/ASTMatchFinder.h>
#include <clang/Basic/CodeGenOptions.h>
#include <cstdint>
#include <llvm/ADT/StringRef.h>
#include <memory>
#include <optional>
#include <string>

export module telar.tbc.linter:pipeline;

import :blank_lines;
import :checked_definitions;
import :const_overloads;
import :core_lowering;
import :heap_lowering;
import :interface_bodies;
import :standard_containers;

export namespace tbc_lint {
  enum class checker_kind : std::uint8_t {
    lifetime,
    bounds,
    blank_lines,
    interface_bodies,
    standard_containers,
    safety,
  };

  std::optional<checker_kind> checkerNamed(llvm::StringRef name);

  struct pipeline_settings {
    bool lifetime = true;
    bool bounds = false;
    bool blank_lines = false;
    bool interface_bodies = false;
    bool standard_containers = false;
    bool safety = false;
    bool errors = false;
    std::string header_filter;
    // The file this unit's functions are written to in tbc-core's form, or nothing.
    std::string core_output;
    // The file this unit's instantiations and their callees are written to in tbc-heap's form, or
    // nothing.
    std::string heap_output = {};
    blank_line_fixes* fixes = nullptr;
    interface_modules* interfaces = nullptr;
    checked_definitions* checked = nullptr;
    container_allowlist* containers = nullptr;
  };

  // Owns the AST matchers and per-TU analysis state for one translation unit, shared between the
  // standalone tbc-lint driver and the Clang compiler plugin.
  class unit_pipeline {
  public:
    explicit unit_pipeline(pipeline_settings settings);
    ~unit_pipeline();

    unit_pipeline(const unit_pipeline&) = delete;
    unit_pipeline& operator=(const unit_pipeline&) = delete;
    unit_pipeline(unit_pipeline&&) = delete;
    unit_pipeline& operator=(unit_pipeline&&) = delete;

    [[nodiscard]] std::unique_ptr<clang::ASTConsumer> createConsumer(const clang::CodeGenOptions& options);

  private:
    class borrow_check;

    pipeline_settings settings_;
    clang::ast_matchers::MatchFinder finder_;
    std::unique_ptr<borrow_check> borrows_;
    std::optional<const_overload_check> overloads_;
    std::optional<blank_line_check> blank_lines_;
    std::optional<standard_container_check> containers_;
    std::optional<core_emitter> core_;
    std::optional<heap_emitter> heap_;
    bool has_matchers_ = false;
  };
}
