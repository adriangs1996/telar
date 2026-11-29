#include "core_lowering.hpp"

#include <clang/AST/DeclCXX.h>
#include <clang/AST/Expr.h>
#include <clang/AST/ExprCXX.h>
#include <clang/AST/GlobalDecl.h>
#include <clang/AST/Mangle.h>
#include <clang/AST/Stmt.h>
#include <clang/Basic/SourceManager.h>
#include <llvm/ADT/DenseMap.h>
#include <llvm/ADT/StringExtras.h>
#include <llvm/Support/raw_ostream.h>

#include <algorithm>
#include <cctype>
#include <cstddef>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <vector>

namespace tbc_lint {
  namespace {
    // A function's lowering, as rustc builds MIR: one local per variable, parameter and temporary, and
    // a basic block wherever control joins. Expressions with side effects inside other expressions,
    // calls, members, globals and pointers that do not designate an integer local are not in tbc-core
    // yet; a function that uses them is unsupported, with the first such construct as the reason.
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

        out << "(func " << name << " " << display << " (locals";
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

    private:
      struct block {
        std::vector<std::string> statements;
        std::string terminator;
      };

      struct loop {
        std::size_t next;
        std::size_t exit;
        std::size_t depth;
      };

      // The function's mangled name, which tells overloads apart and spells nothing tbc-core's reader
      // treats specially; `main` and a C function keep their own. `main` and a function of internal
      // linkage share it with others of other units, so their identifier names the unit too, in
      // characters tbc-core's reader keeps in one atom. The emitter tells apart what still collides
      // within a unit, as the closures one numbering names alike.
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

        if (!function.isExternallyVisible() || function.isMain()) {
          const auto& sources = context_.getSourceManager();
          const auto unit = sources.getFileEntryRefForID(sources.getMainFileID());

          out << '@';
          for (const char character : unit ? unit->getName() : llvm::StringRef("unit")) {
            out << (std::isspace(static_cast<unsigned char>(character)) != 0 || character == '(' || character == ')' || character == '"' || character == ';' ? '_' : character);
          }
        }

        return name;
      }

      // Text between quotes, which tbc-core's reader ends at the next quote.
      static std::string quoted(std::string text) {
        std::ranges::replace(text, '"', '\'');
        return "\"" + text + "\"";
      }

      void lowerFunction(const clang::FunctionDecl& function) {
        if (llvm::isa<clang::CXXMethodDecl>(function)) {
          fail("a member function");
          return;
        }

        const auto result = function.getReturnType();
        if (!result->isVoidType() && !result->isIntegerType()) {
          fail("a result that is not an integer");
          return;
        }

        for (const auto* parameter : function.parameters()) {
          const auto type = intType(parameter->getType());
          if (!type) {
            fail("a parameter that is not an integer passed by value");
            return;
          }

          locals_[parameter] = addLocal(*type);
        }

        params_ = types_.size();
        blocks_.emplace_back();
        open_ = true;
        scopes_.emplace_back();
        if (!statement(function.getBody())) {
          return;
        }

        // Falling off the end returns from a void function and from main, which returns 0; from any
        // other function it is undefined, which the checker rejects wherever control can reach it.
        if (open_) {
          terminate(result->isVoidType() || function.isMain() ? "(ret (const 0))" : "(unreachable)");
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

      std::optional<std::string> intType(clang::QualType type) const {
        if (!type->isIntegerType() || type->isEnumeralType()) {
          return std::nullopt;
        }

        const auto bits = context_.getIntWidth(type);

        return "(int " + std::to_string(bits) + (type->isSignedIntegerType() ? " signed)" : " unsigned)");
      }

      // The kind of a reference or a pointer to an integer.
      static std::optional<std::string> refKind(clang::QualType type) {
        if (!type->isReferenceType() && !type->isPointerType()) {
          return std::nullopt;
        }

        const auto pointee = type->getPointeeType();
        if (!pointee->isIntegerType() || pointee->isEnumeralType()) {
          return std::nullopt;
        }

        return pointee.isConstQualified() ? "shared" : "unique";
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

      static std::string var(unsigned local) {
        return "(var " + std::to_string(local) + ")";
      }

      static std::string deref(unsigned local) {
        return "(deref " + std::to_string(local) + ")";
      }

      std::optional<unsigned> localOf(const clang::Expr* expression) {
        const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(expression->IgnoreParens());
        const auto* variable = reference == nullptr ? nullptr : llvm::dyn_cast<clang::VarDecl>(reference->getDecl());
        const auto found = variable == nullptr ? locals_.end() : locals_.find(variable);
        if (found == locals_.end()) {
          fail("a variable that is not a local or a parameter");
          return std::nullopt;
        }

        return found->second;
      }

      static const clang::Expr* withoutNoOp(const clang::Expr* expression) {
        expression = expression->IgnoreParens();
        while (const auto* cast = llvm::dyn_cast<clang::ImplicitCastExpr>(expression)) {
          if (cast->getCastKind() != clang::CK_NoOp) {
            break;
          }

          expression = cast->getSubExpr()->IgnoreParens();
        }

        return expression;
      }

      // The place an lvalue designates: a local, what a reference local designates, or what a pointer
      // local points to.
      std::optional<std::string> place(const clang::Expr* expression) {
        expression = withoutNoOp(expression);
        if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(expression)) {
          const auto local = localOf(reference);
          if (!local) {
            return std::nullopt;
          }

          return reference->getDecl()->getType()->isReferenceType() ? deref(*local) : var(*local);
        }

        if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(expression); unary != nullptr && unary->getOpcode() == clang::UO_Deref) {
          const auto* pointer = unary->getSubExpr()->IgnoreParenImpCasts();
          const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(pointer);
          if (reference == nullptr || !reference->getDecl()->getType()->isPointerType()) {
            fail("a dereference of what is not a pointer local");
            return std::nullopt;
          }

          const auto local = localOf(reference);
          if (!local) {
            return std::nullopt;
          }

          return deref(*local);
        }

        fail(std::string("the place ") + expression->getStmtClassName());
        return std::nullopt;
      }

      std::optional<std::string> temporary(clang::QualType type, const std::string& rvalue) {
        const auto core = intType(type);
        if (!core) {
          fail("a value that is not an integer");
          return std::nullopt;
        }

        const auto local = addLocal(*core);

        emit("(assign " + var(local) + " " + rvalue + ")");
        return "(copy " + var(local) + ")";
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

      // An integer operand: a constant, a copy of a place, or a temporary holding the value of a
      // computation.
      std::optional<std::string> operand(const clang::Expr* expression) {
        expression = expression->IgnoreParens();
        // A constant expression is its value in its own type, as MIR folds it: `3` converted to long
        // is the constant 3 of type long.
        if (expression->getType()->isIntegerType() && !expression->isValueDependent()) {
          if (const auto value = expression->getIntegerConstantExpr(context_)) {
            return "(const " + llvm::toString(*value, 10) + ")";
          }
        }

        if (const auto* cast = llvm::dyn_cast<clang::CastExpr>(expression)) {
          return conversion(*cast);
        }

        if (const auto* binary = llvm::dyn_cast<clang::BinaryOperator>(expression)) {
          return binaryValue(*binary);
        }

        if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(expression)) {
          return unaryValue(*unary);
        }

        if (const auto* conditional = llvm::dyn_cast<clang::ConditionalOperator>(expression)) {
          return choice(conditional->getCond(), conditional->getTrueExpr(), conditional->getFalseExpr(), conditional->getType());
        }

        fail(std::string("the expression ") + expression->getStmtClassName());
        return std::nullopt;
      }

      std::optional<std::string> conversion(const clang::CastExpr& cast) {
        const auto* source = cast.getSubExpr();

        switch (cast.getCastKind()) {
        case clang::CK_LValueToRValue: {
          if (!cast.getType()->isIntegerType()) {
            fail("a value that is not an integer");
            return std::nullopt;
          }

          const auto read = place(source);
          if (!read) {
            return std::nullopt;
          }

          return "(copy " + *read + ")";
        }
        case clang::CK_NoOp:
          return operand(source);
        case clang::CK_IntegralCast: {
          const auto value = operand(source);
          const auto type = intType(cast.getType());
          if (!value) {
            return std::nullopt;
          }

          if (!type) {
            return missing("a value that is not an integer");
          }

          return temporary(cast.getType(), "(cast " + *type + " " + *value + ")");
        }
        case clang::CK_IntegralToBoolean: {
          const auto value = operand(source);
          const auto type = intType(source->getType());
          if (!value) {
            return std::nullopt;
          }

          if (!type) {
            return missing("a value that is not an integer");
          }

          return temporary(cast.getType(), "(binop ne " + *type + " " + *value + " (const 0))");
        }
        default:
          fail(std::string("the conversion ") + cast.getCastKindName());
          return std::nullopt;
        }
      }

      std::optional<std::string> binaryValue(const clang::BinaryOperator& binary) {
        if (binary.getOpcode() == clang::BO_LAnd || binary.getOpcode() == clang::BO_LOr) {
          const bool conjunction = binary.getOpcode() == clang::BO_LAnd;

          // `a && b` is `a ? b : false`, and `a || b` is `a ? true : b`.
          return conjunction ? choice(binary.getLHS(), binary.getRHS(), nullptr, binary.getType()) : choice(binary.getLHS(), nullptr, binary.getRHS(), binary.getType());
        }

        bool swap = false;
        const auto op = binaryOp(binary.getOpcode(), swap);
        if (!op) {
          fail(std::string("the operator ") + binary.getOpcodeStr().str());
          return std::nullopt;
        }

        const bool comparison = binary.isComparisonOp();
        const auto type = intType(comparison ? binary.getLHS()->getType() : binary.getType());
        const auto left = operand(binary.getLHS());
        const auto right = left ? operand(binary.getRHS()) : std::nullopt;
        if (!type) {
          return missing("a value that is not an integer");
        }

        if (!left || !right) {
          return std::nullopt;
        }

        return temporary(binary.getType(), "(binop " + *op + " " + *type + " " + (swap ? *right + " " + *left : *left + " " + *right) + ")");
      }

      std::optional<std::string> unaryValue(const clang::UnaryOperator& unary) {
        const auto* source = unary.getSubExpr();

        switch (unary.getOpcode()) {
        case clang::UO_Plus:
          return operand(source);
        case clang::UO_Minus: {
          const auto value = operand(source);
          const auto type = intType(unary.getType());
          if (!value) {
            return std::nullopt;
          }

          if (!type) {
            return missing("a value that is not an integer");
          }

          return temporary(unary.getType(), "(binop sub " + *type + " (const 0) " + *value + ")");
        }
        case clang::UO_LNot: {
          const auto value = operand(source);
          const auto type = intType(source->getType());
          if (!value) {
            return std::nullopt;
          }

          if (!type) {
            return missing("a value that is not an integer");
          }

          return temporary(unary.getType(), "(binop eq " + *type + " " + *value + " (const 0))");
        }
        default:
          fail(std::string("the operator ") + clang::UnaryOperator::getOpcodeStr(unary.getOpcode()).str() + " inside an expression");
          return std::nullopt;
        }
      }

      // `condition ? yes : no` into a temporary; a missing branch is the constant `true` or `false` of
      // a logical operator.
      std::optional<std::string> choice(const clang::Expr* condition, const clang::Expr* yes, const clang::Expr* no, clang::QualType type) {
        const auto core = intType(type);
        if (!core) {
          fail("a value that is not an integer");
          return std::nullopt;
        }

        const auto local = addLocal(*core);
        const auto then_block = newBlock();
        const auto else_block = newBlock();
        const auto join = newBlock();

        if (!branch(condition, then_block, else_block)) {
          return std::nullopt;
        }

        for (const auto& [target, value, constant] : {std::tuple{then_block, yes, "(const 1)"}, std::tuple{else_block, no, "(const 0)"}}) {
          startBlock(target);

          const auto lowered = value == nullptr ? std::optional<std::string>(constant) : operand(value);
          if (!lowered) {
            return std::nullopt;
          }

          emit("(assign " + var(local) + " (use " + *lowered + "))");
          terminate("(goto " + std::to_string(join) + ")");
        }

        startBlock(join);
        return "(copy " + var(local) + ")";
      }

      bool branch(const clang::Expr* condition, std::size_t yes, std::size_t no) {
        const auto value = operand(condition);
        if (!value) {
          return false;
        }

        terminate("(branch " + *value + " " + std::to_string(yes) + " " + std::to_string(no) + ")");
        return true;
      }

      // The value a pointer local or a reference local takes: the address of an integer local, or a copy
      // of another pointer local with the same kind.
      bool pointerValue(unsigned target, const std::string& kind, const clang::Expr* value) {
        value = withoutNoOp(value);
        if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(value); unary != nullptr && unary->getOpcode() == clang::UO_AddrOf) {
          const auto designated = place(unary->getSubExpr());
          if (!designated) {
            return false;
          }

          return borrowInto(target, kind, *designated);
        }

        if (const auto* cast = llvm::dyn_cast<clang::ImplicitCastExpr>(value); cast != nullptr && cast->getCastKind() == clang::CK_LValueToRValue) {
          const auto* source = withoutNoOp(cast->getSubExpr());
          const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(source);
          if (reference != nullptr && reference->getDecl()->getType()->isPointerType() && refKind(reference->getDecl()->getType()) == kind) {
            const auto local = localOf(reference);
            if (!local) {
              return false;
            }

            emit("(assign " + var(target) + " (use (copy " + var(*local) + ")))");
            return true;
          }
        }

        return fail("a pointer that does not designate an integer local");
      }

      bool borrowInto(unsigned target, const std::string& kind, const std::string& designated) {
        if (!designated.starts_with("(var ")) {
          return fail("a reborrow through a reference");
        }

        // "(var N)" names the local; the borrow takes its index.
        emit("(assign " + var(target) + " (borrow " + kind + " " + designated.substr(5) + ")");
        return true;
      }

      bool declaration(const clang::VarDecl& variable) {
        if (!variable.hasLocalStorage()) {
          return fail("a static or external variable");
        }

        const auto type = variable.getType();
        const auto kind = refKind(type);
        const auto integer = intType(type);
        if (!kind && !integer) {
          return fail("a local that is not an integer or a reference to one");
        }

        const auto local = addLocal(kind ? "(ref " + *kind + ")" : *integer);

        locals_[&variable] = local;
        scopes_.back().push_back(local);
        emit("(live " + std::to_string(local) + ")");
        if (!variable.hasInit()) {
          return !type->isReferenceType() || fail("a reference without an initializer");
        }

        const auto* init = variable.getInit();
        if (type->isReferenceType()) {
          const auto designated = place(init);

          return designated && borrowInto(local, *kind, *designated);
        }

        if (type->isPointerType()) {
          return pointerValue(local, *kind, init);
        }

        const auto value = operand(init);
        if (!value) {
          return false;
        }

        emit("(assign " + var(local) + " (use " + *value + "))");
        return true;
      }

      // `place = value`, `place op= value`, `++place` and `place++` as statements.
      bool assignment(const clang::Expr* expression) {
        expression = expression->IgnoreParens();
        if (const auto* compound = llvm::dyn_cast<clang::CompoundAssignOperator>(expression)) {
          bool swap = false;
          const auto op = binaryOp(clang::BinaryOperator::getOpForCompoundAssignment(compound->getOpcode()), swap);
          const auto target = place(compound->getLHS());
          const auto computed = intType(compound->getComputationResultType());
          const auto stored = intType(compound->getLHS()->getType());
          if (!op || !target || !computed || !stored) {
            return fail("a compound assignment tbc-core does not have");
          }

          const auto left = temporary(compound->getComputationResultType(), "(cast " + *computed + " (copy " + *target + "))");
          const auto right = left ? operand(compound->getRHS()) : std::nullopt;
          const auto result = right ? temporary(compound->getComputationResultType(), "(binop " + *op + " " + *computed + " " + *left + " " + *right + ")") : std::nullopt;
          if (!result) {
            return false;
          }

          emit("(assign " + *target + " " + convert(*result, *computed, compound->getLHS()->getType()) + ")");
          return true;
        }

        if (const auto* binary = llvm::dyn_cast<clang::BinaryOperator>(expression); binary != nullptr && binary->getOpcode() == clang::BO_Assign) {
          const auto target = place(binary->getLHS());
          if (!target) {
            return false;
          }

          if (binary->getLHS()->getType()->isPointerType()) {
            const auto kind = refKind(binary->getLHS()->getType());

            return target->starts_with("(var ") && kind ? pointerValue(static_cast<unsigned>(std::stoul(target->substr(5))), *kind, binary->getRHS()) : fail("a pointer that does not designate an integer local");
          }

          const auto value = operand(binary->getRHS());
          if (!value) {
            return false;
          }

          emit("(assign " + *target + " (use " + *value + "))");
          return true;
        }

        if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(expression); unary != nullptr && unary->isIncrementDecrementOp()) {
          const auto target = place(unary->getSubExpr());
          const auto type = intType(unary->getSubExpr()->getType());
          if (!target || !type) {
            return fail("an increment of what is not an integer");
          }

          if (unary->getSubExpr()->getType()->isBooleanType()) {
            return fail("an increment of a bool");
          }

          emit("(assign " + *target + " (binop " + (unary->isIncrementOp() ? "add " : "sub ") + *type + " (copy " + *target + ") (const 1)))");
          return true;
        }

        const auto value = operand(expression);

        return value.has_value();
      }

      // The rvalue that converts `value`, an integer of type `from`, to `to`: a bool is whether it is
      // not zero, as C++ converts to bool, and any other integer wraps.
      std::string convert(const std::string& value, const std::string& from, clang::QualType to) const {
        if (to->isBooleanType()) {
          return "(binop ne " + from + " " + value + " (const 0))";
        }

        return "(cast " + intType(to).value_or("(int 64 signed)") + " " + value + ")";
      }

      void leaveScopes(std::size_t depth) {
        for (auto scope = scopes_.size(); scope > depth; --scope) {
          const auto& locals = scopes_[scope - 1];

          for (auto local = locals.rbegin(); local != locals.rend(); ++local) {
            emit("(dead " + std::to_string(*local) + ")");
          }
        }
      }

      void popScope() {
        leaveScopes(scopes_.size() - 1);
        scopes_.pop_back();
      }

      bool loopBody(const clang::Stmt* body, std::size_t next, std::size_t exit) {
        loops_.push_back({.next = next, .exit = exit, .depth = scopes_.size()});

        const bool lowered = statement(body);

        loops_.pop_back();
        terminate("(goto " + std::to_string(next) + ")");
        return lowered;
      }

      bool statement(const clang::Stmt* statement) {
        if (statement == nullptr || llvm::isa<clang::NullStmt>(statement)) {
          return true;
        }

        if (const auto* compound = llvm::dyn_cast<clang::CompoundStmt>(statement)) {
          scopes_.emplace_back();
          for (const auto* child : compound->body()) {
            if (!this->statement(child)) {
              return false;
            }
          }

          popScope();
          return true;
        }

        if (const auto* declarations = llvm::dyn_cast<clang::DeclStmt>(statement)) {
          for (const auto* declared : declarations->decls()) {
            const auto* variable = llvm::dyn_cast<clang::VarDecl>(declared);
            if (variable == nullptr || !declaration(*variable)) {
              return variable == nullptr ? fail("a declaration that is not a variable") : false;
            }
          }

          return true;
        }

        if (const auto* returned = llvm::dyn_cast<clang::ReturnStmt>(statement)) {
          const auto value = returned->getRetValue() == nullptr ? std::optional<std::string>("(const 0)") : operand(returned->getRetValue());
          if (!value) {
            return false;
          }

          terminate("(ret " + *value + ")");
          startBlock(newBlock());
          return true;
        }

        if (const auto* choice = llvm::dyn_cast<clang::IfStmt>(statement)) {
          if (choice->getInit() != nullptr || choice->getConditionVariable() != nullptr || choice->isConsteval()) {
            return fail("an if with an initializer");
          }

          const auto then_block = newBlock();
          const auto else_block = newBlock();
          const auto join = newBlock();

          if (!branch(choice->getCond(), then_block, choice->getElse() == nullptr ? join : else_block)) {
            return false;
          }

          for (const auto& [target, branch_statement] : {std::pair{then_block, choice->getThen()}, std::pair{else_block, choice->getElse()}}) {
            startBlock(target);
            scopes_.emplace_back();
            if (!this->statement(branch_statement)) {
              return false;
            }

            popScope();
            terminate("(goto " + std::to_string(join) + ")");
          }

          startBlock(join);
          return true;
        }

        if (const auto* loop = llvm::dyn_cast<clang::WhileStmt>(statement)) {
          if (loop->getConditionVariable() != nullptr) {
            return fail("a while with a condition variable");
          }

          const auto header = newBlock();
          const auto body = newBlock();
          const auto exit = newBlock();

          terminate("(goto " + std::to_string(header) + ")");
          startBlock(header);
          if (!branch(loop->getCond(), body, exit)) {
            return false;
          }

          startBlock(body);
          if (!loopBody(loop->getBody(), header, exit)) {
            return false;
          }

          startBlock(exit);
          return true;
        }

        if (const auto* loop = llvm::dyn_cast<clang::DoStmt>(statement)) {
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

        if (const auto* loop = llvm::dyn_cast<clang::ForStmt>(statement)) {
          if (loop->getConditionVariable() != nullptr) {
            return fail("a for with a condition variable");
          }

          scopes_.emplace_back();
          if (!this->statement(loop->getInit())) {
            return false;
          }

          const auto header = newBlock();
          const auto body = newBlock();
          const auto step = newBlock();
          const auto exit = newBlock();

          terminate("(goto " + std::to_string(header) + ")");
          startBlock(header);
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
          if (loop->getInc() != nullptr && !assignment(loop->getInc())) {
            return false;
          }

          terminate("(goto " + std::to_string(header) + ")");
          startBlock(exit);
          popScope();
          return true;
        }

        if (llvm::isa<clang::BreakStmt>(statement) || llvm::isa<clang::ContinueStmt>(statement)) {
          if (loops_.empty()) {
            return fail("a break outside a loop");
          }

          const auto& target = loops_.back();

          leaveScopes(target.depth);
          terminate("(goto " + std::to_string(llvm::isa<clang::BreakStmt>(statement) ? target.exit : target.next) + ")");
          startBlock(newBlock());
          return true;
        }

        if (const auto* expression = llvm::dyn_cast<clang::Expr>(statement)) {
          return assignment(expression);
        }

        return fail(std::string("the statement ") + statement->getStmtClassName());
      }

      clang::ASTContext& context_;
      std::vector<std::string> types_;
      std::size_t params_ = 0;
      llvm::DenseMap<const clang::VarDecl*, unsigned> locals_;
      std::vector<block> blocks_;
      std::size_t current_ = 0;
      bool open_ = false;
      std::vector<std::vector<unsigned>> scopes_;
      std::vector<loop> loops_;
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

  core_emitter::core_emitter(std::string output)
      : output_(std::move(output)) {}

  void core_emitter::registerMatchers(clang::ast_matchers::MatchFinder& finder) {
    using namespace clang::ast_matchers;

    finder.addMatcher(functionDecl(isDefinition(), isExpansionInMainFile(), unless(isImplicit())).bind("core"), this);
  }

  void core_emitter::run(const clang::ast_matchers::MatchFinder::MatchResult& result) {
    const auto* function = result.Nodes.getNodeAs<clang::FunctionDecl>("core");
    // A template is lowered where it is instantiated, which tbc-core does not do yet.
    if (function == nullptr || function->isDependentContext() || function->isTemplateInstantiation()) {
      return;
    }

    // `(func ID ...` or `(unsupported ID ...`: an ID the unit already used takes the next number.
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
