#ifndef TBC_LINTER_HEAP_LOWERING_HPP
#define TBC_LINTER_HEAP_LOWERING_HPP

#include <clang/AST/ASTContext.h>
#include <clang/AST/Decl.h>
#include <clang/ASTMatchers/ASTMatchFinder.h>
#include <clang/Basic/CodeGenOptions.h>
#include <llvm/ADT/SmallPtrSet.h>

#include <string>
#include <vector>

namespace tbc_lint {
  // The tbc-heap form of a function (lib/tbc/formal/TbcHeap/Text.lean), or `(unsupported ID "NAME"
  // "reason")` when it uses a construct the lowering does not translate. tbc-heap is the language whose
  // semantics lib/tbc/formal/TbcHeap gives, over which the proofs of telar::ds are stated. The
  // functions the lowered body calls are appended to `callees`. Every function of a unit compiled with
  // strict aliasing is unsupported: tbc-heap's typed cells model -fno-strict-aliasing.
  [[nodiscard]] std::string lowerToHeap(const clang::FunctionDecl& function, clang::ASTContext& context, bool strict_aliasing, std::vector<const clang::FunctionDecl*>& callees);

  // Writes, to one file per unit, the tbc-heap form of every template instantiation the unit's own
  // file instantiates, of every function it defines, and of every function they call, transitively.
  class heap_emitter final : public clang::ast_matchers::MatchFinder::MatchCallback {
  public:
    explicit heap_emitter(std::string output);

    void registerMatchers(clang::ast_matchers::MatchFinder& finder);
    // The options the unit is compiled with, which say whether it assumes strict aliasing.
    void compiledWith(const clang::CodeGenOptions& options);
    void run(const clang::ast_matchers::MatchFinder::MatchResult& result) override;
    void onEndOfTranslationUnit() override;

  private:
    std::string output_;
    clang::ASTContext* context_ = nullptr;
    bool strict_aliasing_ = true;
    std::vector<const clang::FunctionDecl*> roots_;
    llvm::SmallPtrSet<const clang::FunctionDecl*, 16> found_;
  };
}

#endif
