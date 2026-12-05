module;
#include <clang/AST/ASTConsumer.h>
#include <clang/AST/DeclBase.h>
#include <llvm/ADT/STLFunctionalExtras.h>
#include <memory>

export module telar.qt_moc.ast_extractor;

import telar.qt_moc.meta_model;

export namespace telar::qt_moc {

  std::unique_ptr<clang::ASTConsumer> createExtractorConsumer(UnitMeta& output);

  // Calls `visit` on each namespace and class definition that `context` holds and this unit parsed,
  // enclosing ones first. Never deserializes an imported BMI nor enters a function body.
  void forEachLocalDecl(const clang::DeclContext& context, llvm::function_ref<void(const clang::Decl&)> visit);

}
