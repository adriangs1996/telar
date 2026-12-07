module;
#include <clang/AST/ASTContext.h>
#include <clang/AST/Decl.h>
#include <clang/ASTMatchers/ASTMatchFinder.h>
#include <llvm/ADT/StringMap.h>
#include <string>
#include <string_view>

export module telar.tbc.linter:core_lowering;

export namespace tbc_lint {
  // The tbc-core form of a function (lib/tbc/formal/TbcCore/Text.lean), or `(unsupported NAME
  // "reason")` when it uses what tbc-core does not have yet. tbc-core is the language the Lean model
  // gives a semantics, and whose checker is proven sound against it.
  [[nodiscard]] std::string lowerToCore(const clang::FunctionDecl& function, clang::ASTContext& context);

  // The ID `lowerToCore` gives the function, without lowering it.
  [[nodiscard]] std::string coreIdentifier(const clang::FunctionDecl& function, clang::ASTContext& context);

  // The name of a unit's tbc-core file: its source path with '/' spelled '%', as its stamp's.
  [[nodiscard]] std::string coreFileName(std::string_view source);

  // Writes the tbc-core form of every function the main file defines and a line-range sidecar per unit.
  class core_emitter final : public clang::ast_matchers::MatchFinder::MatchCallback {
  public:
    explicit core_emitter(std::string output);

    void registerMatchers(clang::ast_matchers::MatchFinder& finder);
    void run(const clang::ast_matchers::MatchFinder::MatchResult& result) override;
    void onEndOfTranslationUnit() override;

  private:
    std::string output_;
    std::string text_;
    std::string locations_;
    // How many functions of the unit took each identifier.
    llvm::StringMap<unsigned> identifiers_;
  };
}
