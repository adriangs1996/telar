#include "core_lowering.hpp"

#include "view_type.hpp"

#include <clang/AST/DeclCXX.h>
#include <clang/AST/Expr.h>
#include <clang/AST/ExprCXX.h>
#include <clang/AST/GlobalDecl.h>
#include <clang/AST/Mangle.h>
#include <clang/AST/Stmt.h>
#include <clang/Basic/SourceManager.h>
#include <llvm/ADT/DenseMap.h>
#include <llvm/ADT/STLExtras.h>
#include <llvm/ADT/SmallPtrSet.h>
#include <llvm/ADT/SmallVector.h>
#include <llvm/ADT/StringExtras.h>
#include <llvm/Support/raw_ostream.h>

#include <algorithm>
#include <cctype>
#include <cstddef>
#include <map>
#include <memory>
#include <optional>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

namespace tbc_lint {
  namespace {
    // A function's lowering, as rustc builds MIR: one local per variable, parameter and temporary, and
    // a basic block wherever control joins. Expressions with side effects inside other expressions,
    // calls, members, globals and pointers that do not designate an integer local are not in tbc-core
    // yet; a function that uses them is unsupported, with the first such construct as the reason.
    // A field of `this` as the chain of fields that names it, `this->a.b` as {a, b}.
    using field_path = std::vector<const clang::FieldDecl*>;

    // The type of an object: a zero-bit integer, which holds only 0, so the storage is all there is.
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

      // The function's mangled name, which tells overloads apart and spells nothing tbc-core's reader
      // treats specially; `main` and a C function keep their own. `main` and a function of internal
      // linkage share it with others of other units, and so does a weak definition, one candidate the
      // linker may replace with another unit's: their identifier names the unit too, in characters
      // tbc-core's reader keeps in one atom. The emitter tells apart what still collides within a
      // unit, as the closures one numbering names alike.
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

        return name;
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

      // The integer fields of `this` a method reaches: those its body names and those of the methods
      // it calls on `this`, in a fixed order; none when it uses `this` in any other way.
      // The fields `this->a.b.c` names, outermost first, or none when the member is not a chain of
      // fields of `this`.
      static std::optional<field_path> fieldPath(const clang::MemberExpr& member) {
        field_path path;
        const clang::Expr* base = &member;

        while (const auto* step = llvm::dyn_cast<clang::MemberExpr>(base)) {
          // A field of a union shares its bytes with the others, one that is a reference or a pointer
          // reaches beyond the object, and a mutable one may change under a `&self`. A field of an
          // object with a virtual base may lie in it, at an offset its vtable gives.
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
              if (path->back()->isBitField() || !valueType(path->back()->getType())) {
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

        // One field and one of its own fields would be two borrows of the same bytes.
        for (const auto& outer : fields) {
          for (const auto& inner : fields) {
            if (&outer != &inner && outer.size() < inner.size() && std::equal(outer.begin(), outer.end(), inner.begin())) {
              return std::nullopt;
            }
          }
        }

        // Declaration order, which every caller and the method agree on.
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

      // The borrow a method takes of a field: `&` in a const method unless the field is mutable, and
      // of a const field; `&mut` otherwise.
      static std::string fieldKind(const clang::CXXMethodDecl& method, const field_path& path) {
        const bool constant = llvm::any_of(path, [](const clang::FieldDecl* field) {
          return field->getType().isConstQualified();
        });

        const bool mutable_field = llvm::any_of(path, [](const clang::FieldDecl* field) {
          return field->isMutable();
        });

        return constant || (method.isConst() && !mutable_field) ? "shared" : "unique";
      }

      void lowerFunction(const clang::FunctionDecl& function) {
        // A defaulted function's body is the compiler's, which the AST does not spell.
        if (function.isDefaulted() || function.getBody() == nullptr) {
          fail("a function whose body the compiler writes");
          return;
        }

        // A method reaches its object through the integer fields it names: each is a referent passed
        // in and borrowed on entry, `&` in a const method and `&mut` otherwise, as Rust's `&self` and
        // `&mut self` are, each field its own location as Tree Borrows keeps them.
        std::vector<field_path> fields;
        const auto* self = llvm::dyn_cast<clang::CXXMethodDecl>(&function);
        if (self != nullptr && !self->isInstance()) {
          self = nullptr;
        }

        if (const auto* method = self) {
          if (llvm::isa<clang::CXXConstructorDecl>(method) || llvm::isa<clang::CXXDestructorDecl>(method) || method->getParent()->isLambda()) {
            fail("a constructor, a destructor or a lambda");
            return;
          }

          // The object of a class with a virtual function or a virtual base holds a vtable pointer,
          // which the code reads to find a virtual base, and which no field passed in stands for.
          if (method->getParent()->isPolymorphic() || method->getParent()->getNumVBases() != 0) {
            fail("a method of a class with a virtual function or a virtual base");
            return;
          }

          const auto named = thisFields(*method);
          if (!named) {
            fail("a use of this other than its integer fields and its methods");
            return;
          }

          fields = *named;
        }

        const auto result = function.getReturnType();
        if (!result->isVoidType() && !valueType(result)) {
          fail("a result that is not an integer or an object");
          return;
        }

        // A reference to an integer is a parameter of its referent's value and a borrow of it on
        // entry, as Rust's `&T` and `&mut T` arguments are: the referent is valid, and the caller
        // touches it in no other way until the call returns, as the protector of a Rust argument
        // makes it.
        llvm::SmallVector<std::tuple<const clang::ParmVarDecl*, unsigned, std::string>, 4> referents;

        for (const auto* parameter : function.parameters()) {
          const auto parameter_type = parameter->getType();
          const auto kind = referenceKind(parameter_type);
          const auto type = valueType(kind ? parameter_type.getNonReferenceType() : parameter_type);
          if (!type) {
            fail("a parameter that is not an integer or an object passed by value or by reference");
            return;
          }

          const auto local = addLocal(*type);

          if (kind) {
            referents.emplace_back(parameter, local, *kind);
          } else {
            locals_[parameter] = local;
          }
        }

        llvm::SmallVector<std::pair<unsigned, std::string>, 4> field_referents;

        for (const auto& field : fields) {
          const auto type = valueType(field.back()->getType());
          if (!type) {
            fail("a field tbc-core does not hold");
            return;
          }

          field_referents.emplace_back(addLocal(*type), fieldKind(*self, field));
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

        for (const auto& [parameter, referent, kind] : referents) {
          const auto reference = addLocal("(ref " + kind + ")");

          locals_[parameter] = reference;
          emit("(assign " + var(reference) + " (borrow " + kind + " " + std::to_string(referent) + "))");
        }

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

      [[nodiscard]] std::optional<std::string> intType(clang::QualType type) const {
        // A volatile access is one the program sees, which tbc-core reads as a plain one.
        if (type.isVolatileQualified()) {
          return std::nullopt;
        }

        // An enumeration with a fixed underlying type holds every value of that type, as a C++
        // scoped enumeration does; one without may hold fewer, which tbc-core cannot say.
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

      // A record of plain data: integers, enumerations, floating values and records of them, without a
      // pointer, a reference, a virtual function, a destructor that does anything, or an annotation
      // that it manages what it holds. Such a record reaches nothing beyond its own bytes.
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

      // An object tbc-core holds without seeing into it: a record of plain data, which borrows
      // nothing. Its storage and permissions are a local's, its value one tbc-core never reads, and
      // what it does it does in the calls it is given to. Its destructor is trivial, so tbc-core omits
      // it, and a dead local stays dead to every reference. A copy or a move of it is a constructor's
      // or an assignment operator's call in the code, trivial or not, so the lowering writes it.
      // A volatile one is accessed otherwise than tbc-core says.
      [[nodiscard]] std::optional<std::string> objectType(clang::QualType type) const {
        const auto* record = type->getAsCXXRecordDecl();
        if (record == nullptr || type.isVolatileQualified() || !plainRecord(*record)) {
          return std::nullopt;
        }

        return std::string(object_type);
      }

      // A value a local holds: an integer or an object.
      [[nodiscard]] std::optional<std::string> valueType(clang::QualType type) const {
        if (auto integer = intType(type)) {
          return integer;
        }

        return objectType(type);
      }

      // The kind of a reference to a value: `&` to const, `&mut` otherwise.
      [[nodiscard]] std::optional<std::string> referenceKind(clang::QualType type) const {
        if (!type->isReferenceType() || !valueType(type.getNonReferenceType())) {
          return std::nullopt;
        }

        return type.getNonReferenceType().isConstQualified() ? "shared" : "unique";
      }

      // The kind of a reference or a pointer to an integer.
      static std::optional<std::string> refKind(clang::QualType type) {
        if (!type->isReferenceType() && !type->isPointerType()) {
          return std::nullopt;
        }

        const auto pointee = type->getPointeeType();
        if (!pointee->isIntegerType() || pointee->isEnumeralType() || pointee.isVolatileQualified()) {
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

        if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(expression); const auto path = member != nullptr ? fieldPath(*member) : std::nullopt) {
          const auto found = fields_.find(*path);
          if (found == fields_.end()) {
            fail("a field of this that is not an integer");
            return std::nullopt;
          }

          return deref(found->second);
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

      // Whether evaluating the expression calls a function: a call that is neither a builtin, which
      // the code folds, nor inside a constant expression, whose value the code holds.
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

      // An integer operand: a constant, a copy of a place, or a temporary holding the value of a
      // computation.
      std::optional<std::string> operand(const clang::Expr* expression) {
        expression = expression->IgnoreParens();
        // A constant expression is its value in its own type, as MIR folds it: `3` converted to long
        // is the constant 3 of type long.
        // A scoped enumerator is no integer constant expression to Clang, but a constant all the same.
        if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(expression)) {
          if (const auto* enumerator = llvm::dyn_cast<clang::EnumConstantDecl>(reference->getDecl()); enumerator != nullptr && intType(expression->getType())) {
            return "(const " + llvm::toString(enumerator->getInitVal(), 10) + ")";
          }
        }

        // A call outside a constant expression is one the code makes, constexpr or not, so it is not
        // folded.
        if (intType(expression->getType()) && !expression->isValueDependent() && !callsAtRuntime(*expression)) {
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

        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(expression)) {
          return callValue(*call);
        }

        if (const auto* cleanups = llvm::dyn_cast<clang::ExprWithCleanups>(expression)) {
          return operand(cleanups->getSubExpr());
        }

        // An object in a place that wants a value, as a statement that makes one and drops it.
        if (objectType(expression->getType())) {
          const auto local = object(expression);
          if (!local) {
            return std::nullopt;
          }

          return "(copy " + var(*local) + ")";
        }

        fail(std::string("the expression ") + expression->getStmtClassName());
        return std::nullopt;
      }

      // An argument passed to a reference parameter of `kind`: the reference local that designates
      // its place, borrowed into a temporary when the place is a local.
      std::optional<std::string> referenceArgument(const clang::Expr* argument, const std::string& kind) {
        // A temporary bound to the reference is a local of its own.
        if (objectType(argument->getType()) && !argument->isGLValue()) {
          const auto temporary = object(argument);
          if (!temporary) {
            return std::nullopt;
          }

          const auto reference = addLocal("(ref " + kind + ")");

          emit("(assign " + var(reference) + " (borrow " + kind + " " + std::to_string(*temporary) + "))");
          return "(" + kind + " " + std::to_string(reference) + ")";
        }

        if (const auto* materialized = llvm::dyn_cast<clang::MaterializeTemporaryExpr>(withoutNoOp(argument))) {
          return referenceArgument(materialized->getSubExpr(), kind);
        }

        const auto designated = place(argument);
        if (!designated) {
          return std::nullopt;
        }

        if (designated->starts_with("(deref ")) {
          return "(" + kind + " " + designated->substr(7, designated->size() - 8) + ")";
        }

        const auto reference = addLocal("(ref " + kind + ")");

        if (!borrowInto(reference, kind, *designated)) {
          return std::nullopt;
        }

        return "(" + kind + " " + std::to_string(reference) + ")";
      }

      // The arguments of a call: a receiver, if any, then one per parameter. Values first, then the
      // references, as binding a C++ reference accesses nothing: a call borrows its arguments' places
      // only once every value is computed. An object passed by value is a temporary the call takes.
      std::optional<std::string> callArguments(const clang::FunctionDecl& callee, const clang::Expr* receiver, const std::string& receiver_kind, llvm::ArrayRef<const clang::Expr*> passed) {
        const auto count = passed.size() + (receiver != nullptr ? 1 : 0);
        std::vector<const clang::Expr*> expressions;
        std::vector<std::optional<std::string>> kinds;
        std::vector<std::string> values(count);

        if (receiver != nullptr) {
          expressions.push_back(receiver);
          kinds.emplace_back(receiver_kind);
        }

        for (std::size_t index = 0; index < passed.size(); ++index) {
          if (index >= callee.getNumParams()) {
            return missing("a call with more arguments than parameters");
          }

          const auto parameter = callee.getParamDecl(static_cast<unsigned>(index))->getType();

          expressions.push_back(passed[index]);
          kinds.push_back(referenceKind(parameter));
          if (!kinds.back() && !valueType(parameter)) {
            return missing("a call with an argument that is not an integer or an object passed by value or by reference");
          }
        }

        for (std::size_t index = 0; index < count; ++index) {
          if (kinds[index]) {
            continue;
          }

          if (objectType(expressions[index]->getType())) {
            const auto temporary = object(expressions[index]);
            if (!temporary) {
              return std::nullopt;
            }

            values[index] = "(copy " + var(*temporary) + ")";
            continue;
          }

          const auto value = operand(expressions[index]);
          if (!value) {
            return std::nullopt;
          }

          // A value read from a place is copied before the call borrows anything, as C++ computes
          // every argument before the call begins.
          if (value->starts_with("(copy ")) {
            const auto copied = temporary(expressions[index]->getType(), "(use " + *value + ")");
            if (!copied) {
              return std::nullopt;
            }

            values[index] = *copied;
          } else {
            values[index] = *value;
          }
        }

        std::string arguments;

        for (std::size_t index = 0; index < count; ++index) {
          if (const auto& kind = kinds[index]) {
            const auto reference = referenceArgument(expressions[index], *kind);
            if (!reference) {
              return std::nullopt;
            }

            values[index] = *reference;
          }

          arguments += " " + values[index];
        }

        return arguments;
      }

      // A call of a function by name, of a method or an operator of an object, or of a method of the
      // same object on `this`: the local that holds its result, a constant one when it returns
      // nothing. A method on `this` is given the fields it reaches, after its arguments; one on an
      // object is given the object, `&` when it is const and `&mut` otherwise, before them.
      std::optional<unsigned> callInto(const clang::CallExpr& call) {
        const auto* callee = call.getDirectCallee();
        if (callee == nullptr || callee->isVariadic() || callee->getBuiltinID() != 0) {
          missing("a call that is not of a function by name");
          return std::nullopt;
        }

        const auto* member = llvm::dyn_cast<clang::CXXMemberCallExpr>(&call);
        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(callee);
        const clang::Expr* receiver = nullptr;
        const clang::CXXMethodDecl* self_callee = nullptr;
        std::size_t first = 0;

        if (llvm::isa_and_nonnull<clang::CXXDestructorDecl>(method)) {
          missing("a call of a destructor");
          return std::nullopt;
        }

        if (method != nullptr && method->isInstance()) {
          if (member != nullptr) {
            receiver = member->getImplicitObjectArgument();
          } else if (llvm::isa<clang::CXXOperatorCallExpr>(call) && call.getNumArgs() > 0) {
            receiver = call.getArg(0);
            first = 1;
          }

          if (receiver == nullptr) {
            missing("a call of a method without its object");
            return std::nullopt;
          }

          if (llvm::isa<clang::CXXThisExpr>(receiver->IgnoreParenImpCasts())) {
            self_callee = member != nullptr ? thisCallee(*member) : nullptr;
            if (self_callee == nullptr) {
              missing("a call on this of a method an override may replace or whose body is not known");
              return std::nullopt;
            }

            receiver = nullptr;
          } else if (!objectType(receiver->getType())) {
            missing("a call on an object tbc-core does not hold");
            return std::nullopt;
          }
        }

        const auto result = callee->getReturnType();
        const auto type = result->isVoidType() ? std::optional<std::string>("(int 8 unsigned)") : valueType(result);
        if (!type) {
          missing("a call whose result is not an integer or an object");
          return std::nullopt;
        }

        const auto receiver_kind = method != nullptr && method->isConst() ? std::string("shared") : std::string("unique");
        const llvm::ArrayRef<const clang::Expr*> passed(call.getArgs() + first, call.getNumArgs() - first);
        auto arguments = callArguments(*callee, receiver, receiver_kind, passed);
        if (!arguments) {
          return std::nullopt;
        }

        if (self_callee != nullptr) {
          const auto fields = thisFields(*self_callee);
          if (!fields) {
            missing("a call of a method that uses this other than through its fields");
            return std::nullopt;
          }

          for (const auto& field : *fields) {
            const auto found = fields_.find(field);
            if (found == fields_.end()) {
              missing("a call of a method that reaches a field the caller does not");
              return std::nullopt;
            }

            *arguments += " (" + fieldKind(*self_callee, field) + " " + std::to_string(found->second) + ")";
          }
        }

        const auto local = addLocal(*type);

        emit("(assign " + var(local) + " (call " + identifier(*callee) + " " + *type + *arguments + "))");
        return local;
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

      // A constructor's call: what it constructs is the object it returns.
      std::optional<std::string> constructValue(const clang::CXXConstructExpr& construct) {
        const auto* constructor = construct.getConstructor();
        if (constructor == nullptr || constructor->isVariadic()) {
          return missing("a constructor tbc-core does not have");
        }

        const llvm::ArrayRef<const clang::Expr*> passed(construct.getArgs(), construct.getNumArgs());
        const auto arguments = callArguments(*constructor, nullptr, "", passed);
        if (!arguments) {
          return std::nullopt;
        }

        return "(call " + identifier(*constructor) + " " + std::string(object_type) + *arguments + ")";
      }

      // The local that holds what an expression of object type makes or names: a temporary that a
      // constructor or a call initializes, or the local it names.
      std::optional<unsigned> object(const clang::Expr* expression) {
        while (true) {
          expression = expression->IgnoreParens();
          if (const auto* cleanups = llvm::dyn_cast<clang::ExprWithCleanups>(expression)) {
            expression = cleanups->getSubExpr();
          } else if (const auto* materialized = llvm::dyn_cast<clang::MaterializeTemporaryExpr>(expression)) {
            expression = materialized->getSubExpr();
          } else if (const auto* bound = llvm::dyn_cast<clang::CXXBindTemporaryExpr>(expression)) {
            expression = bound->getSubExpr();
          } else if (const auto* cast = llvm::dyn_cast<clang::CastExpr>(expression); cast != nullptr && (cast->getCastKind() == clang::CK_NoOp || cast->getCastKind() == clang::CK_ConstructorConversion)) {
            expression = cast->getSubExpr();
          } else {
            break;
          }
        }

        if (const auto* construct = llvm::dyn_cast<clang::CXXConstructExpr>(expression)) {
          // A trivial default constructor leaves the object's bytes indeterminate.
          if (leavesIndeterminate(*construct)) {
            return addLocal(std::string(object_type));
          }

          const auto value = constructValue(*construct);
          if (!value) {
            return std::nullopt;
          }

          const auto local = addLocal(std::string(object_type));

          emit("(assign " + var(local) + " " + *value + ")");
          return local;
        }

        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(expression)) {
          return callInto(*call);
        }

        if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(expression); reference != nullptr && !reference->getDecl()->getType()->isReferenceType()) {
          return localOf(reference);
        }

        missing(std::string("the object expression ") + expression->getStmtClassName());
        return std::nullopt;
      }

      std::optional<std::string> conversion(const clang::CastExpr& cast) {
        const auto* source = cast.getSubExpr();

        switch (cast.getCastKind()) {
        case clang::CK_LValueToRValue: {
          if (!intType(cast.getType())) {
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
      std::optional<std::string> choice(const clang::Expr* condition, const clang::Expr* yes, const clang::Expr* no, clang::QualType type) { // NOLINT(bugprone-easily-swappable-parameters): the branches are in the order `condition ? yes : no` writes them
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
        // An object is a local its initializer, a constructor or a call, gives its value.
        if (!type->isReferenceType() && !type->isPointerType() && objectType(type)) {
          if (!variable.hasInit()) {
            return fail("an object without an initializer");
          }

          const auto local = addLocal(std::string(object_type));

          locals_[&variable] = local;
          scopes_.back().push_back(local);
          emit("(live " + std::to_string(local) + ")");

          // Left indeterminate by a trivial default constructor, it holds no value until written.
          if (const auto* construct = llvm::dyn_cast<clang::CXXConstructExpr>(variable.getInit()->IgnoreImplicit()); construct != nullptr && leavesIndeterminate(*construct)) {
            return true;
          }

          const auto made = object(variable.getInit());
          if (!made) {
            return false;
          }

          emit("(assign " + var(local) + " (use (copy " + var(*made) + ")))");
          return true;
        }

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

        if (type->isReferenceType() && kind) {
          const auto designated = place(init);

          return designated && borrowInto(local, *kind, *designated);
        }

        if (type->isPointerType() && kind) {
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
      [[nodiscard]] std::string convert(const std::string& value, const std::string& from, clang::QualType to) const {
        if (to->isBooleanType()) {
          return "(binop ne " + from + " " + value + " (const 0))";
        }

        return "(cast " + intType(to).value_or("(int 64 signed)") + " " + value + ")";
      }

      void leaveScopes(std::size_t depth) {
        for (auto scope = scopes_.size(); scope > depth; --scope) {
          const auto& locals = scopes_[scope - 1];

          for (const auto local : llvm::reverse(locals)) {
            emit("(dead " + std::to_string(local) + ")");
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
          const auto* result = returned->getRetValue();
          std::optional<std::string> value;

          if (result == nullptr) {
            value = "(const 0)";
          } else if (objectType(result->getType())) {
            const auto made = object(result);

            value = made ? std::optional<std::string>("(copy " + var(*made) + ")") : std::nullopt;
          } else {
            value = operand(result);
          }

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
          if (!assignment(expression)) {
            return false;
          }

          // A call that never returns ends the path: what follows it is not reached from it.
          if (const auto* call = llvm::dyn_cast<clang::CallExpr>(expression->IgnoreImplicit()); call != nullptr && call->getDirectCallee() != nullptr && call->getDirectCallee()->isNoReturn()) {
            terminate("(ret (const 0))");
            startBlock(newBlock());
          }

          return true;
        }

        return fail(std::string("the statement ") + statement->getStmtClassName());
      }

      clang::ASTContext& context_;
      std::vector<std::string> types_;
      std::size_t params_ = 0;
      llvm::DenseMap<const clang::VarDecl*, unsigned> locals_;
      // The reference local of each field of `this` a method names.
      std::map<field_path, unsigned> fields_;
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
