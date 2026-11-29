#include "safety_checks.hpp"

#include "view_type.hpp"

#include <clang/AST/Attr.h>
#include <clang/AST/DeclCXX.h>
#include <clang/AST/Expr.h>
#include <clang/AST/ExprCXX.h>
#include <clang/AST/ParentMapContext.h>
#include <clang/AST/RecursiveASTVisitor.h>
#include <clang/AST/StmtCXX.h>
#include <clang/Basic/Diagnostic.h>
#include <llvm/ADT/StringSwitch.h>

#include <optional>
#include <set>
#include <string>

namespace tbc_lint {
  namespace {
    bool unsafeRegion(const clang::AttributedStmt& statement) {
      for (const auto* attribute : statement.getAttrs()) {
        if (const auto* annotation = llvm::dyn_cast<clang::AnnotateAttr>(attribute); annotation != nullptr && annotation->getAnnotation() == "tbc::unsafe") {
          return true;
        }
      }

      return false;
    }

    // The C functions over raw memory and C strings (U2).
    bool rawMemoryFunction(llvm::StringRef name) {
      return llvm::StringSwitch<bool>(name)
          .Cases({"malloc", "calloc", "realloc", "free", "aligned_alloc", "posix_memalign"}, true)
          .Cases({"memcpy", "memmove", "memset", "memcmp", "memchr", "bzero", "bcopy"}, true)
          .Cases({"strcpy", "strncpy", "strcat", "strncat", "strlen", "strcmp", "strncmp"}, true)
          .Default(false);
    }

    bool jumpFunction(llvm::StringRef name) {
      return llvm::StringSwitch<bool>(name).Cases({"setjmp", "_setjmp", "sigsetjmp", "longjmp", "_longjmp", "siglongjmp"}, true).Default(false);
    }

    // A type with bit patterns that are not its values, which a bit_cast to it may produce (U3).
    bool hasInvalidValues(clang::QualType type) {
      type = type.getCanonicalType();
      if (type->isBooleanType() || type->isEnumeralType() || type->isPointerType() || type->isMemberPointerType() || type->isReferenceType()) {
        return true;
      }

      if (const auto* array = type->getAsArrayTypeUnsafe()) {
        return hasInvalidValues(array->getElementType());
      }

      if (const auto* record = type->getAsCXXRecordDecl(); record != nullptr && record->hasDefinition()) {
        for (const auto* field : record->fields()) {
          if (hasInvalidValues(field->getType())) {
            return true;
          }
        }

        for (const auto& base : record->bases()) {
          if (hasInvalidValues(base.getType())) {
            return true;
          }
        }
      }

      return false;
    }

    // Whether every value of an enumeration's underlying type is one of its values.
    bool takesEveryValue(clang::QualType type) {
      const auto* enumeration = llvm::dyn_cast_or_null<clang::EnumDecl>(type->getAsTagDecl());

      return enumeration == nullptr || enumeration->isFixed();
    }

    std::optional<llvm::APSInt> constantOf(const clang::Expr* expression, const clang::ASTContext& context) {
      if (expression == nullptr || expression->isValueDependent()) {
        return std::nullopt;
      }

      return expression->getIntegerConstantExpr(context);
    }

    const clang::VarDecl* variableOf(const clang::Expr* expression) {
      const auto* reference = llvm::dyn_cast_or_null<clang::DeclRefExpr>(expression == nullptr ? nullptr : expression->IgnoreParenImpCasts());

      return reference == nullptr ? nullptr : llvm::dyn_cast<clang::VarDecl>(reference->getDecl());
    }

    // `variable` compared with a constant: the operator with the variable on the left, and the constant.
    std::optional<std::pair<clang::BinaryOperatorKind, llvm::APSInt>> comparison(const clang::Expr* condition, const clang::VarDecl& variable, const clang::ASTContext& context) {
      const auto* binary = llvm::dyn_cast_or_null<clang::BinaryOperator>(condition == nullptr ? nullptr : condition->IgnoreParenImpCasts());
      if (binary == nullptr || !binary->isComparisonOp()) {
        return std::nullopt;
      }

      if (variableOf(binary->getLHS()) == &variable) {
        if (const auto value = constantOf(binary->getRHS(), context)) {
          return std::pair{binary->getOpcode(), *value};
        }
      }

      if (variableOf(binary->getRHS()) == &variable) {
        if (const auto value = constantOf(binary->getLHS(), context)) {
          return std::pair{clang::BinaryOperator::reverseComparisonOp(binary->getOpcode()), *value};
        }
      }

      return std::nullopt;
    }

    // Whether `condition` holding proves `variable` is not -1.
    bool provesNotMinusOne(const clang::Expr* condition, const clang::VarDecl& variable, const clang::ASTContext& context) {
      if (const auto* binary = llvm::dyn_cast_or_null<clang::BinaryOperator>(condition == nullptr ? nullptr : condition->IgnoreParenImpCasts()); binary != nullptr && binary->getOpcode() == clang::BO_LAnd) {
        return provesNotMinusOne(binary->getLHS(), variable, context) || provesNotMinusOne(binary->getRHS(), variable, context);
      }

      const auto compared = comparison(condition, variable, context);
      if (!compared) {
        return false;
      }

      const auto value = compared->second.getExtValue();

      switch (compared->first) {
      case clang::BO_NE:
        return value == -1;
      case clang::BO_EQ:
        return value != -1;
      case clang::BO_GT:
        return value >= -1;
      case clang::BO_GE:
        return value >= 0;
      case clang::BO_LT:
        return value <= -1;
      case clang::BO_LE:
        return value <= -2;
      default:
        return false;
      }
    }

    // Whether `condition` failing proves `variable` is not -1.
    bool refutesMinusOne(const clang::Expr* condition, const clang::VarDecl& variable, const clang::ASTContext& context) {
      if (const auto* binary = llvm::dyn_cast_or_null<clang::BinaryOperator>(condition == nullptr ? nullptr : condition->IgnoreParenImpCasts()); binary != nullptr && binary->getOpcode() == clang::BO_LOr) {
        return refutesMinusOne(binary->getLHS(), variable, context) || refutesMinusOne(binary->getRHS(), variable, context);
      }

      const auto compared = comparison(condition, variable, context);
      if (!compared) {
        return false;
      }

      const auto value = compared->second.getExtValue();

      switch (compared->first) {
      case clang::BO_EQ:
        return value == -1;
      case clang::BO_LT:
        return value <= 0;
      case clang::BO_LE:
        return value <= -1;
      default:
        return false;
      }
    }

    bool alwaysExits(const clang::Stmt* statement) {
      if (statement == nullptr) {
        return false;
      }

      if (llvm::isa<clang::ReturnStmt>(statement) || llvm::isa<clang::BreakStmt>(statement) || llvm::isa<clang::ContinueStmt>(statement) || llvm::isa<clang::CXXThrowExpr>(statement)) {
        return true;
      }

      if (const auto* compound = llvm::dyn_cast<clang::CompoundStmt>(statement)) {
        return !compound->body_empty() && alwaysExits(compound->body_back());
      }

      return false;
    }

    // Send and Sync, inferred over a type's instantiated layout (docs/rust-parity.md, "Send and
    // Sync"). A lambda's closure is a class whose fields are its captures.
    class auto_traits {
    public:
      explicit auto_traits(const clang::ASTContext& context)
          : context_(context) {}

      bool send(clang::QualType type) {
        return holds(type, true);
      }

      bool sync(clang::QualType type) {
        return holds(type, false);
      }

      // Whether a value of the type borrows nothing, as Rust's `'static` asks: no reference or
      // pointer of its own. A class that is unsafe inside holds raw pointers, which carry no borrow.
      bool ownsOnly(clang::QualType type) {
        type = type.getCanonicalType();
        if (type->isReferenceType() || type->isPointerType()) {
          return type->getPointeeType()->isFunctionType();
        }

        if (const auto* array = context_.getAsArrayType(type)) {
          return ownsOnly(array->getElementType());
        }

        const auto* record = type->getAsCXXRecordDecl();
        if (record == nullptr || !record->hasDefinition() || unsafeInside(*record) || !visiting_.insert({record, 2}).second) {
          return true;
        }

        bool owns = true;

        for (const auto* field : record->fields()) {
          owns = owns && ownsOnly(field->getType());
        }

        for (const auto& base : record->bases()) {
          owns = owns && ownsOnly(base.getType());
        }

        visiting_.erase({record, 2});
        return owns;
      }

    private:
      static bool unsafeInside(const clang::CXXRecordDecl& record) {
        return annotated(record, "tbc::send") || annotated(record, "tbc::sync") || annotated(record, "tbc::not_send") || annotated(record, "tbc::not_sync") || sharedRecord(record) || ownerRecord(record);
      }

      bool holds(clang::QualType type, bool send) {
        type = type.getCanonicalType();
        if (type->isReferenceType() || type->isPointerType()) {
          const auto pointee = type->getPointeeType();
          if (pointee->isFunctionType()) {
            return true;
          }

          // `&T` is Send when T is Sync, `&mut T` when T is Send; either is Sync when T is.
          return holds(pointee, send && !pointee.isConstQualified());
        }

        if (type->isArithmeticType() || type->isEnumeralType() || type->isNullPtrType()) {
          return true;
        }

        if (const auto* array = context_.getAsArrayType(type)) {
          return holds(array->getElementType(), send);
        }

        const auto* record = type->getAsCXXRecordDecl();
        if (record == nullptr || !record->hasDefinition()) {
          return false;
        }

        if (annotated(*record, send ? "tbc::not_send" : "tbc::not_sync")) {
          return false;
        }

        if (annotated(*record, send ? "tbc::send" : "tbc::sync") || isSynchronizationType(type)) {
          return true;
        }

        // A standard type is neither until it is migrated; a class unsafe inside is neither unless
        // it declares them, as a raw pointer makes a Rust type neither.
        if (record->isInStdNamespace() || sharedRecord(*record) || ownerRecord(*record)) {
          return false;
        }

        if (!visiting_.insert({record, send ? 1 : 0}).second) {
          return true;
        }

        bool holds_all = true;

        for (const auto* field : record->fields()) {
          holds_all = holds_all && holds(field->getType(), send);
        }

        for (const auto& base : record->bases()) {
          holds_all = holds_all && holds(base.getType(), send);
        }

        visiting_.erase({record, send ? 1 : 0});
        return holds_all;
      }

      const clang::ASTContext& context_;
      std::set<std::pair<const clang::CXXRecordDecl*, int>> visiting_;
    };

    // Every use of the variable in the function reads its value: nothing assigns it, takes its address
    // or binds a reference to it.
    class only_read final : public clang::RecursiveASTVisitor<only_read> {
    public:
      only_read(const clang::VarDecl& variable, clang::ASTContext& context)
          : variable_(variable),
            context_(context) {}

      bool VisitDeclRefExpr(clang::DeclRefExpr* reference) {
        if (reference->getDecl() != &variable_) {
          return true;
        }

        const auto parents = context_.getParents(*reference);
        const auto* cast = parents.empty() ? nullptr : parents[0].get<clang::ImplicitCastExpr>();
        if (cast == nullptr || cast->getCastKind() != clang::CK_LValueToRValue) {
          read_only_ = false;
        }

        return true;
      }

      [[nodiscard]] bool readOnly() const {
        return read_only_;
      }

    private:
      const clang::VarDecl& variable_;
      clang::ASTContext& context_;
      bool read_only_ = true;
    };

    class safety_visitor final : public clang::RecursiveASTVisitor<safety_visitor> {
    public:
      safety_visitor(clang::ASTContext& context, bool errors, const clang::FunctionDecl& function)
          : context_(context),
            function_(function),
            severity_(errors ? clang::DiagnosticsEngine::Error : clang::DiagnosticsEngine::Warning) {}

      bool shouldVisitTemplateInstantiations() const {
        return true;
      }

      bool TraverseAttributedStmt(clang::AttributedStmt* statement) {
        if (unsafeRegion(*statement)) {
          ++depth_;

          const bool traversed = RecursiveASTVisitor::TraverseAttributedStmt(statement);

          --depth_;
          return traversed;
        }

        for (const auto* attribute : statement->getAttrs()) {
          if (llvm::isa<clang::CXXAssumeAttr>(attribute)) {
            report(statement->getBeginLoc(), "[[assume]]");
          }
        }

        return RecursiveASTVisitor::TraverseAttributedStmt(statement);
      }

      // A range-for's iterators and their arithmetic are the language's own, bounded by the range.
      bool TraverseCXXForRangeStmt(clang::CXXForRangeStmt* loop) {
        return (loop->getInit() == nullptr || TraverseStmt(loop->getInit())) && TraverseStmt(loop->getRangeInit()) && TraverseStmt(loop->getBody());
      }

      bool VisitCXXNewExpr(clang::CXXNewExpr* expression) {
        report(expression->getBeginLoc(), expression->getNumPlacementArgs() > 0 ? "placement new" : "new");
        return true;
      }

      bool VisitCXXDeleteExpr(clang::CXXDeleteExpr* expression) {
        report(expression->getBeginLoc(), "delete");
        return true;
      }

      bool VisitVarDecl(clang::VarDecl* variable) {
        if (variable->getType()->isVariableArrayType()) {
          report(variable->getLocation(), "a variable-length array");
        }

        return true;
      }

      bool VisitCallExpr(clang::CallExpr* call) {
        if (const auto* member = llvm::dyn_cast<clang::CXXMemberCallExpr>(call); member != nullptr && llvm::isa_and_nonnull<clang::CXXDestructorDecl>(member->getMethodDecl())) {
          report(call->getBeginLoc(), "an explicit destructor call");
          return true;
        }

        const auto* callee = call->getDirectCallee();
        if (callee == nullptr) {
          return true;
        }

        checkThreadArguments(*call, *callee);

        const auto name = callee->getIdentifier() != nullptr ? callee->getName() : llvm::StringRef();
        const bool standard = callee->isInStdNamespace();
        const bool global = callee->getDeclContext()->getRedeclContext()->isTranslationUnit();
        const auto what = [&](llvm::StringRef kind) {
          return (kind + " " + name).str();
        };

        if ((name == "alloca" || name == "__builtin_alloca") && !standard) {
          report(call->getBeginLoc(), "alloca");
        } else if (rawMemoryFunction(name) && (standard || global || callee->isExternC())) {
          report(call->getBeginLoc(), what("a call to"));
        } else if (jumpFunction(name) && (global || callee->isExternC())) {
          report(call->getBeginLoc(), what("a call to"));
        } else if (name == "__builtin_unreachable" || name == "__builtin_assume" || (standard && name == "unreachable")) {
          report(call->getBeginLoc(), what("a call to"));
        } else if (standard && name == "launder") {
          report(call->getBeginLoc(), "std::launder");
        } else if (standard && name == "bit_cast" && hasInvalidValues(call->getType())) {
          report(call->getBeginLoc(), "a bit_cast to a type with invalid values");
        } else if (annotated(*callee, "tbc::unchecked")) {
          report(call->getBeginLoc(), what("a call to the unchecked function"));
        } else if (callee->isExternC()) {
          report(call->getBeginLoc(), what("a call to the C function"));
        } else if (callee->isVariadic()) {
          report(call->getBeginLoc(), what("a call to the C variadic function"));
        }

        return true;
      }

      bool VisitCXXReinterpretCastExpr(clang::CXXReinterpretCastExpr* cast) {
        report(cast->getBeginLoc(), "reinterpret_cast");
        return true;
      }

      bool VisitCXXStaticCastExpr(clang::CXXStaticCastExpr* cast) {
        checkCast(*cast, false);
        return true;
      }

      bool VisitCStyleCastExpr(clang::CStyleCastExpr* cast) {
        checkCast(*cast, true);
        return true;
      }

      bool VisitCXXFunctionalCastExpr(clang::CXXFunctionalCastExpr* cast) {
        checkCast(*cast, true);
        return true;
      }

      bool VisitMemberExpr(clang::MemberExpr* member) {
        const auto* field = llvm::dyn_cast<clang::FieldDecl>(member->getMemberDecl());
        if (field != nullptr && field->getParent()->isUnion()) {
          report(member->getMemberLoc(), "an access to a union member");
        }

        return true;
      }

      bool VisitBinaryOperator(clang::BinaryOperator* binary) {
        const auto opcode = binary->getOpcode();
        const bool pointers = binary->getLHS()->getType()->isPointerType() || binary->getRHS()->getType()->isPointerType();

        if ((opcode == clang::BO_Add || opcode == clang::BO_Sub || opcode == clang::BO_AddAssign || opcode == clang::BO_SubAssign) && pointers) {
          report(binary->getOperatorLoc(), "pointer arithmetic");
        }

        if (opcode == clang::BO_Div || opcode == clang::BO_Rem) {
          if (binary->getType()->isSignedIntegerType()) {
            checkDivision(*binary->getRHS(), *binary);
          }
        } else if (const auto* compound = llvm::dyn_cast<clang::CompoundAssignOperator>(binary); compound != nullptr && (opcode == clang::BO_DivAssign || opcode == clang::BO_RemAssign)) {
          if (compound->getComputationResultType()->isSignedIntegerType()) {
            checkDivision(*binary->getRHS(), *binary);
          }
        }

        return true;
      }

      bool VisitUnaryOperator(clang::UnaryOperator* unary) {
        if (unary->isIncrementDecrementOp() && unary->getSubExpr()->getType()->isPointerType()) {
          report(unary->getOperatorLoc(), "pointer arithmetic");
        }

        return true;
      }

      bool VisitArraySubscriptExpr(clang::ArraySubscriptExpr* subscript) {
        report(subscript->getBeginLoc(), "indexing through a pointer or a C array");
        return true;
      }

      bool VisitGCCAsmStmt(clang::GCCAsmStmt* statement) {
        report(statement->getBeginLoc(), "inline assembly");
        return true;
      }

      bool VisitMSAsmStmt(clang::MSAsmStmt* statement) {
        report(statement->getBeginLoc(), "inline assembly");
        return true;
      }

      bool VisitCoroutineBodyStmt(clang::CoroutineBodyStmt* statement) {
        report(statement->getBeginLoc(), "a coroutine");
        return true;
      }

      void enterUnsafe() {
        ++depth_;
      }

      // A function's own rules, which its body does not decide.
      void checkFunction() {
        if (function_.isVariadic() && function_.doesThisDeclarationHaveABody()) {
          report(function_.getLocation(), "the definition of a C variadic function");
        }

        const auto* prototype = function_.getType()->getAs<clang::FunctionProtoType>();
        if (function_.isExternC() && function_.doesThisDeclarationHaveABody() && (prototype == nullptr || !prototype->isNothrow())) {
          auto& diagnostics = context_.getDiagnostics();
          const auto id = diagnostics.getCustomDiagID(severity_, "C code calls this function, and unwinding into a C frame is undefined; declare it noexcept [tbc-unwind-boundary]");

          diagnostics.Report(function_.getLocation(), id);
        }
      }

    private:
      void report(clang::SourceLocation location, llvm::StringRef what) {
        if (depth_ > 0) {
          return;
        }

        auto& diagnostics = context_.getDiagnostics();
        const auto id = diagnostics.getCustomDiagID(severity_, "%0 is an unsafe operation; put it in a [[tbc::unsafe(\"...\")]] region that states why it holds [tbc-unsafe-operation]");

        diagnostics.Report(location, id) << what;
      }

      // An argument that runs on or moves to another thread is Send, and one that may outlive the
      // caller borrows nothing. These are rules of types, not unsafe operations: an unsafe region
      // does not lift them, as `unsafe` does not lift Rust's `F: Send + 'static`.
      void checkThreadArguments(const clang::CallExpr& call, const clang::FunctionDecl& callee) {
        const auto offset = llvm::isa<clang::CXXOperatorCallExpr>(call) && llvm::isa<clang::CXXMethodDecl>(callee) ? 1U : 0U;

        for (unsigned index = 0; index < callee.getNumParams() && index + offset < call.getNumArgs(); ++index) {
          const auto* parameter = callee.getParamDecl(index);
          const bool spawns = annotated(*parameter, "tbc::spawns");
          if (!spawns && !annotated(*parameter, "tbc::sends")) {
            continue;
          }

          const auto* argument = call.getArg(index + offset);
          const auto type = argument->getType();
          auto& diagnostics = context_.getDiagnostics();

          if (spawns && !traits_.ownsOnly(type)) {
            const auto id = diagnostics.getCustomDiagID(severity_, "this task runs on another thread and may outlive the caller, but it borrows what it does not own; capture copies or owners instead [tbc-escaping-capture]");

            diagnostics.Report(argument->getBeginLoc(), id);
          } else if (!traits_.send(type)) {
            const auto id = diagnostics.getCustomDiagID(severity_, "this argument moves to another thread, but %0 is not Send [tbc-not-send]");

            diagnostics.Report(argument->getBeginLoc(), id) << type;
          }
        }
      }

      void checkCast(const clang::ExplicitCastExpr& cast, bool c_style) {
        const auto kind = cast.getCastKind();
        const auto* source = cast.getSubExpr();
        const auto written = cast.getTypeAsWritten();

        if (c_style && removesConst(source->getType(), written)) {
          auto& diagnostics = context_.getDiagnostics();
          const auto id = diagnostics.getCustomDiagID(severity_, "this cast removes const, as const_cast does, and breaks shared immutability [tbc-const-cast]");

          if (depth_ == 0) {
            diagnostics.Report(cast.getBeginLoc(), id);
          }

          return;
        }

        if (kind == clang::CK_BaseToDerived || kind == clang::CK_BaseToDerivedMemberPointer) {
          report(cast.getBeginLoc(), "a cast down a class hierarchy");
        } else if (kind == clang::CK_BitCast && source->getType()->isPointerType() && source->getType()->getPointeeType()->isVoidType()) {
          report(cast.getBeginLoc(), "a cast from void*");
        } else if (c_style && (kind == clang::CK_BitCast || kind == clang::CK_LValueBitCast || kind == clang::CK_IntegralToPointer || kind == clang::CK_ReinterpretMemberPointer)) {
          report(cast.getBeginLoc(), "a cast that reinterprets, as reinterpret_cast does");
        } else if (written->isEnumeralType() && !takesEveryValue(written) && source->getType()->isIntegerType() && !source->getType()->isEnumeralType()) {
          report(cast.getBeginLoc(), "an integer converted to an enumeration without a fixed underlying type");
        }
      }

      static bool removesConst(clang::QualType source, clang::QualType written) {
        if (written->isReferenceType()) {
          return source.isConstQualified() && !written->getPointeeType().isConstQualified();
        }

        if (written->isPointerType() && source->isPointerType()) {
          return source->getPointeeType().isConstQualified() && !written->getPointeeType().isConstQualified();
        }

        return false;
      }

      // A signed `/` or `%` whose divisor may be -1 divides the minimum into an overflow no flag traps.
      void checkDivision(const clang::Expr& divisor, const clang::BinaryOperator& operation) {
        if (const auto value = constantOf(&divisor, context_)) {
          if (*value != -1) {
            return;
          }
        } else if (const auto* variable = variableOf(&divisor); variable != nullptr && guarded(*variable, operation)) {
          return;
        } else if (const auto* inner = divisor.IgnoreParenImpCasts(); inner->getType()->isUnsignedIntegerType()) {
          // An unsigned divisor promoted to a signed type is not negative.
          return;
        }

        if (depth_ > 0) {
          return;
        }

        auto& diagnostics = context_.getDiagnostics();
        const auto id = diagnostics.getCustomDiagID(severity_, "the divisor may be -1, which overflows dividing the minimum; guard against -1 or divide by a constant [tbc-division-overflow]");

        diagnostics.Report(operation.getOperatorLoc(), id);
      }

      // Whether an enclosing condition, or an earlier early exit of an enclosing block, proves the
      // variable is not -1 where `use` reads it. The variable must only be read in the function.
      bool guarded(const clang::VarDecl& variable, const clang::Stmt& use) {
        only_read reads(variable, context_);

        reads.TraverseStmt(function_.getBody());
        if (!reads.readOnly()) {
          return false;
        }

        clang::DynTypedNode node = clang::DynTypedNode::create(use);

        while (true) {
          const auto parents = context_.getParents(node);
          if (parents.empty()) {
            return false;
          }

          const auto& parent = parents[0];
          const auto* child = node.get<clang::Stmt>();

          if (const auto* choice = parent.get<clang::IfStmt>()) {
            if (child == choice->getThen() && provesNotMinusOne(choice->getCond(), variable, context_)) {
              return true;
            }

            if (child == choice->getElse() && refutesMinusOne(choice->getCond(), variable, context_)) {
              return true;
            }
          } else if (const auto* conditional = parent.get<clang::ConditionalOperator>()) {
            if (child == conditional->getTrueExpr() && provesNotMinusOne(conditional->getCond(), variable, context_)) {
              return true;
            }

            if (child == conditional->getFalseExpr() && refutesMinusOne(conditional->getCond(), variable, context_)) {
              return true;
            }
          } else if (const auto* binary = parent.get<clang::BinaryOperator>(); binary != nullptr && binary->getOpcode() == clang::BO_LAnd && child == binary->getRHS()) {
            if (provesNotMinusOne(binary->getLHS(), variable, context_)) {
              return true;
            }
          } else if (const auto* block = parent.get<clang::CompoundStmt>()) {
            for (const auto* statement : block->body()) {
              if (statement == child) {
                break;
              }

              const auto* exit = llvm::dyn_cast<clang::IfStmt>(statement);
              if (exit != nullptr && exit->getElse() == nullptr && alwaysExits(exit->getThen()) && refutesMinusOne(exit->getCond(), variable, context_)) {
                return true;
              }
            }
          } else if (parent.get<clang::FunctionDecl>() != nullptr || parent.get<clang::LambdaExpr>() != nullptr) {
            return false;
          }

          node = parent;
        }
      }

      clang::ASTContext& context_;
      const clang::FunctionDecl& function_;
      clang::DiagnosticsEngine::Level severity_;
      auto_traits traits_{context_};
      int depth_ = 0;
    };
  }

  void checkSafety(const clang::FunctionDecl& function, clang::ASTContext& context, bool errors) {
    const auto* definition = function.getDefinition();
    if (definition == nullptr || definition->getBody() == nullptr) {
      return;
    }

    safety_visitor visitor(context, errors, *definition);

    visitor.checkFunction();
    if (annotated(*definition, "tbc::unsafe")) {
      visitor.enterUnsafe();
    }

    visitor.TraverseDecl(const_cast<clang::FunctionDecl*>(definition)); // NOLINT(cppcoreguidelines-pro-type-const-cast): RecursiveASTVisitor takes mutable nodes it does not change
  }

  bool inUnsafeRegion(const clang::Stmt& statement, clang::ASTContext& context) {
    auto node = clang::DynTypedNode::create(statement);

    while (true) {
      const auto parents = context.getParents(node);
      if (parents.empty()) {
        return false;
      }

      node = parents[0];
      if (const auto* attributed = node.get<clang::AttributedStmt>(); attributed != nullptr && unsafeRegion(*attributed)) {
        return true;
      }

      if (const auto* function = node.get<clang::FunctionDecl>()) {
        return annotated(*function, "tbc::unsafe");
      }
    }
  }
}
