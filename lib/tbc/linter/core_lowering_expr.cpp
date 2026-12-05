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
  // Traps on out-of-range shift counts at their original width before narrowing to the LHS type.
  void lowering::guardShiftCount(const operand& count, const std::string& count_type, const std::string& lhs_type) {
    const auto lhs_bits = intTypeBits(lhs_type);
    const auto rhs_bits = intTypeBits(count_type);
    if (!lhs_bits || !rhs_bits || *rhs_bits <= *lhs_bits) {
      return;
    }

    const std::string unsigned_rhs = "(int " + std::to_string(*rhs_bits) + " unsigned)";
    const operand count_u = count_type == unsigned_rhs ? count : temporary(unsigned_rhs, "(cast " + unsigned_rhs + " " + count.format() + ")");
    const operand in_range = temporary("(int 1 unsigned)", "(binop lt " + unsigned_rhs + " " + count_u.format() + " (const " + std::to_string(*lhs_bits) + "))");

    (void)temporary("(int 1 unsigned)", "(binop div (int 1 unsigned) (const 1) " + in_range.format() + ")");
  }

  std::optional<std::string> lowering::binaryOp(clang::BinaryOperatorKind kind, bool& swap) {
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

  bool lowering::callsAtRuntime(const clang::Stmt& statement) {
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
  std::optional<lowering::operand> lowering::evalAny(const clang::Expr* expression) {
    if (expression == nullptr) {
      return operand::constant("0");
    }

    expression = expression->IgnoreParens();

    // Constants and scoped enumerators.
    if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(expression)) {
      if (const auto* enumerator = llvm::dyn_cast<clang::EnumConstantDecl>(reference->getDecl())) {
        if (const auto ty = intType(expression->getType())) {
          return operand::constant(llvm::toString(enumerator->getInitVal(), 10), *ty);
        }
      }
    }

    if (const auto ty = intType(expression->getType()); ty && !expression->isValueDependent() && !callsAtRuntime(*expression)) {
      if (const auto value = expression->getIntegerConstantExpr(context_)) {
        return operand::constant(llvm::toString(*value, 10), *ty);
      }
    }

    if (const auto* cleanups = llvm::dyn_cast<clang::ExprWithCleanups>(expression)) {
      if (cleanups->getNumObjects() > 0) {
        markApproximate("__tbc_expr_cleanups");
      }

      return evalAny(cleanups->getSubExpr());
    }

    if (const auto* materialized = llvm::dyn_cast<clang::MaterializeTemporaryExpr>(expression)) {
      return evalAny(materialized->getSubExpr());
    }

    if (const auto* bound = llvm::dyn_cast<clang::CXXBindTemporaryExpr>(expression)) {
      auto val = evalAny(bound->getSubExpr());
      if (!val) {
        return std::nullopt;
      }

      if (const auto* temp = bound->getTemporary(); temp != nullptr && temp->getDestructor() != nullptr && !temp->getDestructor()->isTrivial()) {
        markApproximate("__tbc_temp_dtor");
      }

      return val;
    }

    if (const auto* subst = llvm::dyn_cast<clang::SubstNonTypeTemplateParmExpr>(expression)) {
      return evalAny(subst->getReplacement());
    }

    if (const auto* constant = llvm::dyn_cast<clang::ConstantExpr>(expression)) {
      if (constant->hasAPValueResult()) {
        const auto& val = constant->getAPValueResult();
        if (val.isInt()) {
          if (const auto ty = intType(constant->getType())) {
            return operand::constant(llvm::toString(val.getInt(), 10), *ty);
          }
        } else if (val.isFloat() && floatType(constant->getType())) {
          const auto bits = val.getFloat().bitcastToAPInt().getZExtValue();

          return operand::constant(std::to_string(bits), "(int 64 unsigned)");
        }

        markApproximate("__tbc_const_expr");
      }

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
        return copyLocal(found->second);
      }

      return opaque->getSourceExpr() != nullptr ? evalAny(opaque->getSourceExpr()) : std::optional<operand>(approximateZero("__tbc_opaque_value"));
    }

    if (const auto* pseudo = llvm::dyn_cast<clang::PseudoObjectExpr>(expression)) {
      std::optional<operand> last;

      for (const auto* sem : pseudo->semantics()) {
        if (const auto* expr = llvm::dyn_cast<clang::Expr>(sem)) {
          last = evalAny(expr);
          if (!last) {
            return std::nullopt;
          }
        }
      }

      if (last) {
        return last;
      }

      return approximateZero("__tbc_pseudo_object");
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

      return copyLocal(*local);
    }

    if (const auto* init_list = llvm::dyn_cast<clang::InitListExpr>(expression)) {
      if (intType(expression->getType()) || floatType(expression->getType())) {
        if (init_list->getNumInits() == 0) {
          return operand::constant("0", generalValueType(expression->getType()));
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

      return approximateZero("__tbc_init_list");
    }

    if (const auto* std_init = llvm::dyn_cast<clang::CXXStdInitializerListExpr>(expression)) {
      if (!evalAny(std_init->getSubExpr())) {
        return std::nullopt;
      }

      return approximateZero("__tbc_std_init_list");
    }

    if (const auto* lambda = llvm::dyn_cast<clang::LambdaExpr>(expression)) {
      for (const auto* capture_init : lambda->capture_inits()) {
        if (capture_init != nullptr && !evalAny(capture_init)) {
          return std::nullopt;
        }
      }

      return copyLocal(emitOpaqueCall("__tbc_lambda", std::string(object_type), ""));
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

      return operand::constant("0");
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

      return copyLocal(emitOpaqueCall("__tbc_new", std::string(object_type), ""));
    }

    if (const auto* del_expr = llvm::dyn_cast<clang::CXXDeleteExpr>(expression)) {
      if (!evalAny(del_expr->getArgument())) {
        return std::nullopt;
      }

      emitOpaqueCall("__tbc_delete", std::string(object_type), "");
      return operand::constant("0");
    }

    if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(expression)) {
      if (const auto designated = trackedPlace(member)) {
        return copyPlace(*designated);
      }

      const bool on_this = member->getBase() != nullptr && llvm::isa<clang::CXXThisExpr>(member->getBase()->IgnoreParenImpCasts());
      if (member->getBase() != nullptr && !on_this && !evalAny(member->getBase())) {
        return std::nullopt;
      }

      const std::string res_type = generalValueType(expression->getType());
      const std::string args = self_ref_ && on_this ? " (" + self_kind_ + " " + std::to_string(*self_ref_) + ")" : "";

      return copyLocal(emitOpaqueCall("__tbc_member", res_type, args));
    }

    if (const auto* sub = llvm::dyn_cast<clang::ArraySubscriptExpr>(expression)) {
      if (const auto designated = trackedPlace(sub)) {
        return copyPlace(*designated);
      }

      if (!evalAny(sub->getLHS()) || !evalAny(sub->getRHS())) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_subscript", generalValueType(expression->getType()), ""));
    }

    if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(expression)) {
      if (const auto* variable = llvm::dyn_cast<clang::VarDecl>(reference->getDecl()); variable != nullptr && flat_locals_.contains(variable)) {
        readFlatLocal(variable);
        return operand::constant("0");
      }

      if (const auto designated = trackedPlace(reference)) {
        return copyPlace(*designated);
      }

      return copyLocal(emitOpaqueCall("__tbc_global", generalValueType(expression->getType()), ""));
    }

    if (llvm::isa<clang::CXXThisExpr>(expression)) {
      if (self_ref_) {
        return copyPlace(place::deref(*self_ref_));
      }

      return approximateZero("__tbc_this");
    }

    if (const auto* flt_lit = llvm::dyn_cast<clang::FloatingLiteral>(expression)) {
      if (!floatType(flt_lit->getType())) {
        return approximateZero("__tbc_float_lit");
      }

      const auto bits = flt_lit->getValue().bitcastToAPInt().getZExtValue();

      return operand::constant(std::to_string(bits), "(int 64 unsigned)");
    }

    if (llvm::isa<clang::ImplicitValueInitExpr>(expression) || llvm::isa<clang::CXXScalarValueInitExpr>(expression)) {
      if (intType(expression->getType()) || floatType(expression->getType())) {
        return operand::constant("0", generalValueType(expression->getType()));
      }

      return approximateZero("__tbc_value_init");
    }

    if (llvm::isa<clang::IntegerLiteral>(expression) || llvm::isa<clang::CXXBoolLiteralExpr>(expression) || llvm::isa<clang::CharacterLiteral>(expression) || llvm::isa<clang::StringLiteral>(expression) || llvm::isa<clang::CXXNullPtrLiteralExpr>(expression) || llvm::isa<clang::PredefinedExpr>(expression) || llvm::isa<clang::UnaryExprOrTypeTraitExpr>(expression) || llvm::isa<clang::SizeOfPackExpr>(expression) || llvm::isa<clang::SourceLocExpr>(expression) || llvm::isa<clang::CXXNoexceptExpr>(expression) || llvm::isa<clang::AddrLabelExpr>(expression) || llvm::isa<clang::ObjCStringLiteral>(expression) || llvm::isa<clang::ObjCEncodeExpr>(expression) || llvm::isa<clang::ObjCProtocolExpr>(expression) || llvm::isa<clang::ObjCSelectorExpr>(expression) || llvm::isa<clang::ObjCBoolLiteralExpr>(expression)) {
      return approximateZero("__tbc_literal");
    }

    if (const auto* typeid_expr = llvm::dyn_cast<clang::CXXTypeidExpr>(expression)) {
      if (!typeid_expr->isTypeOperand() && typeid_expr->getExprOperand() != nullptr) {
        if (!evalAny(typeid_expr->getExprOperand())) {
          return std::nullopt;
        }
      }

      return copyLocal(emitOpaqueCall("__tbc_typeid", std::string(object_type), ""));
    }

    if (const auto* stmt_expr = llvm::dyn_cast<clang::StmtExpr>(expression)) {
      if (!statement(stmt_expr->getSubStmt())) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_stmt_expr", generalValueType(expression->getType()), ""));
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

      return copyLocal(emitOpaqueCall("__tbc_objc_msg", generalValueType(expression->getType()), ""));
    }

    if (const auto* boxed = llvm::dyn_cast<clang::ObjCBoxedExpr>(expression)) {
      if (!evalAny(boxed->getSubExpr())) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_objc_box", std::string(object_type), ""));
    }

    if (const auto* arr = llvm::dyn_cast<clang::ObjCArrayLiteral>(expression)) {
      for (unsigned i = 0; i < arr->getNumElements(); ++i) {
        if (!evalAny(arr->getElement(i))) {
          return std::nullopt;
        }
      }

      return copyLocal(emitOpaqueCall("__tbc_objc_arr", std::string(object_type), ""));
    }

    if (const auto* dict = llvm::dyn_cast<clang::ObjCDictionaryLiteral>(expression)) {
      for (unsigned i = 0; i < dict->getNumElements(); ++i) {
        const auto elem = dict->getKeyValueElement(i);
        if (!evalAny(elem.Key) || !evalAny(elem.Value)) {
          return std::nullopt;
        }
      }

      return copyLocal(emitOpaqueCall("__tbc_objc_dict", std::string(object_type), ""));
    }

    if (const auto* bridged = llvm::dyn_cast<clang::ObjCBridgedCastExpr>(expression)) {
      if (!evalAny(bridged->getSubExpr())) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_objc_bridge", generalValueType(expression->getType()), ""));
    }

    if (llvm::isa<clang::BlockExpr>(expression)) {
      return copyLocal(emitOpaqueCall("__tbc_block", std::string(object_type), ""));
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

    return copyLocal(emitOpaqueCall("__tbc_expr", generalValueType(expression->getType()), ""));
  }

  // Evaluate an expression as an integer operand of `expected_type`.
  std::optional<lowering::operand> lowering::evalInt(const clang::Expr* expression, const std::string& expected_type) {
    auto val = evalAny(expression);
    if (!val) {
      return std::nullopt;
    }

    if (expression != nullptr && intType(expression->getType())) {
      return val;
    }

    return copyLocal(emitOpaqueCall("__tbc_to_int", expected_type, ""));
  }

  std::optional<lowering::prepared_ref> lowering::prepareReferenceArgument(const clang::Expr* argument, bool materialized_temp) {
    if (argument == nullptr) {
      const auto temp = emitOpaqueCall("__tbc_tmp", std::string(object_type), "");

      return prepared_ref{.target = std::nullopt, .materialized_slot = {.index = temp}};
    }

    if (const auto* materialized = llvm::dyn_cast<clang::MaterializeTemporaryExpr>(withoutNoOp(argument))) {
      return prepareReferenceArgument(materialized->getSubExpr(), true);
    }

    if (const auto* cleanups = llvm::dyn_cast<clang::ExprWithCleanups>(withoutNoOp(argument))) {
      if (cleanups->getNumObjects() > 0) {
        markApproximate("__tbc_expr_cleanups");
      }

      return prepareReferenceArgument(cleanups->getSubExpr(), materialized_temp);
    }

    if (const auto* ref = llvm::dyn_cast<clang::DeclRefExpr>(withoutNoOp(argument))) {
      if (const auto* variable = llvm::dyn_cast<clang::VarDecl>(ref->getDecl()); variable != nullptr && flat_locals_.contains(variable)) {
        readFlatLocal(variable);
        markApproximate("__tbc_flat_local_ref_arg");
        const auto slot = addLocal(std::string(object_type));

        scopes_.back().push_back({.local = slot, .dtor_name = {}});
        emit("(live " + std::to_string(slot) + ")");
        emit("(assign " + var(slot) + " (use (const 0)))");
        return prepared_ref{.target = std::nullopt, .materialized_slot = {.index = slot}};
      }
    }

    if (const auto designated = trackedPlace(argument)) {
      return prepared_ref{.target = designated, .materialized_slot = {}};
    }

    if (const auto* construct = llvm::dyn_cast<clang::CXXConstructExpr>(withoutNoOp(argument))) {
      const auto local = constructObject(*construct);
      if (!local) {
        return std::nullopt;
      }

      return prepared_ref{.target = std::nullopt, .materialized_slot = {.index = *local}};
    }

    if (!materialized_temp) {
      markApproximate("__tbc_ref_arg_copy");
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

  std::string lowering::finishReferenceArgument(const prepared_ref& prep, const std::string& kind) {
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

  void lowering::checkStrictFloat(clang::FPOptions fp) {
    if (fp.getFPContractMode() != clang::LangOptions::FPM_Off) {
      markApproximate("__tbc_fp_contract");
    }

    if (fp.getAllowFPReassociate() || fp.getNoHonorNaNs() || fp.getNoHonorInfs() || fp.getNoSignedZero() || fp.getAllowReciprocal() || fp.getAllowApproxFunc() || fp.isFPConstrained()) {
      markApproximate("__tbc_fp_options");
    }
  }

  std::optional<std::string> lowering::callArguments(const clang::FunctionDecl* callee, const clang::Expr* receiver, const std::string& receiver_kind, llvm::ArrayRef<const clang::Expr*> passed, bool* signature_mismatch, bool rhs_first) {
    struct arg_slot {
      const clang::Expr* expr = nullptr;
      std::optional<std::string> kind;
      std::string expected_type;
      std::optional<prepared_ref> prep;
      std::string value;
      bool evaluate_first = false;
      bool discard = false;
    };

    const clang::FunctionDecl* def = callee != nullptr ? callee->getDefinition() : nullptr;
    std::vector<arg_slot> slots;

    // Regular parameters come first, matching `lowerFunction`'s parameter order.
    for (std::size_t index = 0; index < passed.size(); ++index) {
      const auto* expr = passed[index];
      const auto* def_param = (def != nullptr && index < def->getNumParams()) ? def->getParamDecl(static_cast<unsigned>(index)) : nullptr;

      if (def != nullptr && def_param != nullptr) {
        if (const auto exploded = explodedParamFields(*def, def_param)) {
          const auto* unwrapped = withoutNoOp(expr);
          if (const auto* mat = llvm::dyn_cast_or_null<clang::MaterializeTemporaryExpr>(unwrapped)) {
            unwrapped = withoutNoOp(mat->getSubExpr());
          }

          const clang::VarDecl* flat_var = nullptr;
          const clang::ParmVarDecl* exploded_param_var = nullptr;

          if (const auto* ref = llvm::dyn_cast_or_null<clang::DeclRefExpr>(unwrapped)) {
            if (const auto* variable = llvm::dyn_cast<clang::VarDecl>(ref->getDecl()); variable != nullptr && flat_locals_.contains(variable)) {
              flat_var = variable;
            } else if (const auto* pvar = llvm::dyn_cast<clang::ParmVarDecl>(ref->getDecl()); pvar != nullptr && param_fields_.contains(pvar)) {
              exploded_param_var = pvar;
            }
          }

          bool matched_flat = flat_var != nullptr;
          if (matched_flat) {
            const auto& flat_map = flat_locals_.at(flat_var);

            for (const auto& [path, _] : *exploded) {
              if (!flat_map.contains(path)) {
                matched_flat = false;
                break;
              }
            }
          }

          if (matched_flat) {
            const auto& flat_map = flat_locals_.at(flat_var);

            for (const auto& [path, fkind] : *exploded) {
              const unsigned field_local = flat_map.at(path);

              slots.push_back({
                  .expr = nullptr,
                  .kind = fkind,
                  .expected_type = {},
                  .prep = prepared_ref{.target = place::var(field_local), .materialized_slot = {}},
                  .value = {},
              });
            }

            continue;
          }

          bool matched_param = exploded_param_var != nullptr;
          if (matched_param) {
            const auto& pmap = param_fields_.at(exploded_param_var);

            for (const auto& [path, _] : *exploded) {
              if (!pmap.contains(path)) {
                matched_param = false;
                break;
              }
            }
          }

          if (matched_param) {
            const auto& pmap = param_fields_.at(exploded_param_var);

            for (const auto& [path, fkind] : *exploded) {
              const unsigned field_ref = pmap.at(path);

              slots.push_back({
                  .expr = nullptr,
                  .kind = fkind,
                  .expected_type = {},
                  .prep = prepared_ref{.target = place::deref(field_ref), .materialized_slot = {}},
                  .value = {},
              });
            }

            continue;
          }

          // Callee explodes this parameter into per-field arguments, but the caller argument is
          // not a matching flattened local: flag signature mismatch so callInto emits an opaque call.
          if (signature_mismatch != nullptr) {
            *signature_mismatch = true;
          }

          markApproximate("__tbc_record_arg_mismatch");
        }
      }

      std::optional<std::string> param_kind;
      std::string expected_type;

      if (callee != nullptr && index < callee->getNumParams()) {
        const auto param_type = callee->getParamDecl(static_cast<unsigned>(index))->getType();

        param_kind = generalRefKind(param_type);
        if (!param_kind) {
          expected_type = generalValueType(param_type);
        }
      }

      slots.push_back({
          .expr = expr,
          .kind = std::move(param_kind),
          .expected_type = std::move(expected_type),
          .prep = std::nullopt,
          .value = {},
          .evaluate_first = rhs_first && (receiver != nullptr || index > 0),
      });
    }

    // `this` comes after regular parameters, matching `lowerFunction`'s exact layout.
    if (receiver != nullptr) {
      const this_signature callee_this = def != nullptr ? thisSignature(*def) : this_signature{.has_self = true, .exploded = false, .fields = {}, .self_kind = receiver_kind};
      const bool is_this_receiver = llvm::isa<clang::CXXThisExpr>(receiver->IgnoreParenImpCasts());

      if (is_this_receiver) {
        if (callee_this.exploded) {
          bool matched_all = true;

          for (const auto& [path, _] : callee_this.fields) {
            if (!fields_.contains(path)) {
              matched_all = false;
              break;
            }
          }

          if (matched_all) {
            for (const auto& [path, fkind] : callee_this.fields) {
              slots.push_back({
                  .expr = nullptr,
                  .kind = fkind,
                  .expected_type = {},
                  .prep = prepared_ref{.target = place::deref(fields_.at(path)), .materialized_slot = {}},
                  .value = {},
              });
            }
          } else {
            if (signature_mismatch != nullptr) {
              *signature_mismatch = true;
            }

            markApproximate("__tbc_this_arg_mismatch");
            if (self_ref_) {
              const std::string kind = self_kind_ == "shared" ? "shared" : callee_this.self_kind;

              slots.push_back({
                  .expr = nullptr,
                  .kind = kind,
                  .expected_type = {},
                  .prep = prepared_ref{.target = place::deref(*self_ref_), .materialized_slot = {}},
                  .value = {},
              });
            }
          }
        } else if (callee_this.has_self) {
          if (self_ref_) {
            const std::string kind = self_kind_ == "shared" ? "shared" : callee_this.self_kind;

            slots.push_back({
                .expr = nullptr,
                .kind = kind,
                .expected_type = {},
                .prep = prepared_ref{.target = place::deref(*self_ref_), .materialized_slot = {}},
                .value = {},
            });
          } else {
            if (signature_mismatch != nullptr) {
              *signature_mismatch = true;
            }

            markApproximate("__tbc_this_arg_mismatch");
            for (const auto& [_, field_ref] : fields_) {
              slots.push_back({
                  .expr = nullptr,
                  .kind = callee_this.self_kind,
                  .expected_type = {},
                  .prep = prepared_ref{.target = place::deref(field_ref), .materialized_slot = {}},
                  .value = {},
              });
            }
          }
        }
      } else if (callee_this.exploded && callee_this.fields.empty()) {
        // Field-free method takes no `this` parameter; still evaluate receiver side effects / deref borrow.
        const auto* unwrapped = withoutNoOp(receiver);
        const auto designated = trackedPlace(receiver);
        const bool is_flat_decl = llvm::isa_and_nonnull<clang::DeclRefExpr>(unwrapped) && llvm::isa<clang::VarDecl>(llvm::cast<clang::DeclRefExpr>(unwrapped)->getDecl()) && flat_locals_.contains(llvm::cast<clang::VarDecl>(llvm::cast<clang::DeclRefExpr>(unwrapped)->getDecl()));

        if ((designated && designated->isDeref()) || (!designated && !is_flat_decl)) {
          slots.push_back({
              .expr = receiver,
              .kind = std::nullopt,
              .expected_type = {},
              .prep = std::nullopt,
              .value = {},
              .evaluate_first = !rhs_first,
              .discard = true,
          });
        }
      } else if (callee_this.exploded) {
        const auto* unwrapped = withoutNoOp(receiver);
        if (const auto* mat = llvm::dyn_cast_or_null<clang::MaterializeTemporaryExpr>(unwrapped)) {
          unwrapped = withoutNoOp(mat->getSubExpr());
        }

        const clang::VarDecl* flat_var = nullptr;
        const clang::ParmVarDecl* exploded_param_var = nullptr;

        if (const auto* ref = llvm::dyn_cast_or_null<clang::DeclRefExpr>(unwrapped)) {
          if (const auto* variable = llvm::dyn_cast<clang::VarDecl>(ref->getDecl()); variable != nullptr && flat_locals_.contains(variable)) {
            flat_var = variable;
          } else if (const auto* pvar = llvm::dyn_cast<clang::ParmVarDecl>(ref->getDecl()); pvar != nullptr && param_fields_.contains(pvar)) {
            exploded_param_var = pvar;
          }
        }

        bool matched_flat = flat_var != nullptr;
        if (matched_flat) {
          const auto& flat_map = flat_locals_.at(flat_var);

          for (const auto& [path, _] : callee_this.fields) {
            if (!flat_map.contains(path)) {
              matched_flat = false;
              break;
            }
          }
        }

        bool matched_param = !matched_flat && exploded_param_var != nullptr;
        if (matched_param) {
          const auto& pmap = param_fields_.at(exploded_param_var);

          for (const auto& [path, _] : callee_this.fields) {
            if (!pmap.contains(path)) {
              matched_param = false;
              break;
            }
          }
        }

        if (matched_flat) {
          const auto& flat_map = flat_locals_.at(flat_var);

          for (const auto& [path, fkind] : callee_this.fields) {
            slots.push_back({
                .expr = nullptr,
                .kind = fkind,
                .expected_type = {},
                .prep = prepared_ref{.target = place::var(flat_map.at(path)), .materialized_slot = {}},
                .value = {},
            });
          }
        } else if (matched_param) {
          const auto& pmap = param_fields_.at(exploded_param_var);

          for (const auto& [path, fkind] : callee_this.fields) {
            slots.push_back({
                .expr = nullptr,
                .kind = fkind,
                .expected_type = {},
                .prep = prepared_ref{.target = place::deref(pmap.at(path)), .materialized_slot = {}},
                .value = {},
            });
          }
        } else {
          if (signature_mismatch != nullptr) {
            *signature_mismatch = true;
          }

          markApproximate("__tbc_this_arg_mismatch");
          slots.push_back({
              .expr = receiver,
              .kind = callee_this.self_kind,
              .expected_type = {},
              .prep = std::nullopt,
              .value = {},
              .evaluate_first = !rhs_first,
          });
        }
      } else if (callee_this.has_self) {
        const auto* unwrapped = withoutNoOp(receiver);
        if (const auto* ref = llvm::dyn_cast_or_null<clang::DeclRefExpr>(unwrapped)) {
          if (const auto* variable = llvm::dyn_cast<clang::VarDecl>(ref->getDecl()); variable != nullptr && flat_locals_.contains(variable)) {
            if (signature_mismatch != nullptr) {
              *signature_mismatch = true;
            }

            markApproximate("__tbc_this_arg_mismatch");
          }
        }

        slots.push_back({
            .expr = receiver,
            .kind = callee_this.self_kind,
            .expected_type = {},
            .prep = std::nullopt,
            .value = {},
            .evaluate_first = !rhs_first,
        });
      }
    }

    auto eval_slot = [&](arg_slot& slot) -> bool {
      if (slot.prep) {
        return true;
      }

      if (slot.kind) {
        const auto prep = prepareReferenceArgument(slot.expr);
        if (!prep) {
          return false;
        }

        slot.prep = *prep;
        return true;
      }

      const auto value = evalAny(slot.expr);
      if (!value) {
        return false;
      }

      if (slot.discard) {
        // Materialize a copy of a dereferenced receiver so Tree Borrows checks borrow validity.
        if (value->isCopy() && value->source.isDeref()) {
          const auto copy_ty = value->copyType();
          const std::string check_type = copy_ty ? std::string(*copy_ty) : generalValueType(slot.expr->getType());
          const auto tmp = addLocal(check_type);

          emitAssign(var(tmp), check_type, *value);
        }

        return true;
      }

      const std::string tmp_type = !slot.expected_type.empty() ? slot.expected_type : (value->copyType() ? std::string(*value->copyType()) : generalValueType(slot.expr->getType()));

      if (value->isCopy()) {
        const auto tmp = addLocal(tmp_type);

        emitAssign(var(tmp), tmp_type, *value);
        slot.value = "(copy " + var(tmp) + ")";
      } else if (tmp_type == object_type && value->constant_text != "0") {
        markApproximate("__tbc_lossy_arg");
        slot.value = "(const 0)";
      } else {
        slot.value = value->format();
      }

      return true;
    };

    // Pass 1: evaluate C++17-sequenced-first operands (receiver for member calls, RHS for overloaded
    // assignments), then all remaining arguments, before emitting any borrows so
    // `bytes = bytes.subspan(...)` finishes reading before `&mut`.
    for (auto& slot : slots) {
      if (slot.evaluate_first && !eval_slot(slot)) {
        return std::nullopt;
      }
    }

    for (auto& slot : slots) {
      if (!slot.evaluate_first && !eval_slot(slot)) {
        return std::nullopt;
      }
    }

    // Pass 2: emit borrows for all reference arguments in lowered parameter order.
    std::string arguments;

    for (auto& slot : slots) {
      if (slot.discard) {
        continue;
      }

      if (slot.kind && slot.prep) {
        slot.value = finishReferenceArgument(*slot.prep, *slot.kind);
      }

      arguments += " " + slot.value;
    }

    return arguments;
  }

  std::optional<unsigned> lowering::callInto(const clang::CallExpr& call) {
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
    std::size_t first = 0;

    if (method != nullptr && method->isInstance()) {
      if (member != nullptr) {
        receiver = member->getImplicitObjectArgument();
      } else if (llvm::isa<clang::CXXOperatorCallExpr>(call) && call.getNumArgs() > 0) {
        receiver = call.getArg(0);
        first = 1;
      }
    } else if (method != nullptr && method->isStatic()) {
      // C++ still evaluates the object expression of `expr.staticMethod()` for side effects.
      if (const auto* mem_expr = llvm::dyn_cast<clang::MemberExpr>(call.getCallee()->IgnoreParenImpCasts())) {
        if (!evalAny(mem_expr->getBase())) {
          return std::nullopt;
        }
      }
    }

    const auto result = callee->getReturnType();
    const std::string type = result->isVoidType() ? "(int 8 unsigned)" : generalValueType(result);
    const bool shared_receiver = method != nullptr && method->getParent() != nullptr && sharedRecord(*method->getParent());
    const std::string receiver_kind = (method != nullptr && (method->isConst() || shared_receiver)) ? "shared" : "unique";
    const llvm::ArrayRef<const clang::Expr*> passed(call.getArgs() + first, call.getNumArgs() - first);
    const auto* chosen_member = member == nullptr ? nullptr : llvm::dyn_cast<clang::MemberExpr>(member->getCallee()->IgnoreParens());
    const bool dynamic_virtual = method != nullptr && method->isInstance() && method->isVirtual() && !method->hasAttr<clang::FinalAttr>() && !method->getParent()->hasAttr<clang::FinalAttr>() && (chosen_member == nullptr || !chosen_member->hasQualifier());

    const auto* op_call = llvm::dyn_cast<clang::CXXOperatorCallExpr>(&call);
    const bool rhs_first = op_call != nullptr && op_call->isAssignmentOp();

    bool signature_mismatch = false;
    auto arguments = callArguments(callee, receiver, receiver_kind, passed, &signature_mismatch, rhs_first);
    if (!arguments) {
      return std::nullopt;
    }

    if (dynamic_virtual) {
      return emitOpaqueCall("__tbc_virtual_call", type, *arguments);
    }

    if (signature_mismatch && !isBannedStdContainerCallee(*callee)) {
      return emitOpaqueCall("__tbc_record_arg_mismatch", type, *arguments);
    }

    const auto local = addLocal(type);

    emit("(assign " + var(local) + " (call " + calleeSymbol(*callee) + " " + type + *arguments + "))");
    return local;
  }

  std::optional<lowering::operand> lowering::callValue(const clang::CallExpr& call) {
    const auto local = callInto(call);
    if (!local) {
      return std::nullopt;
    }

    return copyLocal(*local);
  }

  bool lowering::leavesIndeterminate(const clang::CXXConstructExpr& construct) {
    const auto* constructor = construct.getConstructor();

    return constructor != nullptr && constructor->isDefaultConstructor() && constructor->isTrivial() && !construct.requiresZeroInitialization();
  }

  std::optional<unsigned> lowering::constructObject(const clang::CXXConstructExpr& construct) {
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

  std::optional<lowering::operand> lowering::conversion(const clang::CastExpr& cast) {
    const auto* source = cast.getSubExpr();

    switch (cast.getCastKind()) {
    case clang::CK_LValueToRValue: {
      if (const auto designated = trackedPlace(source)) {
        return copyPlace(*designated);
      }

      if (source->getType().isVolatileQualified()) {
        if (!evalAny(source)) {
          return std::nullopt;
        }

        return copyLocal(emitOpaqueCall("__tbc_volatile_read", generalValueType(cast.getType()), ""));
      }

      auto val = evalAny(source);
      if (!val) {
        return std::nullopt;
      }

      const std::string target_type = generalValueType(cast.getType());
      const auto val_type = val->copyType();
      if (val_type && *val_type == target_type) {
        return val;
      }

      if (val->isConst() && target_type == object_type) {
        return approximateZero("__tbc_opaque_load");
      }

      return copyLocal(emitOpaqueCall("__tbc_load", target_type, ""));
    }
    case clang::CK_NoOp:
      return evalAny(source);
    case clang::CK_NullToPointer:
    case clang::CK_NullToMemberPointer: {
      if (!evalAny(source)) {
        return std::nullopt;
      }

      return approximateZero("__tbc_null_ptr");
    }
    case clang::CK_UserDefinedConversion:
    case clang::CK_ConstructorConversion: {
      auto val = evalAny(source);
      if (!val) {
        return std::nullopt;
      }

      const std::string target_type = generalValueType(cast.getType());
      const auto val_type = val->copyType();
      if (val_type && *val_type == target_type) {
        return val;
      }

      if (target_type == object_type) {
        return approximateZero("__tbc_conv_object");
      }

      if (intType(cast.getType()) && intType(source->getType())) {
        return temporary(target_type, "(cast " + target_type + " " + val->format() + ")");
      }

      return copyLocal(emitOpaqueCall("__tbc_cast", target_type, ""));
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
      auto val = evalAny(source);
      if (!val) {
        return std::nullopt;
      }

      const bool virtual_base = (cast.getCastKind() == clang::CK_DerivedToBase || cast.getCastKind() == clang::CK_BaseToDerived) && llvm::any_of(cast.path(), [](const clang::CXXBaseSpecifier* spec) {
        return spec->isVirtual();
      });
      if (!virtual_base && generalValueType(cast.getType()) == object_type) {
        const auto val_type = val->copyType();
        if (val_type && *val_type == object_type) {
          return val;
        }

        return approximateZero("__tbc_opaque_cast");
      }

      return copyLocal(emitOpaqueCall("__tbc_cast", generalValueType(cast.getType()), ""));
    }
    case clang::CK_IntegralCast: {
      const auto target_int = intType(cast.getType());
      const auto source_int = intType(source->getType());
      if (target_int && source_int) {
        const auto value = evalAny(source);
        if (!value) {
          return std::nullopt;
        }

        return temporary(*target_int, "(cast " + *target_int + " " + value->format() + ")");
      }

      if (!evalAny(source)) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_cast", generalValueType(cast.getType()), ""));
    }
    case clang::CK_IntegralToBoolean: {
      const auto source_int = intType(source->getType());
      const auto target_int = intType(cast.getType());
      if (source_int && target_int) {
        const auto value = evalAny(source);
        if (!value) {
          return std::nullopt;
        }

        return temporary(*target_int, "(binop ne " + *source_int + " " + value->format() + " (const 0))");
      }

      if (!evalAny(source)) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_to_bool", generalValueType(cast.getType()), ""));
    }
    case clang::CK_FloatingCast: {
      auto val = evalAny(source);
      if (!val) {
        return std::nullopt;
      }

      if (floatType(cast.getType()) && floatType(source->getType())) {
        return val;
      }

      return copyLocal(emitOpaqueCall("__tbc_cast", generalValueType(cast.getType()), ""));
    }
    case clang::CK_IntegralToFloating: {
      const auto source_int = intType(source->getType());
      if (source_int && floatType(cast.getType())) {
        checkStrictFloat(cast.getFPFeaturesInEffect(context_.getLangOpts()));
        const auto value = evalAny(source);
        if (!value) {
          return std::nullopt;
        }

        const bool is_signed = source->getType().getNonReferenceType()->isSignedIntegerOrEnumerationType();
        const std::string op_name = is_signed ? "sitof" : "uitof";

        return temporary("(int 64 unsigned)", "(binop " + op_name + " " + *source_int + " " + value->format() + " (const 0))");
      }

      if (!evalAny(source)) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_cast", generalValueType(cast.getType()), ""));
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
          checkStrictFloat(cast.getFPFeaturesInEffect(context_.getLangOpts()));
          const auto value = evalAny(source);
          if (!value) {
            return std::nullopt;
          }

          const bool is_signed = dest_type->isSignedIntegerType();
          const std::string op_name = is_signed ? "ftosi" : "ftoui";
          const std::string mid_type = is_signed ? "(int 64 signed)" : "(int 64 unsigned)";
          auto mid = temporary(mid_type, "(binop " + op_name + " (int 64 unsigned) " + value->format() + " (const 0))");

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
            const auto too_hi = temporary("(int 1 unsigned)", "(binop lt " + mid_type + " (const " + std::to_string(max_val) + ") " + mid.format() + ")");

            terminate("(branch " + too_hi.format() + " " + std::to_string(clamp_hi) + " " + std::to_string(keep) + ")");
            startBlock(clamp_hi);
            emit("(assign " + var(result) + " (use (const " + std::to_string(max_val) + ")))");
            terminate("(goto " + std::to_string(done) + ")");
            startBlock(keep);
            emit("(assign " + var(result) + " (cast " + *target_int + " " + mid.format() + "))");
            terminate("(goto " + std::to_string(done) + ")");
            startBlock(done);
            return copyLocal(result);
          }

          const auto max_val = static_cast<std::int64_t>((std::uint64_t{1} << (bits - 1)) - 1);
          const std::int64_t min_val = -max_val - 1;
          const auto check_lo = newBlock();
          const auto clamp_lo = newBlock();
          const auto keep = newBlock();
          const auto too_hi = temporary("(int 1 unsigned)", "(binop lt " + mid_type + " (const " + std::to_string(max_val) + ") " + mid.format() + ")");

          terminate("(branch " + too_hi.format() + " " + std::to_string(clamp_hi) + " " + std::to_string(check_lo) + ")");
          startBlock(clamp_hi);
          emit("(assign " + var(result) + " (use (const " + std::to_string(max_val) + ")))");
          terminate("(goto " + std::to_string(done) + ")");
          startBlock(check_lo);
          const auto too_lo = temporary("(int 1 unsigned)", "(binop lt " + mid_type + " " + mid.format() + " (const " + std::to_string(min_val) + "))");

          terminate("(branch " + too_lo.format() + " " + std::to_string(clamp_lo) + " " + std::to_string(keep) + ")");
          startBlock(clamp_lo);
          emit("(assign " + var(result) + " (use (const " + std::to_string(min_val) + ")))");
          terminate("(goto " + std::to_string(done) + ")");
          startBlock(keep);
          emit("(assign " + var(result) + " (cast " + *target_int + " " + mid.format() + "))");
          terminate("(goto " + std::to_string(done) + ")");
          startBlock(done);
          return copyLocal(result);
        }
      }

      if (!evalAny(source)) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_cast", generalValueType(cast.getType()), ""));
    }
    case clang::CK_FloatingToBoolean: {
      if (floatType(source->getType()) && intType(cast.getType())) {
        checkStrictFloat(cast.getFPFeaturesInEffect(context_.getLangOpts()));
        const auto value = evalAny(source);
        if (!value) {
          return std::nullopt;
        }

        return temporary("(int 1 unsigned)", "(binop fne (int 64 unsigned) " + value->format() + " (const 0))");
      }

      if (!evalAny(source)) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_to_bool", generalValueType(cast.getType()), ""));
    }
    case clang::CK_ToVoid: {
      if (!evalAny(source)) {
        return std::nullopt;
      }

      return operand::constant("0");
    }
    default: {
      if (!evalAny(source)) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_cast", generalValueType(cast.getType()), ""));
    }
    }
  }

  std::optional<lowering::operand> lowering::binaryValue(const clang::BinaryOperator& binary) {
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
      if (!left) {
        return std::nullopt;
      }

      // C++ sequences the left operand of `<<` / `>>` before the right operand: snapshot its value
      // before lowering RHS so side effects on the right cannot alter the left value.
      if ((*op == "shl" || *op == "shr") && left->isCopy()) {
        const auto left_ty = left->copyType();
        const std::string snap_type = left_ty ? std::string(*left_ty) : *lhs_int;
        const auto snap = addLocal(snap_type);

        emitAssign(var(snap), snap_type, *left);
        left = copyLocal(snap);
      }

      auto right = evalAny(binary.getRHS());
      if (!right) {
        return std::nullopt;
      }

      const auto left_core = left->copyType();
      const auto right_core = right->copyType();
      if ((left_core && *left_core == object_type) || (right_core && *right_core == object_type)) {
        return copyLocal(emitOpaqueCall("__tbc_binop", *res_int, ""));
      }

      if ((left_core && *left_core != *op_type) || (!left_core && *lhs_int != *op_type)) {
        left = temporary(*op_type, "(cast " + *op_type + " " + left->format() + ")");
      }

      const std::string effective_rhs = right_core ? std::string(*right_core) : *rhs_int;

      if (*op == "shl" || *op == "shr") {
        guardShiftCount(*right, effective_rhs, *op_type);
      }

      if (effective_rhs != *op_type) {
        right = temporary(*op_type, "(cast " + *op_type + " " + right->format() + ")");
      }

      return temporary(*res_int, "(binop " + *op + " " + *op_type + " " + (swap ? right->format() + " " + left->format() : left->format() + " " + right->format()) + ")");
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
        checkStrictFloat(binary.getFPFeaturesInEffect(context_.getLangOpts()));
        auto left = evalAny(binary.getLHS());
        auto right = left ? evalAny(binary.getRHS()) : std::nullopt;
        if (!left || !right) {
          return std::nullopt;
        }

        const auto left_core = left->copyType();
        const auto right_core = right->copyType();
        if ((!left_core || *left_core == "(int 64 unsigned)") && (!right_core || *right_core == "(int 64 unsigned)")) {
          const std::string res_ty = comparison ? "(int 1 unsigned)" : "(int 64 unsigned)";

          return temporary(res_ty, "(binop " + *fop + " (int 64 unsigned) " + (fswap ? right->format() + " " + left->format() : left->format() + " " + right->format()) + ")");
        }
      }
    }

    // Non-integer binary operator (pointer arithmetic, spaceship, etc.).
    if (!evalAny(binary.getLHS()) || !evalAny(binary.getRHS())) {
      return std::nullopt;
    }

    return copyLocal(emitOpaqueCall("__tbc_binop", generalValueType(binary.getType()), ""));
  }

  std::optional<lowering::operand> lowering::unaryValue(const clang::UnaryOperator& unary) {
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

        return temporary(*type, "(binop sub " + *type + " (const 0) " + value->format() + ")");
      }

      if (floatType(unary.getType()) && floatType(source->getType())) {
        checkStrictFloat(unary.getFPFeaturesInEffect(context_.getLangOpts()));
        const auto value = evalAny(source);
        if (!value) {
          return std::nullopt;
        }

        return temporary("(int 64 unsigned)", "(binop bitxor (int 64 unsigned) " + value->format() + " (const 9223372036854775808))");
      }

      if (!evalAny(source)) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_neg", generalValueType(unary.getType()), ""));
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

        return temporary(*type, "(binop bitxor " + *type + " " + value->format() + " (const " + mask + "))");
      }

      if (!evalAny(source)) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_bitnot", generalValueType(unary.getType()), ""));
    }
    case clang::UO_LNot: {
      const auto src_type = intType(source->getType());
      const auto res_type = intType(unary.getType());
      if (src_type && res_type) {
        const auto value = evalAny(source);
        if (!value) {
          return std::nullopt;
        }

        return temporary(*res_type, "(binop eq " + *src_type + " " + value->format() + " (const 0))");
      }

      if (!evalAny(source)) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_lnot", generalValueType(unary.getType()), ""));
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
        return copyPlace(*target);
      }

      if (!evalAny(source)) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_incdec", generalValueType(unary.getType()), ""));
    }
    case clang::UO_AddrOf: {
      if (!evalAny(source)) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_addrof", std::string(object_type), ""));
    }
    case clang::UO_Deref: {
      if (const auto designated = trackedPlace(&unary)) {
        return copyPlace(*designated);
      }

      if (!evalAny(source)) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_deref", generalValueType(unary.getType()), ""));
    }
    default: {
      if (!evalAny(source)) {
        return std::nullopt;
      }

      return copyLocal(emitOpaqueCall("__tbc_unary", generalValueType(unary.getType()), ""));
    }
    }
  }

  std::optional<lowering::operand> lowering::assignValue(const clang::BinaryOperator& binary) {
    const auto target = trackedPlace(binary.getLHS());

    // Tracked integer pointer reassignment.
    if (target && binary.getLHS()->getType()->isPointerType()) {
      const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(withoutNoOp(binary.getLHS()));
      const auto* variable = reference == nullptr ? nullptr : llvm::dyn_cast<clang::VarDecl>(reference->getDecl());
      if (variable != nullptr && !opaque_pointers_.contains(variable) && target->isVar()) {
        const auto kind = refKind(binary.getLHS()->getType());
        if (kind && tryPointerValue(target->local.index, *kind, binary.getRHS())) {
          return copyPlace(*target);
        }
      }
    }

    if (target) {
      const auto value = evalAny(binary.getRHS());
      if (!value) {
        return std::nullopt;
      }

      emitAssign(target->format(), generalValueType(binary.getLHS()->getType()), *value);
      return copyPlace(*target);
    }

    // Assignment to non-tracked place (member, array element, global, deref).
    // C++17+ sequences RHS before LHS for assignment.
    if (!evalAny(binary.getRHS()) || !evalAny(binary.getLHS())) {
      return std::nullopt;
    }

    return copyLocal(emitOpaqueCall("__tbc_store", generalValueType(binary.getType()), ""));
  }

  std::optional<lowering::operand> lowering::compoundAssignValue(const clang::CompoundAssignOperator& compound) {
    bool swap = false;
    const auto op = binaryOp(clang::BinaryOperator::getOpForCompoundAssignment(compound.getOpcode()), swap);
    const auto target = trackedPlace(compound.getLHS());
    const auto computed = intType(compound.getComputationResultType());
    const auto stored = intType(compound.getLHS()->getType());
    const auto rhs_int = intType(compound.getRHS()->getType());

    if (op && target && computed && stored && rhs_int) {
      // C++23 sequences the RHS before reading the LHS destination.
      auto right = evalAny(compound.getRHS());
      if (!right) {
        return std::nullopt;
      }

      const auto right_core = right->copyType();
      if (right_core && *right_core == object_type) {
        return copyLocal(emitOpaqueCall("__tbc_compound_assign", *stored, ""));
      }

      const auto target_str = target->format();
      const auto left = temporary(*computed, "(cast " + *computed + " (copy " + target_str + "))");
      const std::string effective_rhs = right_core ? std::string(*right_core) : *rhs_int;

      if (*op == "shl" || *op == "shr") {
        guardShiftCount(*right, effective_rhs, *computed);
      }

      if (effective_rhs != *computed) {
        right = temporary(*computed, "(cast " + *computed + " " + right->format() + ")");
      }

      const auto result = temporary(*computed, "(binop " + *op + " " + *computed + " " + left.format() + " " + right->format() + ")");

      emit("(assign " + target_str + " " + convert(result, *computed, compound.getLHS()->getType()) + ")");
      return copyPlace(*target);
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
        checkStrictFloat(compound.getFPFeaturesInEffect(context_.getLangOpts()));
        const auto right = evalAny(compound.getRHS());
        if (!right) {
          return std::nullopt;
        }

        const auto target_str = target->format();

        emit("(assign " + target_str + " (binop " + *fop + " (int 64 unsigned) (copy " + target_str + ") " + right->format() + "))");
        return copyPlace(*target);
      }
    }

    if (!evalAny(compound.getRHS()) || !evalAny(compound.getLHS())) {
      return std::nullopt;
    }

    return copyLocal(emitOpaqueCall("__tbc_compound_assign", generalValueType(compound.getType()), ""));
  }

  // `condition ? yes : no` into a temporary; a missing branch is `true` or `false` of `&&`/`||`.
  std::optional<lowering::operand> lowering::choice(const clang::Expr* condition, const clang::Expr* yes, const clang::Expr* no, clang::QualType type) { // NOLINT(bugprone-easily-swappable-parameters)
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
    return copyLocal(local);
  }

  bool lowering::branch(const clang::Expr* condition, std::size_t yes, std::size_t no) {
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

    if (value->isConst()) {
      terminate("(goto " + std::to_string(value->constant_text == "0" ? no : yes) + ")");
      return true;
    }

    terminate("(branch " + value->format() + " " + std::to_string(yes) + " " + std::to_string(no) + ")");
    return true;
  }

  std::string lowering::convert(const operand& value, const std::string& from, clang::QualType to) const {
    if (to->isBooleanType()) {
      return "(binop ne " + from + " " + value.format() + " (const 0))";
    }

    return "(cast " + intType(to).value_or("(int 64 signed)") + " " + value.format() + ")";
  }
}
