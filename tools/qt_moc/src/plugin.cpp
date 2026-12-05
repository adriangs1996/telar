#include <clang/AST/ASTConsumer.h>
#include <clang/AST/ASTContext.h>
#include <clang/AST/Attr.h>
#include <clang/AST/Decl.h>
#include <clang/AST/DeclCXX.h>
#include <clang/Basic/Diagnostic.h>
#include <clang/Basic/Module.h>
#include <clang/Basic/SourceManager.h>
#include <clang/Frontend/CompilerInstance.h>
#include <clang/Frontend/FrontendAction.h>
#include <clang/Frontend/FrontendPluginRegistry.h>
#include <llvm/ADT/SmallString.h>
#include <llvm/ADT/StringRef.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/Process.h>

#include <cctype>
#include <filesystem>
#include <fstream>
#include <memory>
#include <string>
#include <utility>
#include <vector>

import telar.qt_moc.ast_extractor;
import telar.qt_moc.attributes;
import telar.qt_moc.meta_model;

namespace {

  bool hasAnnotation(const clang::Decl* decl, llvm::StringRef annotation) {
    for (const auto* attr : decl->specific_attrs<clang::AnnotateAttr>()) {
      if (attr->getAnnotation() == annotation) {
        return true;
      }
    }

    return false;
  }

  // Validates that a [[qt::object]] class declares the 5 direct meta-object members required by
  // Qt 6.12's HasQ_OBJECT_Macro and QMetaObject linkage.
  void validateQtObject(clang::ASTContext& context, const clang::CXXRecordDecl* record) {
    bool has_static_meta = false;
    bool has_meta_object = false;
    bool has_metacast = false;
    bool has_metacall = false;
    bool has_static_metacall = false;

    for (const auto* decl : record->noload_decls()) {
      if (const auto* var = llvm::dyn_cast<clang::VarDecl>(decl)) {
        if (var->isStaticDataMember() && var->getName() == "staticMetaObject") {
          has_static_meta = true;
        }
      } else if (const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(decl)) {
        const auto name = method->getName();
        if (name == "metaObject") {
          has_meta_object = true;
        } else if (name == "qt_metacast") {
          has_metacast = true;
        } else if (name == "qt_metacall") {
          has_metacall = true;
        } else if (name == "qt_static_metacall" && method->isStatic()) {
          has_static_metacall = true;
        }
      }
    }

    auto& diagnostics = context.getDiagnostics();
    const auto missing = [&](llvm::StringRef member) {
      const auto id = diagnostics.getCustomDiagID(clang::DiagnosticsEngine::Error, "[[qt::object]] class '%0' must directly declare '%1'");

      diagnostics.Report(record->getLocation(), id) << record->getName() << member;
    };

    if (!has_static_meta) {
      missing("static const QMetaObject staticMetaObject");
    }

    if (!has_meta_object) {
      missing("const QMetaObject* metaObject() const override");
    }

    if (!has_metacast) {
      missing("void* qt_metacast(const char*) override");
    }

    if (!has_metacall) {
      missing("int qt_metacall(QMetaObject::Call, int, void**) override");
    }

    if (!has_static_metacall) {
      missing("static void qt_static_metacall(QObject*, QMetaObject::Call, int, void**)");
    }
  }

  bool writeAtomic(const std::filesystem::path& path, const std::string& content) {
    if (path.has_parent_path()) {
      std::error_code ec;

      std::filesystem::create_directories(path.parent_path(), ec);
    }

    const auto tmp = path.string() + "." + std::to_string(llvm::sys::Process::getProcessId()) + ".tmp";
    {
      std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
      if (!out) {
        return false;
      }

      out << content;
      if (!out) {
        return false;
      }
    }

    std::error_code ec;

    std::filesystem::rename(tmp, path, ec);
    if (ec) {
      std::filesystem::remove(tmp, ec);
      return false;
    }

    return true;
  }

  std::string makeStem(llvm::StringRef file_path, llvm::StringRef source_root) {
    llvm::SmallString<256> real_file;
    llvm::SmallString<256> real_root;
    llvm::StringRef effective_file = file_path;
    llvm::StringRef effective_root = source_root;

    if (!file_path.empty() && !llvm::sys::fs::real_path(file_path, real_file)) {
      effective_file = real_file;
    }

    if (!source_root.empty() && !llvm::sys::fs::real_path(source_root, real_root)) {
      effective_root = real_root;
    }

    llvm::StringRef rel = effective_file;

    if (!effective_root.empty() && rel.consume_front(effective_root)) {
      if (rel.starts_with("/") || rel.starts_with("\\")) {
        rel = rel.drop_front();
      }
    }

    std::string stem;

    stem.reserve(rel.size());
    for (const char ch : rel) {
      if (std::isalnum(static_cast<unsigned char>(ch)) || ch == '_') {
        stem.push_back(ch);
      } else {
        stem.push_back('_');
      }
    }

    return stem;
  }

  class QtPluginConsumer final : public clang::ASTConsumer {
  public:
    QtPluginConsumer(std::string meta_dir, std::string source_root, std::string file)
        : meta_dir_(std::move(meta_dir)),
          source_root_(std::move(source_root)),
          file_(std::move(file)) {}

    void HandleTranslationUnit(clang::ASTContext& context) override {
      const auto& sources = context.getSourceManager();
      bool declares_qt = false;

      telar::qt_moc::forEachLocalDecl(*context.getTranslationUnitDecl(), [&](const clang::Decl& decl) {
        if (!sources.isInMainFile(decl.getLocation())) {
          return;
        }

        if (const auto* record = llvm::dyn_cast<clang::CXXRecordDecl>(&decl); record != nullptr && hasAnnotation(record, "qt::object")) {
          declares_qt = true;
          validateQtObject(context, record);
        } else if (llvm::isa<clang::NamespaceDecl>(decl) && hasAnnotation(&decl, "qt::ns")) {
          declares_qt = true;
        }
      });

      // The meta-object of an interface, written beside the build for telar-moc --merge-batch.
      if (meta_dir_.empty() || !declares_qt || context.getDiagnostics().hasErrorOccurred()) {
        return;
      }

      const auto* mod = context.getCurrentNamedModule();
      if (mod == nullptr || !mod->isModuleInterfaceUnit()) {
        return;
      }

      telar::qt_moc::UnitMeta unit;

      unit.input_file = llvm::sys::path::filename(file_).str();
      telar::qt_moc::createExtractorConsumer(unit)->HandleTranslationUnit(context);

      if (!unit.errors.empty()) {
        auto& diagnostics = context.getDiagnostics();
        const auto id = diagnostics.getCustomDiagID(clang::DiagnosticsEngine::Error, "telar-qt: %0");

        for (const auto& error : unit.errors) {
          diagnostics.Report(id) << error;
        }

        return;
      }

      const auto stem = makeStem(file_, source_root_);
      const std::filesystem::path dir(meta_dir_);
      // A part left from an earlier compile would hand telar-moc a stale meta-object.
      const auto write = [&](const std::string& suffix, const std::string& content) {
        if (!writeAtomic(dir / (stem + suffix), content)) {
          auto& diagnostics = context.getDiagnostics();
          const auto id = diagnostics.getCustomDiagID(clang::DiagnosticsEngine::Error, "telar-qt: cannot write %0");

          diagnostics.Report(id) << (dir / (stem + suffix)).string();
        }
      };

      write(".moc.part", telar::qt_moc::emitMocPart(unit));
      write(".metatypes.json", telar::qt_moc::emitMetatypesJson(unit));
      write(".qmlmeta", telar::qt_moc::emitQmlMeta(unit));
    }

  private:
    std::string meta_dir_;
    std::string source_root_;
    std::string file_;
  };

  class QtPluginAction final : public clang::PluginASTAction {
  public:
    QtPluginAction() {
      telar::qt_moc::registerAttributes();
    }

    ActionType getActionType() override {
      return AddBeforeMainAction;
    }

  protected:
    bool ParseArgs(const clang::CompilerInstance& /*compiler*/, const std::vector<std::string>& arguments) override {
      for (const auto& raw : arguments) {
        llvm::StringRef arg(raw);

        if (arg.consume_front("meta-dir=")) {
          meta_dir_ = arg.str();
        } else if (arg.consume_front("source-root=")) {
          source_root_ = arg.str();
        }
      }

      return true;
    }

    std::unique_ptr<clang::ASTConsumer> CreateASTConsumer(clang::CompilerInstance& compiler, llvm::StringRef file) override {
      if (!compiler.getLangOpts().CPlusPlus) {
        return std::make_unique<clang::ASTConsumer>();
      }

      return std::make_unique<QtPluginConsumer>(meta_dir_, source_root_, file.str());
    }

  private:
    std::string meta_dir_;
    std::string source_root_;
  };

  // NOLINTNEXTLINE(bugprone-throwing-static-initialization)
  const clang::FrontendPluginRegistry::Add<QtPluginAction> registration("telar_qt", "Telar Qt module attribute registration and validation.");

}
