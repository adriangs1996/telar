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
  bool lowering::declaration(const clang::VarDecl& variable) {
    if (variable.hasAttr<clang::CleanupAttr>()) {
      markApproximate("__tbc_cleanup_attr");
    }

    if (variable.getType()->isVariablyModifiedType()) {
      markApproximate("__tbc_vla");
    }

    // Static or thread_local variables live outside the frame; stateful, mutable, dynamic, or
    // non-trivially destructible ones (which register __cxa_atexit) are approximate.
    if (!variable.hasLocalStorage()) {
      const auto canonical = variable.getType().getCanonicalType();
      const auto* record = canonical->getBaseElementTypeUnsafe()->getAsCXXRecordDecl();
      const bool constant_immutable = variable.getTLSKind() == clang::VarDecl::TLS_None && canonical.isConstant(context_) && !canonical.isVolatileQualified() && (record == nullptr || !record->hasMutableFields()) && (!variable.hasInit() || variable.hasConstantInitialization()) && variable.needsDestruction(context_) == clang::QualType::DK_none;
      if (!constant_immutable) {
        markApproximate("__tbc_static_local");
        if (variable.hasInit()) {
          return evalAny(variable.getInit()).has_value();
        }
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
          // Aliasing an existing immutable reference local is exact; aliasing a dereference of a
          // reassignable pointer local (`int& r = *p; p = &b;`) would follow later reassignments.
          if (const auto* deref_op = llvm::dyn_cast_or_null<clang::UnaryOperator>(withoutNoOp(init)); deref_op != nullptr && deref_op->getOpcode() == clang::UO_Deref) {
            markApproximate("__tbc_ptr_deref_ref_binding");
          }

          locals_[&variable] = designated->local.index;
          ref_locals_.insert(&variable);
          return true;
        }
      }

      const auto local = addRefLocal(kind, generalValueType(type.getNonReferenceType()));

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

      // Non-tracked referent (e.g. member, call result, global, conditional lvalue): bind to a
      // frame slot. Copying an lvalue into a fresh slot loses aliasing/writes to the original
      // storage, so only materialized prvalue temporaries remain precise.
      const auto* unwrapped_init = withoutNoOp(init);
      if (const auto* cleanups = llvm::dyn_cast_or_null<clang::ExprWithCleanups>(unwrapped_init)) {
        unwrapped_init = withoutNoOp(cleanups->getSubExpr());
      }

      if (unwrapped_init == nullptr || !llvm::isa<clang::MaterializeTemporaryExpr>(unwrapped_init)) {
        markApproximate("__tbc_ref_copy");
      }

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
      const auto local = addRefLocal(*ptr_kind, generalValueType(type->getPointeeType()));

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
            emitAssign(var(elems[i]), elem_core, operand::constant("0", elem_core));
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
        return initFlatFields(map, *record, prefix, nullptr, ctor->requiresZeroInitialization());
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
        markApproximate("__tbc_opaque_array");
        emit("(assign " + var(local) + " (use (const 0)))");
      }

      return true;
    }

    // Plain record with trivial default constructor stays uninitialized (preserves readsIndeterminate),
    // except empty structs (no fields can be indeterminate) and telar::ds::Array whose compile-time size() reads no elements.
    if (const auto* construct = llvm::dyn_cast<clang::CXXConstructExpr>(variable.getInit()->IgnoreImplicit()); construct != nullptr && leavesIndeterminate(*construct) && plainObjectType(type)) {
      const auto* record = type->getAsCXXRecordDecl();
      if (record != nullptr && record->isEmpty()) {
        emit("(assign " + var(local) + " (use (const 0)))");
      } else if (record != nullptr && record->getQualifiedNameAsString().starts_with("telar::ds::Array")) {
        markApproximate("__tbc_opaque_array");
        emit("(assign " + var(local) + " (use (const 0)))");
      }

      return true;
    }

    // Constant-initialized locals usable in constant expressions hold Clang's constant-evaluated
    // value (`if consteval` true), matching EmitAutoVarInit rather than runtime evaluation.
    if (variable.mightBeUsableInConstantExpressions(context_) || variable.isConstexpr()) {
      if (const auto* constant = variable.evaluateValue()) {
        if (constant->isInt() && intType(type)) {
          emitAssign(var(local), core_type, operand::constant(llvm::toString(constant->getInt(), 10), core_type));
          return true;
        }

        if (constant->isFloat() && floatType(type)) {
          const auto bits = constant->getFloat().bitcastToAPInt().getZExtValue();

          emitAssign(var(local), core_type, operand::constant(std::to_string(bits), core_type));
          return true;
        }

        // Clang constant-evaluated this local, but tbc-core cannot emit its value directly:
        // fail closed as approximate instead of evaluating the initializer as runtime code.
        markApproximate("__tbc_const_init");
      } else if (variable.isConstexpr()) {
        markApproximate("__tbc_const_init");
      }
    }

    const auto value = evalAny(variable.getInit());
    if (!value) {
      return false;
    }

    emitAssign(var(local), core_type, *value);
    return true;
  }

  void lowering::leaveScopes(std::size_t depth) {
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

  void lowering::popScope() {
    leaveScopes(scopes_.size() - 1);
    scopes_.pop_back();
  }

  std::size_t lowering::labelBlock(const clang::LabelDecl* label) {
    const auto found = labels_.find(label);
    if (found != labels_.end()) {
      return found->second;
    }

    const auto block = newBlock();

    labels_[label] = block;
    return block;
  }

  bool lowering::loopBody(const clang::Stmt* body, std::size_t next, std::size_t exit) {
    loops_.push_back({.next = next, .exit = exit, .depth = scopes_.size()});

    const bool lowered = statement(body);

    loops_.pop_back();
    terminate("(goto " + std::to_string(next) + ")");
    return lowered;
  }

  bool lowering::lowerSwitch(const clang::SwitchStmt& sw) {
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

          terminate("(branch " + cmp.format() + " " + std::to_string(target) + " " + std::to_string(next_check) + ")");
        } else {
          const llvm::APSInt rhs_val = cs->getRHS()->EvaluateKnownConstInt(context_);
          const std::string rhs_str = llvm::toString(rhs_val.extOrTrunc(cond_bits), 10, cond_signed);
          const auto hi_check = newBlock();
          const auto ge_cmp = temporary("(int 1 unsigned)", "(binop le " + *cond_type + " (const " + lhs_str + ") (copy " + var(*cond_slot) + "))");

          terminate("(branch " + ge_cmp.format() + " " + std::to_string(hi_check) + " " + std::to_string(next_check) + ")");
          startBlock(hi_check);
          const auto le_cmp = temporary("(int 1 unsigned)", "(binop le " + *cond_type + " (copy " + var(*cond_slot) + ") (const " + rhs_str + "))");

          terminate("(branch " + le_cmp.format() + " " + std::to_string(target) + " " + std::to_string(next_check) + ")");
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

  bool lowering::statement(const clang::Stmt* stmt) {
    if (stmt == nullptr || llvm::isa<clang::NullStmt>(stmt)) {
      return true;
    }

    if (const auto* attr = llvm::dyn_cast<clang::AttributedStmt>(stmt)) {
      for (const auto* attribute : attr->getAttrs()) {
        const auto* annotation = llvm::dyn_cast<clang::AnnotateAttr>(attribute);
        if (!llvm::isa<clang::LikelyAttr>(attribute) && !llvm::isa<clang::UnlikelyAttr>(attribute) && !llvm::isa<clang::FallThroughAttr>(attribute) && !llvm::isa<clang::SuppressAttr>(attribute) && (annotation == nullptr || !annotation->getAnnotation().starts_with("tbc::"))) {
          markApproximate("__tbc_stmt_attr");
          break;
        }
      }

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
        } else if (const auto* typedef_decl = llvm::dyn_cast<clang::TypedefNameDecl>(declared)) {
          if (typedef_decl->getUnderlyingType()->isVariablyModifiedType()) {
            markApproximate("__tbc_vla_typedef");
          }
        }
      }

      return true;
    }

    if (const auto* returned = llvm::dyn_cast<clang::ReturnStmt>(stmt)) {
      const auto* result = returned->getRetValue();
      std::optional<operand> value;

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
          const auto ref_tmp = addRefLocal(*kind, generalValueType(return_type_.getNonReferenceType()));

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
        const auto ret_tmp = addLocal(*ret_int);

        emitAssign(var(ret_tmp), *ret_int, *value);
        ret_operand = "(copy " + var(ret_tmp) + ")";
      } else if (ret_flt && floatType(result->getType())) {
        const auto ret_tmp = addLocal(*ret_flt);

        emitAssign(var(ret_tmp), *ret_flt, *value);
        ret_operand = "(copy " + var(ret_tmp) + ")";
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
      const auto cond_false = newBlock();
      const auto exit = newBlock();

      terminate("(goto " + std::to_string(header) + ")");
      startBlock(header);
      const std::size_t cond_depth = scopes_.size();

      scopes_.emplace_back();
      if (const auto* cond_var = loop->getConditionVariable(); cond_var != nullptr && !declaration(*cond_var)) {
        return false;
      }

      if (!branch(loop->getCond(), body, cond_false)) {
        return false;
      }

      startBlock(cond_false);
      leaveScopes(cond_depth);
      terminate("(goto " + std::to_string(exit) + ")");

      startBlock(body);
      loops_.push_back({.next = header, .exit = exit, .depth = cond_depth});
      scopes_.emplace_back();
      const bool lowered = statement(loop->getBody());

      loops_.pop_back();
      leaveScopes(cond_depth);
      scopes_.pop_back();
      terminate("(goto " + std::to_string(header) + ")");
      if (!lowered) {
        return false;
      }

      startBlock(exit);
      scopes_.pop_back();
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
      const std::size_t loop_var_depth = scopes_.size();

      scopes_.emplace_back();
      if (range->getLoopVarStmt() != nullptr && !statement(range->getLoopVarStmt())) {
        return false;
      }

      loops_.push_back({.next = step, .exit = exit, .depth = loop_var_depth});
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

      label_depths_[label->getDecl()] = scopes_.size();
      terminate("(goto " + std::to_string(target) + ")");
      startBlock(target);
      return statement(label->getSubStmt());
    }

    if (const auto* go = llvm::dyn_cast<clang::GotoStmt>(stmt)) {
      const auto target = labelBlock(go->getLabel());
      const auto found_depth = label_depths_.find(go->getLabel());
      if (found_depth != label_depths_.end() && found_depth->second <= scopes_.size()) {
        leaveScopes(found_depth->second);
      } else {
        // Forward jump or cross-scope jump whose target scope depth is not yet known: if any
        // active scope holds locals/destructors, mark approximate so cleanups are not silently skipped.
        const bool has_active_locals = llvm::any_of(scopes_, [](const auto& scope) {
          return !scope.empty();
        });
        if (has_active_locals) {
          markApproximate("__tbc_goto_scope");
        }
      }

      terminate("(goto " + std::to_string(target) + ")");
      startBlock(newBlock());
      return true;
    }

    if (const auto* pool = llvm::dyn_cast<clang::ObjCAutoreleasePoolStmt>(stmt)) {
      markApproximate("__tbc_objc_autoreleasepool");
      return statement(pool->getSubStmt());
    }

    if (const auto* sync = llvm::dyn_cast<clang::ObjCAtSynchronizedStmt>(stmt)) {
      markApproximate("__tbc_objc_synchronized");
      if (!evalAny(sync->getSynchExpr())) {
        return false;
      }

      return statement(sync->getSynchBody());
    }

    if (const auto* objc_try = llvm::dyn_cast<clang::ObjCAtTryStmt>(stmt)) {
      markApproximate("__tbc_objc_try");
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
              const auto elem_type = generalValueType(variable->getType());

              emitAssign(var(*local), elem_type, operand::constant("0", elem_type));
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
}
