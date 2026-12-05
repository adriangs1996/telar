module;
#include <clang/AST/ASTContext.h>
#include <clang/AST/Decl.h>
#include <clang/AST/Stmt.h>
#include <cstdint>
#include <llvm/ADT/DenseSet.h>

export module telar.tbc.linter:safety_checks;

export namespace tbc_lint {
  // Reports the operations safe C++ leaves to [[tbc::unsafe("...")]] regions (docs/rust-parity.md,
  // "The safe subset"), outside any such region of the function: tbc-unsafe-operation for each, and
  // tbc-const-cast for a C-style cast that removes const. A signed division or remainder whose divisor
  // may be -1 is tbc-division-overflow, and a function C or Objective-C calls that may throw is
  // tbc-unwind-boundary.
  void checkSafety(const clang::FunctionDecl& function, clang::ASTContext& context, bool errors, llvm::DenseSet<std::uint64_t>& reported);

  // The same rules for what runs outside any function body: a global's initializer, a field's
  // default initializer, a parameter's default argument, and an Objective-C method.
  void checkSafety(const clang::Decl& declaration, clang::ASTContext& context, bool errors, llvm::DenseSet<std::uint64_t>& reported);

  // Whether `statement` lies in a [[tbc::unsafe("...")]] region: a compound statement or a function
  // definition so marked, where the checks of safe code give way to the region's own reasoning.
  [[nodiscard]] bool inUnsafeRegion(const clang::Stmt& statement, clang::ASTContext& context);
}
