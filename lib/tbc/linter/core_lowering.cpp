module;
#include <clang/AST/ASTContext.h>
#include <clang/AST/Attr.h>
#include <clang/AST/Decl.h>
#include <clang/AST/DeclCXX.h>
#include <clang/AST/DeclObjC.h>
#include <clang/AST/DeclTemplate.h>
#include <clang/AST/Expr.h>
#include <clang/AST/ExprCXX.h>
#include <clang/AST/ExprObjC.h>
#include <clang/AST/GlobalDecl.h>
#include <clang/AST/Mangle.h>
#include <clang/AST/Stmt.h>
#include <clang/AST/StmtCXX.h>
#include <clang/AST/StmtObjC.h>
#include <clang/AST/Type.h>
#include <clang/ASTMatchers/ASTMatchFinder.h>
#include <clang/Basic/LangOptions.h>
#include <clang/Basic/SourceManager.h>
#include <llvm/ADT/ArrayRef.h>
#include <llvm/ADT/DenseMap.h>
#include <llvm/ADT/DenseSet.h>
#include <llvm/ADT/STLExtras.h>
#include <llvm/ADT/SmallPtrSet.h>
#include <llvm/ADT/SmallVector.h>
#include <llvm/ADT/StringExtras.h>
#include <llvm/ADT/StringMap.h>
#include <llvm/Support/raw_ostream.h>
#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include <algorithm>
#include <bit>
#include <cctype>
#include <charconv>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <tuple>
#include <utility>

module telar.tbc.linter;

import :core_lowering_internal;

namespace tbc_lint::core_lowering_detail {
  std::string lowering::lower(const clang::FunctionDecl& function) {
    const auto name = identifier(function);
    const auto display = quoted(function.getQualifiedNameAsString());

    lowerFunction(function);
    if (!error_.empty()) {
      return "(unsupported " + name + " " + display + " " + quoted(error_) + ")";
    }

    // Opt-in precision: a function is exact only when lowerFunction explicitly commits exactness.
    if (precision_ == precision_state::unreviewed) {
      markApproximate("__tbc_unreviewed");
    }

    std::string text;
    llvm::raw_string_ostream out(text);

    out << "(func " << name << " " << display;
    if (!approx_reasons_.empty()) {
      out << " (approx";
      for (const auto& reason : approx_reasons_) {
        out << ' ' << quoted(reason);
      }

      out << ')';
    }

    out << " (locals";
    for (const auto& type : types_) {
      out << ' ' << type;
    }

    out << ") (params " << params_ << ")";
    for (const auto& item : blocks_) {
      out << "\n  (block (";
      for (std::size_t index = 0; index < item.statements.size(); ++index) {
        out << (index == 0 ? "" : " ") << item.statements[index];
      }

      out << ") " << item.terminator << ')';
    }

    out << ')';
    return text;
  }

  // The function's mangled name, which tells overloads apart and spells nothing tbc-core's reader
  // treats specially; `main` and a C function keep their own. `main` and a function of internal
  // linkage share it with others of other units, and so does a weak definition, one candidate the
  // linker may replace with another unit's: their identifier names the unit too, in characters
  // tbc-core's reader keeps in one atom.
  std::string lowering::identifier(const clang::FunctionDecl& function) {
    const std::unique_ptr<clang::MangleContext> mangler(context_.createMangleContext());
    std::string name;
    llvm::raw_string_ostream out(name);

    if (mangler->shouldMangleDeclName(&function)) {
      const auto global = [&] {
        if (const auto* constructor = llvm::dyn_cast<clang::CXXConstructorDecl>(&function)) {
          return clang::GlobalDecl(constructor, clang::Ctor_Complete);
        }

        if (const auto* destructor = llvm::dyn_cast<clang::CXXDestructorDecl>(&function)) {
          return clang::GlobalDecl(destructor, clang::Dtor_Complete);
        }

        return clang::GlobalDecl(&function);
      }();

      mangler->mangleName(global, out);
    } else {
      out << function.getName();
    }

    const bool weak = llvm::any_of(function.redecls(), [](const clang::FunctionDecl* declaration) {
      return declaration->isWeak();
    });

    if (!function.isExternallyVisible() || function.isMain() || weak) {
      const auto& sources = context_.getSourceManager();
      const auto unit = sources.getFileEntryRefForID(sources.getMainFileID());

      out << '@';
      for (const char character : unit ? unit->getName() : llvm::StringRef("unit")) {
        out << (std::isspace(static_cast<unsigned char>(character)) != 0 || character == '(' || character == ')' || character == '"' || character == ';' ? '_' : character);
      }
    }

    return sanitizeAtom(std::move(name));
  }

  std::string lowering::sanitizeAtom(std::string text) {
    if (text.empty()) {
      return "_";
    }

    for (char& character : text) {
      if (std::isspace(static_cast<unsigned char>(character)) != 0 || character == '(' || character == ')' || character == '"' || character == ';') {
        character = '_';
      }
    }

    return text;
  }

  // Text between quotes, which tbc-core's reader ends at the next quote.
  std::string lowering::quoted(std::string_view from) {
    std::string text{from};

    std::ranges::replace(text, '"', '\'');
    return "\"" + text + "\"";
  }

  void lowering::lowerFunction(const clang::FunctionDecl& function) {
    const auto* self = llvm::dyn_cast<clang::CXXMethodDecl>(&function);
    if (self != nullptr && !self->isInstance()) {
      self = nullptr;
    }

    const auto result = function.getReturnType();

    return_type_ = result;
    is_consteval_ = function.isConsteval();
    const bool void_return = result->isVoidType();

    // Function-attribute preflight mirroring heap_lowering: attributes that impose UB or
    // optimization contracts not proven by tbc-core mark the function approximate.
    if (function.isNoReturn() || function.hasAttr<clang::ConstAttr>() || function.hasAttr<clang::PureAttr>() || function.hasAttr<clang::NonNullAttr>() || function.hasAttr<clang::ReturnsNonNullAttr>() || function.hasAttr<clang::AssumeAlignedAttr>() || function.hasAttr<clang::AllocAlignAttr>() || function.hasAttr<clang::RestrictAttr>() || (self != nullptr && self->getMethodQualifiers().hasRestrict()) || llvm::any_of(function.parameters(), [](const clang::ParmVarDecl* parameter) {
          return parameter->hasAttr<clang::NonNullAttr>() || parameter->hasAttr<clang::NoEscapeAttr>() || parameter->getType().getCanonicalType().isRestrictQualified() || parameter->getOriginalType().getCanonicalType().isRestrictQualified();
        })) {
      markApproximate("__tbc_func_attr");
    }

    // Shared caller/callee decision for `this`: exploded fields or a single caller-owned object slot.
    const auto self_sig = thisSignature(function);

    // Parameters: struct parameters whose uses are all plain field accesses explode into per-field
    // referents (like `this`); other reference params get a referent slot + borrowed ref local;
    // value params get an integer or opaque object slot.
    llvm::SmallVector<std::tuple<const clang::ParmVarDecl*, unsigned, std::string>, 8> referents;
    llvm::SmallVector<std::tuple<const clang::ParmVarDecl*, field_path, unsigned, std::string>, 8> param_field_referents;

    for (const auto* parameter : function.parameters()) {
      const auto parameter_type = parameter->getType();

      if (const auto exploded = explodedParamFields(function, parameter)) {
        for (const auto& [path, kind] : *exploded) {
          const auto slot = addLocal(plainValueType(path.back()->getType()).value_or(std::string(object_type)));

          param_field_referents.emplace_back(parameter, path, slot, kind);
        }

        continue;
      }

      if (parameter_type->isReferenceType()) {
        const auto inner = parameter_type.getNonReferenceType();
        const std::string kind = generalRefKind(parameter_type).value_or("unique");
        const auto slot = addLocal(generalValueType(inner));

        referents.emplace_back(parameter, slot, kind);
      } else {
        const auto slot = addLocal(generalValueType(parameter_type));

        locals_[parameter] = slot;
        if (parameter_type->isPointerType()) {
          opaque_pointers_.insert(parameter);
        }
      }
    }

    // `this`: either exploded integer/plain fields (fast path) or a single caller-owned object slot.
    llvm::SmallVector<std::pair<unsigned, std::string>, 4> field_referents;
    std::optional<std::pair<unsigned, std::string>> self_referent;

    if (self_sig.exploded) {
      for (const auto& [field, kind] : self_sig.fields) {
        field_referents.emplace_back(addLocal(plainValueType(field.back()->getType()).value_or(std::string(object_type))), kind);
      }
    } else if (self_sig.has_self) {
      self_referent = {addLocal(std::string(object_type)), self_sig.self_kind};
    }

    params_ = types_.size();
    blocks_.emplace_back();
    open_ = true;
    scopes_.emplace_back();

    for (std::size_t index = 0; index < self_sig.fields.size(); ++index) {
      const auto& [referent, kind] = field_referents[index];
      const auto reference = addRefLocal(kind, types_[referent]);

      fields_[self_sig.fields[index].first] = reference;
      emit("(assign " + var(reference) + " (borrow " + kind + " " + std::to_string(referent) + "))");
    }

    if (self_referent) {
      const auto& [referent, kind] = *self_referent;
      const auto reference = addRefLocal(kind, std::string(object_type));

      self_ref_ = reference;
      self_kind_ = kind;
      emit("(assign " + var(reference) + " (borrow " + kind + " " + std::to_string(referent) + "))");
    }

    for (const auto& [parameter, referent, kind] : referents) {
      const auto reference = addRefLocal(kind, types_[referent]);

      locals_[parameter] = reference;
      ref_locals_.insert(parameter);
      emit("(assign " + var(reference) + " (borrow " + kind + " " + std::to_string(referent) + "))");
    }

    for (const auto& [parameter, path, referent, kind] : param_field_referents) {
      const auto reference = addRefLocal(kind, types_[referent]);

      param_fields_[parameter][path] = reference;
      emit("(assign " + var(reference) + " (borrow " + kind + " " + std::to_string(referent) + "))");
    }

    // Defaulted or bodyless functions: model compiler-generated behavior directly.
    if (function.isDefaulted() || function.getBody() == nullptr) {
      if (self_ref_) {
        emitOpaqueCall("__tbc_default", std::string(object_type), " (" + self_kind_ + " " + std::to_string(*self_ref_) + ")");
      } else {
        emitOpaqueCall("__tbc_default", std::string(object_type), "");
      }

      terminate("(ret (const 0))");
      return;
    }

    // Constructors: lower member initializers before the body. Because `this` is not exploded in
    // constructors, member initializers do not store into destination fields, so mark approximate.
    if (const auto* ctor = llvm::dyn_cast<clang::CXXConstructorDecl>(&function)) {
      if (ctor->getNumCtorInitializers() > 0) {
        markApproximate("__tbc_ctor_init");
      }

      for (const auto* initializer : ctor->inits()) {
        if (const auto* init_expr = initializer->getInit()) {
          if (!evalAny(init_expr)) {
            return;
          }
        }
      }
    }

    if (function.getBody() != nullptr) {
      analyzeBodyLocals(function.getBody());
    }

    if (!statement(function.getBody())) {
      return;
    }

    // Destructors: run field/base destructors before returning.
    if (llvm::isa<clang::CXXDestructorDecl>(&function) && self_ref_ && open_) {
      emitOpaqueCall("__tbc_dtor_fields", std::string(object_type), " (unique " + std::to_string(*self_ref_) + ")");
    }

    // Falling off the end returns from void, main, constructors, and destructors;
    // from any other function it is undefined, which the checker rejects wherever reachable.
    if (open_) {
      leaveScopes(0);
      const bool implicit_return = void_return || function.isMain() || llvm::isa<clang::CXXConstructorDecl>(&function) || llvm::isa<clang::CXXDestructorDecl>(&function);

      terminate(implicit_return ? "(ret (const 0))" : "(unreachable)");
    }

    commitExactIfClean();
  }

  bool lowering::fail(std::string reason) {
    if (error_.empty()) {
      error_ = std::move(reason);
    }

    return false;
  }

  std::nullopt_t lowering::missing(std::string reason) {
    fail(std::move(reason));
    return std::nullopt;
  }

  unsigned lowering::addLocal(std::string type) {
    types_.push_back(std::move(type));
    return static_cast<unsigned>(types_.size() - 1);
  }

  unsigned lowering::addRefLocal(std::string_view kind, std::string target_type) { // NOLINT(bugprone-easily-swappable-parameters)
    const auto local = addLocal("(ref " + std::string(kind) + ")");

    ref_target_types_[local] = std::move(target_type);
    return local;
  }

  std::string lowering::placeCoreType(const place& target) const {
    if (target.isVar()) {
      return target.local.index < types_.size() ? types_[target.local.index] : std::string();
    }

    const auto found = ref_target_types_.find(target.local.index);

    return found != ref_target_types_.end() ? found->second : std::string();
  }

  lowering::operand lowering::copyPlace(const place& target) const {
    return operand::copy(target, placeCoreType(target));
  }

  lowering::operand lowering::copyLocal(unsigned local) const {
    return operand::copy(place::var(local), local < types_.size() ? types_[local] : std::string());
  }

  std::size_t lowering::newBlock() {
    blocks_.emplace_back();
    return blocks_.size() - 1;
  }

  void lowering::emit(std::string statement) {
    if (open_) {
      blocks_[current_].statements.push_back(std::move(statement));
    }
  }

  void lowering::terminate(std::string terminator) {
    if (open_) {
      blocks_[current_].terminator = std::move(terminator);
      open_ = false;
    }
  }

  void lowering::startBlock(std::size_t index) {
    current_ = index;
    open_ = true;
  }

  void lowering::markApproximate(std::string_view reason) {
    precision_ = precision_state::approximate;
    if (std::ranges::find(approx_reasons_, reason) == approx_reasons_.end()) {
      approx_reasons_.emplace_back(reason);
    }
  }

  void lowering::commitExactIfClean() {
    if (precision_ == precision_state::unreviewed && approx_reasons_.empty()) {
      precision_ = precision_state::exact;
    }
  }

  // Lossy placeholder: any lowering path that invents storage, discards state, or substitutes a
  // value must use this helper so the function becomes approximate by construction.
  lowering::operand lowering::approximateZero(std::string_view reason) {
    markApproximate(reason);
    return operand::constant("0");
  }

  unsigned lowering::emitOpaqueCall(std::string_view callee, const std::string& result_type, const std::string& args) {
    if (!callee.starts_with("__tbc_std_container_")) {
      markApproximate(callee);
    }

    const auto local = addLocal(result_type);

    emit("(assign " + var(local) + " (call " + std::string(callee) + " " + result_type + args + "))");
    return local;
  }

  // Emits `(assign target_place ...)` with guaranteed type match to `target_type`.
  void lowering::emitAssign(const std::string& target_place, const std::string& target_type, const operand& val_operand) {
    if (val_operand.isConst()) {
      // If target is `(int 0 unsigned)` and constant isn't 0, discarding its value is approximate.
      if (target_type == object_type && val_operand.constant_text != "0") {
        markApproximate("__tbc_lossy_assign");
        emit("(assign " + target_place + " (use (const 0)))");
        return;
      }

      emit("(assign " + target_place + " (use " + val_operand.format() + "))");
      return;
    }

    const auto src_type = val_operand.copyType();
    if (src_type && *src_type != target_type) {
      if (src_type->starts_with("(ref ") || target_type.starts_with("(ref ")) {
        const auto coerced = emitOpaqueCall("__tbc_coerce", target_type, "");

        emit("(assign " + target_place + " (use (copy " + var(coerced) + ")))");
      } else {
        if (target_type == object_type || *src_type == object_type) {
          markApproximate("__tbc_lossy_cast");
        }

        emit("(assign " + target_place + " (cast " + target_type + " " + val_operand.format() + "))");
      }

      return;
    }

    emit("(assign " + target_place + " (use " + val_operand.format() + "))");
  }

  std::string lowering::var(unsigned local) {
    return "(var " + std::to_string(local) + ")";
  }

  std::string lowering::deref(unsigned local) {
    return "(deref " + std::to_string(local) + ")";
  }

  lowering::operand lowering::temporary(const std::string& core_type, const std::string& rvalue) { // NOLINT(bugprone-easily-swappable-parameters)
    const auto local = addLocal(core_type);

    emit("(assign " + var(local) + " " + rvalue + ")");
    return operand::copy(place::var(local), core_type);
  }

  // Classifies owning standard containers from Clang's AST (independent of libc++ vs libstdc++
  // mangling) so tbc-verify's call audit does not rely on ABI-specific symbol prefixes.
  bool lowering::isBannedStdContainerCallee(const clang::FunctionDecl& callee) {
    const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&callee);
    const auto* record = method != nullptr ? method->getParent() : nullptr;
    if (record == nullptr || record->getIdentifier() == nullptr) {
      return false;
    }

    const auto* context = record->getDeclContext()->getRedeclContext();

    for (const auto* inline_space = llvm::dyn_cast<clang::NamespaceDecl>(context); inline_space != nullptr && inline_space->isInlineNamespace(); inline_space = llvm::dyn_cast<clang::NamespaceDecl>(context)) {
      context = inline_space->getParent()->getRedeclContext();
    }

    const auto* name_space = llvm::dyn_cast<clang::NamespaceDecl>(context);
    if (name_space == nullptr || !name_space->getParent()->getRedeclContext()->isTranslationUnit() || name_space->getName() != "std") {
      return false;
    }

    const auto name = record->getName();

    return name == "vector" || name == "basic_string" || name == "unordered_map" || name == "unordered_set" || name == "map" || name == "set" || name == "list" || name == "deque";
  }

  std::string lowering::calleeSymbol(const clang::FunctionDecl& callee) {
    std::string symbol = identifier(callee);

    if (isBannedStdContainerCallee(callee)) {
      return "__tbc_std_container_" + symbol;
    }

    return symbol;
  }
}

namespace tbc_lint {
  std::string coreFileName(std::string_view source) {
    std::string escaped;

    escaped.reserve(source.size() + 5);
    for (const char ch : source) {
      if (ch == '%') {
        escaped += "%%";
      } else if (ch == '/') {
        escaped += '%';
      } else {
        escaped += ch;
      }
    }

    escaped += ".core";
    return escaped;
  }

  std::string lowerToCore(const clang::FunctionDecl& function, clang::ASTContext& context) {
    return core_lowering_detail::lowering(context).lower(function);
  }

  std::string coreIdentifier(const clang::FunctionDecl& function, clang::ASTContext& context) {
    return core_lowering_detail::lowering(context).identifier(function);
  }

  core_emitter::core_emitter(std::string output)
      : output_(std::move(output)) {}

  void core_emitter::registerMatchers(clang::ast_matchers::MatchFinder& finder) {
    using namespace clang::ast_matchers;

    finder.addMatcher(functionDecl(isDefinition(), isExpansionInMainFile()).bind("core"), this);
  }

  void core_emitter::run(const clang::ast_matchers::MatchFinder::MatchResult& result) {
    const auto* function = result.Nodes.getNodeAs<clang::FunctionDecl>("core");
    if (function == nullptr || function->isDependentContext() || function->isDeleted()) {
      return;
    }

    const auto& sources = *result.SourceManager;

    locations_ += std::to_string(sources.getExpansionLineNumber(function->getBeginLoc())) + '\t' + std::to_string(sources.getExpansionLineNumber(function->getEndLoc())) + '\n';

    // Record skipped template instantiations and implicit definitions explicitly so call audits
    // distinguish skipped same-unit definitions from external callees.
    if (function->isTemplateInstantiation() || function->isImplicit()) {
      const auto id = coreIdentifier(*function, *result.Context);
      const auto* reason = function->isTemplateInstantiation() ? "template-instantiation" : "implicit";
      auto display = function->getQualifiedNameAsString();

      std::ranges::replace(display, '"', '\'');
      text_ += "(skipped " + id + " \"" + display + "\" \"" + reason + "\")\n";
      return;
    }

    auto lowered = lowerToCore(*function, *result.Context);
    const auto begin = lowered.find(' ') + 1;
    const auto end = lowered.find(' ', begin);
    const auto uses = identifiers_[llvm::StringRef(lowered).slice(begin, end)]++;

    if (uses > 0) {
      lowered.insert(end, "#" + std::to_string(uses));
    }

    text_ += lowered;
    text_ += '\n';
  }

  void core_emitter::onEndOfTranslationUnit() {
    std::error_code error;
    llvm::raw_fd_ostream out(output_, error);

    if (error) {
      llvm::errs() << "tbc: cannot write " << output_ << ": " << error.message() << '\n';
      return;
    }

    out << text_;
    text_.clear();
    identifiers_.clear();

    const auto location_path = output_ + ".locations";
    llvm::raw_fd_ostream locations(location_path, error);

    if (error) {
      llvm::errs() << "tbc: cannot write " << location_path << ": " << error.message() << '\n';
      return;
    }

    locations << locations_;
    locations_.clear();
  }
}
