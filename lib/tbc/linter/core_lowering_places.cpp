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
import :view_type;

namespace tbc_lint::core_lowering_detail {
  // A method of the same object a call on `this` reaches, whose body is known and which no override
  // replaces: an override could touch fields the call does not pass.
  const clang::CXXMethodDecl* lowering::thisCallee(const clang::CXXMemberCallExpr& call) {
    const auto* object = call.getImplicitObjectArgument();
    const auto* method = call.getMethodDecl();
    if (object == nullptr || method == nullptr || !llvm::isa<clang::CXXThisExpr>(object->IgnoreParenImpCasts())) {
      return nullptr;
    }

    const bool replaced = method->isVirtual() && !method->hasAttr<clang::FinalAttr>() && !method->getParent()->hasAttr<clang::FinalAttr>();
    const auto* definition = llvm::dyn_cast_or_null<clang::CXXMethodDecl>(method->getDefinition());

    return replaced || definition == nullptr || definition->getBody() == nullptr ? nullptr : definition;
  }

  std::optional<field_path> lowering::fieldPath(const clang::MemberExpr& member) {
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

  bool lowering::thisFields(const clang::CXXMethodDecl& method, std::vector<field_path>& fields, llvm::SmallPtrSetImpl<const clang::CXXMethodDecl*>& visited) {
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

  std::optional<std::vector<field_path>> lowering::thisFields(const clang::CXXMethodDecl& method) {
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

  lowering::this_signature lowering::thisSignature(const clang::FunctionDecl& function) {
    this_signature sig;
    const auto* self = llvm::dyn_cast<clang::CXXMethodDecl>(&function);
    if (self == nullptr || !self->isInstance()) {
      return sig;
    }

    sig.has_self = true;
    const bool ctor_or_dtor = llvm::isa<clang::CXXConstructorDecl>(self) || llvm::isa<clang::CXXDestructorDecl>(self);
    const bool shared_self = !ctor_or_dtor && (self->isConst() || (self->getParent() != nullptr && sharedRecord(*self->getParent())));

    sig.self_kind = shared_self ? "shared" : "unique";
    if (!function.isDefaulted() && function.getBody() != nullptr && !llvm::isa<clang::CXXConstructorDecl>(self) && !llvm::isa<clang::CXXDestructorDecl>(self) && !self->getParent()->isLambda() && !self->getParent()->isPolymorphic() && self->getParent()->getNumVBases() == 0) {
      if (const auto named = thisFields(*self)) {
        sig.exploded = true;
        sig.fields.reserve(named->size());
        for (const auto& field : *named) {
          sig.fields.emplace_back(field, fieldKind(*self, field));
        }
      }
    }

    return sig;
  }

  std::string lowering::fieldKind(const clang::CXXMethodDecl& method, const field_path& path) {
    const bool constant = llvm::any_of(path, [](const clang::FieldDecl* field) {
      return field->getType().isConstQualified();
    });

    const bool mutable_field = llvm::any_of(path, [](const clang::FieldDecl* field) {
      return field->isMutable();
    });

    return constant || (method.isConst() && !mutable_field) ? "shared" : "unique";
  }

  // Whether a value type has a non-trivial destructor that must run on scope exit.
  std::string lowering::destructorName(clang::QualType type) {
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
  std::optional<field_path> lowering::paramFieldPathFor(const clang::MemberExpr& member, const clang::ParmVarDecl* target_param) {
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
  std::optional<std::vector<field_path>> lowering::paramFields(const clang::Stmt* body, const clang::ParmVarDecl* param) const {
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

  std::optional<std::vector<std::pair<field_path, std::string>>> lowering::explodedParamFields(const clang::FunctionDecl& function, const clang::ParmVarDecl* parameter) const {
    if (function.isDefaulted() || function.getBody() == nullptr || parameter == nullptr) {
      return std::nullopt;
    }

    const auto parameter_type = parameter->getType();
    if (parameter_type->isPointerType()) {
      return std::nullopt;
    }

    const auto pfields = paramFields(function.getBody(), parameter);
    if (!pfields) {
      return std::nullopt;
    }

    const auto inner = parameter_type.getNonReferenceType();
    const bool is_mut = !inner.isConstQualified() && !(inner->getAsCXXRecordDecl() != nullptr && sharedRecord(*inner->getAsCXXRecordDecl()));
    std::vector<std::pair<field_path, std::string>> result;

    result.reserve(pfields->size());
    for (const auto& path : *pfields) {
      const bool const_field = llvm::any_of(path, [](const clang::FieldDecl* f) {
        return f->getType().isConstQualified();
      });

      result.emplace_back(path, (is_mut && !const_field) ? "unique" : "shared");
    }

    return result;
  }

  std::optional<std::string> lowering::intType(clang::QualType type) const {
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

  std::optional<unsigned> lowering::intTypeBits(std::string_view ty) {
    if (!ty.starts_with("(int ")) {
      return std::nullopt;
    }

    ty.remove_prefix(5);
    const auto space = ty.find(' ');
    if (space == std::string_view::npos) {
      return std::nullopt;
    }

    unsigned bits = 0;
    const std::string_view digits = ty.substr(0, space);
    const auto [ptr, ec] = std::from_chars(digits.data(), digits.data() + digits.size(), bits);
    if (ec != std::errc{} || ptr != digits.data() + digits.size() || bits == 0) {
      return std::nullopt;
    }

    return bits;
  }

  // A record of plain data: used by the fast path for call-free frame certification.
  bool lowering::plainRecord(const clang::CXXRecordDecl& record, unsigned depth) {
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

  std::optional<std::string> lowering::plainObjectType(clang::QualType type) const {
    const auto* record = type.isNull() ? nullptr : type->getAsCXXRecordDecl();
    if (record == nullptr || type.isVolatileQualified() || !plainRecord(*record)) {
      return std::nullopt;
    }

    return std::string(object_type);
  }

  // Only IEEE-754 binary64 matches tbc-core's Float representation; float and long double fall
  // through to opaque calls so their rounding is not silently misrepresented.
  std::optional<std::string> lowering::floatType(clang::QualType type) const {
    if (type.isNull()) {
      return std::nullopt;
    }

    type = type.getNonReferenceType();
    if (type.isVolatileQualified() || !type->isSpecificBuiltinType(clang::BuiltinType::Double) || context_.getTypeSize(type) != 64) {
      return std::nullopt;
    }

    return std::string("(int 64 unsigned)");
  }

  std::optional<std::string> lowering::plainValueType(clang::QualType type) const {
    if (auto integer = intType(type)) {
      return integer;
    }

    if (auto flt = floatType(type)) {
      return flt;
    }

    return plainObjectType(type);
  }

  // Any non-void, non-reference type: integer or float when known, opaque object otherwise.
  std::string lowering::generalValueType(clang::QualType type) const {
    if (auto integer = intType(type)) {
      return *integer;
    }

    if (auto flt = floatType(type)) {
      return *flt;
    }

    return std::string(object_type);
  }

  // The kind of a reference or a pointer to a non-volatile object (for tracked local pointers).
  std::optional<std::string> lowering::refKind(clang::QualType type) {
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
  bool lowering::collectFlatFields(const clang::CXXRecordDecl& record, field_path& prefix, std::vector<field_path>& out) const {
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

  std::optional<std::pair<const clang::VarDecl*, field_path>> lowering::localFieldPath(const clang::MemberExpr& member) const {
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
  void lowering::analyzeBodyLocals(const clang::Stmt* body) {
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
            if (const auto* arr_ty = context_.getAsConstantArrayType(type); arr_ty != nullptr && !type.isVolatileQualified() && !var->isConstexpr()) {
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
              } else if (!var->isConstexpr()) {
                if (const auto* record = type->getAsCXXRecordDecl()) {
                  field_path prefix;
                  std::vector<field_path> fields;
                  if (collectFlatFields(*record, prefix, fields)) {
                    bool ok_init = !var->hasInit();

                    if (var->hasInit()) {
                      const auto* init = withoutNoOp(var->getInit());
                      if (llvm::isa_and_nonnull<clang::InitListExpr>(init)) {
                        ok_init = true;
                      } else if (const auto* ctor = llvm::dyn_cast_or_null<clang::CXXConstructExpr>(init)) {
                        ok_init = leavesIndeterminate(*ctor) || (ctor->getNumArgs() == 0 && (ctor->getConstructor()->isTrivial() || ctor->getConstructor()->isDefaulted()));
                      }
                    }

                    if (ok_init) {
                      flat_candidates.insert(var);
                    }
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

        bool flat_member_receiver = false;

        if (const auto* member_call = llvm::dyn_cast<clang::CXXMemberCallExpr>(call); member_call != nullptr && callee != nullptr) {
          const auto* receiver = withoutNoOp(member_call->getImplicitObjectArgument());
          const auto* recv_ref = llvm::dyn_cast_or_null<clang::DeclRefExpr>(receiver);
          const auto* recv_var = recv_ref == nullptr ? nullptr : llvm::dyn_cast<clang::VarDecl>(recv_ref->getDecl());
          const auto* def = callee->getDefinition();
          const bool returns_view = viewType(callee->getReturnType()) || viewAnnotation(callee->getReturnType(), context_).present;

          flat_member_receiver = recv_var != nullptr && flat_candidates.contains(recv_var) && def != nullptr && !returns_view && thisSignature(*def).exploded;
        }

        if (!flat_member_receiver) {
          self_visit(self_visit, call->getCallee());
        }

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

  std::optional<std::string> lowering::generalRefKind(clang::QualType type) {
    if (type.isNull() || !type->isReferenceType()) {
      return std::nullopt;
    }

    const auto inner = type.getNonReferenceType();
    if (const auto* record = inner->getAsCXXRecordDecl(); record != nullptr && sharedRecord(*record)) {
      return "shared";
    }

    return (type->isLValueReferenceType() && inner.isConstQualified()) ? "shared" : "unique";
  }

  std::optional<unsigned> lowering::findLocal(const clang::VarDecl* variable) const {
    if (variable == nullptr) {
      return std::nullopt;
    }

    const auto found = locals_.find(variable);
    if (found == locals_.end()) {
      return std::nullopt;
    }

    return found->second;
  }

  const clang::Expr* lowering::withoutNoOp(const clang::Expr* expression) {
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
  std::optional<lowering::place> lowering::trackedPlace(const clang::Expr* expression) {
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

  // Tries to lower `value` as a tracked local-borrowing pointer assignment.
  bool lowering::tryPointerValue(unsigned target, const std::string& kind, const clang::Expr* value) {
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
  const clang::Expr* lowering::unwrapViewExpr(const clang::Expr* expr) {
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
  bool lowering::isReadOnlyViewType(clang::QualType type) {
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
  bool lowering::tryViewBorrowInit(const clang::VarDecl& variable) {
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

      const auto local = addRefLocal(kind, owner_local < types_.size() ? types_[owner_local] : std::string());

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

      const auto local = addRefLocal(kind, ref_target_types_.lookup(src_ref));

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
  bool lowering::isTrackedPointerInit(const clang::VarDecl& variable) {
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

  void lowering::readFlatLocal(const clang::VarDecl* variable) {
    const auto found = flat_locals_.find(variable);
    if (found == flat_locals_.end()) {
      return;
    }

    for (const auto& [path, local] : found->second) {
      (void)temporary(types_[local], "(use (copy " + var(local) + "))");
    }
  }

  bool lowering::initFlatFields(const std::map<field_path, unsigned>& map, const clang::CXXRecordDecl& record, field_path& prefix, const clang::InitListExpr* init_list, bool zero_missing) {
    unsigned idx = 0;

    for (const auto* field : record.fields()) {
      prefix.push_back(field);
      const clang::Expr* item = (init_list != nullptr && idx < init_list->getNumInits()) ? init_list->getInit(idx) : nullptr;
      if (item == nullptr && field->hasInClassInitializer()) {
        item = field->getInClassInitializer();
      }

      ++idx;

      if (intType(field->getType()) || floatType(field->getType())) {
        const unsigned local = map.at(prefix);

        if (item == nullptr) {
          if (zero_missing) {
            emitAssign(var(local), types_[local], operand::constant("0", types_[local]));
          }
        } else if (llvm::isa<clang::ImplicitValueInitExpr>(item)) {
          emitAssign(var(local), types_[local], operand::constant("0", types_[local]));
        } else {
          const auto val = evalAny(item);
          if (!val) {
            return false;
          }

          emitAssign(var(local), types_[local], *val);
        }
      } else if (const auto* sub_record = field->getType()->getAsCXXRecordDecl()) {
        const auto* unwrapped = item == nullptr ? nullptr : withoutNoOp(item);
        const auto* sub_init = llvm::dyn_cast_or_null<clang::InitListExpr>(unwrapped);
        if (unwrapped != nullptr && sub_init == nullptr && !llvm::isa<clang::ImplicitValueInitExpr>(unwrapped)) {
          if (const auto* cast = llvm::dyn_cast<clang::CXXFunctionalCastExpr>(unwrapped)) {
            sub_init = llvm::dyn_cast_or_null<clang::InitListExpr>(withoutNoOp(cast->getSubExpr()));
          }

          if (sub_init == nullptr) {
            markApproximate("__tbc_nested_aggregate_init");
            if (!evalAny(unwrapped)) {
              return false;
            }
          }
        }

        if (!initFlatFields(map, *sub_record, prefix, sub_init, zero_missing || sub_init != nullptr)) {
          return false;
        }
      }

      prefix.pop_back();
    }

    return true;
  }
}
