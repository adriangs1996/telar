#include "heap_lowering.hpp"

#include "core_lowering.hpp"

#include <clang/AST/DeclCXX.h>
#include <clang/AST/Expr.h>
#include <clang/AST/ExprCXX.h>
#include <clang/AST/RecordLayout.h>
#include <clang/AST/Stmt.h>
#include <clang/AST/StmtCXX.h>
#include <clang/Basic/Builtins.h>
#include <clang/Basic/SourceManager.h>
#include <llvm/ADT/APSInt.h>
#include <llvm/ADT/DenseMap.h>
#include <llvm/ADT/SmallVector.h>
#include <llvm/ADT/StringExtras.h>
#include <llvm/Support/raw_ostream.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

namespace tbc_lint {
  namespace {
    // The terminator of a block. A jump and a branch keep their targets apart from their text, so that
    // the blocks no path reaches can be dropped and the others renumbered.
    struct terminator {
      enum class shape : std::uint8_t {
        jump,
        branch,
        other,
      };

      shape kind = shape::other;
      // The whole terminator of `other`, the condition of `branch`.
      std::string text = {};
      std::size_t yes = 0;
      std::size_t no = 0;
    };

    struct heap_block {
      std::vector<std::string> statements;
      // A block no statement terminated is one no path reaches, as the one after a `return`.
      terminator end = {.text = "(unreachable)"};
      bool closed = false;
      std::optional<std::size_t> unwind;
    };

    // An object a glvalue designates: the local holding a pointer, the byte offset from it, and whether
    // the offset is a field's, which Clang computes with an inbounds GEP.
    struct designation {
      std::size_t local;
      std::uint64_t offset;
      bool field;
    };

    // The terminator of a path that falls off the end of a function returning a value, which the
    // lowering rejects if a path reaches it.
    constexpr std::string_view falls_off = "falls-off";

    // A function's lowering into tbc-heap, as Clang's code generation reads the AST: `this` and every
    // parameter a scalar local, a reference a pointer, a field an object at its layout offset from the
    // pointer to its record, a temporary a local whose storage begins where it is computed. What it
    // does not translate exactly, it rejects with the first such construct as the reason.
    class heap_lowering {
    public:
      explicit heap_lowering(clang::ASTContext& context)
          : context_(context) {}

      std::string lower(const clang::FunctionDecl& function, std::vector<const clang::FunctionDecl*>& callees) {
        const auto name = coreIdentifier(function, context_);
        const auto display = quoted(heapDisplay(function, context_));

        lowerFunction(function);
        auto order = finish();

        if (!error_.empty()) {
          return "(unsupported " + name + " " + display + " " + quoted(error_) + ")";
        }

        callees.insert(callees.end(), callees_.begin(), callees_.end());

        std::string text;
        llvm::raw_string_ostream out(text);

        out << "(heapfunc " << name << " " << display << "\n  (locals";
        for (const auto& type : types_) {
          out << ' ' << type;
        }

        out << ")\n  (params " << params_ << ")";
        for (const auto index : order) {
          const auto& item = blocks_[index];

          out << "\n  (block (";
          for (std::size_t position = 0; position < item.statements.size(); ++position) {
            out << (position == 0 ? "" : " ") << item.statements[position];
          }

          out << ") " << render(item.end, order);
          if (item.unwind) {
            out << " (unwind " << renumbered(*item.unwind, order) << ')';
          }

          out << ')';
        }

        out << ')';
        return text;
      }

      static std::string heapDisplay(const clang::FunctionDecl& function, const clang::ASTContext& context) {
        const auto& policy = context.getPrintingPolicy();
        std::string text;
        llvm::raw_string_ostream out(text);

        function.getNameForDiagnostic(out, policy, /*Qualified=*/true);
        out << '(';
        for (const auto* parameter : function.parameters()) {
          out << (parameter == function.parameters().front() ? "" : ", ") << parameter->getType().getAsString(policy);
        }

        out << ')';
        if (const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&function); method != nullptr && method->isConst()) {
          out << " const";
        }

        return text;
      }

      // Text between quotes, which tbc-core's reader ends at the next quote.
      static std::string quoted(std::string text) {
        std::ranges::replace(text, '"', '\'');
        return "\"" + text + "\"";
      }

    private:
      void lowerFunction(const clang::FunctionDecl& function) {
        // A defaulted function's body is the compiler's, which the AST does not spell; a constructor's
        // initializers and a destructor's member destructions are not statements of its body.
        if (function.isDefaulted() || !function.doesThisDeclarationHaveABody()) {
          fail("a function whose body the compiler writes");
          return;
        }

        if (llvm::isa<clang::CXXConstructorDecl>(function) || llvm::isa<clang::CXXDestructorDecl>(function)) {
          fail("a constructor or a destructor");
          return;
        }

        if (function.isVariadic()) {
          fail("a variadic function");
          return;
        }

        // `this` is the first parameter, a pointer, as the Itanium ABI passes it.
        if (const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&function); method != nullptr && method->isInstance()) {
          if (method->getParent()->getNumVBases() != 0) {
            fail("a method of a class with a virtual base, whose fields lie at offsets its vtable gives");
            return;
          }

          this_ = addLocal("(ptr)");
        }

        const auto result = function.getReturnType();
        if (!result->isVoidType() && !memType(result)) {
          fail("a result that is neither a scalar nor a reference");
          return;
        }

        reference_result_ = result->isReferenceType();
        for (const auto* parameter : function.parameters()) {
          const auto type = memType(parameter->getType());
          if (!type) {
            fail("a parameter that is neither a scalar nor a reference");
            return;
          }

          locals_[parameter] = addLocal(*type);
        }

        params_ = types_.size();
        // A call that unwinds out of a noexcept function calls std::terminate, as the landing pad Clang
        // gives each such call does.
        const auto* prototype = function.getType()->getAs<clang::FunctionProtoType>();

        terminates_ = context_.getLangOpts().CXXExceptions && prototype != nullptr && prototype->isNothrow();
        current_ = newBlock();
        open_ = true;
        if (!statement(function.getBody())) {
          return;
        }

        terminate({.text = result->isVoidType() ? "(ret)" : std::string(falls_off)});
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

      // The type of a scalar local, cell or result: an integer, `bool` as one unsigned bit, or a pointer,
      // which a reference is too. A volatile access is one the program sees, which tbc-heap reads as a
      // plain one; an enumeration may hold fewer values than its type, which tbc-heap cannot say.
      [[nodiscard]] std::optional<std::string> memType(clang::QualType type) const {
        type = type.getCanonicalType();
        if (type->isReferenceType()) {
          return type.getNonReferenceType().isVolatileQualified() ? std::nullopt : std::optional<std::string>("(ptr)");
        }

        if (type.isVolatileQualified()) {
          return std::nullopt;
        }

        if (type->isPointerType()) {
          return "(ptr)";
        }

        if (!type->isIntegerType() || type->isEnumeralType()) {
          return std::nullopt;
        }

        return "(int " + std::to_string(context_.getIntWidth(type)) + (type->isSignedIntegerType() ? " signed)" : " unsigned)");
      }

      std::size_t addLocal(std::string type) {
        types_.push_back(std::move(type));
        return types_.size() - 1;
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

      void terminate(terminator end) {
        if (open_) {
          blocks_[current_].end = std::move(end);
          blocks_[current_].closed = true;
          open_ = false;
        }
      }

      void jump(std::size_t target) {
        terminate({.kind = terminator::shape::jump, .yes = target});
      }

      void startBlock(std::size_t index) {
        current_ = index;
        open_ = true;
      }

      // A local whose storage begins here, as MIR's StorageLive: a temporary is dead until it is computed.
      std::size_t temporary(std::string type) {
        const auto local = addLocal(std::move(type));

        emit("(live " + std::to_string(local) + ")");
        return local;
      }

      static std::string var(std::size_t local) {
        return "(var " + std::to_string(local) + ")";
      }

      static std::string copyOf(std::size_t local) {
        return "(copy " + var(local) + ")";
      }

      // The expression without parentheses and casts that change no value: `static_cast<T&&>(x)` is `x`.
      static const clang::Expr* bare(const clang::Expr* expression) {
        expression = expression->IgnoreParens();
        while (const auto* cast = llvm::dyn_cast<clang::CastExpr>(expression)) {
          if (cast->getCastKind() != clang::CK_NoOp) {
            break;
          }

          expression = cast->getSubExpr()->IgnoreParens();
        }

        return expression;
      }

      // std::move and std::forward, which Clang folds as builtins into the reference they are given,
      // as its code generation does.
      static const clang::Expr* identityArgument(const clang::Expr* expression) {
        const auto* call = llvm::dyn_cast<clang::CallExpr>(expression);
        if (call == nullptr || call->getNumArgs() != 1) {
          return nullptr;
        }

        const auto builtin = call->getBuiltinCallee();

        return builtin == clang::Builtin::BImove || builtin == clang::Builtin::BIforward ? call->getArg(0) : nullptr;
      }

      // Whether evaluating the expression may change memory or call a function: then a value read before
      // it may not be read again after it.
      static bool effects(const clang::Stmt& statement) {
        llvm::SmallVector<const clang::Stmt*, 16> pending{&statement};

        while (!pending.empty()) {
          const auto* node = pending.pop_back_val();
          if (node == nullptr) {
            continue;
          }

          if (const auto* call = llvm::dyn_cast<clang::CallExpr>(node); call != nullptr && identityArgument(call) == nullptr) {
            return true;
          }

          if (const auto* binary = llvm::dyn_cast<clang::BinaryOperator>(node); binary != nullptr && binary->isAssignmentOp()) {
            return true;
          }

          if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(node); unary != nullptr && unary->isIncrementDecrementOp()) {
            return true;
          }

          // A construction may call a constructor, a temporary a destructor, and a pseudo-destructor ends a
          // lifetime.
          if (llvm::isa<clang::CXXNewExpr>(node) || llvm::isa<clang::CXXDeleteExpr>(node) || llvm::isa<clang::CXXThrowExpr>(node) || llvm::isa<clang::LambdaExpr>(node) || llvm::isa<clang::StmtExpr>(node) || llvm::isa<clang::CXXConstructExpr>(node) || llvm::isa<clang::CXXBindTemporaryExpr>(node) || llvm::isa<clang::CXXPseudoDestructorExpr>(node) || llvm::isa<clang::AtomicExpr>(node)) {
            return true;
          }

          for (const auto* child : node->children()) {
            pending.push_back(child);
          }
        }

        return false;
      }

      // The byte offset of a field within its record, as the record's layout gives it.
      std::optional<std::uint64_t> fieldOffset(const clang::ValueDecl& member) {
        llvm::SmallVector<const clang::FieldDecl*, 2> fields;

        if (const auto* field = llvm::dyn_cast<clang::FieldDecl>(&member)) {
          fields.push_back(field);
        } else if (const auto* indirect = llvm::dyn_cast<clang::IndirectFieldDecl>(&member)) {
          for (const auto* step : indirect->chain()) {
            fields.push_back(llvm::cast<clang::FieldDecl>(step));
          }
        } else {
          return missing("a member that is not a field");
        }

        std::uint64_t offset = 0;

        for (const auto* field : fields) {
          if (field->isBitField()) {
            return missing("a bit-field");
          }

          const auto& layout = context_.getASTRecordLayout(field->getParent());

          offset += static_cast<std::uint64_t>(context_.toCharUnitsFromBits(static_cast<std::int64_t>(layout.getFieldOffset(field->getFieldIndex()))).getQuantity());
        }

        return offset;
      }

      // A local holding the pointer a pointer expression evaluates to: `this`, a pointer parameter, or a
      // temporary.
      std::optional<std::size_t> pointerLocal(const clang::Expr* expression) {
        expression = bare(expression);
        if (llvm::isa<clang::CXXThisExpr>(expression)) {
          if (!this_) {
            return missing("this outside an instance method");
          }

          return *this_;
        }

        if (const auto* load = llvm::dyn_cast<clang::ImplicitCastExpr>(expression); load != nullptr && load->getCastKind() == clang::CK_LValueToRValue) {
          if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(bare(load->getSubExpr()))) {
            const auto found = locals_.find(reference->getDecl());
            if (found != locals_.end() && !reference->getDecl()->getType()->isReferenceType()) {
              return found->second;
            }
          }
        }

        const auto pointer = operand(expression);
        if (!pointer) {
          return std::nullopt;
        }

        if (const auto computed = localCopied(*pointer)) {
          return computed;
        }

        const auto local = temporary("(ptr)");

        emit("(assign " + var(local) + " (use " + *pointer + "))");
        return local;
      }

      // The pointer local and byte offset of the object a glvalue of a record or a field of one
      // designates: `*p`, a reference parameter, `this->f`, `p->f.g`.
      std::optional<designation> object(const clang::Expr* expression) {
        expression = bare(expression);
        if (const auto* argument = identityArgument(expression)) {
          return object(argument);
        }

        if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(expression)) {
          const auto offset = fieldOffset(*member->getMemberDecl());
          if (!offset) {
            return std::nullopt;
          }

          if (member->isArrow()) {
            const auto base = pointerLocal(member->getBase());
            if (!base) {
              return std::nullopt;
            }

            return designation{.local = *base, .offset = *offset, .field = true};
          }

          const auto base = object(member->getBase());
          if (!base) {
            return std::nullopt;
          }

          return designation{.local = base->local, .offset = base->offset + *offset, .field = true};
        }

        if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(expression); unary != nullptr && unary->getOpcode() == clang::UO_Deref) {
          const auto base = pointerLocal(unary->getSubExpr());
          if (!base) {
            return std::nullopt;
          }

          return designation{.local = *base, .offset = 0, .field = false};
        }

        if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(expression)) {
          const auto found = locals_.find(reference->getDecl());
          if (found == locals_.end()) {
            return missing("a variable that is not a parameter");
          }

          if (!reference->getDecl()->getType()->isReferenceType()) {
            return missing("an object that is a parameter's own storage");
          }

          return designation{.local = found->second, .offset = 0, .field = false};
        }

        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(expression); call != nullptr && call->getCallReturnType(context_)->isReferenceType()) {
          const auto result = callValue(*call);
          if (!result) {
            return std::nullopt;
          }

          return designation{.local = *result, .offset = 0, .field = false};
        }

        return missing(std::string("the object ") + expression->getStmtClassName());
      }

      // The place a scalar glvalue designates: a parameter's own local, or a cell at a pointer local plus
      // an offset.
      std::optional<std::string> place(const clang::Expr* expression) {
        const auto type = memType(expression->getType());
        if (!type || expression->getType()->isReferenceType()) {
          return missing("a place that is not a scalar");
        }

        if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(bare(expression)); reference != nullptr && !reference->getDecl()->getType()->isReferenceType()) {
          const auto found = locals_.find(reference->getDecl());
          if (found == locals_.end()) {
            return missing("a variable that is not a parameter");
          }

          return var(found->second);
        }

        const auto designated = object(expression);
        if (!designated) {
          return std::nullopt;
        }

        return "(at " + std::to_string(designated->local) + " " + std::to_string(designated->offset) + " " + *type + ")";
      }

      // The address of the object a glvalue designates, as an operand.
      std::optional<std::string> address(const clang::Expr* expression) {
        const auto designated = object(expression);
        if (!designated) {
          return std::nullopt;
        }

        if (!designated->field) {
          return copyOf(designated->local);
        }

        // A field's address, as the inbounds GEP Clang emits for it.
        const auto local = temporary("(ptr)");

        emit("(assign " + var(local) + " (offset " + copyOf(designated->local) + " (const " + std::to_string(designated->offset) + ") 1))");
        return copyOf(local);
      }

      // A scalar prvalue as an operand: a constant, a load of a place, or a temporary holding what a
      // conversion, a call or a new-expression computes.
      std::optional<std::string> operand(const clang::Expr* expression) {
        expression = expression->IgnoreParens();
        if (const auto* constant = llvm::dyn_cast<clang::ConstantExpr>(expression); constant != nullptr && constant->hasAPValueResult() && constant->getAPValueResult().isInt()) {
          return "(const " + llvm::toString(constant->getAPValueResult().getInt(), 10) + ")";
        }

        // A literal is its value in its own type, as Clang evaluates it: '\xff' of a signed char is -1.
        if (llvm::isa<clang::IntegerLiteral>(expression) || llvm::isa<clang::CXXBoolLiteralExpr>(expression) || llvm::isa<clang::CharacterLiteral>(expression)) {
          return "(const " + llvm::toString(expression->EvaluateKnownConstInt(context_), 10) + ")";
        }

        if (llvm::isa<clang::CXXNullPtrLiteralExpr>(expression)) {
          return std::string("(null)");
        }

        if (llvm::isa<clang::CXXThisExpr>(expression)) {
          if (!this_) {
            return missing("this outside an instance method");
          }

          return copyOf(*this_);
        }

        if (const auto* cast = llvm::dyn_cast<clang::CastExpr>(expression)) {
          return conversion(*cast);
        }

        if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(expression)) {
          if (unary->getOpcode() == clang::UO_AddrOf) {
            return address(unary->getSubExpr());
          }

          if (unary->getOpcode() == clang::UO_LNot && unary->getSubExpr()->getType()->isBooleanType()) {
            const auto value = operand(unary->getSubExpr());
            if (!value) {
              return std::nullopt;
            }

            const auto local = temporary("(int 1 unsigned)");

            emit("(assign " + var(local) + " (binop eq (int 1 unsigned) " + *value + " (const 0)))");
            return copyOf(local);
          }

          return missing(std::string("the operator ") + clang::UnaryOperator::getOpcodeStr(unary->getOpcode()).str());
        }

        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(expression)) {
          const auto result = callValue(*call);
          if (!result) {
            return std::nullopt;
          }

          return copyOf(*result);
        }

        if (const auto* made = llvm::dyn_cast<clang::CXXNewExpr>(expression)) {
          return placement(*made);
        }

        return missing(std::string("the expression ") + expression->getStmtClassName());
      }

      std::optional<std::string> conversion(const clang::CastExpr& cast) {
        const auto* inner = cast.getSubExpr();

        switch (cast.getCastKind()) {
        case clang::CK_LValueToRValue: {
          const auto loaded = place(inner);
          if (!loaded) {
            return std::nullopt;
          }

          return "(copy " + *loaded + ")";
        }
        case clang::CK_NoOp:
          return operand(inner);
        case clang::CK_BitCast:
          if (!cast.getType()->isPointerType() || !inner->getType()->isPointerType()) {
            return missing("a bit cast that is not between pointers");
          }

          return operand(inner);
        case clang::CK_NullToPointer:
          return std::string("(null)");
        // A conversion to bool is a comparison with 0: tbc-heap's cast to one unsigned bit keeps the
        // lowest bit instead.
        case clang::CK_IntegralToBoolean: {
          const auto value = operand(inner);
          const auto type = memType(inner->getType());
          if (!value || !type) {
            return value ? missing("a conversion to bool of what is not an integer") : std::nullopt;
          }

          const auto local = temporary("(int 1 unsigned)");

          emit("(assign " + var(local) + " (binop ne " + *type + " " + *value + " (const 0)))");
          return copyOf(local);
        }
        case clang::CK_IntegralCast: {
          const auto value = operand(inner);
          const auto type = memType(cast.getType());
          if (!value || !type) {
            return value ? missing("an integer conversion to what is not an integer") : std::nullopt;
          }

          const auto local = temporary(*type);

          emit("(assign " + var(local) + " (cast " + *type + " " + *value + "))");
          return copyOf(local);
        }
        default:
          return missing(std::string("the conversion ") + cast.getCastKindName());
        }
      }

      // `::new (p) T(v)` with the reserved placement operator new, which allocates nothing: a store of
      // the value at `p`, and `p`. Clang checks no null pointer before it, as the standard makes a null
      // one undefined.
      std::optional<std::string> placement(const clang::CXXNewExpr& made) {
        const auto* allocator = made.getOperatorNew();
        if (made.isArray() || allocator == nullptr || !allocator->isReservedGlobalPlacementOperator() || made.getNumPlacementArgs() != 1) {
          return missing("a new-expression other than the reserved placement new of one object");
        }

        const auto type = memType(made.getAllocatedType());
        const auto* initializer = made.getInitializer();

        if (!type || made.getAllocatedType()->isReferenceType()) {
          return missing("a placement new of what is not a scalar");
        }

        if (initializer == nullptr || llvm::isa<clang::InitListExpr>(initializer) || llvm::isa<clang::ParenListExpr>(initializer) || llvm::isa<clang::ImplicitValueInitExpr>(initializer) || llvm::isa<clang::CXXConstructExpr>(initializer)) {
          return missing("a placement new whose initializer is not one value");
        }

        // The pointer is read before the value is computed; one the value's computation could change is
        // held in a temporary first.
        const auto pointer = operand(made.getPlacementArg(0));
        if (!pointer) {
          return std::nullopt;
        }

        if (effects(*initializer)) {
          return missing("a placement new whose initializer has side effects");
        }

        std::size_t local = 0;

        if (const auto parsed = localCopied(*pointer)) {
          local = *parsed;
        } else {
          local = temporary("(ptr)");
          emit("(assign " + var(local) + " (use " + *pointer + "))");
        }

        const auto value = operand(initializer);
        if (!value) {
          return std::nullopt;
        }

        emit("(assign (at " + std::to_string(local) + " 0 " + *type + ") (use " + *value + "))");
        return copyOf(local);
      }

      // The local of an operand `(copy (var X))`.
      static std::optional<std::size_t> localCopied(llvm::StringRef text) {
        std::size_t local = 0;

        if (!text.consume_front("(copy (var ") || !text.consume_back("))") || text.getAsInteger(10, local)) {
          return std::nullopt;
        }

        return local;
      }

      // The local the call's result goes to.
      std::optional<std::size_t> callValue(const clang::CallExpr& call) {
        if (identityArgument(&call) != nullptr) {
          return missing("a std::move or std::forward whose result is not a reference bound or read");
        }

        const auto type = memType(call.getCallReturnType(context_));
        if (!type) {
          return missing("a call whose result is neither a scalar nor a reference");
        }

        std::size_t local = 0;

        if (!callStatement(call, &local, *type)) {
          return std::nullopt;
        }

        return local;
      }

      // A call of a function whose body the program has: `(call DEST ID ARGS)`, `this` first, a reference
      // argument as the address of what it designates. Its result goes to a new temporary when `result`
      // asks for one.
      bool callStatement(const clang::CallExpr& call, std::size_t* result, const std::string& type) {
        const auto* callee = call.getDirectCallee();
        if (callee == nullptr) {
          return fail("an indirect call");
        }

        if (call.getBuiltinCallee() != 0) {
          return fail("the builtin " + callee->getNameAsString());
        }

        if (llvm::isa<clang::CXXOperatorCallExpr>(call)) {
          return fail("an operator call");
        }

        if (callee->isVariadic()) {
          return fail("a call of a variadic function");
        }

        llvm::SmallVector<std::string, 4> arguments;
        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(callee);

        if (const auto* member = llvm::dyn_cast<clang::CXXMemberCallExpr>(&call)) {
          if (method == nullptr || !method->isInstance()) {
            return fail("a member call of what is not an instance method");
          }

          const auto* chosen = llvm::dyn_cast<clang::MemberExpr>(member->getCallee()->IgnoreParens());
          if (method->isVirtual() && !method->hasAttr<clang::FinalAttr>() && !method->getParent()->hasAttr<clang::FinalAttr>() && (chosen == nullptr || !chosen->hasQualifier())) {
            return fail("a virtual call");
          }

          const auto* object = member->getImplicitObjectArgument();
          if (object == nullptr || effects(*object)) {
            return fail("a member call on an object whose evaluation has side effects");
          }

          const auto self = object->getType()->isPointerType() ? operand(object) : address(object);
          if (!self) {
            return false;
          }

          arguments.push_back(*self);
        } else if (method != nullptr && method->isInstance()) {
          return fail("a call of an instance method that is not a member call");
        }

        if (call.getNumArgs() != callee->getNumParams()) {
          return fail("a call whose arguments are not its parameters");
        }

        for (unsigned index = 0; index < call.getNumArgs(); ++index) {
          const auto* argument = call.getArg(index);
          if (llvm::isa<clang::CXXDefaultArgExpr>(argument) || effects(*argument)) {
            return fail("an argument that is a default argument or has side effects");
          }

          const auto parameter = callee->getParamDecl(index)->getType();
          const auto value = parameter->isReferenceType() ? address(argument) : operand(argument);
          if (!value) {
            return false;
          }

          arguments.push_back(*value);
        }

        std::string destination = "_";

        if (result != nullptr) {
          *result = temporary(type);
          destination = var(*result);
        }

        std::string text = "(call " + destination + " " + coreIdentifier(*callee, context_);

        for (const auto& argument : arguments) {
          text += " " + argument;
        }

        emit(text + ")");
        callees_.push_back(callee);

        // A call that may throw unwinds out of the function, or into std::terminate out of a noexcept one.
        const auto* prototype = callee->getType()->getAs<clang::FunctionProtoType>();
        if (terminates_ && (prototype == nullptr || !prototype->isNothrow())) {
          blocks_[current_].unwind = terminateBlock();
        }

        return true;
      }

      // The landing pad of a noexcept function: std::terminate, which stops the program.
      std::size_t terminateBlock() {
        if (!terminate_block_) {
          terminate_block_ = newBlock();
          blocks_[*terminate_block_].end = terminator{.text = "(trap \"std::terminate\")"};
          blocks_[*terminate_block_].closed = true;
        }

        return *terminate_block_;
      }

      bool branch(const clang::Expr* condition, std::size_t yes, std::size_t no) {
        condition = condition->IgnoreParens();
        if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(condition); unary != nullptr && unary->getOpcode() == clang::UO_LNot) {
          return branch(unary->getSubExpr(), no, yes);
        }

        // An integer tested for being 0, as tbc-heap's branch tests it.
        if (const auto* cast = llvm::dyn_cast<clang::ImplicitCastExpr>(condition); cast != nullptr && cast->getCastKind() == clang::CK_IntegralToBoolean) {
          condition = cast->getSubExpr();
        } else if (!condition->getType()->isBooleanType()) {
          return fail("a condition that is not a bool or an integer");
        }

        const auto value = operand(condition);
        if (!value) {
          return false;
        }

        terminate({.kind = terminator::shape::branch, .text = *value, .yes = yes, .no = no});
        return true;
      }

      // An expression evaluated for its effects.
      bool discard(const clang::Expr* expression) {
        expression = expression->IgnoreParens();
        if (const auto* cleanups = llvm::dyn_cast<clang::ExprWithCleanups>(expression); cleanups != nullptr && cleanups->getNumObjects() == 0 && !cleanups->cleanupsHaveSideEffects()) {
          return discard(cleanups->getSubExpr());
        }

        if (llvm::isa<clang::IntegerLiteral>(expression) || llvm::isa<clang::CXXBoolLiteralExpr>(expression)) {
          return true;
        }

        if (const auto* cast = llvm::dyn_cast<clang::CastExpr>(expression); cast != nullptr && cast->getCastKind() == clang::CK_ToVoid) {
          return discard(cast->getSubExpr());
        }

        // `c ? void() : f()`, as TELAR_CHECK is.
        if (const auto* conditional = llvm::dyn_cast<clang::ConditionalOperator>(expression); conditional != nullptr && conditional->getType()->isVoidType()) {
          const auto yes = newBlock();
          const auto no = newBlock();
          const auto join = newBlock();

          if (!branch(conditional->getCond(), yes, no)) {
            return false;
          }

          for (const auto& [target, arm] : {std::pair{yes, conditional->getTrueExpr()}, std::pair{no, conditional->getFalseExpr()}}) {
            startBlock(target);
            if (!discard(arm)) {
              return false;
            }

            jump(join);
          }

          startBlock(join);
          return true;
        }

        if (const auto* binary = llvm::dyn_cast<clang::BinaryOperator>(expression); binary != nullptr && binary->getOpcode() == clang::BO_Assign) {
          // The right operand is sequenced before the left, and a store evaluates its value first.
          const auto value = operand(binary->getRHS());
          const auto target = value ? place(binary->getLHS()) : std::nullopt;
          if (!target) {
            return false;
          }

          emit("(assign " + *target + " (use " + *value + "))");
          return true;
        }

        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(expression)) {
          return callEffect(*call);
        }

        if (const auto* made = llvm::dyn_cast<clang::CXXNewExpr>(expression)) {
          return placement(*made).has_value();
        }

        return fail(std::string("the expression statement ") + expression->getStmtClassName());
      }

      bool callEffect(const clang::CallExpr& call) {
        // `__builtin_verbose_trap(category, message)`, which TELAR_CHECK expands to: the program stops.
        if (call.getBuiltinCallee() == clang::Builtin::BI__builtin_verbose_trap && call.getNumArgs() == 2) {
          const auto* category = llvm::dyn_cast<clang::StringLiteral>(call.getArg(0)->IgnoreParenImpCasts());
          const auto* message = llvm::dyn_cast<clang::StringLiteral>(call.getArg(1)->IgnoreParenImpCasts());
          if (category == nullptr || message == nullptr) {
            return fail("a verbose trap whose reason is not two string literals");
          }

          terminate({.text = "(trap " + quoted(category->getString().str() + ": " + message->getString().str()) + ")"});
          startBlock(newBlock());
          return true;
        }

        // `p->~T()` of a scalar `T`: its lifetime ends, as `std::destroy_at`'s does.
        if (const auto* destructor = llvm::dyn_cast<clang::CXXPseudoDestructorExpr>(call.getCallee()->IgnoreParens())) {
          const auto type = memType(destructor->getDestroyedType());
          const auto* base = destructor->getBase();
          if (!type || destructor->getDestroyedType()->isReferenceType() || effects(*base)) {
            return fail("a pseudo-destructor of what is not a scalar, or of an object whose evaluation has side effects");
          }

          std::optional<designation> designated;

          if (destructor->isArrow()) {
            if (const auto local = pointerLocal(base)) {
              designated = designation{.local = *local, .offset = 0, .field = false};
            }
          } else {
            designated = object(base);
          }

          if (!designated) {
            return false;
          }

          emit("(kill (at " + std::to_string(designated->local) + " " + std::to_string(designated->offset) + " " + *type + "))");
          return true;
        }

        if (identityArgument(&call) != nullptr) {
          return fail("a std::move or std::forward whose result is discarded");
        }

        // A call that never returns ends the path; tbc-heap has no such function to call.
        if (call.getDirectCallee() != nullptr && call.getDirectCallee()->isNoReturn()) {
          return fail("a call of a function that does not return");
        }

        return callStatement(call, nullptr, {});
      }

      bool statement(const clang::Stmt* statement) {
        if (statement == nullptr || llvm::isa<clang::NullStmt>(statement)) {
          return true;
        }

        if (const auto* compound = llvm::dyn_cast<clang::CompoundStmt>(statement)) {
          return llvm::all_of(compound->body(), [&](const clang::Stmt* child) {
            return this->statement(child);
          });
        }

        // `[[likely]]` and `[[unlikely]]` change the code's layout, not what it does.
        if (const auto* attributed = llvm::dyn_cast<clang::AttributedStmt>(statement)) {
          return this->statement(attributed->getSubStmt());
        }

        if (const auto* returned = llvm::dyn_cast<clang::ReturnStmt>(statement)) {
          const auto* value = returned->getRetValue();

          if (value == nullptr) {
            terminate({.text = "(ret)"});
          } else {
            // A reference is returned as the address of what it designates.
            const auto result = reference_result_ ? address(value) : operand(value);
            if (!result) {
              return false;
            }

            terminate({.text = "(ret " + *result + ")"});
          }

          startBlock(newBlock());
          return true;
        }

        if (const auto* choice = llvm::dyn_cast<clang::IfStmt>(statement)) {
          if (choice->getInit() != nullptr || choice->getConditionVariable() != nullptr || choice->isConsteval()) {
            return fail("an if with an initializer, a condition variable or consteval");
          }

          // `if constexpr` keeps only the branch its constant selects, which is all its instantiation has.
          if (choice->isConstexpr()) {
            const auto known = choice->getCond()->getIntegerConstantExpr(context_);
            if (!known) {
              return fail("an if constexpr whose condition is not a constant");
            }

            return this->statement(known->getBoolValue() ? choice->getThen() : choice->getElse());
          }

          const auto then_block = newBlock();
          const auto else_block = choice->getElse() == nullptr ? std::optional<std::size_t>() : newBlock();
          const auto join = newBlock();

          if (!branch(choice->getCond(), then_block, else_block.value_or(join))) {
            return false;
          }

          startBlock(then_block);
          if (!this->statement(choice->getThen())) {
            return false;
          }

          jump(join);
          if (else_block) {
            startBlock(*else_block);
            if (!this->statement(choice->getElse())) {
              return false;
            }

            jump(join);
          }

          startBlock(join);
          return true;
        }

        if (const auto* expression = llvm::dyn_cast<clang::Expr>(statement)) {
          return discard(expression);
        }

        return fail(std::string("the statement ") + statement->getStmtClassName());
      }

      // The block a target leads to once blocks that only jump are skipped.
      [[nodiscard]] std::size_t resolve(std::size_t index) const {
        for (std::size_t steps = 0; steps < blocks_.size(); ++steps) {
          const auto& item = blocks_[index];
          if (index == 0 || !item.statements.empty() || item.unwind || !item.closed || item.end.kind != terminator::shape::jump || item.end.yes == index) {
            return index;
          }

          index = item.end.yes;
        }

        return index;
      }

      // Skips the blocks that only jump, drops those no path from the entry reaches, and gives each
      // remaining block its number; rejects a reachable fall off the end of a function returning a value.
      std::vector<std::size_t> finish() {
        if (!error_.empty()) {
          return {};
        }

        for (auto& item : blocks_) {
          if (item.end.kind != terminator::shape::other) {
            item.end.yes = resolve(item.end.yes);
            item.end.no = resolve(item.end.no);
          }
        }

        std::vector<bool> reached(blocks_.size(), false);
        llvm::SmallVector<std::size_t, 16> pending{0};

        while (!pending.empty()) {
          const auto index = pending.pop_back_val();
          if (reached[index]) {
            continue;
          }

          reached[index] = true;

          const auto& item = blocks_[index];
          if (item.end.kind != terminator::shape::other) {
            pending.push_back(item.end.yes);
            pending.push_back(item.end.no);
          }

          if (item.unwind) {
            pending.push_back(*item.unwind);
          }
        }

        std::vector<std::size_t> order;

        for (std::size_t index = 0; index < blocks_.size(); ++index) {
          if (!reached[index]) {
            continue;
          }

          if (blocks_[index].end.text == falls_off) {
            fail("a path that falls off the end of a function returning a value");
            return {};
          }

          order.push_back(index);
        }

        return order;
      }

      static std::size_t renumbered(std::size_t index, const std::vector<std::size_t>& order) {
        return static_cast<std::size_t>(std::ranges::find(order, index) - order.begin());
      }

      static std::string render(const terminator& end, const std::vector<std::size_t>& order) {
        switch (end.kind) {
        case terminator::shape::jump:
          return "(goto " + std::to_string(renumbered(end.yes, order)) + ")";
        case terminator::shape::branch:
          return "(branch " + end.text + " " + std::to_string(renumbered(end.yes, order)) + " " + std::to_string(renumbered(end.no, order)) + ")";
        case terminator::shape::other:
          break;
        }

        return end.text;
      }

      clang::ASTContext& context_;
      std::vector<std::string> types_;
      std::size_t params_ = 0;
      std::optional<std::size_t> this_;
      bool reference_result_ = false;
      bool terminates_ = false;
      llvm::DenseMap<const clang::ValueDecl*, std::size_t> locals_;
      std::vector<heap_block> blocks_;
      std::size_t current_ = 0;
      bool open_ = false;
      std::optional<std::size_t> terminate_block_;
      std::vector<const clang::FunctionDecl*> callees_;
      std::string error_;
    };
  }

  std::string lowerToHeap(const clang::FunctionDecl& function, clang::ASTContext& context, std::vector<const clang::FunctionDecl*>& callees) {
    return heap_lowering(context).lower(function, callees);
  }

  heap_emitter::heap_emitter(std::string output)
      : output_(std::move(output)) {}

  void heap_emitter::registerMatchers(clang::ast_matchers::MatchFinder& finder) {
    using namespace clang::ast_matchers;

    finder.addMatcher(functionDecl(isDefinition(), isTemplateInstantiation(), unless(isImplicit())).bind("heap"), this);
  }

  // A root is an instantiation whose point of instantiation is in the unit's own file, where an explicit
  // instantiation names it, wherever its template is defined.
  void heap_emitter::run(const clang::ast_matchers::MatchFinder::MatchResult& result) {
    const auto* function = result.Nodes.getNodeAs<clang::FunctionDecl>("heap");
    if (function == nullptr) {
      return;
    }

    context_ = result.Context;

    const auto& sources = context_->getSourceManager();
    const auto instantiated = function->getPointOfInstantiation();
    if (instantiated.isInvalid() || !sources.isInMainFile(sources.getExpansionLoc(instantiated))) {
      return;
    }

    const auto* canonical = function->getCanonicalDecl();
    if (found_.insert(canonical).second) {
      roots_.push_back(function);
    }
  }

  // The roots, then every function they call, each once, in the order they are found.
  void heap_emitter::onEndOfTranslationUnit() {
    std::error_code error;
    llvm::raw_fd_ostream out(output_, error);

    if (error) {
      llvm::errs() << "tbc: cannot write " << output_ << ": " << error.message() << '\n';
      return;
    }

    for (std::size_t index = 0; index < roots_.size(); ++index) {
      const auto* function = roots_[index];
      const auto* definition = function->getDefinition();
      std::vector<const clang::FunctionDecl*> callees;

      if (definition == nullptr || !definition->doesThisDeclarationHaveABody()) {
        out << "(unsupported " << coreIdentifier(*function, *context_) << " " << heap_lowering::quoted(heap_lowering::heapDisplay(*function, *context_)) << " \"a function whose body the unit does not have\")\n";
        continue;
      }

      out << lowerToHeap(*definition, *context_, callees) << '\n';
      for (const auto* callee : callees) {
        if (found_.insert(callee->getCanonicalDecl()).second) {
          roots_.push_back(callee);
        }
      }
    }

    roots_.clear();
    found_.clear();
  }
}
