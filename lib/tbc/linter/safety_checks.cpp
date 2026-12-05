module;
#include <clang/AST/ASTContext.h>
#include <clang/AST/Attr.h>
#include <clang/AST/Decl.h>
#include <clang/AST/DeclCXX.h>
#include <clang/AST/DeclTemplate.h>
#include <clang/AST/Expr.h>
#include <clang/AST/ExprCXX.h>
#include <clang/AST/ParentMapContext.h>
#include <clang/AST/RecursiveASTVisitor.h>
#include <clang/AST/Stmt.h>
#include <clang/AST/StmtCXX.h>
#include <clang/AST/Type.h>
#include <clang/Basic/Diagnostic.h>
#include <clang/Basic/SourceManager.h>
#include <llvm/ADT/DenseMap.h>
#include <llvm/ADT/DenseSet.h>
#include <llvm/ADT/STLExtras.h>
#include <llvm/ADT/SmallPtrSet.h>
#include <llvm/ADT/StringSwitch.h>

#include <cstdint>
#include <optional>
#include <set>
#include <string>

module telar.tbc.linter;

import :view_type;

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

    // The variable an expression reads, through conversions that keep its value: a promotion or a
    // widening to a signed type. A conversion to unsigned, which turns -1 into the maximum, is none.
    const clang::VarDecl* variableOf(const clang::Expr* expression) {
      while (expression != nullptr) {
        expression = expression->IgnoreParens();
        const auto* cast = llvm::dyn_cast<clang::ImplicitCastExpr>(expression);
        if (cast == nullptr) {
          break;
        }

        const auto from = cast->getSubExpr()->getType();
        const auto to = cast->getType();
        const bool keeps = cast->getCastKind() == clang::CK_LValueToRValue || cast->getCastKind() == clang::CK_NoOp ||
                           (cast->getCastKind() == clang::CK_IntegralCast && to->isSignedIntegerType() && from->isIntegerType() && !from->isBooleanType());
        if (!keeps) {
          return nullptr;
        }

        expression = cast->getSubExpr();
      }

      const auto* reference = llvm::dyn_cast_or_null<clang::DeclRefExpr>(expression);

      return reference == nullptr ? nullptr : llvm::dyn_cast<clang::VarDecl>(reference->getDecl());
    }

    // `variable` compared with a constant: the operator with the variable on the left, and the constant.
    std::optional<std::pair<clang::BinaryOperatorKind, llvm::APSInt>> comparison(const clang::Expr* condition, const clang::VarDecl& variable, const clang::ASTContext& context) {
      const auto* binary = llvm::dyn_cast_or_null<clang::BinaryOperator>(condition == nullptr ? nullptr : condition->IgnoreParenImpCasts());
      // An unsigned comparison compares -1 as the maximum: it says nothing of the signed value.
      if (binary == nullptr || !binary->isComparisonOp() || !binary->getLHS()->getType()->isSignedIntegerType()) {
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

      // The negation of each comparison: `!(v == c)` is `v != c`, `!(v < c)` is `v >= c`, and so on.
      switch (compared->first) {
      case clang::BO_EQ:
        return value == -1;
      case clang::BO_NE:
        return value != -1;
      case clang::BO_LT:
        return value >= 0;
      case clang::BO_LE:
        return value >= -1;
      case clang::BO_GT:
        return value <= -2;
      case clang::BO_GE:
        return value <= -1;
      default:
        return false;
      }
    }

    // Whether a statement holds a label or a case a jump may land on, past a guard before it.
    bool landing(const clang::Stmt* statement) {
      if (statement == nullptr) {
        return false;
      }

      if (llvm::isa<clang::LabelStmt>(statement) || llvm::isa<clang::SwitchCase>(statement)) {
        return true;
      }

      for (const auto* child : statement->children()) {
        if (landing(child)) {
          return true;
        }
      }

      return false;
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

    // Whether a class is the standard library's, in std or in a namespace nested in it, as
    // std::chrono or std::filesystem: isInStdNamespace sees only the first.
    bool standardRecord(const clang::CXXRecordDecl& record) {
      for (const auto* context = record.getDeclContext(); context != nullptr; context = context->getParent()) {
        if (context->isStdNamespace()) {
          return true;
        }
      }

      return false;
    }

    // Whether the class is declared directly in a namespace of that name, inline ones looked through.
    bool namespaceNamed(const clang::CXXRecordDecl& record, llvm::StringRef name) {
      const auto* context = record.getDeclContext();

      while (const auto* space = llvm::dyn_cast<clang::NamespaceDecl>(context)) {
        if (!space->isInline()) {
          return space->getIdentifier() != nullptr && space->getName() == name;
        }

        context = space->getParent();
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
        return holds(type, trait::send);
      }

      bool sync(clang::QualType type) {
        return holds(type, trait::sync);
      }

      // Whether a value of the type borrows nothing, as Rust's `'static` asks: no reference or
      // pointer of its own. A class unsafe inside holds raw pointers, which carry no borrow, so it
      // borrows only through its type arguments; a standard view borrows what it views.
      bool ownsOnly(clang::QualType type) {
        return holds(type, trait::owns);
      }

    private:
      enum class trait : std::uint8_t {
        send,
        sync,
        owns,
      };

      // Qt's implicitly shared value classes: each owns its data through a reference count that is
      // atomic, which "Threads and Implicit Sharing" in Qt's documentation makes safe to copy across
      // threads. QPixmap and the other classes bound to the GUI thread are not among them, nor
      // QVariant, which may hold any of them. A value made by fromRawData, or a QImage over a buffer
      // it was given, views data it does not own: the rule cannot see that, so code that makes one
      // keeps it on its thread.
      static bool qtImplicitlyShared(const clang::CXXRecordDecl& record) {
        if (record.getIdentifier() == nullptr || !record.getDeclContext()->getRedeclContext()->isTranslationUnit()) {
          return false;
        }

        return llvm::StringSwitch<bool>(record.getName())
            .Cases({"QString", "QByteArray", "QList", "QMap", "QHash", "QSet", "QImage", "QUrl"}, true)
            .Cases({"QJsonValue", "QJsonObject", "QJsonArray", "QJsonDocument", "QDateTime", "QRegularExpression"}, true)
            .Default(false);
      }

      static bool unsafeInside(const clang::CXXRecordDecl& record) {
        return annotated(record, "tbc::send") || annotated(record, "tbc::sync") || annotated(record, "tbc::not_send") || annotated(record, "tbc::not_sync") || annotated(record, "tbc::shares") || sharedRecord(record) || ownerRecord(record);
      }

      // Whether every type argument of a specialization has the trait: a class that declares a
      // trait, or owns as Box does, has it as its arguments do.
      bool argumentsHold(const clang::CXXRecordDecl& record, trait wanted) {
        const auto* specialization = llvm::dyn_cast<clang::ClassTemplateSpecializationDecl>(&record);
        if (specialization == nullptr) {
          return true;
        }

        for (const auto& argument : specialization->getTemplateArgs().asArray()) {
          const auto elements = argument.getKind() == clang::TemplateArgument::Pack ? argument.pack_elements() : llvm::ArrayRef<clang::TemplateArgument>(argument);

          for (const auto& element : elements) {
            if (element.getKind() == clang::TemplateArgument::Type && !holds(element.getAsType(), wanted)) {
              return false;
            }
          }
        }

        return true;
      }

      bool holds(clang::QualType type, trait wanted) {
        type = type.getCanonicalType();
        // A function, and a pointer to a member, which is an offset, hold nothing and are shared freely.
        if (type->isFunctionType() || type->isMemberPointerType()) {
          return true;
        }

        if (type->isReferenceType() || type->isPointerType()) {
          const auto pointee = type->getPointeeType();
          if (pointee->isFunctionType()) {
            return true;
          }

          if (wanted == trait::owns) {
            return false;
          }

          // `&T` is Send when T is Sync, `&mut T` when T is Send; either is Sync when T is.
          return holds(pointee, wanted == trait::send && !pointee.isConstQualified() ? trait::send : trait::sync);
        }

        if (type->isArithmeticType() || type->isEnumeralType() || type->isNullPtrType()) {
          return true;
        }

        if (const auto* array = context_.getAsArrayType(type)) {
          return holds(array->getElementType(), wanted);
        }

        const auto* record = type->getAsCXXRecordDecl();
        if (record == nullptr || !record->hasDefinition()) {
          return wanted == trait::owns;
        }

        if (qtImplicitlyShared(*record)) {
          // It owns its data through an atomic count, and Qt makes copying one across threads safe;
          // it is reentrant, not thread-safe, so a shared one is not Sync.
          return wanted != trait::sync && argumentsHold(*record, wanted);
        }

        if (standardRecord(*record)) {
          // A standard type is neither Send nor Sync until it is migrated, except a synchronization
          // primitive, whose atomic of a pointer is the pointer it holds. It owns unless it views.
          if (wanted == trait::owns) {
            return !nativeView(type) && !rangeView(type) && argumentsHold(*record, wanted);
          }

          // A duration holds one count of its Rep, and a time point one duration: each has the
          // traits of that argument. Their ratio and clock arguments are empty tags.
          if (const auto* specialization = llvm::dyn_cast<clang::ClassTemplateSpecializationDecl>(record); specialization != nullptr && record->getIdentifier() != nullptr && (record->getName() == "duration" || record->getName() == "time_point") && namespaceNamed(*record, "chrono")) {
            const auto& arguments = specialization->getTemplateArgs();
            const unsigned held = record->getName() == "duration" ? 0 : 1;

            return arguments.size() > held && arguments[held].getKind() == clang::TemplateArgument::Type && holds(arguments[held].getAsType(), wanted);
          }

          // A stop_token and a stop_source share their state through an atomic count, and the standard
          // makes their const functions free of data races: Send and Sync, as Arc's handle. Their
          // assignment is not, so they are not synchronization primitives a const path may mutate.
          if (record->getIdentifier() != nullptr && (record->getName() == "stop_token" || record->getName() == "stop_source")) {
            return true;
          }

          if (isSynchronizationType(type)) {
            const auto* specialization = llvm::dyn_cast<clang::ClassTemplateSpecializationDecl>(record);
            const bool of_pointer = specialization != nullptr && specialization->getTemplateArgs().size() > 0 && specialization->getTemplateArgs()[0].getKind() == clang::TemplateArgument::Type && specialization->getTemplateArgs()[0].getAsType()->isPointerType();

            return !of_pointer || holds(specialization->getTemplateArgs()[0].getAsType(), wanted);
          }

          return false;
        }

        if (unsafeInside(*record)) {
          // Its raw pointers carry no borrow, as the values it owns through them; a field labeled with a
          // lifetime does, as the allocator a container borrows, and so does any other field or base
          // that borrows.
          if (wanted == trait::owns) {
            return argumentsHold(*record, wanted) && llvm::all_of(record->bases(), [&](const clang::CXXBaseSpecifier& base) {
              return holds(base.getType(), wanted);
            }) && llvm::none_of(record->fields(), [&](const clang::FieldDecl* field) {
              return lifetimeField(*field) || (!field->getType()->isPointerType() && !holds(field->getType(), wanted));
            });
          }

          const auto* negative = wanted == trait::send ? "tbc::not_send" : "tbc::not_sync";
          const auto* positive = wanted == trait::send ? "tbc::send" : "tbc::sync";

          if (annotated(*record, negative)) {
            return false;
          }

          // A class that shares its type arguments between the threads that hold it, as Rust's Arc
          // does, hands each thread a shared access to them and may be the last to drop them there:
          // either trait holds only when every argument is both Send and Sync.
          if (annotated(*record, "tbc::shares")) {
            return argumentsHold(*record, trait::send) && argumentsHold(*record, trait::sync);
          }

          // A declared trait, or an owner's, holds as the type arguments do; a shared type is not
          // Sync, and neither trait holds of an undeclared one.
          if (annotated(*record, positive) || ownerRecord(*record)) {
            return argumentsHold(*record, wanted);
          }

          return false;
        }

        const int key = static_cast<int>(wanted);
        if (!visiting_.insert({record, key}).second) {
          return true;
        }

        bool holds_all = true;

        for (const auto* field : record->fields()) {
          const auto field_type = field->getType().getCanonicalType();
          // A raw pointer of a class that declares no trait makes it neither Send nor Sync, as in
          // Rust; it still owns nothing it points to, so it borrows.
          if (wanted != trait::owns && field_type->isPointerType() && !field_type->getPointeeType()->isFunctionType()) {
            holds_all = false;
            break;
          }

          holds_all = holds_all && holds(field_type, wanted);
        }

        for (const auto& base : record->bases()) {
          holds_all = holds_all && holds(base.getType(), wanted);
        }

        visiting_.erase({record, key});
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
      safety_visitor(clang::ASTContext& context, bool errors, const clang::FunctionDecl* function, llvm::DenseSet<std::uint64_t>& reported)
          : context_(context),
            function_(function),
            severity_(errors ? clang::DiagnosticsEngine::Error : clang::DiagnosticsEngine::Warning),
            reported_(reported) {}

      [[nodiscard]] bool shouldVisitTemplateInstantiations() const {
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
          // The checker follows no borrow out of a call through a function pointer, so one whose
          // result could borrow is unsafe until the call's type gives the result a contract.
          const auto result = call->getType();
          if (!llvm::isa<clang::CXXOperatorCallExpr>(call) && (call->isGLValue() || result->isPointerType() || result->isReferenceType())) {
            report(call->getBeginLoc(), "a call through a function pointer whose result may borrow");
          }

          return true;
        }

        if (const auto* target = llvm::dyn_cast<clang::DeclRefExpr>(call->getCallee()->IgnoreParenImpCasts())) {
          callees_.insert(target);
        }

        if (spawnsOnAnotherThread(*callee)) {
          for (unsigned index = 0; index < call->getNumArgs(); ++index) {
            if (index != 0 || !placesTask(call->getArg(index)->getType())) {
              checkSpawned(*call->getArg(index));
            }
          }

          checkSpawnedResult(*call);
        } else {
          checkThreadArguments(*call, *callee, call->getNumArgs(), [&](unsigned index) {
            return call->getArg(index);
          },
              llvm::isa<clang::CXXOperatorCallExpr>(call) && llvm::isa<clang::CXXMethodDecl>(callee) ? 1U : 0U);
        }

        if (const auto what = unsafeCallee(*callee, call->getType())) {
          report(call->getBeginLoc(), "a call to " + *what);
        }

        return true;
      }

      // A pointer or a reference to a function unsafe to call carries the obligation with it, as a
      // Rust `unsafe fn` pointer does: taking one is unsafe, wherever it is called later.
      bool VisitDeclRefExpr(clang::DeclRefExpr* reference) {
        const auto* function = llvm::dyn_cast<clang::FunctionDecl>(reference->getDecl());
        if (function == nullptr || callees_.contains(reference)) {
          return true;
        }

        if (const auto what = unsafeCallee(*function, function->getReturnType())) {
          report(reference->getBeginLoc(), "a pointer or reference to " + *what);
        }

        return true;
      }

      bool VisitCXXConstructExpr(clang::CXXConstructExpr* construct) {
        const auto* constructor = construct->getConstructor();

        // std::thread and std::jthread run what they are given on another thread, which may outlive
        // the caller, as thread::spawn does.
        if (const auto* record = constructor != nullptr ? constructor->getParent() : nullptr; record != nullptr && record->isInStdNamespace() && record->getIdentifier() != nullptr && (record->getName() == "thread" || record->getName() == "jthread") && !constructor->isCopyOrMoveConstructor()) {
          for (const auto* argument : construct->arguments()) {
            checkSpawned(*argument);
          }

          return true;
        }

        if (constructor != nullptr && annotated(*constructor, "tbc::unchecked")) {
          report(construct->getBeginLoc(), "a call to the unchecked constructor of " + constructor->getParent()->getNameAsString());
        }

        if (constructor != nullptr) {
          checkThreadArguments(*construct, *constructor, construct->getNumArgs(), [&](unsigned index) {
            return construct->getArg(index);
          },
              0U);
        }

        return true;
      }

      bool VisitVAArgExpr(clang::VAArgExpr* expression) {
        report(expression->getBeginLoc(), "va_arg");
        return true;
      }

      // `sizeof`, `alignof` and `decltype` evaluate nothing.
      bool TraverseUnaryExprOrTypeTraitExpr(clang::UnaryExprOrTypeTraitExpr* /*expression*/) {
        return true;
      }

      bool TraverseDecltypeTypeLoc(clang::DecltypeTypeLoc /*type*/, bool /*trait*/ = false) {
        return true;
      }

      // A structured binding's own subscripts are the language's, within the decomposed object.
      bool TraverseBindingDecl(clang::BindingDecl* /*binding*/) {
        return true;
      }

      // A variable whose initializer needs unsafe operations states it on the variable (D5).
      bool TraverseVarDecl(clang::VarDecl* variable) {
        if (!annotated(*variable, "tbc::unsafe")) {
          return RecursiveASTVisitor::TraverseVarDecl(variable);
        }

        ++depth_;

        const bool traversed = RecursiveASTVisitor::TraverseVarDecl(variable);

        --depth_;
        return traversed;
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
        if (opcode == clang::BO_PtrMemD || opcode == clang::BO_PtrMemI) {
          if (const auto* member = binary->getRHS()->getType()->getAs<clang::MemberPointerType>(); member != nullptr && member->getMostRecentCXXRecordDecl() != nullptr && member->getMostRecentCXXRecordDecl()->isUnion()) {
            report(binary->getOperatorLoc(), "an access to a union member");
          }
        }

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
        // A pointer to a member of a union, named or anonymous, reads whichever member it names.
        if (unary->getOpcode() == clang::UO_AddrOf) {
          if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(unary->getSubExpr()->IgnoreParens())) {
            const auto* field = llvm::dyn_cast<clang::FieldDecl>(reference->getDecl());

            if (const auto* indirect = llvm::dyn_cast<clang::IndirectFieldDecl>(reference->getDecl())) {
              field = indirect->getAnonField();
            }

            if (field != nullptr && field->getParent()->isUnion()) {
              report(unary->getOperatorLoc(), "a pointer to a union member");
            }
          }
        }

        if (unary->isIncrementDecrementOp() && unary->getSubExpr()->getType()->isPointerType()) {
          report(unary->getOperatorLoc(), "pointer arithmetic");
        }

        return true;
      }

      bool VisitArraySubscriptExpr(clang::ArraySubscriptExpr* subscript) {
        // A constant index within a C array's extent cannot leave it.
        const auto* base = subscript->getBase()->IgnoreParenImpCasts();
        if (const auto* array = context_.getAsConstantArrayType(base->getType())) {
          if (const auto index = constantOf(subscript->getIdx(), context_); index && !index->isNegative() && index->getZExtValue() < array->getSize().getZExtValue()) {
            return true;
          }
        }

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
        if (function_ == nullptr) {
          return;
        }

        if (function_->isVariadic() && function_->doesThisDeclarationHaveABody()) {
          report(function_->getLocation(), "the definition of a C variadic function");
        }

        // A constructor gives each scalar field a value, by its own initializer or the field's, as a
        // Rust struct expression names every field. A delegating constructor leaves it to its target.
        // An implicit or defaulted constructor writes nothing: what it leaves is followed where an
        // object is declared with it.
        if (const auto* constructor = llvm::dyn_cast<clang::CXXConstructorDecl>(function_); constructor != nullptr && constructor->doesThisDeclarationHaveABody() && !constructor->isImplicit() && !constructor->isDefaulted() && !constructor->isDelegatingConstructor() && !constructor->getParent()->isUnion() && depth_ == 0) {
          for (const auto* field : constructor->getParent()->fields()) {
            if (!field->getType()->isScalarType() || field->hasInClassInitializer() || field->isUnnamedBitField()) {
              continue;
            }

            // As one entity: a constructor imported from a module may name another declaration of the
            // field, merged with this one.
            const bool initialized = llvm::any_of(constructor->inits(), [&](const clang::CXXCtorInitializer* initializer) {
              const auto* member = initializer->getMember();

              return member != nullptr && initializer->isWritten() && clang::declaresSameEntity(member, field);
            });

            if (!initialized && first(constructor->getLocation(), 6)) {
              auto& diagnostics = context_.getDiagnostics();
              const auto id = diagnostics.getCustomDiagID(severity_, "this constructor leaves the field '%0' without a value; initialize it here or where it is declared [tbc-uninitialized-read]");

              diagnostics.Report(constructor->getLocation(), id) << field->getName();
            }
          }
        }

        const auto* prototype = function_->getType()->getAs<clang::FunctionProtoType>();
        if (function_->isExternC() && function_->doesThisDeclarationHaveABody() && (prototype == nullptr || !prototype->isNothrow()) && first(function_->getLocation(), 1)) {
          auto& diagnostics = context_.getDiagnostics();
          const auto id = diagnostics.getCustomDiagID(severity_, "C code calls this function, and unwinding into a C frame is undefined; declare it noexcept [tbc-unwind-boundary]");

          diagnostics.Report(function_->getLocation(), id);
        }
      }

    private:
      // Whether this is the first report of its kind at the location: a template's instantiations
      // and a declaration seen from several places report it once.
      bool first(clang::SourceLocation location, std::uint64_t kind) {
        return reported_.insert((static_cast<std::uint64_t>(location.getRawEncoding()) << 8U) | kind).second;
      }

      void report(clang::SourceLocation location, llvm::StringRef what) {
        if (depth_ > 0 || !first(location, 2)) {
          return;
        }

        auto& diagnostics = context_.getDiagnostics();
        const auto id = diagnostics.getCustomDiagID(severity_, "%0 is an unsafe operation; put it in a [[tbc::unsafe(\"...\")]] region that states why it holds [tbc-unsafe-operation]");

        diagnostics.Report(location, id) << what;
      }

      // What makes a function unsafe to call, or nothing (U2, U7, U8, U9, U10).
      [[nodiscard]] std::optional<std::string> unsafeCallee(const clang::FunctionDecl& callee, clang::QualType result) const {
        const auto name = callee.getIdentifier() != nullptr ? callee.getName() : llvm::StringRef();
        const bool standard = callee.isInStdNamespace();
        const bool global = callee.getDeclContext()->getRedeclContext()->isTranslationUnit();
        const auto& sources = context_.getSourceManager();
        const auto overloaded = callee.getOverloadedOperator();

        if (overloaded == clang::OO_New || overloaded == clang::OO_Delete || overloaded == clang::OO_Array_New || overloaded == clang::OO_Array_Delete) {
          return "operator new or delete";
        }

        if ((name == "alloca" || name == "__builtin_alloca") && !standard) {
          return std::string("alloca");
        }

        if (rawMemoryFunction(name) && (standard || global || callee.isExternC())) {
          return name.str();
        }

        if (jumpFunction(name) && (global || callee.isExternC())) {
          return name.str();
        }

        if (name == "__builtin_unreachable" || name == "__builtin_assume" || (standard && name == "unreachable")) {
          return name.str();
        }

        if (standard && name == "launder") {
          return std::string("std::launder");
        }

        if (standard && name == "bit_cast" && hasInvalidValues(result)) {
          return std::string("bit_cast to a type with invalid values");
        }

        if (annotated(callee, "tbc::unchecked")) {
          return "the unchecked function " + name.str();
        }

        // A C function the project defines is checked code; any other is foreign, except the few that
        // only compute on values or report the state C keeps for the caller.
        const auto* definition = callee.getDefinition();
        const bool defined_here = definition != nullptr && !sources.isInSystemHeader(sources.getExpansionLoc(definition->getLocation()));
        if (callee.isExternC() && !defined_here && !harmlessForeignFunction(name)) {
          return "the C function " + name.str();
        }

        if (callee.isVariadic()) {
          return "the C variadic function " + name.str();
        }

        return std::nullopt;
      }

      // C and builtin functions that take and return values only, or report the caller's own state,
      // defined for every argument. A trap stops the program, as Rust's panic does. abs is not one: C
      // leaves the absolute value of the minimum undefined, whatever a compiler makes of it. Nor is
      // __builtin_nan, which reads a C string; the assertion handlers read the literals assert's
      // macro passes them.
      static bool harmlessForeignFunction(llvm::StringRef name) {
        if (name.starts_with("__builtin_")) {
          return llvm::StringSwitch<bool>(name)
              .Cases({"__builtin_expect", "__builtin_expect_with_probability", "__builtin_constant_p", "__builtin_isnan", "__builtin_isinf", "__builtin_huge_val", "__builtin_huge_valf"}, true)
              .Cases({"__builtin_trap", "__builtin_verbose_trap", "__builtin_popcount", "__builtin_popcountl", "__builtin_popcountll"}, true)
              .Default(false);
        }

        return llvm::StringSwitch<bool>(name)
            .Cases({"sqrt", "sqrtf", "cbrt", "pow", "powf", "exp", "expf", "log", "logf", "log2", "log10"}, true)
            .Cases({"sin", "cos", "tan", "atan", "atan2", "sinf", "cosf", "hypot", "fmod", "fmodf"}, true)
            .Cases({"floor", "floorf", "ceil", "ceilf", "round", "roundf", "trunc", "truncf", "lround", "llround"}, true)
            .Cases({"fabs", "fabsf", "fmin", "fmax", "fminf", "fmaxf", "copysign"}, true)
            .Cases({"__error", "__errno_location", "__assert_rtn", "__assert_fail", "getpid", "getppid", "getuid", "geteuid"}, true)
            .Default(false);
      }

      // An argument that runs on or moves to another thread is Send, and one that may outlive the
      // caller borrows nothing. Send is a rule of types an unsafe region does not lift; an unsafe
      // region lifts the second, as Rust's `spawn_unchecked` lifts `'static` (checkSpawned).
      template <typename argument_of>
      void checkThreadArguments(const clang::Expr& /*call*/, const clang::FunctionDecl& callee, unsigned count, const argument_of& argumentAt, unsigned offset) {
        for (unsigned index = 0; index < callee.getNumParams() && index + offset < count; ++index) {
          const auto* parameter = callee.getParamDecl(index);
          const bool spawns = annotated(*parameter, "tbc::spawns");
          if (!spawns && !annotated(*parameter, "tbc::sends")) {
            continue;
          }

          checkSpawned(*argumentAt(index + offset));
        }
      }

      // The calls besides std::thread's constructors that run a callable on another thread: the
      // standard library's std::async, Qt's QtConcurrent::run, QThreadPool::start and tryStart, and
      // QThread::create. The name is compared before the qualified name is built.
      static bool spawnsOnAnotherThread(const clang::FunctionDecl& callee) {
        const auto* identifier = callee.getIdentifier();
        if (identifier == nullptr) {
          return false;
        }

        const auto name = identifier->getName();
        if (name == "async") {
          return callee.isInStdNamespace();
        }

        if (name != "run" && name != "start" && name != "tryStart" && name != "create") {
          return false;
        }

        const auto qualified = callee.getQualifiedNameAsString();

        return qualified == "QtConcurrent::run" || qualified == "QThreadPool::start" || qualified == "QThreadPool::tryStart" || qualified == "QThread::create";
      }

      // The first argument of a spawning call that says where the task runs, not what it runs: the
      // pool QtConcurrent::run is given. std::async's launch policy is an enumeration, which is Send
      // and owns.
      static bool placesTask(clang::QualType type) {
        type = type.getNonReferenceType().getCanonicalType();
        const auto* pointee = type->getPointeeCXXRecordDecl();

        return pointee != nullptr && pointee->getIdentifier() != nullptr && pointee->getName() == "QThreadPool";
      }

      // What a task returns comes back to the thread that waits for it, as `spawn` requires `T: Send`:
      // the first type argument of the std::future or QFuture the call returns.
      void checkSpawnedResult(const clang::CallExpr& call) {
        const auto* record = call.getType()->getAsCXXRecordDecl();
        const auto* specialization = llvm::dyn_cast_or_null<clang::ClassTemplateSpecializationDecl>(record);
        if (specialization == nullptr || specialization->getTemplateArgs().size() == 0 || specialization->getTemplateArgs()[0].getKind() != clang::TemplateArgument::Type) {
          return;
        }

        const auto result = specialization->getTemplateArgs()[0].getAsType();
        if (!result->isVoidType() && !traits_.send(result) && first(call.getBeginLoc(), 3)) {
          auto& diagnostics = context_.getDiagnostics();
          const auto id = diagnostics.getCustomDiagID(severity_, "this task's result comes back from another thread, but %0 is not Send [tbc-not-send]");

          diagnostics.Report(call.getBeginLoc(), id) << result;
        }
      }

      // What crosses to another thread is Send and borrows nothing. A sent value borrows nothing
      // either: scoped threads, which could let it borrow what outlives the scope, are not modeled.
      // Inside an unsafe region a task may borrow, as Rust's unsafe `Builder::spawn_unchecked` lifts
      // `'static`: the region's reason says why what it borrows outlives it. It must still be Send.
      void checkSpawned(const clang::Expr& argument) {
        const auto type = argument.getType();
        auto& diagnostics = context_.getDiagnostics();

        if (depth_ == 0 && !traits_.ownsOnly(type)) {
          if (first(argument.getBeginLoc(), 3)) {
            const auto id = diagnostics.getCustomDiagID(severity_, "this task runs on another thread and may outlive the caller, but it borrows what it does not own; capture copies or owners instead [tbc-escaping-capture]");

            diagnostics.Report(argument.getBeginLoc(), id);
          }
        } else if (!traits_.send(type) && first(argument.getBeginLoc(), 3)) {
          const auto id = diagnostics.getCustomDiagID(severity_, "this argument moves to another thread, but %0 is not Send [tbc-not-send]");

          diagnostics.Report(argument.getBeginLoc(), id) << type;
        }
      }

      void checkCast(const clang::ExplicitCastExpr& cast, bool c_style) {
        const auto kind = cast.getCastKind();
        const auto* source = cast.getSubExpr();
        const auto written = cast.getTypeAsWritten();

        if (c_style && removesConst(source->getType(), written)) {
          auto& diagnostics = context_.getDiagnostics();
          const auto id = diagnostics.getCustomDiagID(severity_, "this cast removes const, as const_cast does, and breaks shared immutability [tbc-const-cast]");

          if (depth_ == 0 && first(cast.getBeginLoc(), 4)) {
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
        // A constant other than -1, a variable a guard proves is not -1, and an unsigned divisor
        // promoted to a signed type, which is not negative, cannot overflow.
        const auto value = constantOf(&divisor, context_);
        const auto* variable = value ? nullptr : variableOf(&divisor);
        if ((value && *value != -1) || (variable != nullptr && guarded(*variable, operation)) || (!value && divisor.IgnoreParenImpCasts()->getType()->isUnsignedIntegerType())) {
          return;
        }

        if (depth_ > 0 || !first(operation.getOperatorLoc(), 5)) {
          return;
        }

        auto& diagnostics = context_.getDiagnostics();
        const auto id = diagnostics.getCustomDiagID(severity_, "the divisor may be -1, which overflows dividing the minimum; guard against -1 or divide by a constant [tbc-division-overflow]");

        diagnostics.Report(operation.getOperatorLoc(), id);
      }

      // Whether an enclosing condition, or an earlier early exit of an enclosing block, proves the
      // variable is not -1 where `use` reads it. The variable must only be read in the function.
      bool guarded(const clang::VarDecl& variable, const clang::Stmt& use) {
        // Only a local or a parameter by value keeps the value a guard saw, and only when nothing
        // jumps past the guard: a function with a label has goto targets, and a case lands anywhere.
        if (function_ == nullptr || !variable.hasLocalStorage() || variable.getType()->isReferenceType() || variable.getType().isVolatileQualified() || hasLabel(function_->getBody())) {
          return false;
        }

        only_read reads(variable, context_);

        reads.TraverseStmt(function_->getBody());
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

          // A case of a switch may be jumped to past any guard.
          if (parent.get<clang::SwitchStmt>() != nullptr) {
            return false;
          }

          if (const auto* choice = parent.get<clang::IfStmt>()) {
            if (landing(child)) {
              return false;
            }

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
            if (landing(block)) {
              return false;
            }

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

      static bool hasLabel(const clang::Stmt* statement) {
        if (statement == nullptr) {
          return false;
        }

        if (llvm::isa<clang::LabelStmt>(statement)) {
          return true;
        }

        for (const auto* child : statement->children()) {
          if (hasLabel(child)) {
            return true;
          }
        }

        return false;
      }

      clang::ASTContext& context_;
      const clang::FunctionDecl* function_;
      clang::DiagnosticsEngine::Level severity_;
      llvm::DenseSet<std::uint64_t>& reported_;
      auto_traits traits_{context_};
      llvm::SmallPtrSet<const clang::DeclRefExpr*, 16> callees_;
      int depth_ = 0;
    };
  }

  void checkSafety(const clang::FunctionDecl& function, clang::ASTContext& context, bool errors, llvm::DenseSet<std::uint64_t>& reported) {
    const auto* definition = function.getDefinition();
    // A template is checked in each instantiation (D4), and a lambda's call operator with the
    // function that writes the lambda, whose regions it is in.
    if (definition == nullptr || definition->getBody() == nullptr || definition->isDependentContext()) {
      return;
    }

    if (const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(definition); method != nullptr && method->getParent()->isLambda()) {
      return;
    }

    safety_visitor visitor(context, errors, definition, reported);

    if (annotated(*definition, "tbc::unsafe")) {
      visitor.enterUnsafe();
    }

    visitor.checkFunction();

    visitor.TraverseDecl(const_cast<clang::FunctionDecl*>(definition)); // NOLINT(cppcoreguidelines-pro-type-const-cast): RecursiveASTVisitor takes mutable nodes it does not change
  }

  void checkSafety(const clang::Decl& declaration, clang::ASTContext& context, bool errors, llvm::DenseSet<std::uint64_t>& reported) {
    // A declaration inside a function is checked with the function, in its regions.
    // A parameter's default argument is the function's declaration, wherever it is defined.
    const auto* parameter = llvm::dyn_cast<clang::ParmVarDecl>(&declaration);
    const auto* owner = parameter != nullptr ? llvm::dyn_cast<clang::Decl>(parameter->getDeclContext()) : &declaration;
    if (declaration.isTemplated() || owner == nullptr || owner->getParentFunctionOrMethod() != nullptr) {
      return;
    }

    if (parameter != nullptr && (parameter->hasUninstantiatedDefaultArg() || parameter->hasUnparsedDefaultArg())) {
      return;
    }

    safety_visitor visitor(context, errors, nullptr, reported);

    if (annotated(declaration, "tbc::unsafe")) {
      visitor.enterUnsafe();
    }

    if (const auto* variable = llvm::dyn_cast<clang::VarDecl>(&declaration)) {
      visitor.TraverseStmt(const_cast<clang::Expr*>(llvm::isa<clang::ParmVarDecl>(variable) ? llvm::cast<clang::ParmVarDecl>(variable)->getDefaultArg() : variable->getInit())); // NOLINT(cppcoreguidelines-pro-type-const-cast): RecursiveASTVisitor takes mutable nodes it does not change
    } else if (const auto* field = llvm::dyn_cast<clang::FieldDecl>(&declaration)) {
      visitor.TraverseStmt(const_cast<clang::Expr*>(field->getInClassInitializer())); // NOLINT(cppcoreguidelines-pro-type-const-cast): RecursiveASTVisitor takes mutable nodes it does not change
    } else {
      visitor.TraverseDecl(const_cast<clang::Decl*>(&declaration)); // NOLINT(cppcoreguidelines-pro-type-const-cast): RecursiveASTVisitor takes mutable nodes it does not change
    }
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
        if (annotated(*function, "tbc::unsafe")) {
          return true;
        }

        // A lambda is in the regions of the function that writes it: go on from its class.
        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(function);
        if (method == nullptr || !method->getParent()->isLambda()) {
          return false;
        }

        node = clang::DynTypedNode::create(*method->getParent());
        continue;
      }

      if (const auto* variable = node.get<clang::VarDecl>(); variable != nullptr && annotated(*variable, "tbc::unsafe")) {
        return true;
      }
    }
  }
}
