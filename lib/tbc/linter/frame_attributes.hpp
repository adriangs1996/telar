#ifndef TBC_LINTER_FRAME_ATTRIBUTES_HPP
#define TBC_LINTER_FRAME_ATTRIBUTES_HPP

#include <clang/AST/ASTConsumer.h>
#include <clang/Frontend/CompilerInstance.h>
#include <llvm/ADT/StringRef.h>
#include <llvm/Support/Error.h>

#include <memory>

namespace tbc_lint {
  // Reads the list `tbc-verify frame` writes: the tbc-core form of every function the checker
  // accepts whose body makes no call, which Func.frame (formal/TbcCore/Frame.lean) proves reads and
  // writes only its own storage and what its reference parameters designate, and Func.frame_nofree
  // proves ends the lifetime of none of them. The pass of this plugin, loaded again with
  // -fpass-plugin, gives those functions LLVM's memory(argmem: readwrite) and nofree.
  llvm::Error loadFrameList(llvm::StringRef path);

  // Lowers each function the unit's main file defines that the list names, and records whether its
  // tbc-core form is still the one the list certifies, and whether the compiler's options instrument
  // the unit after the pass. It runs before code generation, as the plugin's other consumers do, so
  // the pass that follows knows it; a unit it does not run over gets no attribute.
  std::unique_ptr<clang::ASTConsumer> createFrameConsumer(const clang::CompilerInstance& compiler);
}

#endif
