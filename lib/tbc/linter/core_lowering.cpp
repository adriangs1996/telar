#include "core_lowering.hpp"

#include "view_type.hpp"

#include <clang/AST/DeclCXX.h>
#include <clang/AST/DeclObjC.h>
#include <clang/AST/Expr.h>
#include <clang/AST/ExprCXX.h>
#include <clang/AST/ExprObjC.h>
#include <clang/AST/GlobalDecl.h>
#include <clang/AST/Mangle.h>
#include <clang/AST/Stmt.h>
#include <clang/AST/StmtCXX.h>
#include <clang/AST/StmtObjC.h>
#include <clang/Basic/SourceManager.h>
#include <llvm/ADT/DenseMap.h>
#include <llvm/ADT/DenseSet.h>
#include <llvm/ADT/STLExtras.h>
#include <llvm/ADT/SmallPtrSet.h>
#include <llvm/ADT/SmallVector.h>
#include <llvm/ADT/StringExtras.h>
#include <llvm/Support/raw_ostream.h>

#include <algorithm>
#include <bit>
#include <cctype>
#include <cstddef>
#include <cstdint>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

namespace tbc_lint {
  namespace {
    // A field of `this` as the chain of fields that names it, `this->a.b` as {a, b}.
    using field_path = std::vector<const clang::FieldDecl*>;

    // The type of an opaque object or non-integer value: a zero-bit integer, which holds only 0,
    // so its storage, initialization, borrows and destructor calls are all tbc-core tracks of it.
    constexpr std::string_view object_type = "(int 0 unsigned)";

    class lowering {
    public:
      explicit lowering(clang::ASTContext& context)
          : context_(context) {}

      std::string lower(const clang::FunctionDecl& function) {
        const auto name = identifier(function);
        const auto display = quoted(function.getQualifiedNameAsString());

        lowerFunction(function);
        if (!error_.empty()) {
          return "(unsupported " + name + " " + display + " " + quoted(error_) + ")";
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
      std::string identifier(const clang::FunctionDecl& function) {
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

    private:
      struct local_id {
        unsigned index = 0;

        [[nodiscard]] std::string str() const {
          return std::to_string(index);
        }
      };

      struct place {
        enum class kind : std::uint8_t {
          var,
          deref,
        };

        kind tag = kind::var;
        local_id local{};

        [[nodiscard]] bool isVar() const noexcept {
          return tag == kind::var;
        }

        [[nodiscard]] bool isDeref() const noexcept {
          return tag == kind::deref;
        }

        [[nodiscard]] std::string format() const {
          return (isVar() ? "(var " : "(deref ") + local.str() + ")";
        }

        [[nodiscard]] static place var(unsigned index) noexcept {
          return {.tag = kind::var, .local = {.index = index}};
        }

        [[nodiscard]] static place deref(unsigned index) noexcept {
          return {.tag = kind::deref, .local = {.index = index}};
        }
      };

      struct operand {
        enum class kind : std::uint8_t {
          constant,
          copy,
        };

        kind tag = kind::constant;
        std::string constant_text;
        place source{};

        [[nodiscard]] std::string format() const {
          return tag == kind::constant ? "(const " + constant_text + ")" : "(copy " + source.format() + ")";
        }

        [[nodiscard]] static operand constant(std::string value) {
          return {.tag = kind::constant, .constant_text = std::move(value), .source = {}};
        }

        [[nodiscard]] static operand copy(place target) noexcept {
          return {.tag = kind::copy, .constant_text = {}, .source = target};
        }
      };

      struct block {
        std::vector<std::string> statements;
        std::string terminator;
      };

      struct scope_entry {
        unsigned local = 0;
        std::string dtor_name;
      };

      struct loop {
        std::optional<std::size_t> next;
        std::size_t exit = 0;
        std::size_t depth = 0;
      };

      static std::string sanitizeAtom(std::string text) {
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
      static std::string quoted(std::string text) {
        std::ranges::replace(text, '"', '\'');
        return "\"" + text + "\"";
      }

      // A method of the same object a call on `this` reaches, whose body is known and which no override
      // replaces: an override could touch fields the call does not pass.
      static const clang::CXXMethodDecl* thisCallee(const clang::CXXMemberCallExpr& call) {
        const auto* object = call.getImplicitObjectArgument();
        const auto* method = call.getMethodDecl();
        if (object == nullptr || method == nullptr || !llvm::isa<clang::CXXThisExpr>(object->IgnoreParenImpCasts())) {
          return nullptr;
        }

        const bool replaced = method->isVirtual() && !method->hasAttr<clang::FinalAttr>() && !method->getParent()->hasAttr<clang::FinalAttr>();
        const auto* definition = llvm::dyn_cast_or_null<clang::CXXMethodDecl>(method->getDefinition());

        return replaced || definition == nullptr || definition->getBody() == nullptr ? nullptr : definition;
      }

      static std::optional<field_path> fieldPath(const clang::MemberExpr& member) {
        field_path path;
        const clang::Expr* base = &member;

        while (const auto* step = llvm::dyn_cast<clang::MemberExpr>(base)) {
          const auto* field = llvm::dyn_cast<clang::FieldDecl>(step->getMemberDecl());
          const auto object = step->isArrow() ? step->getBase()->getType()->getPointeeType() : step->getBase()->getType();
          const auto* holder = object.isNull() ? nullptr : object->getAsCXXRecordDecl();
          if (field == nullptr || holder == nullptr || holder->getNumVBases() != 0 || field->getParent()->isUnion() || field->getType()->isReferenceType() || field->getType()->isAnyPointerType() || field->isMutable()) {
            return std::nullopt;
          }

          path.insert(path.begin(), field);
          base = step->getBase()->IgnoreParenImpCasts();
          if (step->isArrow() && !llvm::isa<clang::CXXThisExpr>(base)) {
            return std::nullopt;
          }
        }

        if (!llvm::isa<clang::CXXThisExpr>(base)) {
          return std::nullopt;
        }

        return path;
      }

      bool thisFields(const clang::CXXMethodDecl& method, std::vector<field_path>& fields, llvm::SmallPtrSetImpl<const clang::CXXMethodDecl*>& visited) {
        if (!visited.insert(&method).second) {
          return true;
        }

        llvm::SmallVector<const clang::Stmt*, 32> pending{method.getBody()};

        while (!pending.empty()) {
          const auto* node = pending.pop_back_val();
          if (node == nullptr) {
            continue;
          }

          if (const auto* call = llvm::dyn_cast<clang::CXXMemberCallExpr>(node); call != nullptr && llvm::isa<clang::CXXThisExpr>(call->getImplicitObjectArgument() == nullptr ? call : call->getImplicitObjectArgument()->IgnoreParenImpCasts())) {
            const auto* callee = thisCallee(*call);
            if (callee == nullptr || !thisFields(*callee, fields, visited)) {
              return false;
            }

            for (const auto* argument : call->arguments()) {
              pending.push_back(argument);
            }

            continue;
          }

          if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(node)) {
            if (const auto path = fieldPath(*member)) {
              if (path->back()->isBitField() || !plainValueType(path->back()->getType())) {
                return false;
              }

              if (std::ranges::find(fields, *path) == fields.end()) {
                fields.push_back(*path);
              }

              continue;
            }
          }

          if (llvm::isa<clang::CXXThisExpr>(node) || llvm::isa<clang::LambdaExpr>(node)) {
            return false;
          }

          for (const auto* child : node->children()) {
            pending.push_back(child);
          }
        }

        return true;
      }

      std::optional<std::vector<field_path>> thisFields(const clang::CXXMethodDecl& method) {
        std::vector<field_path> fields;
        llvm::SmallPtrSet<const clang::CXXMethodDecl*, 8> visited;

        if (!thisFields(method, fields, visited)) {
          return std::nullopt;
        }

        for (const auto& outer : fields) {
          for (const auto& inner : fields) {
            if (&outer != &inner && outer.size() < inner.size() && std::equal(outer.begin(), outer.end(), inner.begin())) {
              return std::nullopt;
            }
          }
        }

        std::ranges::sort(fields, [](const field_path& left, const field_path& right) {
          return std::ranges::lexicographical_compare(left, right, {}, [](const clang::FieldDecl* field) {
            return field->getFieldIndex();
          },
              [](const clang::FieldDecl* field) {
                return field->getFieldIndex();
              });
        });

        return fields;
      }

      static std::string fieldKind(const clang::CXXMethodDecl& method, const field_path& path) {
        const bool constant = llvm::any_of(path, [](const clang::FieldDecl* field) {
          return field->getType().isConstQualified();
        });

        const bool mutable_field = llvm::any_of(path, [](const clang::FieldDecl* field) {
          return field->isMutable();
        });

        return constant || (method.isConst() && !mutable_field) ? "shared" : "unique";
      }

      // Whether a value type has a non-trivial destructor that must run on scope exit.
      static std::string destructorName(clang::QualType type) {
        type = type.getCanonicalType();
        while (const auto* array = llvm::dyn_cast<clang::ConstantArrayType>(type.getTypePtr())) {
          type = array->getElementType().getCanonicalType();
        }

        const auto* record = type->getAsCXXRecordDecl();
        if (record == nullptr || !record->hasDefinition() || record->hasTrivialDestructor()) {
          return {};
        }

        return sanitizeAtom("__dtor_" + record->getQualifiedNameAsString());
      }

      // Field path rooted at a non-pointer parameter `param.a.b`.
      static std::optional<field_path> paramFieldPathFor(const clang::MemberExpr& member, const clang::ParmVarDecl* target_param) {
        field_path path;
        const clang::Expr* base = &member;

        while (const auto* step = llvm::dyn_cast<clang::MemberExpr>(base)) {
          if (step->isArrow()) {
            return std::nullopt;
          }

          const auto* field = llvm::dyn_cast<clang::FieldDecl>(step->getMemberDecl());
          const auto object = step->getBase()->getType();
          const auto* holder = object.isNull() ? nullptr : object->getAsCXXRecordDecl();
          if (field == nullptr || holder == nullptr || holder->getNumVBases() != 0 || field->getParent()->isUnion() || field->getType()->isReferenceType() || field->getType()->isAnyPointerType() || field->isMutable() || field->isBitField() || field->getType().isVolatileQualified()) {
            return std::nullopt;
          }

          path.insert(path.begin(), field);
          base = withoutNoOp(step->getBase());
        }

        const auto* ref = llvm::dyn_cast_or_null<clang::DeclRefExpr>(base);
        if (ref == nullptr || ref->getDecl() != target_param) {
          return std::nullopt;
        }

        return path;
      }

      // Collects all accessed plain fields of a non-pointer struct parameter `param` if every use of
      // `param` in `body` is a field access with no prefix overlap.
      std::optional<std::vector<field_path>> paramFields(const clang::Stmt* body, const clang::ParmVarDecl* param) const {
        const auto inner = param->getType().getNonReferenceType();
        const auto* record = inner.isNull() || inner.isVolatileQualified() ? nullptr : inner->getAsCXXRecordDecl();
        if (record == nullptr || !record->hasDefinition() || record->isUnion() || record->isPolymorphic() || record->getNumVBases() != 0) {
          return std::nullopt;
        }

        std::vector<field_path> fields;
        bool ok = true;

        auto visit = [&](auto&& self_visit, const clang::Stmt* node) -> void {
          if (node == nullptr || !ok) {
            return;
          }

          if (const auto* lambda = llvm::dyn_cast<clang::LambdaExpr>(node)) {
            for (const auto& cap : lambda->captures()) {
              if (cap.capturesVariable() && cap.getCapturedVar() == param) {
                ok = false;
                return;
              }
            }

            self_visit(self_visit, lambda->getBody());
            return;
          }

          if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(node)) {
            if (const auto path = paramFieldPathFor(*member, param)) {
              if (!plainValueType(path->back()->getType())) {
                ok = false;
                return;
              }

              if (std::ranges::find(fields, *path) == fields.end()) {
                fields.push_back(*path);
              }

              return;
            }
          }

          if (const auto* ref = llvm::dyn_cast<clang::DeclRefExpr>(node); ref != nullptr && ref->getDecl() == param) {
            ok = false;
            return;
          }

          for (const auto* child : node->children()) {
            self_visit(self_visit, child);
          }
        };

        visit(visit, body);
        if (!ok || fields.empty()) {
          return std::nullopt;
        }

        for (const auto& outer : fields) {
          for (const auto& inner_path : fields) {
            if (&outer != &inner_path && outer.size() < inner_path.size() && std::equal(outer.begin(), outer.end(), inner_path.begin())) {
              return std::nullopt;
            }
          }
        }

        std::ranges::sort(fields, [](const field_path& left, const field_path& right) {
          return std::ranges::lexicographical_compare(left, right, {}, [](const clang::FieldDecl* field) {
            return field->getFieldIndex();
          },
              [](const clang::FieldDecl* field) {
                return field->getFieldIndex();
              });
        });

        return fields;
      }

      void lowerFunction(const clang::FunctionDecl& function) {
        const auto* self = llvm::dyn_cast<clang::CXXMethodDecl>(&function);
        if (self != nullptr && !self->isInstance()) {
          self = nullptr;
        }

        const auto result = function.getReturnType();

        return_type_ = result;
        is_consteval_ = function.isConsteval();
        const bool void_return = result->isVoidType();

        // Fast path: non-defaulted, non-polymorphic plain method with exploded `this` fields,
        // preserving exact call-free lowering for `tbc-verify frame` and differential tests.
        std::vector<field_path> fields;
        bool use_exploded_this = false;

        if (self != nullptr && !function.isDefaulted() && function.getBody() != nullptr && !llvm::isa<clang::CXXConstructorDecl>(self) && !llvm::isa<clang::CXXDestructorDecl>(self) && !self->getParent()->isLambda() && !self->getParent()->isPolymorphic() && self->getParent()->getNumVBases() == 0) {
          if (const auto named = thisFields(*self)) {
            fields = *named;
            use_exploded_this = true;
          }
        }

        // Parameters: struct parameters whose uses are all plain field accesses explode into per-field
        // referents (like `this`); other reference params get a referent slot + borrowed ref local;
        // value params get an integer or opaque object slot.
        llvm::SmallVector<std::tuple<const clang::ParmVarDecl*, unsigned, std::string>, 8> referents;
        llvm::SmallVector<std::tuple<const clang::ParmVarDecl*, field_path, unsigned, std::string>, 8> param_field_referents;

        for (const auto* parameter : function.parameters()) {
          const auto parameter_type = parameter->getType();
          if (!function.isDefaulted() && function.getBody() != nullptr && !parameter_type->isPointerType()) {
            if (const auto pfields = paramFields(function.getBody(), parameter)) {
              const auto inner = parameter_type.getNonReferenceType();
              const bool is_mut = !inner.isConstQualified() && !(inner->getAsCXXRecordDecl() != nullptr && sharedRecord(*inner->getAsCXXRecordDecl()));

              for (const auto& path : *pfields) {
                const bool const_field = llvm::any_of(path, [](const clang::FieldDecl* f) {
                  return f->getType().isConstQualified();
                });

                const std::string kind = (is_mut && !const_field) ? "unique" : "shared";
                const auto slot = addLocal(*plainValueType(path.back()->getType()));

                param_field_referents.emplace_back(parameter, path, slot, kind);
              }

              continue;
            }
          }

          if (parameter_type->isReferenceType()) {
            const auto inner = parameter_type.getNonReferenceType();
            const std::string kind = *generalRefKind(parameter_type);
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

        if (use_exploded_this) {
          for (const auto& field : fields) {
            field_referents.emplace_back(addLocal(*plainValueType(field.back()->getType())), fieldKind(*self, field));
          }
        } else if (self != nullptr) {
          const std::string kind = self->isConst() ? "shared" : "unique";

          self_referent = {addLocal(std::string(object_type)), kind};
        }

        params_ = types_.size();
        blocks_.emplace_back();
        open_ = true;
        scopes_.emplace_back();

        for (std::size_t index = 0; index < fields.size(); ++index) {
          const auto& [referent, kind] = field_referents[index];
          const auto reference = addLocal("(ref " + kind + ")");

          fields_[fields[index]] = reference;
          emit("(assign " + var(reference) + " (borrow " + kind + " " + std::to_string(referent) + "))");
        }

        if (self_referent) {
          const auto& [referent, kind] = *self_referent;
          const auto reference = addLocal("(ref " + kind + ")");

          self_ref_ = reference;
          self_kind_ = kind;
          emit("(assign " + var(reference) + " (borrow " + kind + " " + std::to_string(referent) + "))");
        }

        for (const auto& [parameter, referent, kind] : referents) {
          const auto reference = addLocal("(ref " + kind + ")");

          locals_[parameter] = reference;
          ref_locals_.insert(parameter);
          emit("(assign " + var(reference) + " (borrow " + kind + " " + std::to_string(referent) + "))");
        }

        for (const auto& [parameter, path, referent, kind] : param_field_referents) {
          const auto reference = addLocal("(ref " + kind + ")");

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

        // Constructors: lower member initializers before the body.
        if (const auto* ctor = llvm::dyn_cast<clang::CXXConstructorDecl>(&function)) {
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
      }

      bool fail(std::string reason) {
        if (error_.empty()) {
          error_ = std::move(reason);
        }

        return false;
      }

      std::nullopt_t missing(std::string reason) {
        fail(std::move(reason));
        return std::nullopt;
      }

      [[nodiscard]] std::optional<std::string> intType(clang::QualType type) const {
        if (type.isNull()) {
          return std::nullopt;
        }

        type = type.getNonReferenceType();
        if (type.isVolatileQualified()) {
          return std::nullopt;
        }

        if (const auto* enumeration = type->getAs<clang::EnumType>()) {
          const auto* declaration = enumeration->getDecl()->getDefinition();
          if (declaration == nullptr || !declaration->isFixed()) {
            return std::nullopt;
          }

          type = declaration->getIntegerType();
        }

        if (!type->isIntegerType()) {
          return std::nullopt;
        }

        const auto bits = context_.getIntWidth(type);

        return "(int " + std::to_string(bits) + (type->isSignedIntegerType() ? " signed)" : " unsigned)");
      }

      // A record of plain data: used by the fast path for call-free frame certification.
      static bool plainRecord(const clang::CXXRecordDecl& record, unsigned depth = 0) {
        const auto* definition = record.getDefinition();
        if (definition == nullptr || depth > 8 || definition->isUnion() || definition->isLambda() || definition->isPolymorphic() || definition->isInStdNamespace() || !definition->hasTrivialDestructor()) {
          return false;
        }

        for (const auto* name : {"tbc::owner", "tbc::shared", "tbc::send", "tbc::sync", "tbc::not_send", "tbc::not_sync", "tbc::shares", "tbc::unsafe"}) {
          if (annotated(*definition, name)) {
            return false;
          }
        }

        const auto plain = [&](clang::QualType type) {
          type = type.getCanonicalType();
          while (const auto* array = llvm::dyn_cast<clang::ConstantArrayType>(type.getTypePtr())) {
            type = array->getElementType().getCanonicalType();
          }

          if (type->isIntegralOrEnumerationType() || type->isRealFloatingType()) {
            return true;
          }

          const auto* nested = type->getAsCXXRecordDecl();

          return nested != nullptr && plainRecord(*nested, depth + 1);
        };

        return llvm::all_of(definition->bases(), [&](const clang::CXXBaseSpecifier& base) {
          return !base.isVirtual() && plain(base.getType());
        }) && llvm::all_of(definition->fields(), [&](const clang::FieldDecl* field) {
          return plain(field->getType());
        });
      }

      [[nodiscard]] std::optional<std::string> plainObjectType(clang::QualType type) const {
        const auto* record = type.isNull() ? nullptr : type->getAsCXXRecordDecl();
        if (record == nullptr || type.isVolatileQualified() || !plainRecord(*record)) {
          return std::nullopt;
        }

        return std::string(object_type);
      }

      // Only IEEE-754 binary64 matches tbc-core's Float representation; float and long double fall
      // through to opaque calls so their rounding is not silently misrepresented.
      [[nodiscard]] std::optional<std::string> floatType(clang::QualType type) const {
        if (type.isNull()) {
          return std::nullopt;
        }

        type = type.getNonReferenceType();
        if (type.isVolatileQualified() || !type->isSpecificBuiltinType(clang::BuiltinType::Double) || context_.getTypeSize(type) != 64) {
          return std::nullopt;
        }

        return std::string("(int 64 unsigned)");
      }

      [[nodiscard]] std::optional<std::string> plainValueType(clang::QualType type) const {
        if (auto integer = intType(type)) {
          return integer;
        }

        if (auto flt = floatType(type)) {
          return flt;
        }

        return plainObjectType(type);
      }

      // Any non-void, non-reference type: integer or float when known, opaque object otherwise.
      [[nodiscard]] std::string generalValueType(clang::QualType type) const {
        if (auto integer = intType(type)) {
          return *integer;
        }

        if (auto flt = floatType(type)) {
          return *flt;
        }

        return std::string(object_type);
      }

      // The kind of a reference or a pointer to a non-volatile object (for tracked local pointers).
      static std::optional<std::string> refKind(clang::QualType type) {
        if (type.isNull() || (!type->isReferenceType() && !type->isPointerType())) {
          return std::nullopt;
        }

        const auto pointee = type->getPointeeType();
        if (pointee.isNull() || pointee->isVoidType() || pointee->isFunctionType() || pointee.isVolatileQualified()) {
          return std::nullopt;
        }

        if (const auto* record = pointee->getAsCXXRecordDecl(); record != nullptr && sharedRecord(*record)) {
          return "shared";
        }

        return pointee.isConstQualified() ? "shared" : "unique";
      }

      // Collects all leaf integer/enum fields of a plain, non-empty, non-polymorphic struct.
      bool collectFlatFields(const clang::CXXRecordDecl& record, field_path& prefix, std::vector<field_path>& out) const {
        if (!record.hasDefinition() || record.isUnion() || record.isPolymorphic() || record.getNumVBases() != 0 || record.getNumBases() != 0 || !plainRecord(record)) {
          return false;
        }

        for (const auto* field : record.fields()) {
          if (field->isBitField() || field->isMutable() || field->getType().isVolatileQualified() || field->getType()->isReferenceType()) {
            return false;
          }

          prefix.push_back(field);
          if (intType(field->getType()) || floatType(field->getType())) {
            out.push_back(prefix);
            if (out.size() > 32) {
              return false;
            }
          } else if (const auto* sub = field->getType()->getAsCXXRecordDecl()) {
            if (!collectFlatFields(*sub, prefix, out)) {
              return false;
            }
          } else {
            return false;
          }

          prefix.pop_back();
        }

        return !out.empty();
      }

      [[nodiscard]] std::optional<std::pair<const clang::VarDecl*, field_path>> localFieldPath(const clang::MemberExpr& member) const {
        field_path path;
        const clang::Expr* base = &member;

        while (const auto* step = llvm::dyn_cast<clang::MemberExpr>(base)) {
          if (step->isArrow()) {
            return std::nullopt;
          }

          const auto* field = llvm::dyn_cast<clang::FieldDecl>(step->getMemberDecl());
          if (field == nullptr) {
            return std::nullopt;
          }

          path.insert(path.begin(), field);
          base = withoutNoOp(step->getBase());
        }

        const auto* ref = llvm::dyn_cast_or_null<clang::DeclRefExpr>(base);
        const auto* var = ref == nullptr ? nullptr : llvm::dyn_cast<clang::VarDecl>(ref->getDecl());
        if (var == nullptr || !flat_locals_.contains(var)) {
          return std::nullopt;
        }

        return std::pair{var, std::move(path)};
      }

      // Pre-scans the function body to identify:
      // 1. Plain local structs safe to flatten into per-field locals (`flattenable_locals_`).
      // 2. Local pointers that cannot be represented as tracked `(ref ...)` locals (`opaque_pointers_`).
      void analyzeBodyLocals(const clang::Stmt* body) {
        llvm::SmallPtrSet<const clang::VarDecl*, 16> flat_candidates;
        llvm::SmallPtrSet<const clang::VarDecl*, 16> array_candidates;
        llvm::SmallPtrSet<const clang::VarDecl*, 16> ptr_candidates;
        llvm::SmallPtrSet<const clang::VarDecl*, 16> view_candidates;

        // Pass 1: gather local variable declarations.
        {
          llvm::SmallVector<const clang::Stmt*, 64> stack{body};

          while (!stack.empty()) {
            const auto* node = stack.pop_back_val();
            if (node == nullptr) {
              continue;
            }

            if (const auto* decl_stmt = llvm::dyn_cast<clang::DeclStmt>(node)) {
              for (const auto* decl : decl_stmt->decls()) {
                const auto* var = llvm::dyn_cast<clang::VarDecl>(decl);
                if (var == nullptr || !var->hasLocalStorage() || llvm::isa<clang::DecompositionDecl>(var)) {
                  continue;
                }

                const auto type = var->getType();
                if (const auto* arr_ty = context_.getAsConstantArrayType(type); arr_ty != nullptr && !type.isVolatileQualified()) {
                  const auto size = arr_ty->getZExtSize();
                  const auto elem = arr_ty->getElementType();
                  if (size > 0 && size <= 16 && (intType(elem) || floatType(elem))) {
                    const bool ok_init = !var->hasInit() || llvm::isa_and_nonnull<clang::InitListExpr>(withoutNoOp(var->getInit()));
                    if (ok_init) {
                      array_candidates.insert(var);
                    }
                  }
                } else if (!type->isReferenceType() && !type->isPointerType() && !type.isVolatileQualified()) {
                  if (var->hasInit() && (viewType(type) || viewAnnotation(type, context_).present)) {
                    view_candidates.insert(var);
                  } else if (const auto* record = type->getAsCXXRecordDecl()) {
                    field_path prefix;
                    std::vector<field_path> fields;
                    if (collectFlatFields(*record, prefix, fields)) {
                      bool ok_init = !var->hasInit();

                      if (var->hasInit()) {
                        const auto* init = withoutNoOp(var->getInit());
                        if (llvm::isa_and_nonnull<clang::InitListExpr>(init)) {
                          ok_init = true;
                        } else if (const auto* ctor = llvm::dyn_cast_or_null<clang::CXXConstructExpr>(init)) {
                          ok_init = leavesIndeterminate(*ctor) || (ctor->getNumArgs() == 0 && ctor->getConstructor()->isTrivial());
                        }
                      }

                      if (ok_init) {
                        flat_candidates.insert(var);
                      }
                    }
                  }
                } else if (type->isPointerType() && refKind(type)) {
                  ptr_candidates.insert(var);
                }
              }
            }

            for (const auto* child : node->children()) {
              stack.push_back(child);
            }
          }
        }

        if (flat_candidates.empty() && array_candidates.empty() && ptr_candidates.empty() && view_candidates.empty()) {
          return;
        }

        // Pass 2: walk expressions top-down and disqualify unsafe uses.
        auto visit = [&](auto&& self_visit, const clang::Stmt* node) -> void {
          if (node == nullptr) {
            return;
          }

          if (const auto* lambda = llvm::dyn_cast<clang::LambdaExpr>(node)) {
            for (const auto& capture : lambda->captures()) {
              if (capture.capturesVariable()) {
                if (const auto* var = llvm::dyn_cast_or_null<clang::VarDecl>(capture.getCapturedVar())) {
                  flat_candidates.erase(var);
                  array_candidates.erase(var);
                  if (ptr_candidates.contains(var)) {
                    opaque_pointers_.insert(var);
                  }

                  if (view_candidates.contains(var)) {
                    non_tracked_views_.insert(var);
                  }
                }
              }
            }

            self_visit(self_visit, lambda->getBody());
            return;
          }

          // Constant-index subscript `arr[k]`: safe for array_candidates when 0 <= k < N.
          if (const auto* sub = llvm::dyn_cast<clang::ArraySubscriptExpr>(node)) {
            const auto* base = sub->getBase()->IgnoreParenImpCasts();
            if (const auto* ref = llvm::dyn_cast<clang::DeclRefExpr>(base)) {
              if (const auto* var = llvm::dyn_cast<clang::VarDecl>(ref->getDecl()); var != nullptr && array_candidates.contains(var)) {
                clang::Expr::EvalResult idx_res;
                const auto* arr_ty = context_.getAsConstantArrayType(var->getType());
                if (arr_ty != nullptr && sub->getIdx()->EvaluateAsInt(idx_res, context_) && !idx_res.Val.getInt().isNegative() && idx_res.Val.getInt().getZExtValue() < arr_ty->getZExtSize()) {
                  return;
                }
              }
            }
          }

          // MemberExpr `v.f`: allowed for flattened local `v` when `f` is a FieldDecl,
          // and for view_candidates when calling a member function `v.size()` / `v.empty()`.
          if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(node)) {
            const auto* base = withoutNoOp(member->getBase());

            if (!member->isArrow()) {
              if (const auto* ref = llvm::dyn_cast_or_null<clang::DeclRefExpr>(base)) {
                if (const auto* var = llvm::dyn_cast<clang::VarDecl>(ref->getDecl())) {
                  if (llvm::isa<clang::FieldDecl>(member->getMemberDecl()) && flat_candidates.contains(var)) {
                    return;
                  }

                  if (view_candidates.contains(var)) {
                    return;
                  }
                }
              }

              if (llvm::isa<clang::FieldDecl>(member->getMemberDecl())) {
                self_visit(self_visit, base);
                return;
              }
            }
          }

          // Whole-object rvalue read of a flattened local or tracked view (`return v;`, pass by value).
          if (const auto* cast = llvm::dyn_cast<clang::ImplicitCastExpr>(node); cast != nullptr && cast->getCastKind() == clang::CK_LValueToRValue) {
            if (const auto* ref = llvm::dyn_cast_or_null<clang::DeclRefExpr>(withoutNoOp(cast->getSubExpr()))) {
              if (const auto* var = llvm::dyn_cast<clang::VarDecl>(ref->getDecl()); var != nullptr && (flat_candidates.contains(var) || view_candidates.contains(var))) {
                return;
              }
            }
          }

          // Passing a flattened local or tracked view to a `const T&` parameter is read-only and safe.
          if (const auto* call = llvm::dyn_cast<clang::CallExpr>(node)) {
            const auto* callee = call->getDirectCallee();

            if (const auto* op_call = llvm::dyn_cast<clang::CXXOperatorCallExpr>(call); op_call != nullptr && op_call->getOperator() == clang::OO_Equal && op_call->getNumArgs() > 0) {
              if (const auto* lhs_ref = llvm::dyn_cast_or_null<clang::DeclRefExpr>(withoutNoOp(op_call->getArg(0)))) {
                if (const auto* var = llvm::dyn_cast<clang::VarDecl>(lhs_ref->getDecl()); var != nullptr && view_candidates.contains(var)) {
                  non_tracked_views_.insert(var);
                }
              }
            }

            self_visit(self_visit, call->getCallee());
            for (unsigned i = 0; i < call->getNumArgs(); ++i) {
              const auto* arg = call->getArg(i);
              const bool is_const_ref = callee != nullptr && i < callee->getNumParams() && callee->getParamDecl(i)->getType()->isLValueReferenceType() && callee->getParamDecl(i)->getType().getNonReferenceType().isConstQualified();
              if (is_const_ref) {
                if (const auto* ref = llvm::dyn_cast_or_null<clang::DeclRefExpr>(withoutNoOp(arg))) {
                  if (const auto* var = llvm::dyn_cast<clang::VarDecl>(ref->getDecl()); var != nullptr && (flat_candidates.contains(var) || view_candidates.contains(var))) {
                    continue;
                  }
                }
              }

              self_visit(self_visit, arg);
            }

            return;
          }

          // Tracked pointer dereference `*p`: safe for ptr_candidates.
          if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(node); unary != nullptr && unary->getOpcode() == clang::UO_Deref) {
            const auto* sub = unary->getSubExpr()->IgnoreParenImpCasts();
            if (const auto* ref = llvm::dyn_cast<clang::DeclRefExpr>(sub)) {
              if (const auto* var = llvm::dyn_cast<clang::VarDecl>(ref->getDecl()); var != nullptr && ptr_candidates.contains(var)) {
                return;
              }
            }
          }

          // Pointer reassignment `p = &local` or `p = q`: safe only if RHS is `&var` or another tracked ptr.
          if (const auto* binary = llvm::dyn_cast<clang::BinaryOperator>(node); binary != nullptr && binary->getOpcode() == clang::BO_Assign) {
            if (const auto* lhs_ref = llvm::dyn_cast_or_null<clang::DeclRefExpr>(withoutNoOp(binary->getLHS()))) {
              if (const auto* var = llvm::dyn_cast<clang::VarDecl>(lhs_ref->getDecl()); var != nullptr && ptr_candidates.contains(var)) {
                const auto* rhs = withoutNoOp(binary->getRHS());
                bool ok_rhs = false;

                if (const auto* addr = llvm::dyn_cast_or_null<clang::UnaryOperator>(rhs); addr != nullptr && addr->getOpcode() == clang::UO_AddrOf) {
                  if (llvm::isa_and_nonnull<clang::DeclRefExpr>(withoutNoOp(addr->getSubExpr()))) {
                    ok_rhs = true;
                  }
                } else if (const auto* rcast = llvm::dyn_cast_or_null<clang::ImplicitCastExpr>(rhs); rcast != nullptr && rcast->getCastKind() == clang::CK_LValueToRValue) {
                  if (const auto* rref = llvm::dyn_cast_or_null<clang::DeclRefExpr>(withoutNoOp(rcast->getSubExpr()))) {
                    if (const auto* rvar = llvm::dyn_cast<clang::VarDecl>(rref->getDecl()); rvar != nullptr && ptr_candidates.contains(rvar)) {
                      ok_rhs = true;
                    }
                  }
                }

                if (!ok_rhs) {
                  opaque_pointers_.insert(var);
                }

                self_visit(self_visit, binary->getRHS());
                return;
              }
            }
          }

          // Any other use of a candidate disqualifies it.
          if (const auto* ref = llvm::dyn_cast<clang::DeclRefExpr>(node)) {
            if (const auto* var = llvm::dyn_cast<clang::VarDecl>(ref->getDecl())) {
              flat_candidates.erase(var);
              array_candidates.erase(var);
              if (ptr_candidates.contains(var)) {
                opaque_pointers_.insert(var);
              }

              if (view_candidates.contains(var)) {
                non_tracked_views_.insert(var);
              }
            }

            return;
          }

          for (const auto* child : node->children()) {
            self_visit(self_visit, child);
          }
        };

        visit(visit, body);
        for (const auto* var : flat_candidates) {
          flattenable_locals_.insert(var);
        }

        for (const auto* var : array_candidates) {
          flattenable_arrays_.insert(var);
        }
      }

      static std::optional<std::string> generalRefKind(clang::QualType type) {
        if (type.isNull() || !type->isReferenceType()) {
          return std::nullopt;
        }

        const auto inner = type.getNonReferenceType();
        if (const auto* record = inner->getAsCXXRecordDecl(); record != nullptr && sharedRecord(*record)) {
          return "shared";
        }

        return (type->isLValueReferenceType() && inner.isConstQualified()) ? "shared" : "unique";
      }

      unsigned addLocal(std::string type) {
        types_.push_back(std::move(type));
        return static_cast<unsigned>(types_.size() - 1);
      }

      std::size_t newBlock() {
        blocks_.emplace_back();
        return blocks_.size() - 1;
      }

      void emit(std::string statement) {
        if (open_) {
          blocks_[current_].statements.push_back(std::move(statement));
        }
      }

      void terminate(std::string terminator) {
        if (open_) {
          blocks_[current_].terminator = std::move(terminator);
          open_ = false;
        }
      }

      void startBlock(std::size_t index) {
        current_ = index;
        open_ = true;
      }

      void markApproximate(std::string_view reason) {
        if (std::ranges::find(approx_reasons_, reason) == approx_reasons_.end()) {
          approx_reasons_.emplace_back(reason);
        }
      }

      unsigned emitOpaqueCall(std::string_view callee, const std::string& result_type, const std::string& args) {
        if (!callee.starts_with("__tbc_std_container_")) {
          markApproximate(callee);
        }

        const auto local = addLocal(result_type);

        emit("(assign " + var(local) + " (call " + std::string(callee) + " " + result_type + args + "))");
        return local;
      }

      // The tbc-core type of an operand `(copy (var N))` or `(copy (deref N))`, if known.
      [[nodiscard]] std::optional<std::string> operandCoreType(const std::string& op) const {
        if (op.starts_with("(copy (var ")) {
          const auto idx = std::stoul(op.substr(11, op.size() - 13));
          if (idx < types_.size()) {
            return types_[idx];
          }
        }

        return std::nullopt;
      }

      // Emits `(assign target_place ...)` with guaranteed type match to `target_type`.
      void emitAssign(const std::string& target_place, const std::string& target_type, const std::string& val_operand) {
        if (val_operand.starts_with("(const ")) {
          // If target is `(int 0 unsigned)` and constant isn't 0, coerce to 0.
          if (target_type == object_type && val_operand != "(const 0)") {
            emit("(assign " + target_place + " (use (const 0)))");
            return;
          }

          emit("(assign " + target_place + " (use " + val_operand + "))");
          return;
        }

        const auto src_type = operandCoreType(val_operand);
        if (src_type && *src_type != target_type) {
          if (src_type->starts_with("(ref ") || target_type.starts_with("(ref ")) {
            const auto coerced = emitOpaqueCall("__tbc_coerce", target_type, "");

            emit("(assign " + target_place + " (use (copy " + var(coerced) + ")))");
          } else {
            emit("(assign " + target_place + " (cast " + target_type + " " + val_operand + "))");
          }

          return;
        }

        emit("(assign " + target_place + " (use " + val_operand + "))");
      }

      static std::string var(unsigned local) {
        return "(var " + std::to_string(local) + ")";
      }

      static std::string deref(unsigned local) {
        return "(deref " + std::to_string(local) + ")";
      }

      std::optional<unsigned> findLocal(const clang::VarDecl* variable) const {
        if (variable == nullptr) {
          return std::nullopt;
        }

        const auto found = locals_.find(variable);
        if (found == locals_.end()) {
          return std::nullopt;
        }

        return found->second;
      }

      static const clang::Expr* withoutNoOp(const clang::Expr* expression) {
        while (expression != nullptr) {
          expression = expression->IgnoreParens();
          if (const auto* cast = llvm::dyn_cast<clang::ImplicitCastExpr>(expression); cast != nullptr && cast->getCastKind() == clang::CK_NoOp) {
            expression = cast->getSubExpr();
          } else {
            break;
          }
        }

        return expression;
      }

      // Whether `expression` designates a tracked tbc-core place (local, ref local, tracked pointer
      // deref, or exploded `this` field). Returns nullopt if it designates external/member/global memory.
      std::optional<place> trackedPlace(const clang::Expr* expression) {
        expression = withoutNoOp(expression);
        if (expression == nullptr || expression->getType().isVolatileQualified()) {
          return std::nullopt;
        }

        if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(expression)) {
          const auto* variable = llvm::dyn_cast<clang::VarDecl>(reference->getDecl());
          const auto local = findLocal(variable);
          if (!local) {
            return std::nullopt;
          }

          return ref_locals_.contains(variable) ? place::deref(*local) : place::var(*local);
        }

        if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(expression)) {
          if (const auto path = fieldPath(*member)) {
            const auto found = fields_.find(*path);
            if (found != fields_.end()) {
              return place::deref(found->second);
            }
          }

          if (const auto local_field = localFieldPath(*member)) {
            const auto& map = flat_locals_.find(local_field->first)->second;
            const auto found = map.find(local_field->second);
            if (found != map.end()) {
              return place::var(found->second);
            }
          }

          for (const auto& [param, pmap] : param_fields_) {
            if (const auto path = paramFieldPathFor(*member, param)) {
              const auto found = pmap.find(*path);
              if (found != pmap.end()) {
                return place::deref(found->second);
              }
            }
          }
        }

        if (const auto* sub = llvm::dyn_cast<clang::ArraySubscriptExpr>(expression)) {
          const auto* base = sub->getBase()->IgnoreParenImpCasts();
          if (const auto* ref = llvm::dyn_cast<clang::DeclRefExpr>(base)) {
            if (const auto* var_decl = llvm::dyn_cast<clang::VarDecl>(ref->getDecl())) {
              if (const auto found = flat_arrays_.find(var_decl); found != flat_arrays_.end()) {
                clang::Expr::EvalResult idx_res;
                if (sub->getIdx()->EvaluateAsInt(idx_res, context_) && !idx_res.Val.getInt().isNegative()) {
                  const auto idx = static_cast<std::size_t>(idx_res.Val.getInt().getZExtValue());
                  if (idx < found->second.size()) {
                    return place::var(found->second[idx]);
                  }
                }
              }
            }
          }
        }

        if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(expression); unary != nullptr && unary->getOpcode() == clang::UO_Deref) {
          const auto* pointer = unary->getSubExpr()->IgnoreParenImpCasts();
          const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(pointer);
          const auto* variable = reference == nullptr ? nullptr : llvm::dyn_cast<clang::VarDecl>(reference->getDecl());
          if (variable != nullptr && variable->getType()->isPointerType() && !opaque_pointers_.contains(variable)) {
            if (const auto local = findLocal(variable)) {
              return place::deref(*local);
            }
          }
        }

        return std::nullopt;
      }

      std::string temporary(const std::string& core_type, const std::string& rvalue) { // NOLINT(bugprone-easily-swappable-parameters)
        const auto local = addLocal(core_type);

        emit("(assign " + var(local) + " " + rvalue + ")");
        return operand::copy(place::var(local)).format();
      }

      static std::optional<std::string> binaryOp(clang::BinaryOperatorKind kind, bool& swap) {
        swap = false;
        switch (kind) {
        case clang::BO_Add:
          return "add";
        case clang::BO_Sub:
          return "sub";
        case clang::BO_Mul:
          return "mul";
        case clang::BO_Div:
          return "div";
        case clang::BO_Rem:
          return "rem";
        case clang::BO_And:
          return "bitand";
        case clang::BO_Or:
          return "bitor";
        case clang::BO_Xor:
          return "bitxor";
        case clang::BO_Shl:
          return "shl";
        case clang::BO_Shr:
          return "shr";
        case clang::BO_LT:
          return "lt";
        case clang::BO_LE:
          return "le";
        case clang::BO_GT:
          swap = true;
          return "lt";
        case clang::BO_GE:
          swap = true;
          return "le";
        case clang::BO_EQ:
          return "eq";
        case clang::BO_NE:
          return "ne";
        default:
          return std::nullopt;
        }
      }

      static bool callsAtRuntime(const clang::Stmt& statement) {
        llvm::SmallVector<const clang::Stmt*, 16> pending{&statement};

        while (!pending.empty()) {
          const auto* node = pending.pop_back_val();
          if (node == nullptr || llvm::isa<clang::ConstantExpr>(node)) {
            continue;
          }

          if (const auto* call = llvm::dyn_cast<clang::CallExpr>(node); call != nullptr && call->getBuiltinCallee() == 0) {
            return true;
          }

          for (const auto* child : node->children()) {
            pending.push_back(child);
          }
        }

        return false;
      }

      // Evaluate any expression into an operand of its generalValueType (integer or opaque object).
      std::optional<std::string> evalAny(const clang::Expr* expression) {
        if (expression == nullptr) {
          return "(const 0)";
        }

        expression = expression->IgnoreParens();

        // Constants and scoped enumerators.
        if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(expression)) {
          if (const auto* enumerator = llvm::dyn_cast<clang::EnumConstantDecl>(reference->getDecl()); enumerator != nullptr && intType(expression->getType())) {
            return "(const " + llvm::toString(enumerator->getInitVal(), 10) + ")";
          }
        }

        if (intType(expression->getType()) && !expression->isValueDependent() && !callsAtRuntime(*expression)) {
          if (const auto value = expression->getIntegerConstantExpr(context_)) {
            return "(const " + llvm::toString(*value, 10) + ")";
          }
        }

        if (const auto* cleanups = llvm::dyn_cast<clang::ExprWithCleanups>(expression)) {
          return evalAny(cleanups->getSubExpr());
        }

        if (const auto* materialized = llvm::dyn_cast<clang::MaterializeTemporaryExpr>(expression)) {
          return evalAny(materialized->getSubExpr());
        }

        if (const auto* bound = llvm::dyn_cast<clang::CXXBindTemporaryExpr>(expression)) {
          return evalAny(bound->getSubExpr());
        }

        if (const auto* subst = llvm::dyn_cast<clang::SubstNonTypeTemplateParmExpr>(expression)) {
          return evalAny(subst->getReplacement());
        }

        if (const auto* constant = llvm::dyn_cast<clang::ConstantExpr>(expression)) {
          return evalAny(constant->getSubExpr());
        }

        if (const auto* def_arg = llvm::dyn_cast<clang::CXXDefaultArgExpr>(expression)) {
          return evalAny(def_arg->getExpr());
        }

        if (const auto* def_init = llvm::dyn_cast<clang::CXXDefaultInitExpr>(expression)) {
          return evalAny(def_init->getExpr());
        }

        if (const auto* opaque = llvm::dyn_cast<clang::OpaqueValueExpr>(expression)) {
          if (const auto found = opaque_values_.find(opaque); found != opaque_values_.end()) {
            return "(copy " + var(found->second) + ")";
          }

          return opaque->getSourceExpr() != nullptr ? evalAny(opaque->getSourceExpr()) : std::optional<std::string>("(const 0)");
        }

        if (const auto* pseudo = llvm::dyn_cast<clang::PseudoObjectExpr>(expression)) {
          std::optional<std::string> last = "(const 0)";

          for (const auto* sem : pseudo->semantics()) {
            if (const auto* expr = llvm::dyn_cast<clang::Expr>(sem)) {
              last = evalAny(expr);
              if (!last) {
                return std::nullopt;
              }
            }
          }

          return last;
        }

        if (const auto* cast = llvm::dyn_cast<clang::CastExpr>(expression)) {
          return conversion(*cast);
        }

        if (const auto* compound = llvm::dyn_cast<clang::CompoundAssignOperator>(expression)) {
          return compoundAssignValue(*compound);
        }

        if (const auto* binary = llvm::dyn_cast<clang::BinaryOperator>(expression)) {
          if (binary->getOpcode() == clang::BO_Assign) {
            return assignValue(*binary);
          }

          return binaryValue(*binary);
        }

        if (const auto* rewritten = llvm::dyn_cast<clang::CXXRewrittenBinaryOperator>(expression)) {
          return evalAny(rewritten->getSemanticForm());
        }

        if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(expression)) {
          return unaryValue(*unary);
        }

        if (const auto* conditional = llvm::dyn_cast<clang::ConditionalOperator>(expression)) {
          return choice(conditional->getCond(), conditional->getTrueExpr(), conditional->getFalseExpr(), conditional->getType());
        }

        if (const auto* bin_cond = llvm::dyn_cast<clang::BinaryConditionalOperator>(expression)) {
          const auto common_val = evalAny(bin_cond->getCommon());
          if (!common_val) {
            return std::nullopt;
          }

          const auto common_type = generalValueType(bin_cond->getCommon()->getType());
          const auto common_local = addLocal(common_type);

          emitAssign(var(common_local), common_type, *common_val);
          opaque_values_[bin_cond->getOpaqueValue()] = common_local;
          auto lowered = choice(bin_cond->getCond(), bin_cond->getTrueExpr(), bin_cond->getFalseExpr(), bin_cond->getType());
          opaque_values_.erase(bin_cond->getOpaqueValue());
          return lowered;
        }

        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(expression)) {
          return callValue(*call);
        }

        if (const auto* construct = llvm::dyn_cast<clang::CXXConstructExpr>(expression)) {
          const auto local = constructObject(*construct);
          if (!local) {
            return std::nullopt;
          }

          return "(copy " + var(*local) + ")";
        }

        if (const auto* init_list = llvm::dyn_cast<clang::InitListExpr>(expression)) {
          if (intType(expression->getType()) || floatType(expression->getType())) {
            if (init_list->getNumInits() == 0) {
              return "(const 0)";
            }

            if (init_list->getNumInits() == 1) {
              return evalAny(init_list->getInit(0));
            }
          }

          for (const auto* item : init_list->inits()) {
            if (!evalAny(item)) {
              return std::nullopt;
            }
          }

          if (const auto* filler = init_list->getArrayFiller()) {
            if (!evalAny(filler)) {
              return std::nullopt;
            }
          }

          return "(const 0)";
        }

        if (const auto* std_init = llvm::dyn_cast<clang::CXXStdInitializerListExpr>(expression)) {
          if (!evalAny(std_init->getSubExpr())) {
            return std::nullopt;
          }

          return "(const 0)";
        }

        if (const auto* lambda = llvm::dyn_cast<clang::LambdaExpr>(expression)) {
          for (const auto* capture_init : lambda->capture_inits()) {
            if (capture_init != nullptr && !evalAny(capture_init)) {
              return std::nullopt;
            }
          }

          return "(copy " + var(emitOpaqueCall("__tbc_lambda", std::string(object_type), "")) + ")";
        }

        if (const auto* thrown = llvm::dyn_cast<clang::CXXThrowExpr>(expression)) {
          if (thrown->getSubExpr() != nullptr && !evalAny(thrown->getSubExpr())) {
            return std::nullopt;
          }

          emitOpaqueCall("__cxa_throw", std::string(object_type), "");
          if (catch_stack_.empty()) {
            leaveScopes(0);
            terminate("(ret (const 0))");
            startBlock(newBlock());
          } else {
            const auto target = catch_stack_.back();

            leaveScopes(target.depth);
            terminate("(goto " + std::to_string(target.block) + ")");
            startBlock(newBlock());
          }

          return "(const 0)";
        }

        if (const auto* new_expr = llvm::dyn_cast<clang::CXXNewExpr>(expression)) {
          for (const auto* arg : new_expr->placement_arguments()) {
            if (!evalAny(arg)) {
              return std::nullopt;
            }
          }

          if (auto size_expr = new_expr->getArraySize()) {
            if (*size_expr != nullptr && !evalAny(*size_expr)) {
              return std::nullopt;
            }
          }

          if (const auto* init = new_expr->getInitializer()) {
            if (!evalAny(init)) {
              return std::nullopt;
            }
          }

          return "(copy " + var(emitOpaqueCall("__tbc_new", std::string(object_type), "")) + ")";
        }

        if (const auto* del_expr = llvm::dyn_cast<clang::CXXDeleteExpr>(expression)) {
          if (!evalAny(del_expr->getArgument())) {
            return std::nullopt;
          }

          emitOpaqueCall("__tbc_delete", std::string(object_type), "");
          return "(const 0)";
        }

        if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(expression)) {
          if (const auto designated = trackedPlace(member)) {
            return operand::copy(*designated).format();
          }

          const bool on_this = member->getBase() != nullptr && llvm::isa<clang::CXXThisExpr>(member->getBase()->IgnoreParenImpCasts());
          if (member->getBase() != nullptr && !on_this && !evalAny(member->getBase())) {
            return std::nullopt;
          }

          const std::string res_type = generalValueType(expression->getType());
          const std::string args = self_ref_ && on_this ? " (" + self_kind_ + " " + std::to_string(*self_ref_) + ")" : "";

          return "(copy " + var(emitOpaqueCall("__tbc_member", res_type, args)) + ")";
        }

        if (const auto* sub = llvm::dyn_cast<clang::ArraySubscriptExpr>(expression)) {
          if (const auto designated = trackedPlace(sub)) {
            return operand::copy(*designated).format();
          }

          if (!evalAny(sub->getLHS()) || !evalAny(sub->getRHS())) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_subscript", generalValueType(expression->getType()), "")) + ")";
        }

        if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(expression)) {
          if (const auto* variable = llvm::dyn_cast<clang::VarDecl>(reference->getDecl()); variable != nullptr && flat_locals_.contains(variable)) {
            readFlatLocal(variable);
            return "(const 0)";
          }

          if (const auto designated = trackedPlace(reference)) {
            return operand::copy(*designated).format();
          }

          return "(copy " + var(emitOpaqueCall("__tbc_global", generalValueType(expression->getType()), "")) + ")";
        }

        if (llvm::isa<clang::CXXThisExpr>(expression)) {
          if (self_ref_) {
            return "(copy " + deref(*self_ref_) + ")";
          }

          return "(const 0)";
        }

        if (const auto* flt_lit = llvm::dyn_cast<clang::FloatingLiteral>(expression)) {
          if (!floatType(flt_lit->getType())) {
            return "(const 0)";
          }

          const double value = flt_lit->getValueAsApproximateDouble();
          const auto bits = std::bit_cast<std::uint64_t>(value);

          return "(const " + std::to_string(bits) + ")";
        }

        if (llvm::isa<clang::IntegerLiteral>(expression) || llvm::isa<clang::CXXBoolLiteralExpr>(expression) || llvm::isa<clang::CharacterLiteral>(expression) || llvm::isa<clang::StringLiteral>(expression) || llvm::isa<clang::CXXNullPtrLiteralExpr>(expression) || llvm::isa<clang::PredefinedExpr>(expression) || llvm::isa<clang::ImplicitValueInitExpr>(expression) || llvm::isa<clang::CXXScalarValueInitExpr>(expression) || llvm::isa<clang::UnaryExprOrTypeTraitExpr>(expression) || llvm::isa<clang::SizeOfPackExpr>(expression) || llvm::isa<clang::SourceLocExpr>(expression) || llvm::isa<clang::CXXNoexceptExpr>(expression) || llvm::isa<clang::AddrLabelExpr>(expression) || llvm::isa<clang::ObjCStringLiteral>(expression) || llvm::isa<clang::ObjCEncodeExpr>(expression) || llvm::isa<clang::ObjCProtocolExpr>(expression) || llvm::isa<clang::ObjCSelectorExpr>(expression) || llvm::isa<clang::ObjCBoolLiteralExpr>(expression)) {
          return "(const 0)";
        }

        if (const auto* typeid_expr = llvm::dyn_cast<clang::CXXTypeidExpr>(expression)) {
          if (!typeid_expr->isTypeOperand() && typeid_expr->getExprOperand() != nullptr) {
            if (!evalAny(typeid_expr->getExprOperand())) {
              return std::nullopt;
            }
          }

          return "(copy " + var(emitOpaqueCall("__tbc_typeid", std::string(object_type), "")) + ")";
        }

        if (const auto* stmt_expr = llvm::dyn_cast<clang::StmtExpr>(expression)) {
          if (!statement(stmt_expr->getSubStmt())) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_stmt_expr", generalValueType(expression->getType()), "")) + ")";
        }

        if (const auto* msg = llvm::dyn_cast<clang::ObjCMessageExpr>(expression)) {
          if (msg->getInstanceReceiver() != nullptr && !evalAny(msg->getInstanceReceiver())) {
            return std::nullopt;
          }

          for (const auto* arg : msg->arguments()) {
            if (!evalAny(arg)) {
              return std::nullopt;
            }
          }

          return "(copy " + var(emitOpaqueCall("__tbc_objc_msg", generalValueType(expression->getType()), "")) + ")";
        }

        if (const auto* boxed = llvm::dyn_cast<clang::ObjCBoxedExpr>(expression)) {
          if (!evalAny(boxed->getSubExpr())) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_objc_box", std::string(object_type), "")) + ")";
        }

        if (const auto* arr = llvm::dyn_cast<clang::ObjCArrayLiteral>(expression)) {
          for (unsigned i = 0; i < arr->getNumElements(); ++i) {
            if (!evalAny(arr->getElement(i))) {
              return std::nullopt;
            }
          }

          return "(copy " + var(emitOpaqueCall("__tbc_objc_arr", std::string(object_type), "")) + ")";
        }

        if (const auto* dict = llvm::dyn_cast<clang::ObjCDictionaryLiteral>(expression)) {
          for (unsigned i = 0; i < dict->getNumElements(); ++i) {
            const auto elem = dict->getKeyValueElement(i);
            if (!evalAny(elem.Key) || !evalAny(elem.Value)) {
              return std::nullopt;
            }
          }

          return "(copy " + var(emitOpaqueCall("__tbc_objc_dict", std::string(object_type), "")) + ")";
        }

        if (const auto* bridged = llvm::dyn_cast<clang::ObjCBridgedCastExpr>(expression)) {
          if (!evalAny(bridged->getSubExpr())) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_objc_bridge", generalValueType(expression->getType()), "")) + ")";
        }

        if (llvm::isa<clang::BlockExpr>(expression)) {
          return "(copy " + var(emitOpaqueCall("__tbc_block", std::string(object_type), "")) + ")";
        }

        // Generic fallback for any remaining expression node: evaluate all child expressions
        // and produce an opaque call result of the expected type.
        for (const auto* child : expression->children()) {
          if (const auto* sub_expr = llvm::dyn_cast_or_null<clang::Expr>(child)) {
            if (!evalAny(sub_expr)) {
              return std::nullopt;
            }
          }
        }

        return "(copy " + var(emitOpaqueCall("__tbc_expr", generalValueType(expression->getType()), "")) + ")";
      }

      // Evaluate an expression as an integer operand of `expected_type`.
      std::optional<std::string> evalInt(const clang::Expr* expression, const std::string& expected_type) {
        auto val = evalAny(expression);
        if (!val) {
          return std::nullopt;
        }

        if (expression != nullptr && intType(expression->getType())) {
          return val;
        }

        return "(copy " + var(emitOpaqueCall("__tbc_to_int", expected_type, "")) + ")";
      }

      // Prepares a reference argument before any borrows are emitted: returns a tracked place
      // (to borrow in pass 2) OR a pre-materialized local slot (also to borrow in pass 2).
      struct prepared_ref {
        std::optional<place> target;
        local_id materialized_slot{};
      };

      std::optional<prepared_ref> prepareReferenceArgument(const clang::Expr* argument) {
        if (argument == nullptr) {
          const auto temp = emitOpaqueCall("__tbc_tmp", std::string(object_type), "");

          return prepared_ref{.target = std::nullopt, .materialized_slot = {.index = temp}};
        }

        if (const auto* materialized = llvm::dyn_cast<clang::MaterializeTemporaryExpr>(withoutNoOp(argument))) {
          return prepareReferenceArgument(materialized->getSubExpr());
        }

        if (const auto* cleanups = llvm::dyn_cast<clang::ExprWithCleanups>(withoutNoOp(argument))) {
          return prepareReferenceArgument(cleanups->getSubExpr());
        }

        if (const auto* ref = llvm::dyn_cast<clang::DeclRefExpr>(withoutNoOp(argument))) {
          if (const auto* variable = llvm::dyn_cast<clang::VarDecl>(ref->getDecl()); variable != nullptr && flat_locals_.contains(variable)) {
            readFlatLocal(variable);
            const auto slot = addLocal(std::string(object_type));

            scopes_.back().push_back({.local = slot, .dtor_name = {}});
            emit("(live " + std::to_string(slot) + ")");
            emit("(assign " + var(slot) + " (use (const 0)))");
            return prepared_ref{.target = std::nullopt, .materialized_slot = {.index = slot}};
          }
        }

        if (const auto designated = trackedPlace(argument)) {
          return prepared_ref{.target = *designated, .materialized_slot = {}};
        }

        if (const auto* construct = llvm::dyn_cast<clang::CXXConstructExpr>(withoutNoOp(argument))) {
          const auto local = constructObject(*construct);
          if (!local) {
            return std::nullopt;
          }

          return prepared_ref{.target = std::nullopt, .materialized_slot = {.index = *local}};
        }

        const auto val = evalAny(argument);
        if (!val) {
          return std::nullopt;
        }

        const auto slot_type = generalValueType(argument->getType());
        const auto slot = addLocal(slot_type);

        emitAssign(var(slot), slot_type, *val);
        return prepared_ref{.target = std::nullopt, .materialized_slot = {.index = slot}};
      }

      std::string finishReferenceArgument(const prepared_ref& prep, const std::string& kind) {
        if (prep.target) {
          if (prep.target->isDeref()) {
            const auto ref_idx = prep.target->local.index;
            const std::string eff_kind = (view_ref_locals_.contains(ref_idx) && ref_idx < types_.size() && types_[ref_idx] == "(ref shared)") ? "shared" : kind;

            return "(" + eff_kind + " " + prep.target->local.str() + ")";
          }

          const auto reference = addLocal("(ref " + kind + ")");

          emit("(assign " + var(reference) + " (borrow " + kind + " " + prep.target->local.str() + "))");
          return "(" + kind + " " + std::to_string(reference) + ")";
        }

        const auto reference = addLocal("(ref " + kind + ")");

        emit("(assign " + var(reference) + " (borrow " + kind + " " + prep.materialized_slot.str() + "))");
        return "(" + kind + " " + std::to_string(reference) + ")";
      }

      std::optional<std::string> callArguments(const clang::FunctionDecl* callee, const clang::Expr* receiver, const std::string& receiver_kind, llvm::ArrayRef<const clang::Expr*> passed) {
        const auto count = passed.size() + (receiver != nullptr ? 1 : 0);
        std::vector<const clang::Expr*> expressions;
        std::vector<std::optional<std::string>> kinds;
        std::vector<std::string> values(count);
        std::vector<std::optional<prepared_ref>> preps(count);

        if (receiver != nullptr) {
          expressions.push_back(receiver);
          kinds.emplace_back(receiver_kind);
        }

        for (std::size_t index = 0; index < passed.size(); ++index) {
          expressions.push_back(passed[index]);
          if (callee != nullptr && index < callee->getNumParams()) {
            const auto param_type = callee->getParamDecl(static_cast<unsigned>(index))->getType();

            kinds.push_back(generalRefKind(param_type));
          } else {
            kinds.emplace_back(std::nullopt);
          }
        }

        // Pass 1: evaluate ALL value arguments and materialize ALL non-tracked reference arguments
        // before emitting any borrows, so RHS expressions like `bytes = bytes.subspan(...)` finish
        // reading `bytes` before `operator=` borrows `&mut bytes`.
        for (std::size_t index = 0; index < count; ++index) {
          if (kinds[index]) {
            const auto prep = prepareReferenceArgument(expressions[index]);
            if (!prep) {
              return std::nullopt;
            }

            preps[index] = *prep;
            continue;
          }

          const auto* expr = expressions[index];
          const auto value = evalAny(expr);
          if (!value) {
            return std::nullopt;
          }

          if (value->starts_with("(copy ")) {
            const auto tmp_type = operandCoreType(*value).value_or(generalValueType(expr->getType()));
            const auto tmp = addLocal(tmp_type);

            emitAssign(var(tmp), tmp_type, *value);
            values[index] = "(copy " + var(tmp) + ")";
          } else {
            values[index] = *value;
          }
        }

        // Pass 2: emit borrows for all reference arguments.
        std::string arguments;

        for (std::size_t index = 0; index < count; ++index) {
          const auto& kind = kinds[index];
          const auto& prep = preps[index];
          if (kind && prep) {
            values[index] = finishReferenceArgument(*prep, *kind);
          }

          arguments += " " + values[index];
        }

        return arguments;
      }

      std::optional<unsigned> callInto(const clang::CallExpr& call) {
        const auto* callee = call.getDirectCallee();

        // Indirect call (function pointer, member function pointer, etc.).
        if (callee == nullptr) {
          if (!evalAny(call.getCallee())) {
            return std::nullopt;
          }

          const llvm::ArrayRef<const clang::Expr*> passed(call.getArgs(), call.getNumArgs());
          const auto arguments = callArguments(nullptr, nullptr, "", passed);
          if (!arguments) {
            return std::nullopt;
          }

          const std::string res_type = call.getType()->isVoidType() ? "(int 8 unsigned)" : generalValueType(call.getType());

          return emitOpaqueCall("__tbc_indirect", res_type, *arguments);
        }

        const auto* member = llvm::dyn_cast<clang::CXXMemberCallExpr>(&call);
        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(callee);
        const clang::Expr* receiver = nullptr;
        const clang::CXXMethodDecl* self_callee = nullptr;
        std::size_t first = 0;

        if (method != nullptr && method->isInstance()) {
          if (member != nullptr) {
            receiver = member->getImplicitObjectArgument();
          } else if (llvm::isa<clang::CXXOperatorCallExpr>(call) && call.getNumArgs() > 0) {
            receiver = call.getArg(0);
            first = 1;
          }

          if (receiver != nullptr && llvm::isa<clang::CXXThisExpr>(receiver->IgnoreParenImpCasts())) {
            if (!fields_.empty()) {
              self_callee = member != nullptr ? thisCallee(*member) : nullptr;
            }

            if (self_callee != nullptr) {
              receiver = nullptr;
            }
          }
        }

        const auto result = callee->getReturnType();
        const std::string type = result->isVoidType() ? "(int 8 unsigned)" : generalValueType(result);
        const bool shared_receiver = method != nullptr && method->getParent() != nullptr && sharedRecord(*method->getParent());
        const std::string receiver_kind = (method != nullptr && (method->isConst() || shared_receiver)) ? "shared" : "unique";
        const llvm::ArrayRef<const clang::Expr*> passed(call.getArgs() + first, call.getNumArgs() - first);

        // If receiver is `this` under `self_ref_`, pass `self_ref_` directly as the receiver ref.
        const bool pass_self_ref = receiver != nullptr && llvm::isa<clang::CXXThisExpr>(receiver->IgnoreParenImpCasts()) && self_ref_.has_value();
        auto arguments = callArguments(callee, pass_self_ref ? nullptr : receiver, receiver_kind, passed);
        if (!arguments) {
          return std::nullopt;
        }

        if (pass_self_ref && self_ref_) {
          const std::string kind = (self_kind_ == "shared") ? "shared" : receiver_kind;

          *arguments = " (" + kind + " " + std::to_string(*self_ref_) + ")" + *arguments;
        }

        if (self_callee != nullptr) {
          if (const auto fields = thisFields(*self_callee)) {
            for (const auto& field : *fields) {
              const auto found = fields_.find(field);
              if (found != fields_.end()) {
                *arguments += " (" + fieldKind(*self_callee, field) + " " + std::to_string(found->second) + ")";
              }
            }
          }
        }

        const auto local = addLocal(type);

        emit("(assign " + var(local) + " (call " + calleeSymbol(*callee) + " " + type + *arguments + "))");
        return local;
      }

      // Classifies owning standard containers from Clang's AST (independent of libc++ vs libstdc++
      // mangling) so tbc-verify's call audit does not rely on ABI-specific symbol prefixes.
      [[nodiscard]] static bool isBannedStdContainerCallee(const clang::FunctionDecl& callee) {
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

      [[nodiscard]] std::string calleeSymbol(const clang::FunctionDecl& callee) {
        std::string symbol = identifier(callee);

        if (isBannedStdContainerCallee(callee)) {
          return "__tbc_std_container_" + symbol;
        }

        return symbol;
      }

      std::optional<std::string> callValue(const clang::CallExpr& call) {
        const auto local = callInto(call);
        if (!local) {
          return std::nullopt;
        }

        return "(copy " + var(*local) + ")";
      }

      static bool leavesIndeterminate(const clang::CXXConstructExpr& construct) {
        const auto* constructor = construct.getConstructor();

        return constructor != nullptr && constructor->isDefaultConstructor() && constructor->isTrivial() && !construct.requiresZeroInitialization();
      }

      std::optional<unsigned> constructObject(const clang::CXXConstructExpr& construct) {
        // A trivial default constructor on a plain record leaves bytes indeterminate (preserves readsIndeterminate).
        if (leavesIndeterminate(construct) && plainObjectType(construct.getType())) {
          return addLocal(std::string(object_type));
        }

        const auto* constructor = construct.getConstructor();
        const llvm::ArrayRef<const clang::Expr*> passed(construct.getArgs(), construct.getNumArgs());
        const auto arguments = callArguments(constructor, nullptr, "", passed);
        if (!arguments) {
          return std::nullopt;
        }

        const auto local = addLocal(std::string(object_type));
        const std::string callee_name = constructor != nullptr ? calleeSymbol(*constructor) : "__tbc_ctor";

        emit("(assign " + var(local) + " (call " + callee_name + " " + std::string(object_type) + *arguments + "))");
        return local;
      }

      std::optional<std::string> conversion(const clang::CastExpr& cast) {
        const auto* source = cast.getSubExpr();

        switch (cast.getCastKind()) {
        case clang::CK_LValueToRValue: {
          if (const auto designated = trackedPlace(source)) {
            return operand::copy(*designated).format();
          }

          if (source->getType().isVolatileQualified()) {
            if (!evalAny(source)) {
              return std::nullopt;
            }

            return "(copy " + var(emitOpaqueCall("__tbc_volatile_read", generalValueType(cast.getType()), "")) + ")";
          }

          auto val = evalAny(source);
          if (!val) {
            return std::nullopt;
          }

          const std::string target_type = generalValueType(cast.getType());
          const auto val_type = operandCoreType(*val);
          if (val_type && *val_type == target_type) {
            return val;
          }

          if (val->starts_with("(const ") && target_type == object_type) {
            return "(const 0)";
          }

          return "(copy " + var(emitOpaqueCall("__tbc_load", target_type, "")) + ")";
        }
        case clang::CK_NoOp:
          return evalAny(source);
        case clang::CK_NullToPointer:
        case clang::CK_NullToMemberPointer: {
          if (!evalAny(source)) {
            return std::nullopt;
          }

          return "(const 0)";
        }
        case clang::CK_UserDefinedConversion:
        case clang::CK_ConstructorConversion: {
          auto val = evalAny(source);
          if (!val) {
            return std::nullopt;
          }

          const std::string target_type = generalValueType(cast.getType());
          const auto val_type = operandCoreType(*val);
          if (val_type && *val_type == target_type) {
            return val;
          }

          if (target_type == object_type) {
            return "(const 0)";
          }

          if (intType(cast.getType()) && intType(source->getType())) {
            return temporary(target_type, "(cast " + target_type + " " + *val + ")");
          }

          return "(copy " + var(emitOpaqueCall("__tbc_cast", target_type, "")) + ")";
        }
        case clang::CK_FunctionToPointerDecay:
        case clang::CK_ArrayToPointerDecay:
        case clang::CK_DerivedToBase:
        case clang::CK_UncheckedDerivedToBase:
        case clang::CK_BaseToDerived:
        case clang::CK_BitCast:
        case clang::CK_LValueBitCast:
        case clang::CK_ReinterpretMemberPointer:
        case clang::CK_ToUnion:
        case clang::CK_NonAtomicToAtomic:
        case clang::CK_AtomicToNonAtomic:
        case clang::CK_CPointerToObjCPointerCast:
        case clang::CK_ObjCObjectLValueCast:
        case clang::CK_ARCProduceObject:
        case clang::CK_ARCConsumeObject:
        case clang::CK_ARCReclaimReturnedObject:
        case clang::CK_ARCExtendBlockObject:
        case clang::CK_CopyAndAutoreleaseBlockObject:
        case clang::CK_AnyPointerToBlockPointerCast:
        case clang::CK_BlockPointerToObjCPointerCast:
        case clang::CK_BuiltinFnToFnPtr: {
          const auto val = evalAny(source);
          if (!val) {
            return std::nullopt;
          }

          const bool virtual_base = (cast.getCastKind() == clang::CK_DerivedToBase || cast.getCastKind() == clang::CK_BaseToDerived) && llvm::any_of(cast.path(), [](const clang::CXXBaseSpecifier* spec) {
            return spec->isVirtual();
          });
          if (!virtual_base && generalValueType(cast.getType()) == object_type) {
            const auto val_type = operandCoreType(*val);
            if (val_type && *val_type == object_type) {
              return *val;
            }

            return "(const 0)";
          }

          return "(copy " + var(emitOpaqueCall("__tbc_cast", generalValueType(cast.getType()), "")) + ")";
        }
        case clang::CK_IntegralCast: {
          const auto target_int = intType(cast.getType());
          const auto source_int = intType(source->getType());
          if (target_int && source_int) {
            const auto value = evalAny(source);
            if (!value) {
              return std::nullopt;
            }

            return temporary(*target_int, "(cast " + *target_int + " " + *value + ")");
          }

          if (!evalAny(source)) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_cast", generalValueType(cast.getType()), "")) + ")";
        }
        case clang::CK_IntegralToBoolean: {
          const auto source_int = intType(source->getType());
          const auto target_int = intType(cast.getType());
          if (source_int && target_int) {
            const auto value = evalAny(source);
            if (!value) {
              return std::nullopt;
            }

            return temporary(*target_int, "(binop ne " + *source_int + " " + *value + " (const 0))");
          }

          if (!evalAny(source)) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_to_bool", generalValueType(cast.getType()), "")) + ")";
        }
        case clang::CK_FloatingCast: {
          auto val = evalAny(source);
          if (!val) {
            return std::nullopt;
          }

          if (floatType(cast.getType()) && floatType(source->getType())) {
            return val;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_cast", generalValueType(cast.getType()), "")) + ")";
        }
        case clang::CK_IntegralToFloating: {
          const auto source_int = intType(source->getType());
          if (source_int && floatType(cast.getType())) {
            const auto value = evalAny(source);
            if (!value) {
              return std::nullopt;
            }

            const bool is_signed = source->getType().getNonReferenceType()->isSignedIntegerOrEnumerationType();
            const std::string op_name = is_signed ? "sitof" : "uitof";

            return temporary("(int 64 unsigned)", "(binop " + op_name + " " + *source_int + " " + *value + " (const 0))");
          }

          if (!evalAny(source)) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_cast", generalValueType(cast.getType()), "")) + ")";
        }
        case clang::CK_FloatingToIntegral: {
          const auto target_int = intType(cast.getType());
          if (target_int && floatType(source->getType())) {
            clang::QualType dest_type = cast.getType().getNonReferenceType();
            if (const auto* enumeration = dest_type->getAs<clang::EnumType>()) {
              dest_type = enumeration->getDecl()->getDefinition()->getIntegerType();
            }

            const unsigned bits = context_.getIntWidth(dest_type);
            if (bits <= 64) {
              const auto value = evalAny(source);
              if (!value) {
                return std::nullopt;
              }

              const bool is_signed = dest_type->isSignedIntegerType();
              const std::string op_name = is_signed ? "ftosi" : "ftoui";
              const std::string mid_type = is_signed ? "(int 64 signed)" : "(int 64 unsigned)";
              auto mid = temporary(mid_type, "(binop " + op_name + " (int 64 unsigned) " + *value + " (const 0))");

              if (bits == 64) {
                return mid;
              }

              // Saturate in 64-bit space to the destination integer range before narrowing, matching
              // -fno-strict-float-cast-overflow.
              const auto result = addLocal(*target_int);
              const auto clamp_hi = newBlock();
              const auto done = newBlock();

              if (!is_signed) {
                const std::uint64_t max_val = (std::uint64_t{1} << bits) - 1;
                const auto keep = newBlock();
                const auto too_hi = temporary("(int 1 unsigned)", "(binop lt " + mid_type + " (const " + std::to_string(max_val) + ") " + mid + ")");

                terminate("(branch " + too_hi + " " + std::to_string(clamp_hi) + " " + std::to_string(keep) + ")");
                startBlock(clamp_hi);
                emit("(assign " + var(result) + " (use (const " + std::to_string(max_val) + ")))");
                terminate("(goto " + std::to_string(done) + ")");
                startBlock(keep);
                emit("(assign " + var(result) + " (cast " + *target_int + " " + mid + "))");
                terminate("(goto " + std::to_string(done) + ")");
                startBlock(done);
                return "(copy " + var(result) + ")";
              }

              const auto max_val = static_cast<std::int64_t>((std::uint64_t{1} << (bits - 1)) - 1);
              const std::int64_t min_val = -max_val - 1;
              const auto check_lo = newBlock();
              const auto clamp_lo = newBlock();
              const auto keep = newBlock();
              const auto too_hi = temporary("(int 1 unsigned)", "(binop lt " + mid_type + " (const " + std::to_string(max_val) + ") " + mid + ")");

              terminate("(branch " + too_hi + " " + std::to_string(clamp_hi) + " " + std::to_string(check_lo) + ")");
              startBlock(clamp_hi);
              emit("(assign " + var(result) + " (use (const " + std::to_string(max_val) + ")))");
              terminate("(goto " + std::to_string(done) + ")");
              startBlock(check_lo);
              const auto too_lo = temporary("(int 1 unsigned)", "(binop lt " + mid_type + " " + mid + " (const " + std::to_string(min_val) + "))");

              terminate("(branch " + too_lo + " " + std::to_string(clamp_lo) + " " + std::to_string(keep) + ")");
              startBlock(clamp_lo);
              emit("(assign " + var(result) + " (use (const " + std::to_string(min_val) + ")))");
              terminate("(goto " + std::to_string(done) + ")");
              startBlock(keep);
              emit("(assign " + var(result) + " (cast " + *target_int + " " + mid + "))");
              terminate("(goto " + std::to_string(done) + ")");
              startBlock(done);
              return "(copy " + var(result) + ")";
            }
          }

          if (!evalAny(source)) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_cast", generalValueType(cast.getType()), "")) + ")";
        }
        case clang::CK_FloatingToBoolean: {
          if (floatType(source->getType()) && intType(cast.getType())) {
            const auto value = evalAny(source);
            if (!value) {
              return std::nullopt;
            }

            return temporary("(int 1 unsigned)", "(binop fne (int 64 unsigned) " + *value + " (const 0))");
          }

          if (!evalAny(source)) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_to_bool", generalValueType(cast.getType()), "")) + ")";
        }
        case clang::CK_ToVoid: {
          if (!evalAny(source)) {
            return std::nullopt;
          }

          return "(const 0)";
        }
        default: {
          if (!evalAny(source)) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_cast", generalValueType(cast.getType()), "")) + ")";
        }
        }
      }

      std::optional<std::string> binaryValue(const clang::BinaryOperator& binary) {
        if (binary.getOpcode() == clang::BO_LAnd || binary.getOpcode() == clang::BO_LOr) {
          const bool conjunction = binary.getOpcode() == clang::BO_LAnd;

          return conjunction ? choice(binary.getLHS(), binary.getRHS(), nullptr, binary.getType()) : choice(binary.getLHS(), nullptr, binary.getRHS(), binary.getType());
        }

        if (binary.getOpcode() == clang::BO_Comma) {
          if (!evalAny(binary.getLHS())) {
            return std::nullopt;
          }

          return evalAny(binary.getRHS());
        }

        bool swap = false;
        const auto op = binaryOp(binary.getOpcode(), swap);
        const bool comparison = binary.isComparisonOp();
        const auto op_type = intType(comparison ? binary.getLHS()->getType() : binary.getType());
        const auto lhs_int = intType(binary.getLHS()->getType());
        const auto rhs_int = intType(binary.getRHS()->getType());
        const auto res_int = intType(binary.getType());

        if (op && op_type && lhs_int && rhs_int && res_int) {
          auto left = evalAny(binary.getLHS());
          auto right = left ? evalAny(binary.getRHS()) : std::nullopt;
          if (!left || !right) {
            return std::nullopt;
          }

          const auto left_core = operandCoreType(*left);
          const auto right_core = operandCoreType(*right);
          if ((left_core && *left_core == object_type) || (right_core && *right_core == object_type)) {
            return "(copy " + var(emitOpaqueCall("__tbc_binop", *res_int, "")) + ")";
          }

          if ((left_core && *left_core != *op_type) || (!left_core && *lhs_int != *op_type)) {
            left = temporary(*op_type, "(cast " + *op_type + " " + *left + ")");
          }

          if ((right_core && *right_core != *op_type) || (!right_core && *rhs_int != *op_type)) {
            right = temporary(*op_type, "(cast " + *op_type + " " + *right + ")");
          }

          return temporary(*res_int, "(binop " + *op + " " + *op_type + " " + (swap ? *right + " " + *left : *left + " " + *right) + ")");
        }

        // Native IEEE-754 floating-point binary operators (`+`, `-`, `*`, `/`, `<`, `<=`, `>`, `>=`, `==`, `!=`).
        if (floatType(binary.getLHS()->getType()) && floatType(binary.getRHS()->getType())) {
          bool fswap = false;
          std::optional<std::string> fop;

          switch (binary.getOpcode()) {
          case clang::BO_Add:
            fop = "fadd";
            break;
          case clang::BO_Sub:
            fop = "fsub";
            break;
          case clang::BO_Mul:
            fop = "fmul";
            break;
          case clang::BO_Div:
            fop = "fdiv";
            break;
          case clang::BO_LT:
            fop = "flt";
            break;
          case clang::BO_LE:
            fop = "fle";
            break;
          case clang::BO_GT:
            fswap = true;
            fop = "flt";
            break;
          case clang::BO_GE:
            fswap = true;
            fop = "fle";
            break;
          case clang::BO_EQ:
            fop = "feq";
            break;
          case clang::BO_NE:
            fop = "fne";
            break;
          default:
            break;
          }

          if (fop) {
            auto left = evalAny(binary.getLHS());
            auto right = left ? evalAny(binary.getRHS()) : std::nullopt;
            if (!left || !right) {
              return std::nullopt;
            }

            const auto left_core = operandCoreType(*left);
            const auto right_core = operandCoreType(*right);
            if ((!left_core || *left_core == "(int 64 unsigned)") && (!right_core || *right_core == "(int 64 unsigned)")) {
              const std::string res_ty = comparison ? "(int 1 unsigned)" : "(int 64 unsigned)";

              return temporary(res_ty, "(binop " + *fop + " (int 64 unsigned) " + (fswap ? *right + " " + *left : *left + " " + *right) + ")");
            }
          }
        }

        // Non-integer binary operator (pointer arithmetic, spaceship, etc.).
        if (!evalAny(binary.getLHS()) || !evalAny(binary.getRHS())) {
          return std::nullopt;
        }

        return "(copy " + var(emitOpaqueCall("__tbc_binop", generalValueType(binary.getType()), "")) + ")";
      }

      std::optional<std::string> unaryValue(const clang::UnaryOperator& unary) {
        const auto* source = unary.getSubExpr();

        switch (unary.getOpcode()) {
        case clang::UO_Plus:
          return evalAny(source);
        case clang::UO_Minus: {
          const auto type = intType(unary.getType());
          if (type && intType(source->getType())) {
            const auto value = evalAny(source);
            if (!value) {
              return std::nullopt;
            }

            return temporary(*type, "(binop sub " + *type + " (const 0) " + *value + ")");
          }

          if (floatType(unary.getType()) && floatType(source->getType())) {
            const auto value = evalAny(source);
            if (!value) {
              return std::nullopt;
            }

            return temporary("(int 64 unsigned)", "(binop bitxor (int 64 unsigned) " + *value + " (const 9223372036854775808))");
          }

          if (!evalAny(source)) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_neg", generalValueType(unary.getType()), "")) + ")";
        }
        case clang::UO_Not: {
          const auto type = intType(unary.getType());
          if (type && intType(source->getType())) {
            const auto value = evalAny(source);
            if (!value) {
              return std::nullopt;
            }

            const auto bits = context_.getIntWidth(unary.getType());
            const std::string mask = unary.getType()->isSignedIntegerType() ? "-1" : llvm::toString(llvm::APInt::getAllOnes(bits), 10, false);

            return temporary(*type, "(binop bitxor " + *type + " " + *value + " (const " + mask + "))");
          }

          if (!evalAny(source)) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_bitnot", generalValueType(unary.getType()), "")) + ")";
        }
        case clang::UO_LNot: {
          const auto src_type = intType(source->getType());
          const auto res_type = intType(unary.getType());
          if (src_type && res_type) {
            const auto value = evalAny(source);
            if (!value) {
              return std::nullopt;
            }

            return temporary(*res_type, "(binop eq " + *src_type + " " + *value + " (const 0))");
          }

          if (!evalAny(source)) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_lnot", generalValueType(unary.getType()), "")) + ")";
        }
        case clang::UO_PreInc:
        case clang::UO_PreDec:
        case clang::UO_PostInc:
        case clang::UO_PostDec: {
          const auto target = trackedPlace(source);
          const auto type = intType(source->getType());
          const char* op = unary.isIncrementOp() ? "add " : "sub ";

          if (target && type && !source->getType()->isBooleanType()) {
            const auto target_str = target->format();
            if (unary.isPostfix()) {
              auto old_val = temporary(*type, "(use (copy " + target_str + "))");

              emit("(assign " + target_str + " (binop " + op + *type + " (copy " + target_str + ") (const 1)))");
              return old_val;
            }

            emit("(assign " + target_str + " (binop " + op + *type + " (copy " + target_str + ") (const 1)))");
            return operand::copy(*target).format();
          }

          if (!evalAny(source)) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_incdec", generalValueType(unary.getType()), "")) + ")";
        }
        case clang::UO_AddrOf: {
          if (!evalAny(source)) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_addrof", std::string(object_type), "")) + ")";
        }
        case clang::UO_Deref: {
          if (const auto designated = trackedPlace(&unary)) {
            return operand::copy(*designated).format();
          }

          if (!evalAny(source)) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_deref", generalValueType(unary.getType()), "")) + ")";
        }
        default: {
          if (!evalAny(source)) {
            return std::nullopt;
          }

          return "(copy " + var(emitOpaqueCall("__tbc_unary", generalValueType(unary.getType()), "")) + ")";
        }
        }
      }

      std::optional<std::string> assignValue(const clang::BinaryOperator& binary) {
        const auto target = trackedPlace(binary.getLHS());

        // Tracked integer pointer reassignment.
        if (target && binary.getLHS()->getType()->isPointerType()) {
          const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(withoutNoOp(binary.getLHS()));
          const auto* variable = reference == nullptr ? nullptr : llvm::dyn_cast<clang::VarDecl>(reference->getDecl());
          if (variable != nullptr && !opaque_pointers_.contains(variable) && target->isVar()) {
            const auto kind = refKind(binary.getLHS()->getType());
            if (kind && tryPointerValue(target->local.index, *kind, binary.getRHS())) {
              return operand::copy(*target).format();
            }
          }
        }

        if (target) {
          const auto value = evalAny(binary.getRHS());
          if (!value) {
            return std::nullopt;
          }

          emitAssign(target->format(), generalValueType(binary.getLHS()->getType()), *value);
          return operand::copy(*target).format();
        }

        // Assignment to non-tracked place (member, array element, global, deref).
        if (!evalAny(binary.getLHS()) || !evalAny(binary.getRHS())) {
          return std::nullopt;
        }

        return "(copy " + var(emitOpaqueCall("__tbc_store", generalValueType(binary.getType()), "")) + ")";
      }

      std::optional<std::string> compoundAssignValue(const clang::CompoundAssignOperator& compound) {
        bool swap = false;
        const auto op = binaryOp(clang::BinaryOperator::getOpForCompoundAssignment(compound.getOpcode()), swap);
        const auto target = trackedPlace(compound.getLHS());
        const auto computed = intType(compound.getComputationResultType());
        const auto stored = intType(compound.getLHS()->getType());
        const auto rhs_int = intType(compound.getRHS()->getType());

        if (op && target && computed && stored && rhs_int) {
          const auto target_str = target->format();
          const auto left = temporary(*computed, "(cast " + *computed + " (copy " + target_str + "))");
          auto right = evalAny(compound.getRHS());
          if (!right) {
            return std::nullopt;
          }

          if (*rhs_int != *computed) {
            right = temporary(*computed, "(cast " + *computed + " " + *right + ")");
          }

          const auto result = temporary(*computed, "(binop " + *op + " " + *computed + " " + left + " " + *right + ")");

          emit("(assign " + target_str + " " + convert(result, *computed, compound.getLHS()->getType()) + ")");
          return operand::copy(*target).format();
        }

        if (target && floatType(compound.getLHS()->getType()) && floatType(compound.getRHS()->getType())) {
          std::optional<std::string> fop;

          switch (clang::BinaryOperator::getOpForCompoundAssignment(compound.getOpcode())) {
          case clang::BO_Add:
            fop = "fadd";
            break;
          case clang::BO_Sub:
            fop = "fsub";
            break;
          case clang::BO_Mul:
            fop = "fmul";
            break;
          case clang::BO_Div:
            fop = "fdiv";
            break;
          default:
            break;
          }

          if (fop) {
            const auto right = evalAny(compound.getRHS());
            if (!right) {
              return std::nullopt;
            }

            const auto target_str = target->format();

            emit("(assign " + target_str + " (binop " + *fop + " (int 64 unsigned) (copy " + target_str + ") " + *right + "))");
            return operand::copy(*target).format();
          }
        }

        if (!evalAny(compound.getLHS()) || !evalAny(compound.getRHS())) {
          return std::nullopt;
        }

        return "(copy " + var(emitOpaqueCall("__tbc_compound_assign", generalValueType(compound.getType()), "")) + ")";
      }

      // `condition ? yes : no` into a temporary; a missing branch is `true` or `false` of `&&`/`||`.
      std::optional<std::string> choice(const clang::Expr* condition, const clang::Expr* yes, const clang::Expr* no, clang::QualType type) { // NOLINT(bugprone-easily-swappable-parameters)
        const bool is_void = type.isNull() || type->isVoidType();
        const std::string core = is_void ? "(int 8 unsigned)" : generalValueType(type);
        const auto local = addLocal(core);
        const auto then_block = newBlock();
        const auto else_block = newBlock();
        const auto join = newBlock();

        if (!branch(condition, then_block, else_block)) {
          return std::nullopt;
        }

        for (const auto& [target, value, constant] : {std::tuple{then_block, yes, "(const 1)"}, std::tuple{else_block, no, "(const 0)"}}) {
          startBlock(target);
          scopes_.emplace_back();
          if (value == nullptr) {
            emit("(assign " + var(local) + " (use " + std::string(constant) + "))");
          } else {
            const auto lowered = evalAny(value);
            if (!lowered) {
              return std::nullopt;
            }

            if (is_void) {
              emit("(assign " + var(local) + " (use (const 0)))");
            } else {
              emitAssign(var(local), core, *lowered);
            }
          }

          popScope();
          terminate("(goto " + std::to_string(join) + ")");
        }

        startBlock(join);
        return "(copy " + var(local) + ")";
      }

      bool branch(const clang::Expr* condition, std::size_t yes, std::size_t no) {
        if (condition != nullptr) {
          const auto* expr = withoutNoOp(condition);

          while (const auto* cleanups = llvm::dyn_cast_or_null<clang::ExprWithCleanups>(expr)) {
            expr = withoutNoOp(cleanups->getSubExpr());
          }

          if (const auto* unary = llvm::dyn_cast_or_null<clang::UnaryOperator>(expr); unary != nullptr && unary->getOpcode() == clang::UO_LNot) {
            return branch(unary->getSubExpr(), no, yes);
          }

          if (const auto* binary = llvm::dyn_cast<clang::BinaryOperator>(expr)) {
            if (binary->getOpcode() == clang::BO_LOr) {
              const auto mid = newBlock();
              if (!branch(binary->getLHS(), yes, mid)) {
                return false;
              }

              startBlock(mid);
              return branch(binary->getRHS(), yes, no);
            }

            if (binary->getOpcode() == clang::BO_LAnd) {
              const auto mid = newBlock();
              if (!branch(binary->getLHS(), mid, no)) {
                return false;
              }

              startBlock(mid);
              return branch(binary->getRHS(), yes, no);
            }
          }
        }

        const auto value = evalInt(condition, "(int 1 unsigned)");
        if (!value) {
          return false;
        }

        if (*value == "(const 0)") {
          terminate("(goto " + std::to_string(no) + ")");
          return true;
        }

        if (value->starts_with("(const ")) {
          terminate("(goto " + std::to_string(yes) + ")");
          return true;
        }

        terminate("(branch " + *value + " " + std::to_string(yes) + " " + std::to_string(no) + ")");
        return true;
      }

      // Tries to lower `value` as a tracked local-borrowing pointer assignment.
      bool tryPointerValue(unsigned target, const std::string& kind, const clang::Expr* value) {
        value = withoutNoOp(value);
        if (const auto* unary = llvm::dyn_cast_or_null<clang::UnaryOperator>(value); unary != nullptr && unary->getOpcode() == clang::UO_AddrOf) {
          const auto designated = trackedPlace(unary->getSubExpr());
          if (designated && designated->isVar()) {
            emit("(assign " + var(target) + " (borrow " + kind + " " + designated->local.str() + "))");
            return true;
          }
        }

        if (const auto* cast = llvm::dyn_cast_or_null<clang::ImplicitCastExpr>(value); cast != nullptr && cast->getCastKind() == clang::CK_LValueToRValue) {
          const auto* source = withoutNoOp(cast->getSubExpr());
          const auto* reference = llvm::dyn_cast_or_null<clang::DeclRefExpr>(source);
          const auto* variable = reference == nullptr ? nullptr : llvm::dyn_cast<clang::VarDecl>(reference->getDecl());
          if (variable != nullptr && variable->getType()->isPointerType() && !opaque_pointers_.contains(variable) && refKind(variable->getType()) == kind) {
            if (const auto local = findLocal(variable)) {
              emit("(assign " + var(target) + " (use (copy " + var(*local) + ")))");
              return true;
            }
          }
        }

        return false;
      }

      // Unwraps cleanups, temporary bindings, and implicit conversion wrappers around a view initializer.
      static const clang::Expr* unwrapViewExpr(const clang::Expr* expr) {
        while (expr != nullptr) {
          expr = withoutNoOp(expr);
          if (const auto* cleanups = llvm::dyn_cast_or_null<clang::ExprWithCleanups>(expr)) {
            expr = cleanups->getSubExpr();
          } else if (const auto* bind = llvm::dyn_cast_or_null<clang::CXXBindTemporaryExpr>(expr)) {
            expr = bind->getSubExpr();
          } else if (const auto* mat = llvm::dyn_cast_or_null<clang::MaterializeTemporaryExpr>(expr)) {
            expr = mat->getSubExpr();
          } else if (const auto* cast = llvm::dyn_cast_or_null<clang::ImplicitCastExpr>(expr); cast != nullptr && (cast->getCastKind() == clang::CK_ConstructorConversion || cast->getCastKind() == clang::CK_UserDefinedConversion || cast->getCastKind() == clang::CK_LValueToRValue)) {
            expr = cast->getSubExpr();
          } else {
            break;
          }
        }

        return expr;
      }

      // Whether a view type only grants read-only access (string_view, span<const T>, etc.).
      static bool isReadOnlyViewType(clang::QualType type) {
        const auto* record = recordOf(type);
        if (record == nullptr) {
          return true;
        }

        if (standardType(type, "basic_string_view")) {
          return true;
        }

        if (standardType(type, "span")) {
          if (const auto* spec = llvm::dyn_cast<clang::ClassTemplateSpecializationDecl>(record)) {
            if (spec->getTemplateArgs().size() >= 1 && spec->getTemplateArgs()[0].getKind() == clang::TemplateArgument::Type) {
              return spec->getTemplateArgs()[0].getAsType().isConstQualified();
            }
          }
        }

        return true;
      }

      // Lowers a local view (`auto v = vec.view()`, `tbc::ref_a` / `ds::` view) as a real `tbc-core`
      // `(ref shared)` / `(ref unique)` borrow of its tracked owner local so Tree Borrows catches
      // owner mutation or scope-exit while the view is still live.
      bool tryViewBorrowInit(const clang::VarDecl& variable) {
        if (!variable.hasInit() || non_tracked_views_.contains(&variable)) {
          return false;
        }

        const auto type = variable.getType();
        if (type->isReferenceType() || type->isPointerType() || type.isVolatileQualified()) {
          return false;
        }

        if (!viewType(type) && !viewAnnotation(type, context_).present) {
          return false;
        }

        const auto* init = unwrapViewExpr(variable.getInit());
        if (init == nullptr) {
          return false;
        }

        const clang::Expr* owner_expr = nullptr;
        std::string kind = "shared";

        if (const auto* member_call = llvm::dyn_cast<clang::CXXMemberCallExpr>(init)) {
          const auto* method = member_call->getMethodDecl();
          const auto* object = member_call->getImplicitObjectArgument();
          if (method == nullptr || object == nullptr) {
            return false;
          }

          owner_expr = object;
          const bool is_shared_owner = method->isConst() || sharedRecord(*method->getParent()) || isReadOnlyViewType(type);

          kind = is_shared_owner ? "shared" : "unique";
        } else if (const auto* ctor = llvm::dyn_cast<clang::CXXConstructExpr>(init); ctor != nullptr && ctor->getNumArgs() >= 1) {
          if (ctor->getNumArgs() == 1) {
            const auto* arg0 = unwrapViewExpr(ctor->getArg(0));
            if (const auto designated = trackedPlace(arg0); designated && designated->isDeref()) {
              const auto src_ref = designated->local.index;
              if (view_ref_locals_.contains(src_ref)) {
                owner_expr = arg0;
                kind = (src_ref < types_.size() && types_[src_ref] == "(ref unique)") ? "unique" : "shared";
              }
            }
          }

          if (owner_expr == nullptr && viewsInto(*ctor, 0)) {
            owner_expr = ctor->getArg(0);
            kind = isReadOnlyViewType(type) ? "shared" : "unique";
          }
        } else if (llvm::isa<clang::DeclRefExpr>(init)) {
          if (const auto designated = trackedPlace(init); designated && designated->isDeref()) {
            const auto src_ref = designated->local.index;
            if (view_ref_locals_.contains(src_ref)) {
              owner_expr = init;
              kind = (src_ref < types_.size() && types_[src_ref] == "(ref unique)") ? "unique" : "shared";
            }
          }
        }

        if (owner_expr == nullptr) {
          return false;
        }

        const auto designated = trackedPlace(owner_expr);
        if (!designated) {
          return false;
        }

        if (designated->isVar()) {
          // Do not borrow a non-owning view parameter/local (e.g. `sv.substr()` on a `string_view` param).
          if (viewType(owner_expr->getType())) {
            return false;
          }

          const auto owner_local = designated->local.index;

          // Evaluate the initializer expression first so arguments/effects run, then bind the borrow.
          if (!evalAny(variable.getInit())) {
            return false;
          }

          const auto local = addLocal("(ref " + kind + ")");

          locals_[&variable] = local;
          ref_locals_.insert(&variable);
          view_ref_locals_.insert(local);
          scopes_.back().push_back({.local = local, .dtor_name = {}});
          emit("(live " + std::to_string(local) + ")");
          emit("(assign " + var(local) + " (borrow " + kind + " " + std::to_string(owner_local) + "))");
          return true;
        }

        if (designated->isDeref()) {
          // Only copy shared refs; copying a unique ref would create two aliasing unique refs to the same target.
          if (kind != "shared") {
            return false;
          }

          const auto src_ref = designated->local.index;
          const std::string expected_ref = "(ref " + kind + ")";
          if (src_ref >= types_.size() || types_[src_ref] != expected_ref) {
            return false;
          }

          if (!evalAny(variable.getInit())) {
            return false;
          }

          const auto local = addLocal(expected_ref);

          locals_[&variable] = local;
          ref_locals_.insert(&variable);
          view_ref_locals_.insert(local);
          scopes_.back().push_back({.local = local, .dtor_name = {}});
          emit("(live " + std::to_string(local) + ")");
          emit("(assign " + var(local) + " (use (copy " + var(src_ref) + ")))");
          return true;
        }

        return false;
      }

      // Whether a local integer pointer's initializer is a tracked local borrow.
      bool isTrackedPointerInit(const clang::VarDecl& variable) {
        if (!variable.hasInit()) {
          return false;
        }

        const auto kind = refKind(variable.getType());
        if (!kind) {
          return false;
        }

        const auto* value = withoutNoOp(variable.getInit());
        if (const auto* unary = llvm::dyn_cast_or_null<clang::UnaryOperator>(value); unary != nullptr && unary->getOpcode() == clang::UO_AddrOf) {
          const auto designated = trackedPlace(unary->getSubExpr());

          return designated.has_value() && designated->isVar();
        }

        if (const auto* cast = llvm::dyn_cast_or_null<clang::ImplicitCastExpr>(value); cast != nullptr && cast->getCastKind() == clang::CK_LValueToRValue) {
          const auto* source = withoutNoOp(cast->getSubExpr());
          const auto* reference = llvm::dyn_cast_or_null<clang::DeclRefExpr>(source);
          const auto* other = reference == nullptr ? nullptr : llvm::dyn_cast<clang::VarDecl>(reference->getDecl());

          return other != nullptr && other->getType()->isPointerType() && !opaque_pointers_.contains(other) && refKind(other->getType()) == kind && findLocal(other).has_value();
        }

        return false;
      }

      void readFlatLocal(const clang::VarDecl* variable) {
        const auto found = flat_locals_.find(variable);
        if (found == flat_locals_.end()) {
          return;
        }

        for (const auto& [path, local] : found->second) {
          (void)temporary(types_[local], "(use (copy " + var(local) + "))");
        }
      }

      bool initFlatFields(const std::map<field_path, unsigned>& map, const clang::CXXRecordDecl& record, field_path& prefix, const clang::InitListExpr* init_list) {
        unsigned idx = 0;

        for (const auto* field : record.fields()) {
          prefix.push_back(field);
          const clang::Expr* item = (init_list != nullptr && idx < init_list->getNumInits()) ? init_list->getInit(idx) : nullptr;

          ++idx;

          if (intType(field->getType()) || floatType(field->getType())) {
            const unsigned local = map.at(prefix);

            if (item == nullptr || llvm::isa<clang::ImplicitValueInitExpr>(item)) {
              emitAssign(var(local), types_[local], "(const 0)");
            } else {
              const auto val = evalAny(item);
              if (!val) {
                return false;
              }

              emitAssign(var(local), types_[local], *val);
            }
          } else if (const auto* sub_record = field->getType()->getAsCXXRecordDecl()) {
            const auto* sub_init = item == nullptr ? nullptr : llvm::dyn_cast_or_null<clang::InitListExpr>(withoutNoOp(item));
            if (!initFlatFields(map, *sub_record, prefix, sub_init)) {
              return false;
            }
          }

          prefix.pop_back();
        }

        return true;
      }

      bool declaration(const clang::VarDecl& variable) {
        // Static or thread_local variables live outside the frame; evaluate initializer if any.
        if (!variable.hasLocalStorage()) {
          if (variable.hasInit()) {
            return evalAny(variable.getInit()).has_value();
          }

          return true;
        }

        // Structured bindings (`auto [a, b] = ...`).
        if (const auto* decomp = llvm::dyn_cast<clang::DecompositionDecl>(&variable)) {
          if (decomp->hasInit() && !evalAny(decomp->getInit())) {
            return false;
          }

          const auto base_local = addLocal(std::string(object_type));

          locals_[decomp] = base_local;
          scopes_.back().push_back({.local = base_local, .dtor_name = destructorName(decomp->getType())});
          emit("(live " + std::to_string(base_local) + ")");
          markApproximate("__tbc_decomp");
          emit("(assign " + var(base_local) + " (call __tbc_decomp " + std::string(object_type) + "))");
          for (const auto* binding : decomp->bindings()) {
            if (const auto* holding = binding->getHoldingVar()) {
              if (!declaration(*holding)) {
                return false;
              }
            }
          }

          return true;
        }

        const auto type = variable.getType();

        // Reference local: alias an existing ref local when initialized directly from one (e.g. range-for
        // `__range1 = vec`), borrow a tracked local, or bind a non-tracked expression to a frame slot.
        if (const auto ref_kind = generalRefKind(type); type->isReferenceType() && ref_kind) {
          const std::string& kind = *ref_kind;

          if (variable.hasInit()) {
            const auto* init = variable.getInit();
            if (const auto designated = trackedPlace(init); designated && designated->isDeref()) {
              locals_[&variable] = designated->local.index;
              ref_locals_.insert(&variable);
              return true;
            }
          }

          const auto local = addLocal("(ref " + kind + ")");

          locals_[&variable] = local;
          ref_locals_.insert(&variable);
          scopes_.back().push_back({.local = local, .dtor_name = {}});
          emit("(live " + std::to_string(local) + ")");
          if (!variable.hasInit()) {
            return true;
          }

          const auto* init = variable.getInit();
          if (const auto designated = trackedPlace(init); designated && designated->isVar()) {
            emit("(assign " + var(local) + " (borrow " + kind + " " + designated->local.str() + "))");
            return true;
          }

          // Non-tracked referent (e.g. member, call result, global): bind to a frame slot.
          const auto val = evalAny(init);
          if (!val) {
            return false;
          }

          const auto backing_type = generalValueType(type.getNonReferenceType());
          const auto backing = addLocal(backing_type);

          scopes_.back().push_back({.local = backing, .dtor_name = {}});
          emit("(live " + std::to_string(backing) + ")");
          emitAssign(var(backing), backing_type, *val);
          emit("(assign " + var(local) + " (borrow " + kind + " " + std::to_string(backing) + "))");
          return true;
        }

        // Tracked local pointer (`T* p = &x;`).
        if (const auto ptr_kind = refKind(type); type->isPointerType() && ptr_kind && !opaque_pointers_.contains(&variable) && isTrackedPointerInit(variable)) {
          const auto local = addLocal("(ref " + *ptr_kind + ")");

          locals_[&variable] = local;
          scopes_.back().push_back({.local = local, .dtor_name = {}});
          emit("(live " + std::to_string(local) + ")");
          return tryPointerValue(local, *ptr_kind, variable.getInit());
        }

        // Tracked view borrow (`auto v = owner.view()`, `std::span`/`std::string_view` over local).
        if (tryViewBorrowInit(variable)) {
          return true;
        }

        // Flattened constant-indexed local array: one tracked local per element.
        if (flattenable_arrays_.contains(&variable)) {
          const auto* arr_ty = context_.getAsConstantArrayType(type);
          const auto count = static_cast<std::size_t>(arr_ty->getZExtSize());
          const auto elem_core = generalValueType(arr_ty->getElementType());
          auto& elems = flat_arrays_[&variable];

          elems.reserve(count);

          for (std::size_t i = 0; i < count; ++i) {
            const auto local = addLocal(elem_core);

            elems.push_back(local);
            scopes_.back().push_back({.local = local, .dtor_name = {}});
            emit("(live " + std::to_string(local) + ")");
          }

          if (!variable.hasInit()) {
            return true;
          }

          if (const auto* init_list = llvm::dyn_cast_or_null<clang::InitListExpr>(withoutNoOp(variable.getInit()))) {
            for (std::size_t i = 0; i < count; ++i) {
              const clang::Expr* item = i < init_list->getNumInits() ? init_list->getInit(static_cast<unsigned>(i)) : nullptr;
              if (item == nullptr || llvm::isa<clang::ImplicitValueInitExpr>(item)) {
                emitAssign(var(elems[i]), elem_core, "(const 0)");
              } else {
                const auto val = evalAny(item);
                if (!val) {
                  return false;
                }

                emitAssign(var(elems[i]), elem_core, *val);
              }
            }
          }

          return true;
        }

        // Flattened plain local struct: one tracked local per leaf field.
        if (flattenable_locals_.contains(&variable)) {
          const auto* record = type->getAsCXXRecordDecl();
          field_path prefix;
          std::vector<field_path> field_paths;

          collectFlatFields(*record, prefix, field_paths);

          auto& map = flat_locals_[&variable];

          for (const auto& path : field_paths) {
            const auto leaf_type = generalValueType(path.back()->getType());
            const auto local = addLocal(leaf_type);

            map[path] = local;
            scopes_.back().push_back({.local = local, .dtor_name = {}});
            emit("(live " + std::to_string(local) + ")");
          }

          if (!variable.hasInit()) {
            return true;
          }

          const auto* init = withoutNoOp(variable.getInit());
          if (const auto* init_list = llvm::dyn_cast_or_null<clang::InitListExpr>(init)) {
            prefix.clear();
            return initFlatFields(map, *record, prefix, init_list);
          }

          if (const auto* ctor = llvm::dyn_cast_or_null<clang::CXXConstructExpr>(init)) {
            if (leavesIndeterminate(*ctor)) {
              return true;
            }

            prefix.clear();
            return initFlatFields(map, *record, prefix, nullptr);
          }

          return true;
        }

        // General local (integer, opaque pointer, float, struct, container, array).
        const auto core_type = generalValueType(type);
        const auto local = addLocal(core_type);

        locals_[&variable] = local;
        if (type->isPointerType()) {
          opaque_pointers_.insert(&variable);
        }

        scopes_.back().push_back({.local = local, .dtor_name = destructorName(type)});
        emit("(live " + std::to_string(local) + ")");

        if (!variable.hasInit()) {
          if (type->isConstantArrayType()) {
            emit("(assign " + var(local) + " (use (const 0)))");
          }

          return true;
        }

        // Plain record with trivial default constructor stays uninitialized (preserves readsIndeterminate),
        // except empty structs (no fields can be indeterminate) and telar::ds::Array whose compile-time size() reads no elements.
        if (const auto* construct = llvm::dyn_cast<clang::CXXConstructExpr>(variable.getInit()->IgnoreImplicit()); construct != nullptr && leavesIndeterminate(*construct) && plainObjectType(type)) {
          const auto* record = type->getAsCXXRecordDecl();
          if (record != nullptr && (record->isEmpty() || record->getQualifiedNameAsString().starts_with("telar::ds::Array"))) {
            emit("(assign " + var(local) + " (use (const 0)))");
          }

          return true;
        }

        const auto value = evalAny(variable.getInit());
        if (!value) {
          return false;
        }

        emitAssign(var(local), core_type, *value);
        return true;
      }

      [[nodiscard]] std::string convert(const std::string& value, const std::string& from, clang::QualType to) const {
        if (to->isBooleanType()) {
          return "(binop ne " + from + " " + value + " (const 0))";
        }

        return "(cast " + intType(to).value_or("(int 64 signed)") + " " + value + ")";
      }

      void leaveScopes(std::size_t depth) {
        for (auto scope = scopes_.size(); scope > depth; --scope) {
          const auto& entries = scopes_[scope - 1];

          for (const auto& entry : llvm::reverse(entries)) {
            if (!entry.dtor_name.empty()) {
              const auto ref = addLocal("(ref unique)");

              emit("(assign " + var(ref) + " (borrow unique " + std::to_string(entry.local) + "))");
              emitOpaqueCall(entry.dtor_name, std::string(object_type), " (unique " + std::to_string(ref) + ")");
            }

            emit("(dead " + std::to_string(entry.local) + ")");
          }
        }
      }

      void popScope() {
        leaveScopes(scopes_.size() - 1);
        scopes_.pop_back();
      }

      std::size_t labelBlock(const clang::LabelDecl* label) {
        const auto found = labels_.find(label);
        if (found != labels_.end()) {
          return found->second;
        }

        const auto block = newBlock();

        labels_[label] = block;
        return block;
      }

      bool loopBody(const clang::Stmt* body, std::size_t next, std::size_t exit) {
        loops_.push_back({.next = next, .exit = exit, .depth = scopes_.size()});

        const bool lowered = statement(body);

        loops_.pop_back();
        terminate("(goto " + std::to_string(next) + ")");
        return lowered;
      }

      bool lowerSwitch(const clang::SwitchStmt& sw) {
        scopes_.emplace_back();
        if (sw.getInit() != nullptr && !statement(sw.getInit())) {
          return false;
        }

        if (const auto* cond_var = sw.getConditionVariable(); cond_var != nullptr && !declaration(*cond_var)) {
          return false;
        }

        const auto cond_val = evalAny(sw.getCond());
        if (!cond_val) {
          return false;
        }

        const auto exit = newBlock();
        std::vector<std::pair<const clang::SwitchCase*, std::size_t>> cases;
        std::optional<std::size_t> default_block;

        for (const auto* sc = sw.getSwitchCaseList(); sc != nullptr; sc = sc->getNextSwitchCase()) {
          const auto target = newBlock();

          switch_cases_[sc] = target;
          if (llvm::isa<clang::DefaultStmt>(sc)) {
            default_block = target;
          } else {
            cases.emplace_back(sc, target);
          }
        }

        const auto cond_type = intType(sw.getCond()->getType());
        const bool cond_signed = sw.getCond()->getType()->isSignedIntegerOrEnumerationType();
        const unsigned cond_bits = cond_type ? static_cast<unsigned>(context_.getTypeSize(sw.getCond()->getType())) : 64;
        std::optional<unsigned> cond_slot;

        if (cond_type) {
          cond_slot = addLocal(*cond_type);
          emitAssign(var(*cond_slot), *cond_type, *cond_val);
        }

        // Dispatch chain: branch to each case block, falling through to default or exit.
        for (const auto& [sc, target] : cases) {
          const auto next_check = newBlock();
          const auto* cs = llvm::dyn_cast<clang::CaseStmt>(sc);
          if (cond_type && cond_slot && cs != nullptr && cs->getLHS() != nullptr) {
            const llvm::APSInt lhs_val = cs->getLHS()->EvaluateKnownConstInt(context_);
            const std::string lhs_str = llvm::toString(lhs_val.extOrTrunc(cond_bits), 10, cond_signed);

            if (cs->getRHS() == nullptr) {
              const auto cmp = temporary("(int 1 unsigned)", "(binop eq " + *cond_type + " (copy " + var(*cond_slot) + ") (const " + lhs_str + "))");

              terminate("(branch " + cmp + " " + std::to_string(target) + " " + std::to_string(next_check) + ")");
            } else {
              const llvm::APSInt rhs_val = cs->getRHS()->EvaluateKnownConstInt(context_);
              const std::string rhs_str = llvm::toString(rhs_val.extOrTrunc(cond_bits), 10, cond_signed);
              const auto hi_check = newBlock();
              const auto ge_cmp = temporary("(int 1 unsigned)", "(binop le " + *cond_type + " (const " + lhs_str + ") (copy " + var(*cond_slot) + "))");

              terminate("(branch " + ge_cmp + " " + std::to_string(hi_check) + " " + std::to_string(next_check) + ")");
              startBlock(hi_check);
              const auto le_cmp = temporary("(int 1 unsigned)", "(binop le " + *cond_type + " (copy " + var(*cond_slot) + ") (const " + rhs_str + "))");

              terminate("(branch " + le_cmp + " " + std::to_string(target) + " " + std::to_string(next_check) + ")");
            }
          } else {
            const auto cond_local = emitOpaqueCall("__tbc_case", "(int 1 unsigned)", "");

            terminate("(branch (copy " + var(cond_local) + ") " + std::to_string(target) + " " + std::to_string(next_check) + ")");
          }

          startBlock(next_check);
        }

        // An enum value may lie outside the named enumerators; without a default, C++ continues
        // after the switch rather than trapping.
        terminate("(goto " + std::to_string(default_block.value_or(exit)) + ")");

        loops_.push_back({.next = std::nullopt, .exit = exit, .depth = scopes_.size()});
        startBlock(newBlock());
        const bool lowered = statement(sw.getBody());

        loops_.pop_back();
        terminate("(goto " + std::to_string(exit) + ")");

        startBlock(exit);
        popScope();
        return lowered;
      }

      bool statement(const clang::Stmt* stmt) {
        if (stmt == nullptr || llvm::isa<clang::NullStmt>(stmt)) {
          return true;
        }

        if (const auto* attr = llvm::dyn_cast<clang::AttributedStmt>(stmt)) {
          return statement(attr->getSubStmt());
        }

        if (const auto* compound = llvm::dyn_cast<clang::CompoundStmt>(stmt)) {
          scopes_.emplace_back();
          for (const auto* child : compound->body()) {
            if (!statement(child)) {
              return false;
            }
          }

          popScope();
          return true;
        }

        if (const auto* declarations = llvm::dyn_cast<clang::DeclStmt>(stmt)) {
          for (const auto* declared : declarations->decls()) {
            if (const auto* variable = llvm::dyn_cast<clang::VarDecl>(declared)) {
              if (!declaration(*variable)) {
                return false;
              }
            }
          }

          return true;
        }

        if (const auto* returned = llvm::dyn_cast<clang::ReturnStmt>(stmt)) {
          const auto* result = returned->getRetValue();
          std::optional<std::string> value;

          if (result == nullptr) {
            leaveScopes(0);
            terminate("(ret (const 0))");
            startBlock(newBlock());
            return true;
          }

          // For reference returns: if returning a reference to a real stack local, copy the ref
          // into a fresh non-scoped local, leave scopes, and read through it so dangling returns
          // are rejected. References bound to external/heap/member results are evaluated before exit.
          if (return_type_->isReferenceType()) {
            const auto designated = trackedPlace(result);
            if (const auto kind = generalRefKind(return_type_); designated && designated->isVar() && kind) {
              const auto ref_tmp = addLocal("(ref " + *kind + ")");

              emit("(assign " + var(ref_tmp) + " (borrow " + *kind + " " + designated->local.str() + "))");
              leaveScopes(0);
              const auto check_tmp = addLocal(generalValueType(return_type_.getNonReferenceType()));

              emit("(assign " + var(check_tmp) + " (use (copy " + deref(ref_tmp) + ")))");
              markApproximate("reference return");
              terminate("(ret (const 0))");
              startBlock(newBlock());
              return true;
            }

            if (!evalAny(result)) {
              return false;
            }

            leaveScopes(0);
            markApproximate("reference return");
            terminate("(ret (const 0))");
            startBlock(newBlock());
            return true;
          }

          value = evalAny(result);
          if (!value) {
            return false;
          }

          // Copy return value into a temporary before running local destructors.
          const auto ret_int = intType(return_type_);
          const auto ret_flt = floatType(return_type_);
          std::string ret_operand;

          if (ret_int && intType(result->getType())) {
            ret_operand = temporary(*ret_int, "(use " + *value + ")");
          } else if (ret_flt && floatType(result->getType())) {
            ret_operand = temporary(*ret_flt, "(use " + *value + ")");
          } else {
            if (!return_type_.isNull() && !return_type_->isVoidType()) {
              markApproximate("non-scalar return");
            }

            ret_operand = "(const 0)";
          }

          leaveScopes(0);
          terminate("(ret " + ret_operand + ")");
          startBlock(newBlock());
          return true;
        }

        if (const auto* choice_stmt = llvm::dyn_cast<clang::IfStmt>(stmt)) {
          // `if constexpr`: only lower the non-discarded branch.
          if (choice_stmt->isConstexpr()) {
            scopes_.emplace_back();
            if (choice_stmt->getInit() != nullptr && !statement(choice_stmt->getInit())) {
              return false;
            }

            if (const auto active = choice_stmt->getNondiscardedCase(context_)) {
              if (!statement(*active)) {
                return false;
              }
            }

            popScope();
            return true;
          }

          // `if consteval` / `if !consteval`: select the runtime branch (or consteval branch in a consteval function).
          if (choice_stmt->isConsteval()) {
            scopes_.emplace_back();
            const bool take_then = choice_stmt->isNegatedConsteval() ? !is_consteval_ : is_consteval_;
            const clang::Stmt* active = take_then ? choice_stmt->getThen() : choice_stmt->getElse();
            if (active != nullptr && !statement(active)) {
              return false;
            }

            popScope();
            return true;
          }

          scopes_.emplace_back();
          if (choice_stmt->getInit() != nullptr && !statement(choice_stmt->getInit())) {
            return false;
          }

          if (const auto* cond_var = choice_stmt->getConditionVariable(); cond_var != nullptr && !declaration(*cond_var)) {
            return false;
          }

          const auto then_block = newBlock();
          const auto else_block = newBlock();
          const auto join = newBlock();

          if (!branch(choice_stmt->getCond(), then_block, choice_stmt->getElse() == nullptr ? join : else_block)) {
            return false;
          }

          for (const auto& [target, branch_statement] : {std::pair{then_block, choice_stmt->getThen()}, std::pair{else_block, choice_stmt->getElse()}}) {
            startBlock(target);
            scopes_.emplace_back();
            if (!statement(branch_statement)) {
              return false;
            }

            popScope();
            terminate("(goto " + std::to_string(join) + ")");
          }

          startBlock(join);
          popScope();
          return true;
        }

        if (const auto* sw = llvm::dyn_cast<clang::SwitchStmt>(stmt)) {
          return lowerSwitch(*sw);
        }

        if (const auto* sc = llvm::dyn_cast<clang::SwitchCase>(stmt)) {
          const auto found = switch_cases_.find(sc);
          if (found != switch_cases_.end()) {
            terminate("(goto " + std::to_string(found->second) + ")");
            startBlock(found->second);
          }

          return statement(sc->getSubStmt());
        }

        if (const auto* loop = llvm::dyn_cast<clang::WhileStmt>(stmt)) {
          const auto header = newBlock();
          const auto body = newBlock();
          const auto exit = newBlock();

          terminate("(goto " + std::to_string(header) + ")");
          startBlock(header);
          scopes_.emplace_back();
          if (const auto* cond_var = loop->getConditionVariable(); cond_var != nullptr && !declaration(*cond_var)) {
            return false;
          }

          if (!branch(loop->getCond(), body, exit)) {
            return false;
          }

          startBlock(body);
          if (!loopBody(loop->getBody(), header, exit)) {
            return false;
          }

          startBlock(exit);
          popScope();
          return true;
        }

        if (const auto* loop = llvm::dyn_cast<clang::DoStmt>(stmt)) {
          const auto body = newBlock();
          const auto test = newBlock();
          const auto exit = newBlock();

          terminate("(goto " + std::to_string(body) + ")");
          startBlock(body);
          if (!loopBody(loop->getBody(), test, exit)) {
            return false;
          }

          startBlock(test);
          if (!branch(loop->getCond(), body, exit)) {
            return false;
          }

          startBlock(exit);
          return true;
        }

        if (const auto* loop = llvm::dyn_cast<clang::ForStmt>(stmt)) {
          scopes_.emplace_back();
          if (!statement(loop->getInit())) {
            return false;
          }

          const auto header = newBlock();
          const auto body = newBlock();
          const auto step = newBlock();
          const auto exit = newBlock();

          terminate("(goto " + std::to_string(header) + ")");
          startBlock(header);
          if (const auto* cond_var = loop->getConditionVariable(); cond_var != nullptr && !declaration(*cond_var)) {
            return false;
          }

          if (loop->getCond() == nullptr) {
            terminate("(goto " + std::to_string(body) + ")");
          } else if (!branch(loop->getCond(), body, exit)) {
            return false;
          }

          startBlock(body);
          if (!loopBody(loop->getBody(), step, exit)) {
            return false;
          }

          startBlock(step);
          if (loop->getInc() != nullptr && !evalAny(loop->getInc())) {
            return false;
          }

          terminate("(goto " + std::to_string(header) + ")");
          startBlock(exit);
          popScope();
          return true;
        }

        if (const auto* range = llvm::dyn_cast<clang::CXXForRangeStmt>(stmt)) {
          scopes_.emplace_back();
          if (range->getInit() != nullptr && !statement(range->getInit())) {
            return false;
          }

          if (range->getRangeStmt() != nullptr && !statement(range->getRangeStmt())) {
            return false;
          }

          if (range->getBeginStmt() != nullptr && !statement(range->getBeginStmt())) {
            return false;
          }

          if (range->getEndStmt() != nullptr && !statement(range->getEndStmt())) {
            return false;
          }

          const auto header = newBlock();
          const auto body = newBlock();
          const auto step = newBlock();
          const auto exit = newBlock();

          terminate("(goto " + std::to_string(header) + ")");
          startBlock(header);
          if (range->getCond() == nullptr) {
            terminate("(goto " + std::to_string(body) + ")");
          } else if (!branch(range->getCond(), body, exit)) {
            return false;
          }

          startBlock(body);
          scopes_.emplace_back();
          if (range->getLoopVarStmt() != nullptr && !statement(range->getLoopVarStmt())) {
            return false;
          }

          loops_.push_back({.next = step, .exit = exit, .depth = scopes_.size()});
          const bool lowered = statement(range->getBody());

          loops_.pop_back();
          popScope();
          terminate("(goto " + std::to_string(step) + ")");
          if (!lowered) {
            return false;
          }

          startBlock(step);
          if (range->getInc() != nullptr && !evalAny(range->getInc())) {
            return false;
          }

          terminate("(goto " + std::to_string(header) + ")");
          startBlock(exit);
          popScope();
          return true;
        }

        if (llvm::isa<clang::BreakStmt>(stmt)) {
          if (loops_.empty()) {
            return fail("a break outside a loop");
          }

          const auto& target = loops_.back();

          leaveScopes(target.depth);
          terminate("(goto " + std::to_string(target.exit) + ")");
          startBlock(newBlock());
          return true;
        }

        if (llvm::isa<clang::ContinueStmt>(stmt)) {
          for (const auto& active_loop : std::views::reverse(loops_)) {
            if (active_loop.next) {
              leaveScopes(active_loop.depth);
              terminate("(goto " + std::to_string(*active_loop.next) + ")");
              startBlock(newBlock());
              return true;
            }
          }

          return fail("a continue outside a loop");
        }

        if (const auto* try_stmt = llvm::dyn_cast<clang::CXXTryStmt>(stmt)) {
          const auto catch_entry = newBlock();
          const auto join = newBlock();

          catch_stack_.push_back({.block = catch_entry, .depth = scopes_.size()});
          if (!statement(try_stmt->getTryBlock())) {
            return false;
          }

          catch_stack_.pop_back();
          const auto unwind_flag = emitOpaqueCall("__tbc_unwind", "(int 1 unsigned)", "");

          terminate("(branch (copy " + var(unwind_flag) + ") " + std::to_string(catch_entry) + " " + std::to_string(join) + ")");

          startBlock(catch_entry);
          for (unsigned i = 0; i < try_stmt->getNumHandlers(); ++i) {
            const auto* handler = try_stmt->getHandler(i);
            const auto h_block = newBlock();
            const auto next_h = newBlock();
            const auto match_flag = emitOpaqueCall("__tbc_catch", "(int 1 unsigned)", "");

            terminate("(branch (copy " + var(match_flag) + ") " + std::to_string(h_block) + " " + std::to_string(next_h) + ")");
            startBlock(h_block);
            scopes_.emplace_back();
            if (const auto* exn = handler->getExceptionDecl()) {
              const auto exn_local = addLocal(generalValueType(exn->getType()));

              locals_[exn] = exn_local;
              scopes_.back().push_back({.local = exn_local, .dtor_name = destructorName(exn->getType())});
              emit("(live " + std::to_string(exn_local) + ")");
              markApproximate("__tbc_exn");
              emit("(assign " + var(exn_local) + " (call __tbc_exn " + generalValueType(exn->getType()) + "))");
            }

            if (!statement(handler->getHandlerBlock())) {
              return false;
            }

            popScope();
            terminate("(goto " + std::to_string(join) + ")");
            startBlock(next_h);
          }

          // No catch handler matched: rethrow out of the function (does not fall through to join).
          emitOpaqueCall("__cxa_rethrow", std::string(object_type), "");
          leaveScopes(0);
          terminate("(ret (const 0))");
          startBlock(join);
          return true;
        }

        if (const auto* label = llvm::dyn_cast<clang::LabelStmt>(stmt)) {
          const auto target = labelBlock(label->getDecl());

          terminate("(goto " + std::to_string(target) + ")");
          startBlock(target);
          return statement(label->getSubStmt());
        }

        if (const auto* go = llvm::dyn_cast<clang::GotoStmt>(stmt)) {
          const auto target = labelBlock(go->getLabel());

          terminate("(goto " + std::to_string(target) + ")");
          startBlock(newBlock());
          return true;
        }

        if (const auto* pool = llvm::dyn_cast<clang::ObjCAutoreleasePoolStmt>(stmt)) {
          return statement(pool->getSubStmt());
        }

        if (const auto* sync = llvm::dyn_cast<clang::ObjCAtSynchronizedStmt>(stmt)) {
          if (!evalAny(sync->getSynchExpr())) {
            return false;
          }

          return statement(sync->getSynchBody());
        }

        if (const auto* objc_try = llvm::dyn_cast<clang::ObjCAtTryStmt>(stmt)) {
          if (!statement(objc_try->getTryBody())) {
            return false;
          }

          for (unsigned i = 0; i < objc_try->getNumCatchStmts(); ++i) {
            if (!statement(objc_try->getCatchStmt(i)->getCatchBody())) {
              return false;
            }
          }

          if (const auto* fin = objc_try->getFinallyStmt()) {
            if (!statement(fin->getFinallyBody())) {
              return false;
            }
          }

          return true;
        }

        if (const auto* objc_for = llvm::dyn_cast<clang::ObjCForCollectionStmt>(stmt)) {
          scopes_.emplace_back();
          if (!statement(objc_for->getElement()) || !evalAny(objc_for->getCollection())) {
            return false;
          }

          const auto header = newBlock();
          const auto body = newBlock();
          const auto exit = newBlock();

          terminate("(goto " + std::to_string(header) + ")");
          startBlock(header);
          const auto more = emitOpaqueCall("__tbc_objc_next", "(int 1 unsigned)", "");

          terminate("(branch (copy " + var(more) + ") " + std::to_string(body) + " " + std::to_string(exit) + ")");
          startBlock(body);
          if (const auto* decl_stmt = llvm::dyn_cast_or_null<clang::DeclStmt>(objc_for->getElement())) {
            for (const auto* decl : decl_stmt->decls()) {
              if (const auto* variable = llvm::dyn_cast<clang::VarDecl>(decl)) {
                if (const auto local = findLocal(variable)) {
                  emitAssign(var(*local), generalValueType(variable->getType()), "(const 0)");
                }
              }
            }
          }

          if (!loopBody(objc_for->getBody(), header, exit)) {
            return false;
          }

          startBlock(exit);
          popScope();
          return true;
        }

        if (llvm::isa<clang::AsmStmt>(stmt)) {
          emitOpaqueCall("__tbc_asm", std::string(object_type), "");
          return true;
        }

        if (const auto* expression = llvm::dyn_cast<clang::Expr>(stmt)) {
          if (!evalAny(expression)) {
            return false;
          }

          // A call that never returns ends the path: what follows it is not reached from it.
          if (const auto* call = llvm::dyn_cast<clang::CallExpr>(expression->IgnoreImplicit()); call != nullptr && call->getDirectCallee() != nullptr && call->getDirectCallee()->isNoReturn()) {
            leaveScopes(0);
            terminate("(ret (const 0))");
            startBlock(newBlock());
          }

          return true;
        }

        return fail(std::string("the statement ") + stmt->getStmtClassName());
      }

      struct catch_target {
        std::size_t block = 0;
        std::size_t depth = 0;
      };

      clang::ASTContext& context_;
      clang::QualType return_type_;
      bool is_consteval_ = false;
      std::vector<std::string> approx_reasons_;
      llvm::DenseMap<const clang::OpaqueValueExpr*, unsigned> opaque_values_;
      std::vector<std::string> types_;
      std::size_t params_ = 0;
      llvm::DenseMap<const clang::VarDecl*, unsigned> locals_;
      llvm::SmallPtrSet<const clang::VarDecl*, 16> ref_locals_;
      llvm::SmallDenseSet<unsigned, 16> view_ref_locals_;
      llvm::SmallPtrSet<const clang::VarDecl*, 16> non_tracked_views_;
      llvm::SmallPtrSet<const clang::VarDecl*, 16> opaque_pointers_;
      llvm::SmallPtrSet<const clang::VarDecl*, 16> flattenable_locals_;
      llvm::SmallPtrSet<const clang::VarDecl*, 16> flattenable_arrays_;
      llvm::DenseMap<const clang::VarDecl*, std::map<field_path, unsigned>> flat_locals_;
      llvm::DenseMap<const clang::VarDecl*, std::vector<unsigned>> flat_arrays_;
      llvm::DenseMap<const clang::ParmVarDecl*, std::map<field_path, unsigned>> param_fields_;
      std::map<field_path, unsigned> fields_;
      std::optional<unsigned> self_ref_;
      std::string self_kind_;
      std::vector<block> blocks_;
      std::size_t current_ = 0;
      bool open_ = false;
      std::vector<std::vector<scope_entry>> scopes_;
      std::vector<loop> loops_;
      std::vector<catch_target> catch_stack_;
      llvm::DenseMap<const clang::SwitchCase*, std::size_t> switch_cases_;
      llvm::DenseMap<const clang::LabelDecl*, std::size_t> labels_;
      std::string error_;
    };
  }

  std::string coreFileName(std::string source) {
    std::ranges::replace(source, '/', '%');
    return source + ".core";
  }

  std::string lowerToCore(const clang::FunctionDecl& function, clang::ASTContext& context) {
    return lowering(context).lower(function);
  }

  std::string coreIdentifier(const clang::FunctionDecl& function, clang::ASTContext& context) {
    return lowering(context).identifier(function);
  }

  core_emitter::core_emitter(std::string output)
      : output_(std::move(output)) {}

  void core_emitter::registerMatchers(clang::ast_matchers::MatchFinder& finder) {
    using namespace clang::ast_matchers;

    finder.addMatcher(functionDecl(isDefinition(), isExpansionInMainFile(), unless(isImplicit())).bind("core"), this);
  }

  void core_emitter::run(const clang::ast_matchers::MatchFinder::MatchResult& result) {
    const auto* function = result.Nodes.getNodeAs<clang::FunctionDecl>("core");
    // A template is lowered where it is instantiated, which tbc-core does not do yet.
    if (function == nullptr || function->isDependentContext() || function->isTemplateInstantiation() || function->isDeleted()) {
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
  }
}
