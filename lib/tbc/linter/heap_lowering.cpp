module;
#include <clang/AST/ASTContext.h>
#include <clang/AST/Decl.h>
#include <clang/AST/DeclCXX.h>
#include <clang/AST/Expr.h>
#include <clang/AST/ExprCXX.h>
#include <clang/AST/Mangle.h>
#include <clang/AST/RecordLayout.h>
#include <clang/AST/Stmt.h>
#include <clang/AST/StmtCXX.h>
#include <clang/ASTMatchers/ASTMatchFinder.h>
#include <clang/Basic/Builtins.h>
#include <clang/Basic/CodeGenOptions.h>
#include <clang/Basic/SourceManager.h>
#include <clang/Basic/TargetInfo.h>
#include <llvm/ADT/APSInt.h>
#include <llvm/ADT/DenseMap.h>
#include <llvm/ADT/DenseSet.h>
#include <llvm/ADT/SmallPtrSet.h>
#include <llvm/ADT/SmallVector.h>
#include <llvm/ADT/StringExtras.h>
#include <llvm/ADT/StringMap.h>
#include <llvm/Support/raw_ostream.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

module telar.tbc.linter;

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

    // Where a `continue` and a `break` of a loop go: the block that tests the condition again, after the
    // increment of a `for`, and the block after the loop.
    struct loop_targets {
      std::size_t next;
      std::size_t exit;
    };

    // A global's symbol, as the Itanium ABI mangles it, which every unit gives it.
    std::string globalIdentifier(const clang::VarDecl& global, clang::ASTContext& context) {
      const std::unique_ptr<clang::MangleContext> mangler(context.createMangleContext());
      std::string name;
      llvm::raw_string_ostream out(name);

      if (mangler->shouldMangleDeclName(&global)) {
        mangler->mangleName(clang::GlobalDecl(&global), out);
      } else {
        out << global.getName();
      }

      return name;
    }

    // A function's lowering into tbc-heap, as Clang's code generation reads the AST: `this` and every
    // parameter a scalar local, a reference a pointer, a field an object at its layout offset from the
    // pointer to its record, a temporary a local whose storage begins where it is computed. What it
    // does not translate exactly, it rejects with the first such construct as the reason.
    class heap_lowering {
    public:
      heap_lowering(clang::ASTContext& context, bool strict_aliasing, bool finite_loops)
          : context_(context),
            strict_aliasing_(strict_aliasing),
            finite_loops_(finite_loops) {}

      std::string lower(const clang::FunctionDecl& function, std::vector<const clang::FunctionDecl*>& callees, std::vector<const clang::VarDecl*>& globals) {
        const auto name = coreIdentifier(function, context_);
        const auto display = quoted(heapDisplay(function, context_));

        lowerFunction(function);
        auto order = finish();

        if (!error_.empty()) {
          return "(unsupported " + name + " " + display + " " + quoted(error_) + ")";
        }

        callees.insert(callees.end(), callees_.begin(), callees_.end());
        globals.insert(globals.end(), globals_.begin(), globals_.end());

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

      // Text between quotes, which tbc-core's reader ends at the next quote, on one line.
      static std::string quoted(std::string_view from) {
        std::string text{from};

        std::ranges::replace(text, '"', '\'');
        std::ranges::replace(text, '\n', ' ');
        return "\"" + text + "\"";
      }

    private:
      void lowerFunction(const clang::FunctionDecl& function) {
        // A load needs a cell of its own type, which holds only where LLVM assumes no access apart from
        // another by its type, as -fno-strict-aliasing makes it.
        if (strict_aliasing_) {
          fail("a unit compiled with strict aliasing, which typed cells do not model, without -fno-strict-aliasing");
          return;
        }

        // tbc-heap's bytes are little-endian and its pointers eight of them (formal/TbcHeap/Memory.lean); the
        // lowering reads the Itanium C++ ABI: its mangled names, `this` and the result's pointer, unwinding.
        if (const auto& target = context_.getTargetInfo(); target.isBigEndian() || target.getPointerWidth(clang::LangAS::Default) != 64 || !target.getCXXABI().isItaniumFamily()) {
          fail("a target that is not little-endian with 64-bit pointers and the Itanium C++ ABI");
          return;
        }

        // A defaulted function's body is the compiler's, which the AST does not spell; but a defaulted
        // default constructor's, once used, is its fields' default initializers, which the AST spells as
        // the constructor's initializers, as a written `T() {}`'s.
        const auto* constructor = llvm::dyn_cast<clang::CXXConstructorDecl>(&function);
        const bool initializes = constructor != nullptr && constructor->isDefaultConstructor() && constructor->getBody() != nullptr;
        if ((function.isDefaulted() && !initializes) || !function.doesThisDeclarationHaveABody()) {
          fail("a function whose body the compiler writes");
          return;
        }

        if (function.isVariadic()) {
          fail("a variadic function");
          return;
        }

        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&function);
        const auto result = function.getReturnType();

        if (method != nullptr && method->isExplicitObjectMemberFunction()) {
          fail("a method with an explicit object parameter");
          return;
        }

        // Attributes from which Clang emits facts LLVM may assume, which tbc-heap would not make
        // undefined when they are false: `malloc` (a noalias result), a `restrict` `this` or parameter,
        // `noescape`; a function that does not return, whose end is undefined.
        if (function.isNoReturn() || function.hasAttr<clang::ConstAttr>() || function.hasAttr<clang::PureAttr>() || function.hasAttr<clang::NonNullAttr>() || function.hasAttr<clang::ReturnsNonNullAttr>() || function.hasAttr<clang::AssumeAlignedAttr>() || function.hasAttr<clang::AllocAlignAttr>() || function.hasAttr<clang::RestrictAttr>() || (method != nullptr && method->getMethodQualifiers().hasRestrict()) || llvm::any_of(function.parameters(), [](const clang::ParmVarDecl* parameter) {
              return parameter->hasAttr<clang::NonNullAttr>() || parameter->hasAttr<clang::NoEscapeAttr>() || parameter->getType().getCanonicalType().isRestrictQualified() || parameter->getOriginalType().getCanonicalType().isRestrictQualified();
            })) {
          fail("a function that does not return, or whose attributes or restrict parameters LLVM may assume");
          return;
        }

        // A record the ABI returns in memory is constructed at a pointer the caller passes, first, before
        // `this`, as the Itanium ABI orders them. One it returns in registers, trivially copyable, Clang
        // constructs in the callee's own storage, whose bytes the caller copies into its object; tbc-heap
        // has no aggregate values, so it too is constructed at the caller's pointer, the copy being the
        // bytes the callee wrote. On an unwind the caller's object differs: in memory the pointer is
        // `dead_on_unwind`, so LLVM may have written any of it, and in registers nothing was copied, while
        // tbc-heap keeps what the callee wrote; a theorem's unwind says nothing of the result's bytes.
        if (const auto* record = result->getAsCXXRecordDecl()) {
          if (record->canPassInRegisters() && !record->isTriviallyCopyable()) {
            fail("a result the ABI returns in registers that is not trivially copyable");
            return;
          }

          result_slot_ = addLocal("(ptr)");
        } else if (!result->isVoidType() && !memType(result)) {
          fail("a result that is neither a scalar nor a reference");
          return;
        }

        // `this` is the first parameter, a pointer, as the Itanium ABI passes it.
        if (method != nullptr && method->isInstance()) {
          if (method->getParent()->getNumVBases() != 0) {
            fail("a method of a class with a virtual base, whose fields lie at offsets its vtable gives");
            return;
          }

          this_ = addLocal("(ptr)");
        }

        reference_result_ = result->isReferenceType();
        // A record passed by value arrives as its scalars, one parameter each, which the entry stores into
        // the parameter's own storage (`spill`).
        std::vector<spilled_parameter> spilled;

        for (const auto* parameter : function.parameters()) {
          if (const auto type = memType(parameter->getType())) {
            // A parameter's storage lasts as long as its frame, so its address may be taken.
            const auto local = addLocal(*type);

            locals_[parameter] = local;
            framed_.insert(local);
            continue;
          }

          const auto split = leaves(parameter->getType());
          if (!split) {
            fail("a parameter that is neither a scalar, a reference nor a record of scalars");
            return;
          }

          spilled.push_back({.parameter = parameter, .first = types_.size(), .scalars = *split});
          for (const auto& scalar : *split) {
            addLocal(scalar.type);
          }
        }

        params_ = types_.size();
        // A call that unwinds out of a noexcept function calls std::terminate, as the landing pad Clang
        // gives each such call does.
        const auto* prototype = function.getType()->getAs<clang::FunctionProtoType>();

        terminates_ = context_.getLangOpts().CXXExceptions && prototype != nullptr && prototype->isNothrow();
        current_ = newBlock();
        open_ = true;
        for (const auto& parameter : spilled) {
          spill(parameter);
        }

        // A constructor's or destructor's function-try-block catches what its member initializers or its
        // members' destruction throw, and rethrows at its handler's end; a polymorphic class's stores its
        // vtable pointer. Neither is spelled in the body.
        if (llvm::isa<clang::CXXConstructorDecl>(function) || llvm::isa<clang::CXXDestructorDecl>(function)) {
          if (llvm::isa<clang::CXXTryStmt>(function.getBody())) {
            fail("a function-try-block of a constructor or a destructor");
            return;
          }

          if (method->getParent()->isPolymorphic()) {
            fail("a constructor or a destructor of a polymorphic class, which stores the vtable pointer");
            return;
          }
        }

        if (constructor != nullptr && !initializers(*constructor)) {
          return;
        }

        if (llvm::isa<clang::CXXDestructorDecl>(function) && !trivialMembers(*method->getParent())) {
          return;
        }

        scope_ = 0;
        if (!statement(function.getBody())) {
          return;
        }

        terminate({.text = result->isVoidType() ? "(ret)" : std::string(falls_off)});
        cleanup();
      }

      // A constructor's member initializers, in the order Clang runs them, each a store of its value at
      // the field's offset from `this`; a constructor of a class with a base or a field that is not a
      // scalar is not translated, as their construction is a call the initializers do not spell. An
      // anonymous union of scalars, as Option's, is one: its members lie at its offset, and only the one
      // an initializer names is written, as the union's trivial construction writes nothing.
      bool initializers(const clang::CXXConstructorDecl& constructor) {
        const auto& record = *constructor.getParent();
        if (record.getNumBases() != 0 || constructor.isDelegatingConstructor() || constructor.isInheritingConstructor() || !this_) {
          return fail("a constructor of a class with a base, or one that delegates or inherits");
        }

        const auto self = *this_;

        for (const auto* field : record.fields()) {
          if (!scalarField(*field) && !scalarUnion(*field) && !uninitialized(constructor, *field) && trivialCopy(constructor, *field) == nullptr) {
            return fail("a constructor of a class with a field that is not a scalar");
          }
        }

        for (const auto* initializer : constructor.inits()) {
          if (trivialDefault(*initializer)) {
            continue;
          }

          const auto* member = initializer->getAnyMember();
          if (member == nullptr || initializer->getInit() == nullptr) {
            return fail("a constructor initializer that is not a field's");
          }

          const auto offset = memberOffset(record, *member);
          const auto type = memType(member->getType());

          if (!offset) {
            return false;
          }

          // A record field copied by its trivial constructor, as `representation_(other.representation_)`:
          // the source's bytes over the field's, the llvm.memcpy Clang emits.
          const auto* field = llvm::dyn_cast<clang::FieldDecl>(member);
          if (const auto* copied = field == nullptr ? nullptr : trivialCopy(constructor, *field)) {
            const auto source = address(copied->getArg(0));
            if (!source) {
              return false;
            }

            if (!emptyRecord(member->getType())) {
              const auto target = temporary("(ptr)");

              emit("(assign " + var(target) + " (offset " + copyOf(self) + " (const " + std::to_string(*offset) + ") 1))");
              emit("(call _ memcpy " + copyOf(target) + " " + *source + " (const " + std::to_string(context_.getTypeSizeInChars(member->getType()).getQuantity()) + "))");
            }

            endFullExpression();
            continue;
          }

          if (!type || member->getType()->isReferenceType()) {
            return fail("a constructor initializer of a field that is not a scalar");
          }

          const auto value = initialValue(initializer->getInit(), member->getType());
          if (!value) {
            return false;
          }

          emit("(assign (at " + std::to_string(self) + " " + std::to_string(*offset) + " " + *type + ") (use " + *value + "))");
          endFullExpression();
        }

        return true;
      }

      [[nodiscard]] bool scalarField(const clang::FieldDecl& field) const {
        return memType(field.getType()) && !field.getType()->isReferenceType();
      }

      // An anonymous union whose members are scalars, which no default member initializer constructs.
      [[nodiscard]] bool scalarUnion(const clang::FieldDecl& field) const {
        const auto* nested = field.getType()->getAsRecordDecl();

        return nested != nullptr && nested->isUnion() && nested->isAnonymousStructOrUnion() && !field.hasInClassInitializer() && llvm::all_of(nested->fields(), [&](const clang::FieldDecl* member) {
          return scalarField(*member) && !member->hasInClassInitializer();
        });
      }

      // A named record field the constructor leaves to its trivial default construction, which writes
      // nothing, as String's representation: it has no default initializer, and no written one names it.
      [[nodiscard]] static bool uninitialized(const clang::CXXConstructorDecl& constructor, const clang::FieldDecl& field) {
        const auto* nested = field.getType()->getAsCXXRecordDecl();

        return nested != nullptr && !nested->isAnonymousStructOrUnion() && nested->hasTrivialDefaultConstructor() && !field.hasInClassInitializer() && llvm::all_of(constructor.inits(), [&](const clang::CXXCtorInitializer* initializer) {
          return initializer->getAnyMember() != &field || trivialDefault(*initializer);
        });
      }

      // The written initializer of a named record field that copies or moves another object of its type by
      // a trivial constructor, which Clang emits as llvm.memcpy of its bytes; none for another field, or one
      // whose tail padding may hold another object's bytes, which Clang does not copy.
      [[nodiscard]] const clang::CXXConstructExpr* trivialCopy(const clang::CXXConstructorDecl& constructor, const clang::FieldDecl& field) const {
        const auto* nested = field.getType()->getAsCXXRecordDecl();
        if (nested == nullptr || nested->isAnonymousStructOrUnion() || field.getType().isVolatileQualified() || field.isBitField() || context_.getTypeInfoDataSizeInChars(field.getType()).Width != context_.getTypeSizeInChars(field.getType())) {
          return nullptr;
        }

        for (const auto* initializer : constructor.inits()) {
          if (initializer->getAnyMember() != &field || !initializer->isWritten()) {
            continue;
          }

          const auto* made = llvm::dyn_cast_or_null<clang::CXXConstructExpr>(initializer->getInit()->IgnoreParens());
          if (made != nullptr && made->getNumArgs() == 1 && made->getConstructor()->isTrivial() && made->getConstructor()->isCopyOrMoveConstructor() && !made->getArg(0)->getType().isVolatileQualified()) {
            return made;
          }
        }

        return nullptr;
      }

      // A class without data, whose trivial copy or move Clang's EmitAggregateCopy leaves out: copying its one
      // byte would write the byte of another object that [[no_unique_address]] puts at its address.
      [[nodiscard]] static bool emptyRecord(clang::QualType type) {
        const auto* record = type->getAsCXXRecordDecl();

        return record != nullptr && record->isEmpty();
      }

      // The initializer Clang adds for a field no written one names: a trivial default construction.
      [[nodiscard]] static bool trivialDefault(const clang::CXXCtorInitializer& initializer) {
        const auto* made = llvm::dyn_cast_or_null<clang::CXXConstructExpr>(initializer.getInit());

        return !initializer.isWritten() && made != nullptr && made->getConstructor()->isDefaultConstructor() && made->getConstructor()->isTrivial() && !made->requiresZeroInitialization();
      }

      // The offset of a field from the start of `record`: its own, plus that of the anonymous union or
      // struct of `record` that holds it, as Clang's code computes it through that member.
      std::optional<std::uint64_t> memberOffset(const clang::CXXRecordDecl& record, const clang::ValueDecl& member) {
        auto offset = fieldOffset(member);
        const auto* field = llvm::dyn_cast<clang::FieldDecl>(&member);
        if (!offset || field == nullptr || field->getParent() == &record) {
          return offset;
        }

        const auto* holder = field->getParent();
        if (!holder->isAnonymousStructOrUnion() || holder->getParent() != &record) {
          return missing("a field of a nested record that is not an anonymous member of the class");
        }

        for (const auto* outer : record.fields()) {
          if (outer->getType()->getAsRecordDecl() == holder) {
            const auto base = fieldOffset(*outer);
            if (!base) {
              return std::nullopt;
            }

            return *base + *offset;
          }
        }

        return missing("a field of an anonymous member the class does not hold");
      }

      // The value a scalar is initialized with: an expression, the field's default initializer, or the
      // zero of value-initialization.
      std::optional<std::string> initialValue(const clang::Expr* initializer, clang::QualType type) {
        initializer = initializer->IgnoreParens();
        if (const auto* cleanups = llvm::dyn_cast<clang::ExprWithCleanups>(initializer); cleanups != nullptr && cleanups->getNumObjects() == 0 && !cleanups->cleanupsHaveSideEffects()) {
          initializer = cleanups->getSubExpr()->IgnoreParens();
        }

        if (const auto* fallback = llvm::dyn_cast<clang::CXXDefaultInitExpr>(initializer)) {
          return initialValue(fallback->getExpr(), type);
        }

        if (llvm::isa<clang::ImplicitValueInitExpr>(initializer)) {
          return type->isPointerType() || type->isNullPtrType() ? std::string("(null)") : std::string("(const 0)");
        }

        // `{v}` of a scalar is `v`, `{}` its zero.
        if (const auto* list = llvm::dyn_cast<clang::InitListExpr>(initializer); list != nullptr && list->getNumInits() <= 1 && !type->isReferenceType() && !type->isRecordType() && !type->isArrayType()) {
          if (list->getNumInits() == 0) {
            return type->isPointerType() || type->isNullPtrType() ? std::string("(null)") : std::string("(const 0)");
          }

          return initialValue(list->getInit(0), type);
        }

        if (llvm::isa<clang::InitListExpr>(initializer) || llvm::isa<clang::ParenListExpr>(initializer)) {
          return missing("an initializer list of a scalar");
        }

        return type->isReferenceType() ? address(initializer) : operand(initializer);
      }

      // A destructor runs its body, then destroys its fields and bases; tbc-heap translates it when the
      // destruction after the body does nothing.
      bool trivialMembers(const clang::CXXRecordDecl& record) {
        if (record.getNumBases() != 0) {
          return fail("a destructor of a class with a base");
        }

        for (const auto* field : record.fields()) {
          const auto* nested = field->getType()->getBaseElementTypeUnsafe()->getAsCXXRecordDecl();
          if (nested != nullptr && !nested->hasTrivialDestructor()) {
            return fail("a destructor of a class with a field whose destructor is not trivial");
          }
        }

        return true;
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

        // std::nullptr_t, whose one value is a null pointer.
        if (type->isPointerType() || type->isNullPtrType()) {
          return "(ptr)";
        }

        // A _BitInt's storage is wider than its bits, which tbc-heap's cells are not.
        if (!type->isIntegerType() || type->isEnumeralType() || type->isBitIntType()) {
          return std::nullopt;
        }

        return "(int " + std::to_string(context_.getIntWidth(type)) + (type->isSignedIntegerType() ? " signed)" : " unsigned)");
      }

      // A scalar a record holds, at its byte offset from the record's start.
      struct leaf {
        std::uint64_t offset;
        std::string type;
      };

      // The scalars of a record that passes and copies as its bytes, at their offsets, as the ABI passes
      // a trivially copyable record by value in registers or a copy (std::string_view, std::span): a
      // scalar field, or the scalars of a field that is such a record itself. A union, a base, a
      // bit-field, an array or a reference field is not split.
      [[nodiscard]] std::optional<std::vector<leaf>> leaves(clang::QualType type) const {
        std::vector<leaf> found;

        if (!split(type, 0, found)) {
          return std::nullopt;
        }

        return found;
      }

      bool split(clang::QualType type, std::uint64_t base, std::vector<leaf>& found) const {
        const auto* record = type.getCanonicalType()->getAsCXXRecordDecl();
        if (record == nullptr || type.isVolatileQualified() || !record->hasDefinition() || record->isUnion() || record->getNumBases() != 0 || !record->isTriviallyCopyable() || record->isDependentContext()) {
          return false;
        }

        const auto& layout = context_.getASTRecordLayout(record);

        for (const auto* field : record->fields()) {
          if (field->isBitField() || field->getType()->isReferenceType()) {
            return false;
          }

          const auto offset = base + static_cast<std::uint64_t>(context_.toCharUnitsFromBits(static_cast<std::int64_t>(layout.getFieldOffset(field->getFieldIndex()))).getQuantity());

          if (const auto scalar = memType(field->getType())) {
            found.push_back({.offset = offset, .type = *scalar});
          } else if (!split(field->getType(), offset, found)) {
            return false;
          }
        }

        return true;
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

      // A record's storage, whose lifetime begins here: an object local of its size, and a pointer local
      // holding its address, through which code reaches it.
      struct storage {
        std::size_t object;
        std::size_t pointer;
      };

      storage recordStorage(clang::QualType type) {
        const auto object = temporary("(obj " + std::to_string(context_.getTypeSizeInChars(type).getQuantity()) + ")");
        const auto pointer = temporary("(ptr)");

        emit("(assign " + var(pointer) + " (use (addr " + std::to_string(object) + ")))");
        return {.object = object, .pointer = pointer};
      }

      // A record parameter passed by value: its scalars' locals, from `first` on.
      struct spilled_parameter {
        const clang::ParmVarDecl* parameter;
        std::size_t first;
        std::vector<leaf> scalars;
      };

      // A record parameter's own storage, which the scalars it arrived as fill, as Clang's entry stores the
      // registers it is passed in into the parameter's alloca. It lasts as long as the frame.
      void spill(const spilled_parameter& spilled) {
        const auto made = recordStorage(spilled.parameter->getType());
        auto index = spilled.first;

        for (const auto& scalar : spilled.scalars) {
          emit("(assign (at " + std::to_string(made.pointer) + " " + std::to_string(scalar.offset) + " " + scalar.type + ") (use " + copyOf(index++) + "))");
        }

        records_[spilled.parameter] = made.pointer;
      }

      static std::string var(std::size_t local) {
        return "(var " + std::to_string(local) + ")";
      }

      static std::string copyOf(std::size_t local) {
        return "(copy " + var(local) + ")";
      }

      // The expression without parentheses and casts that change no value: `static_cast<T&&>(x)` is `x`. A
      // name a structured binding of a class introduces is the member it binds, `d.m` of the decomposed
      // variable `d`; one bound through std::tuple_element and get, which a variable holds, is left.
      static const clang::Expr* bare(const clang::Expr* expression) {
        expression = expression->IgnoreParens();
        while (true) {
          if (const auto* cast = llvm::dyn_cast<clang::CastExpr>(expression); cast != nullptr && cast->getCastKind() == clang::CK_NoOp) {
            expression = cast->getSubExpr()->IgnoreParens();
            continue;
          }

          const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(expression);
          const auto* binding = reference == nullptr ? nullptr : llvm::dyn_cast<clang::BindingDecl>(reference->getDecl());
          if (binding == nullptr || binding->getHoldingVar() != nullptr || binding->getBinding() == nullptr) {
            return expression;
          }

          expression = binding->getBinding()->IgnoreParens();
        }
      }

      // std::move, std::forward and std::as_const, which Clang folds as builtins into the reference they are
      // given, as its code generation does.
      static const clang::Expr* identityArgument(const clang::Expr* expression) {
        const auto* call = llvm::dyn_cast<clang::CallExpr>(expression);
        if (call == nullptr || call->getNumArgs() != 1) {
          return nullptr;
        }

        const auto builtin = call->getBuiltinCallee();

        return builtin == clang::Builtin::BImove || builtin == clang::Builtin::BIforward || builtin == clang::Builtin::BIas_const ? call->getArg(0) : nullptr;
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

      // Whether the expression makes a temporary that a destructor ends.
      static bool destroysTemporary(const clang::Stmt& statement) {
        return contains<clang::CXXBindTemporaryExpr>(statement);
      }

      // Whether the statement holds a node of the class `node_class`.
      template <typename node_class>
      static bool contains(const clang::Stmt& statement) {
        llvm::SmallVector<const clang::Stmt*, 16> pending{&statement};

        while (!pending.empty()) {
          const auto* node = pending.pop_back_val();
          if (node == nullptr) {
            continue;
          }

          if (llvm::isa<node_class>(node)) {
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

          return this_;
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

        // A full-expression whose temporaries are trivially destroyed, which end with it (`endFullExpression`).
        if (const auto* cleanups = llvm::dyn_cast<clang::ExprWithCleanups>(expression); cleanups != nullptr && cleanups->getNumObjects() == 0 && !destroysTemporary(*cleanups->getSubExpr())) {
          return object(cleanups->getSubExpr());
        }

        // `a, b` designates `b`, after `a` is evaluated for its effects, as libc++'s checked accessors write.
        if (const auto* comma = llvm::dyn_cast<clang::BinaryOperator>(expression); comma != nullptr && comma->getOpcode() == clang::BO_Comma) {
          if (!discard(comma->getLHS())) {
            return std::nullopt;
          }

          return object(comma->getRHS());
        }

        if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(expression)) {
          const auto offset = fieldOffset(*member->getMemberDecl());
          if (!offset) {
            return std::nullopt;
          }

          std::optional<designation> field;

          if (member->isArrow()) {
            if (const auto base = pointerLocal(member->getBase())) {
              field = designation{.local = *base, .offset = *offset, .field = true};
            }
          } else if (const auto base = object(member->getBase())) {
            field = designation{.local = base->local, .offset = base->offset + *offset, .field = true};
          }

          if (!field || !member->getMemberDecl()->getType()->isReferenceType()) {
            return field;
          }

          // A reference field holds a pointer, which Clang loads: the object is what it points to.
          const auto local = temporary("(ptr)");

          emit("(assign " + var(local) + " (use (copy (at " + std::to_string(field->local) + " " + std::to_string(field->offset) + " (ptr)))))");
          return designation{.local = local, .offset = 0, .field = false};
        }

        if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(expression); unary != nullptr && unary->getOpcode() == clang::UO_Deref) {
          const auto base = pointerLocal(unary->getSubExpr());
          if (!base) {
            return std::nullopt;
          }

          return designation{.local = *base, .offset = 0, .field = false};
        }

        if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(expression)) {
          if (nrvo_ != nullptr && result_slot_ && reference->getDecl() == nrvo_) {
            return designation{.local = *result_slot_, .offset = 0, .field = false};
          }

          if (const auto record = records_.find(reference->getDecl()); record != records_.end()) {
            return designation{.local = record->second, .offset = 0, .field = false};
          }

          const auto found = locals_.find(reference->getDecl());
          if (found == locals_.end() && constantGlobal(*reference->getDecl())) {
            const auto local = temporary("(ptr)");

            emit("(assign " + var(local) + " (use " + globalAddress(*llvm::cast<clang::VarDecl>(reference->getDecl())) + "))");
            return designation{.local = local, .offset = 0, .field = false};
          }

          if (found == locals_.end()) {
            return missing(std::string(nonlocal));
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

        if (const auto* subscript = llvm::dyn_cast<clang::ArraySubscriptExpr>(expression)) {
          return element(*subscript);
        }

        return missing(std::string("the object ") + expression->getStmtClassName());
      }

      // `p[i]` of a pointer `p`: the object at `p + i`, as `elementAt` computes it. Clang evaluates the
      // operands in the order they are written; `i[p]` is not translated.
      std::optional<designation> element(const clang::ArraySubscriptExpr& subscript) {
        if (!subscript.getLHS()->getType()->isPointerType()) {
          return missing("a subscript whose first operand is not a pointer");
        }

        const auto pointer = elementAt(subscript.getLHS(), subscript.getRHS(), subscript.getType());
        if (!pointer) {
          return std::nullopt;
        }

        return designation{.local = *pointer, .offset = 0, .field = false};
      }

      // A local holding `pointer + index` elements of `type`, or `pointer - index` when `negated`, the GEP
      // Clang emits: tbc-heap's offset of `index` times the element's size, the pointer evaluated first. An
      // index wider than the pointer's 64 bits, which Clang truncates first, is not lowered, added or subtracted. Clang's GEP is inbounds, -fwrapv
      // or not (only -fwrapv-pointer drops it), so a result outside its object is poison; tbc-heap's
      // offset is undefined outside [0, size] of a live block, and no block is larger than PTRDIFF_MAX,
      // so every offset it defines is one the GEP computes without overflow. A variable-length array's
      // size is no constant of the layout, which getTypeSizeInChars gives as 0.
      std::optional<std::size_t> elementAt(const clang::Expr* pointer, const clang::Expr* index, clang::QualType type, bool negated = false) {
        if (type->isIncompleteType() || type->isFunctionType() || type->isVoidType() || type->isVariablyModifiedType() || !index->getType()->isIntegerType() || index->getType()->isEnumeralType() || context_.getTypeSize(index->getType()) > 64) {
          return missing("pointer arithmetic on what is not a complete object type of constant size by an integer of at most 64 bits");
        }

        auto base = operand(pointer);
        if (!base) {
          return std::nullopt;
        }

        if (effects(*index)) {
          hold(*base);
        }

        auto offset = operand(index);
        if (!offset) {
          return std::nullopt;
        }

        // The index extended to the pointer's 64 bits keeps its value, which its negation wraps in them.
        if (negated) {
          const auto negation = temporary("(int 64 signed)");

          emit("(assign " + var(negation) + " (binop sub (int 64 signed) (const 0) " + *offset + "))");
          offset = copyOf(negation);
        }

        const auto size = context_.getTypeSizeInChars(type).getQuantity();
        const auto local = temporary("(ptr)");

        emit("(assign " + var(local) + " (offset " + *base + " " + *offset + " " + std::to_string(size) + "))");
        return local;
      }

      // An operand that reads memory or a variable, held in a temporary before an expression whose effects
      // could change what it reads, as Clang's code holds the value it loaded. A temporary of the
      // lowering's nothing else changes; a variable, an assignment in the expression may.
      void hold(std::string& value) {
        const auto copied = localCopied(value);
        if (!value.starts_with("(copy ") || (copied && !llvm::is_contained(llvm::make_second_range(locals_), *copied))) {
          return;
        }

        const auto local = temporary(operandType(value));

        emit("(assign " + var(local) + " (use " + value + "))");
        value = copyOf(local);
      }

      // The type of an operand `(copy (var X))` or `(copy (at X OFFSET TYPE))`.
      [[nodiscard]] std::string operandType(llvm::StringRef text) const {
        if (const auto local = localCopied(text)) {
          return types_[*local];
        }

        // `(copy (at X OFFSET ` comes before the type, and `))` after it.
        text.consume_front("(copy (at ");
        text = text.drop_until([](char character) {
                     return character == ' ';
                   })
                   .drop_front();
        text = text.drop_until([](char character) {
                     return character == ' ';
                   })
                   .drop_front();
        text.consume_back("))");
        return text.str();
      }

      // Why a variable that is not the function's own is not lowered: it is not one of those `constantGlobal`
      // accepts.
      static constexpr std::string_view nonlocal = "a variable of another frame, or a global that is not constant, constant-initialized and externally visible, or that is weak or selectany, whose bytes the linker may take from another unit";

      // A variable whose address names the same bytes in every unit and which no code may write: of static
      // storage, not thread-local, externally visible, const and not volatile, without a mutable field,
      // constant-initialized, as `empty_group`. A weak or selectany definition is not one: the linker may
      // keep another unit's definition, whose bytes this unit does not see.
      static bool constantGlobal(const clang::ValueDecl& declaration) {
        const auto* global = llvm::dyn_cast<clang::VarDecl>(&declaration);
        if (global == nullptr || !global->hasGlobalStorage() || global->isStaticLocal() || global->getTLSKind() != clang::VarDecl::TLS_None || !global->isExternallyVisible() || global->getType()->isReferenceType()) {
          return false;
        }

        const auto replaceable = [](const clang::VarDecl* redeclaration) {
          return redeclaration->isWeak() || redeclaration->hasAttr<clang::SelectAnyAttr>();
        };

        if (llvm::any_of(global->redecls(), replaceable)) {
          return false;
        }

        const auto type = global->getType().getCanonicalType();
        const auto* record = type->getBaseElementTypeUnsafe()->getAsCXXRecordDecl();

        return type.isConstant(global->getASTContext()) && !type.isVolatileQualified() && (record == nullptr || !record->hasMutableFields()) && global->hasConstantInitialization();
      }

      // `(global ID)`: the address of such a variable, whose bytes the unit's `heapglobal` item gives.
      std::string globalAddress(const clang::VarDecl& global) {
        globals_.push_back(&global);
        return "(global " + globalIdentifier(global, context_) + ")";
      }

      // The place a scalar glvalue designates: a parameter's own local, or a cell at a pointer local plus
      // an offset.
      std::optional<std::string> place(const clang::Expr* expression) {
        const auto type = memType(expression->getType());
        if (!type || expression->getType()->isReferenceType()) {
          return missing("a place that is not a scalar");
        }

        // `std::move(x)` designates what `x` does.
        const auto* target = bare(expression);

        while (const auto* argument = identityArgument(target)) {
          target = bare(argument);
        }

        if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(target); reference != nullptr && !reference->getDecl()->getType()->isReferenceType()) {
          const auto found = locals_.find(reference->getDecl());
          if (found == locals_.end()) {
            return missing(std::string(nonlocal));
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
        if (const auto* made = llvm::dyn_cast<clang::MaterializeTemporaryExpr>(bare(expression))) {
          return materialized(*made);
        }

        // `std::move(x)` designates what `x` does.
        const auto* target = bare(expression);

        while (const auto* argument = identityArgument(target)) {
          target = bare(argument);
        }

        // A variable's own storage: a block of the frame, through its root; the named return value's, the
        // result's.
        if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(target); reference != nullptr && !reference->getDecl()->getType()->isReferenceType()) {
          if (nrvo_ != nullptr && result_slot_ && reference->getDecl() == nrvo_) {
            return copyOf(*result_slot_);
          }

          if (const auto record = records_.find(reference->getDecl()); record != records_.end()) {
            return copyOf(record->second);
          }

          const auto found = locals_.find(reference->getDecl());
          if (found == locals_.end() && constantGlobal(*reference->getDecl())) {
            return globalAddress(*llvm::cast<clang::VarDecl>(reference->getDecl()));
          }

          if (found == locals_.end()) {
            return missing(std::string(nonlocal));
          }

          if (!framed_.contains(found->second)) {
            return missing("the address of a variable whose storage may end before its frame's");
          }

          return "(addr " + std::to_string(found->second) + ")";
        }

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

      // A scalar temporary a reference binds to, as `nullptr` passed to `std::exchange`'s `U&&`: a local
      // holding the value, whose storage ends with the full-expression (`endFullExpression`).
      std::optional<std::string> materialized(const clang::MaterializeTemporaryExpr& made) {
        // Its storage ends on the unwind edge as well, before the handler, which `dead` does not spell.
        if (tried()) {
          return missing("a temporary bound to a reference in a try block");
        }

        // A record temporary, as the span a member is called on: constructed in storage of its own, which
        // ends with the full-expression; its destructor must be trivial, as none is lowered.
        const auto* record = made.getType()->getAsCXXRecordDecl();
        if (record != nullptr && made.getExtendingDecl() == nullptr && record->hasDefinition() && record->hasTrivialDestructor() && !made.getType().isVolatileQualified()) {
          const auto made_storage = recordStorage(made.getType());
          if (!construct(made.getSubExpr(), made_storage.pointer)) {
            return std::nullopt;
          }

          ending_.push_back(made_storage.object);
          return copyOf(made_storage.pointer);
        }

        const auto type = memType(made.getType());
        if (made.getExtendingDecl() != nullptr || !type || made.getType()->isRecordType()) {
          return missing("a temporary that is not a scalar, or whose lifetime a reference extends");
        }

        const auto value = operand(made.getSubExpr());
        if (!value) {
          return std::nullopt;
        }

        const auto local = temporary(*type);

        emit("(assign " + var(local) + " (use " + *value + "))");
        ending_.push_back(local);
        return "(addr " + std::to_string(local) + ")";
      }

      // The temporaries a reference bound in the full-expression end with it.
      void endFullExpression() {
        for (const auto local : ending_) {
          emit("(dead " + std::to_string(local) + ")");
        }

        ending_.clear();
      }

      // A scalar prvalue as an operand: a constant, a load of a place, or a temporary holding what a
      // conversion, a comparison, a conditional, a call or a new-expression computes.
      std::optional<std::string> operand(const clang::Expr* expression) {
        expression = expression->IgnoreParens();
        // A full-expression whose temporaries are scalars, which end with it (`endFullExpression`).
        if (const auto* cleanups = llvm::dyn_cast<clang::ExprWithCleanups>(expression); cleanups != nullptr && cleanups->getNumObjects() == 0 && !destroysTemporary(*cleanups->getSubExpr())) {
          return operand(cleanups->getSubExpr());
        }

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

        // `sizeof` and `alignof` of a type, constants of the layout.
        if (const auto* trait = llvm::dyn_cast<clang::UnaryExprOrTypeTraitExpr>(expression); trait != nullptr && (trait->getKind() == clang::UETT_SizeOf || trait->getKind() == clang::UETT_AlignOf) && trait->isArgumentType() && !trait->getArgumentType()->isVariablyModifiedType()) {
          return "(const " + llvm::toString(trait->EvaluateKnownConstInt(context_), 10) + ")";
        }

        if (const auto* binary = llvm::dyn_cast<clang::BinaryOperator>(expression); binary != nullptr && binary->isComparisonOp() && binary->getOpcode() != clang::BO_Cmp) {
          return comparison(*binary);
        }

        if (const auto* binary = llvm::dyn_cast<clang::BinaryOperator>(expression); binary != nullptr && (binary->isAdditiveOp() || binary->isMultiplicativeOp())) {
          return arithmetic(*binary);
        }

        if (const auto* binary = llvm::dyn_cast<clang::BinaryOperator>(expression); binary != nullptr && binary->isBitwiseOp()) {
          return bitwise(*binary);
        }

        // A constant shift is its value, as before shifts were translated.
        if (const auto* binary = llvm::dyn_cast<clang::BinaryOperator>(expression); binary != nullptr && binary->isShiftOp()) {
          if (const auto constant = folded(expression)) {
            return constant;
          }

          return shift(*binary);
        }

        if (const auto* binary = llvm::dyn_cast<clang::BinaryOperator>(expression); binary != nullptr && binary->isLogicalOp()) {
          return logical(*binary);
        }

        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(expression); call != nullptr && (call->getBuiltinCallee() == clang::Builtin::BI__builtin_ctzg || call->getBuiltinCallee() == clang::Builtin::BI__builtin_clzg)) {
          return count(*call);
        }

        // `__builtin_expect(value, expected)`, around libc++'s assertion conditions: the value, as llvm.expect
        // returns it; the expectation is a hint, a constant, which Clang evaluates and which reads nothing.
        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(expression); call != nullptr && call->getBuiltinCallee() == clang::Builtin::BI__builtin_expect) {
          if (call->getNumArgs() != 2 || !call->getArg(1)->isIntegerConstantExpr(context_)) {
            return missing("a __builtin_expect whose expectation is not a constant");
          }

          return operand(call->getArg(0));
        }

        if (const auto* conditional = llvm::dyn_cast<clang::ConditionalOperator>(expression)) {
          return choice(*conditional);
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

          if (const auto constant = folded(expression)) {
            return constant;
          }

          if (unary->getOpcode() == clang::UO_Not) {
            return complement(*unary);
          }

          return missing(std::string("the operator ") + clang::UnaryOperator::getOpcodeStr(unary->getOpcode()).str());
        }

        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(expression)) {
          if (const auto constant = folded(expression)) {
            return constant;
          }

          const auto result = callValue(*call);
          if (!result) {
            return std::nullopt;
          }

          return copyOf(*result);
        }

        if (const auto* made = llvm::dyn_cast<clang::CXXNewExpr>(expression)) {
          return placement(*made);
        }

        if (const auto constant = folded(expression)) {
          return constant;
        }

        return missing(std::string("the expression ") + expression->getStmtClassName());
      }

      // An integer constant expression, as a template's constant argument, `~flag` or
      // `std::numeric_limits<T>::max()`: its value, which evaluating it at run time computes too, as a
      // constant expression has no effects and no undefined behavior.
      std::optional<std::string> folded(const clang::Expr* expression) const {
        if (expression->isValueDependent() || !expression->getType()->isIntegralOrEnumerationType() || expression->getType()->isEnumeralType()) {
          return std::nullopt;
        }

        const auto value = expression->getIntegerConstantExpr(context_);
        if (!value) {
          return std::nullopt;
        }

        return "(const " + llvm::toString(*value, 10) + ")";
      }

      // `a & b`, `a | b` and `a ^ b` of two integers of the type the usual conversions give them, in a
      // temporary: tbc-heap's bitwise operation on their bits in that type, as LLVM's `and`, `or` and `xor`.
      // The left operand is read first, and held before the right one's effects.
      std::optional<std::string> bitwise(const clang::BinaryOperator& binary) {
        const auto* left = binary.getLHS();
        const auto* right = binary.getRHS();
        const auto computed = binary.getType().getCanonicalType().getUnqualifiedType();
        const auto type = memType(computed);
        if (!type || !computed->isIntegerType() || computed->isBooleanType() || left->getType().getCanonicalType().getUnqualifiedType() != computed || right->getType().getCanonicalType().getUnqualifiedType() != computed) {
          return missing("a bitwise operation on what is not two integers of one type");
        }

        auto first = operand(left);
        if (!first) {
          return std::nullopt;
        }

        if (effects(*right)) {
          hold(*first);
        }

        const auto second = operand(right);
        if (!second) {
          return std::nullopt;
        }

        std::string op = "xor";

        if (binary.getOpcode() == clang::BO_And) {
          op = "and";
        } else if (binary.getOpcode() == clang::BO_Or) {
          op = "or";
        }

        const auto local = temporary(*type);

        emit("(assign " + var(local) + " (bitop " + op + " " + *type + " " + *first + " " + *second + "))");
        return copyOf(local);
      }

      // `a << b` and `a >> b` of an unsigned integer `a`, of the type its promotion gives, by an integer `b`,
      // in a temporary: tbc-heap's shift, undefined unless `b` is below the type's width, as C++ makes it
      // and LLVM's `shl` and `lshr` give poison past it. The left operand is read first, and held before
      // the right one's effects. A signed one is not translated.
      std::optional<std::string> shift(const clang::BinaryOperator& binary) {
        const auto* left = binary.getLHS();
        const auto* right = binary.getRHS();
        const auto computed = binary.getType().getCanonicalType().getUnqualifiedType();
        const auto type = memType(computed);
        const auto amount = right->getType().getCanonicalType();
        if (!type || !computed->isUnsignedIntegerType() || computed->isBooleanType() || left->getType().getCanonicalType().getUnqualifiedType() != computed || !amount->isIntegerType() || amount->isBooleanType() || !memType(amount)) {
          return missing("a shift of what is not an unsigned integer by an integer");
        }

        auto first = operand(left);
        if (!first) {
          return std::nullopt;
        }

        if (effects(*right)) {
          hold(*first);
        }

        const auto second = operand(right);
        if (!second) {
          return std::nullopt;
        }

        // Under `-fsanitize=shift` (which Telar pairs with `-fsanitize-trap=shift`), out-of-range
        // shift counts trap natively rather than reaching UB. Skip the guard when the count is a
        // compile-time constant already in `[0, bits)`.
        const auto bits = context_.getIntWidth(computed);
        const auto constant_count = right->getIntegerConstantExpr(context_);
        const bool proved_in_range = constant_count && !constant_count->isNegative() && constant_count->ult(bits);
        if (context_.getLangOpts().Sanitize.has(clang::SanitizerKind::ShiftExponent) && !proved_in_range) {
          const auto amount_type = memType(amount);
          if (!amount_type) {
            return std::nullopt;
          }

          const auto trap_block = newBlock();

          blocks_[trap_block].end = terminator{.text = "(trap \"shift exponent out of range\")"};
          blocks_[trap_block].closed = true;

          if (amount->isSignedIntegerType()) {
            const auto neg = temporary("(int 1 unsigned)");
            const auto non_neg = newBlock();

            emit("(assign " + var(neg) + " (binop lt " + *amount_type + " " + *second + " (const 0)))");
            terminate({.kind = terminator::shape::branch, .text = copyOf(neg), .yes = trap_block, .no = non_neg});
            startBlock(non_neg);
          }

          const auto too_large = temporary("(int 1 unsigned)");
          const auto ok_block = newBlock();

          emit("(assign " + var(too_large) + " (binop le " + *amount_type + " (const " + std::to_string(bits) + ") " + *second + "))");
          terminate({.kind = terminator::shape::branch, .text = copyOf(too_large), .yes = trap_block, .no = ok_block});
          startBlock(ok_block);
        }

        const auto local = temporary(*type);

        emit("(assign " + var(local) + " (shift " + (binary.getOpcode() == clang::BO_Shl ? "shl " : "shr ") + *type + " " + *first + " " + *second + "))");
        return copyOf(local);
      }

      // `~a` of an integer of the type its promotion gives, in a temporary: its bits flipped, the `xor`
      // with all ones Clang emits.
      std::optional<std::string> complement(const clang::UnaryOperator& unary) {
        const auto computed = unary.getType().getCanonicalType().getUnqualifiedType();
        const auto type = memType(computed);
        if (!type || !computed->isIntegerType() || computed->isBooleanType() || unary.getSubExpr()->getType().getCanonicalType().getUnqualifiedType() != computed) {
          return missing("the operator ~ of what is not an integer");
        }

        const auto value = operand(unary.getSubExpr());
        if (!value) {
          return std::nullopt;
        }

        const auto local = temporary(*type);

        emit("(assign " + var(local) + " (bitop xor " + *type + " " + *value + " (const -1)))");
        return copyOf(local);
      }

      // `__builtin_ctzg(a, fallback)` and `__builtin_clzg(a, fallback)`, which libc++'s countr_zero and
      // countl_zero are, in a temporary of the call's type: the trailing or leading zero bits of an unsigned
      // `a` in its width, or `fallback` when `a` is 0, as Clang selects. The form without a fallback,
      // undefined at 0, is not translated.
      std::optional<std::string> count(const clang::CallExpr& call) {
        const auto* bits = call.getNumArgs() == 2 ? call.getArg(0) : nullptr;
        const auto value_type = bits == nullptr ? clang::QualType{} : bits->getType().getCanonicalType();
        const auto type = bits == nullptr ? std::nullopt : memType(value_type);
        const auto result = memType(call.getType());
        if (!type || !result || !value_type->isUnsignedIntegerType() || value_type->isBooleanType() || !call.getType()->isIntegerType() || effects(*call.getArg(1))) {
          return missing("a count of zero bits without a fallback, or of what is not an unsigned integer");
        }

        const auto value = operand(bits);
        const auto fallback = value ? operand(call.getArg(1)) : std::nullopt;
        if (!fallback) {
          return std::nullopt;
        }

        const auto local = temporary(*result);

        emit("(assign " + var(local) + " (count " + (call.getBuiltinCallee() == clang::Builtin::BI__builtin_ctzg ? "ctz " : "clz ") + *type + " " + *value + " " + *fallback + "))");
        return copyOf(local);
      }

      // `a && b` and `a || b` as a bool, 1 or 0: the right operand evaluated only when the left does not
      // decide, as `branch` tests them.
      std::optional<std::string> logical(const clang::BinaryOperator& binary) {
        const auto local = temporary("(int 1 unsigned)");
        const auto yes = newBlock();
        const auto no = newBlock();
        const auto join = newBlock();

        if (!branch(&binary, yes, no)) {
          return std::nullopt;
        }

        startBlock(yes);
        emit("(assign " + var(local) + " (use (const 1)))");
        jump(join);
        startBlock(no);
        emit("(assign " + var(local) + " (use (const 0)))");
        jump(join);
        startBlock(join);
        return copyOf(local);
      }

      // `a == b` and the other comparisons, of two integers of the type the usual conversions give them,
      // or of two pointers: 1 or 0 in a bool. `a > b` is `b < a`. An operand read before the other's
      // effects is held first, as Clang evaluates the left one first.
      std::optional<std::string> comparison(const clang::BinaryOperator& binary) {
        const auto* left = binary.getLHS();
        const auto* right = binary.getRHS();
        const bool pointers = left->getType()->isPointerType() || left->getType()->isNullPtrType();
        const auto type = memType(left->getType());
        if (!type || (!pointers && !left->getType()->isIntegerType()) || left->getType().getCanonicalType().getUnqualifiedType() != right->getType().getCanonicalType().getUnqualifiedType()) {
          return missing("a comparison of what is not two integers of one type or two pointers");
        }

        auto first = operand(left);
        if (!first) {
          return std::nullopt;
        }

        if (effects(*right) && !first->starts_with("(const ") && *first != "(null)") {
          const auto held = temporary(*type);

          emit("(assign " + var(held) + " (use " + *first + "))");
          first = copyOf(held);
        }

        const auto second = operand(right);
        if (!second) {
          return std::nullopt;
        }

        std::string op;
        bool swap = false;

        switch (binary.getOpcode()) {
        case clang::BO_EQ:
          op = "eq";
          break;
        case clang::BO_NE:
          op = "ne";
          break;
        case clang::BO_LT:
          op = "lt";
          break;
        case clang::BO_LE:
          op = "le";
          break;
        case clang::BO_GT:
          op = "lt";
          swap = true;
          break;
        default:
          op = "le";
          swap = true;
          break;
        }

        const auto& [a, b] = swap ? std::pair{*second, *first} : std::pair{*first, *second};
        const auto local = temporary("(int 1 unsigned)");

        emit("(assign " + var(local) + (pointers ? " (ptrcmp " + op + " " : " (binop " + op + " " + *type + " ") + a + " " + b + "))");
        return copyOf(local);
      }

      // `a + b`, `a - b`, `a * b`, `a / b` and `a % b` of two integers of the type the usual conversions
      // give them, in a temporary, as tbc-core's operations on that type compute them: modulo 2^bits, as
      // unsigned arithmetic is and signed arithmetic under -fwrapv, without which signed overflow is
      // undefined and the operation is not translated. A division by zero traps in tbc-core, which
      // Clang's does only with a trapping sanitizer, so the divisor must be a constant other than 0. A
      // pointer plus an integer is the pointer that many elements further (`elementAt`).
      std::optional<std::string> arithmetic(const clang::BinaryOperator& binary) {
        const auto* left = binary.getLHS();
        const auto* right = binary.getRHS();
        const auto opcode = binary.getOpcode();

        if (opcode == clang::BO_Add && (left->getType()->isPointerType() || right->getType()->isPointerType())) {
          if (!left->getType()->isPointerType()) {
            return missing("an integer plus a pointer, written in that order");
          }

          const auto local = elementAt(left, right, left->getType()->getPointeeType());
          if (!local) {
            return std::nullopt;
          }

          return copyOf(*local);
        }

        // `p - n`: `p` plus the index negated in the pointer's width, as Clang's `sub i64 0, n` feeds the GEP.
        if (opcode == clang::BO_Sub && left->getType()->isPointerType() && right->getType()->isIntegerType()) {
          const auto local = elementAt(left, right, left->getType()->getPointeeType(), true);
          if (!local) {
            return std::nullopt;
          }

          return copyOf(*local);
        }

        const auto computed = binary.getType().getCanonicalType().getUnqualifiedType();
        const auto type = memType(computed);
        if (!type || !computed->isIntegerType() || computed->isBooleanType() || left->getType().getCanonicalType().getUnqualifiedType() != computed || right->getType().getCanonicalType().getUnqualifiedType() != computed) {
          return missing("arithmetic on what is not two integers of one type");
        }

        if (computed->isSignedIntegerType() && !context_.getLangOpts().isSignedOverflowDefined()) {
          return missing("signed arithmetic whose overflow is undefined, without -fwrapv");
        }

        if (opcode == clang::BO_Div || opcode == clang::BO_Rem) {
          const auto divisor = right->getIntegerConstantExpr(context_);
          if (!divisor || divisor->isZero()) {
            return missing("a division by what is not a constant other than 0");
          }
        }

        auto first = operand(left);
        if (!first) {
          return std::nullopt;
        }

        if (effects(*right)) {
          hold(*first);
        }

        const auto second = operand(right);
        if (!second) {
          return std::nullopt;
        }

        const char* op = "add";

        switch (opcode) {
        case clang::BO_Sub:
          op = "sub";
          break;
        case clang::BO_Mul:
          op = "mul";
          break;
        case clang::BO_Div:
          op = "div";
          break;
        case clang::BO_Rem:
          op = "rem";
          break;
        default:
          break;
        }

        const auto local = temporary(*type);

        emit("(assign " + var(local) + " (binop " + op + " " + *type + " " + *first + " " + *second + "))");
        return copyOf(local);
      }

      // `c ? a : b` of a scalar: a local each arm assigns, read where they join.
      std::optional<std::string> choice(const clang::ConditionalOperator& conditional) {
        const auto type = memType(conditional.getType());
        if (!type || conditional.isGLValue()) {
          return missing("a conditional that is not a scalar value");
        }

        const auto local = temporary(*type);
        const auto yes = newBlock();
        const auto no = newBlock();
        const auto join = newBlock();

        if (!branch(conditional.getCond(), yes, no)) {
          return std::nullopt;
        }

        for (const auto& [target, arm] : {std::pair{yes, conditional.getTrueExpr()}, std::pair{no, conditional.getFalseExpr()}}) {
          startBlock(target);

          const auto value = operand(arm);
          if (!value) {
            return std::nullopt;
          }

          emit("(assign " + var(local) + " (use " + *value + "))");
          jump(join);
        }

        startBlock(join);
        return copyOf(local);
      }

      std::optional<std::string> conversion(const clang::CastExpr& cast) {
        const auto* inner = cast.getSubExpr();

        switch (cast.getCastKind()) {
        case clang::CK_LValueToRValue: {
          if (auto constant = constantVariable(inner)) {
            return constant;
          }

          const auto loaded = place(inner);
          if (!loaded) {
            return std::nullopt;
          }

          return "(copy " + *loaded + ")";
        }
        case clang::CK_NoOp:
          return operand(inner);
        // An array's name is the address of its first element, which is the array's own.
        case clang::CK_ArrayToPointerDecay:
          return address(inner);
        case clang::CK_BitCast:
          if (!cast.getType()->isPointerType() || !inner->getType()->isPointerType()) {
            return missing("a bit cast that is not between pointers");
          }

          return operand(inner);
        // A null pointer constant is null, and so is an object of std::nullptr_t, which the conversion
        // designates but does not read (CWG 2140).
        case clang::CK_NullToPointer: {
          const auto* designated = inner->IgnoreParens();

          for (const auto* load = llvm::dyn_cast<clang::ImplicitCastExpr>(designated); load != nullptr && load->getCastKind() == clang::CK_LValueToRValue; load = llvm::dyn_cast<clang::ImplicitCastExpr>(designated)) {
            designated = load->getSubExpr()->IgnoreParens();
          }

          if (designated->isGLValue()) {
            if (!place(designated)) {
              return std::nullopt;
            }
          } else if (!llvm::isa<clang::CXXNullPtrLiteralExpr>(designated) && !llvm::isa<clang::GNUNullExpr>(designated) && !designated->getType()->isIntegerType()) {
            // A computed std::nullptr_t, as a call returning one, is evaluated for its effects.
            if (!operand(designated)) {
              return std::nullopt;
            }
          }

          return std::string("(null)");
        }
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

      // A variable Clang's code generation reads as its value rather than loading it, as
      // CodeGenFunction::tryEmitAsConstant does: not a parameter, of an integer type const and not
      // volatile, whose value the constant evaluator gives, as `std::numeric_limits<T>::__max` and a
      // `static constexpr` member. A const variable whose initializer is not constant is loaded.
      std::optional<std::string> constantVariable(const clang::Expr* expression) {
        const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(expression->IgnoreParens());
        const auto* declared = reference == nullptr ? nullptr : llvm::dyn_cast<clang::VarDecl>(reference->getDecl());
        if (declared == nullptr || llvm::isa<clang::ParmVarDecl>(declared) || reference->refersToEnclosingVariableOrCapture()) {
          return std::nullopt;
        }

        const auto type = declared->getType().getCanonicalType();
        const auto qualifiers = type.getLocalQualifiers();
        if (!qualifiers.hasConst() || qualifiers.hasVolatile() || !type->isIntegerType() || type->isEnumeralType()) {
          return std::nullopt;
        }

        clang::Expr::EvalResult result;
        if (!reference->EvaluateAsRValue(result, context_) || result.HasSideEffects || !result.Val.isInt()) {
          return std::nullopt;
        }

        return "(const " + llvm::toString(result.Val.getInt(), 10) + ")";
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

        if (const auto* list = llvm::dyn_cast_or_null<clang::CXXParenListInitExpr>(initializer); list != nullptr && made.getAllocatedType()->isRecordType()) {
          return aggregatePlacement(made, *list);
        }

        // A copy or a move by a trivial constructor, as std::construct_at(p, entry): the pointer read first,
        // then the source's bytes over the object's, the llvm.memcpy Clang emits; and `p`.
        if (const auto* copied = llvm::dyn_cast_or_null<clang::CXXConstructExpr>(initializer); copied != nullptr && made.getAllocatedType()->isRecordType() && copied->getNumArgs() == 1 && copied->getConstructor()->isTrivial() && copied->getConstructor()->isCopyOrMoveConstructor() && !made.getAllocatedType().isVolatileQualified() && !copied->getArg(0)->getType().isVolatileQualified()) {
          if (effects(*copied->getArg(0))) {
            return missing("a placement new whose initializer has side effects");
          }

          const auto pointer = operand(made.getPlacementArg(0));
          if (!pointer) {
            return std::nullopt;
          }

          const auto local = pointerOf(*pointer);
          const auto source = address(copied->getArg(0));
          if (!source) {
            return std::nullopt;
          }

          if (!emptyRecord(made.getAllocatedType())) {
            emit("(call _ memcpy " + copyOf(local) + " " + *source + " (const " + std::to_string(context_.getTypeSizeInChars(made.getAllocatedType()).getQuantity()) + "))");
          }

          return copyOf(local);
        }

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

      // `::new (p) T(v...)` of an aggregate of scalar fields, one value each, as std::construct_at builds an
      // aggregate in C++20: the pointer read first, then each field stored at its offset once its value is
      // computed, in the order the fields are declared, as Clang's code does; and `p`.
      std::optional<std::string> aggregatePlacement(const clang::CXXNewExpr& made, const clang::CXXParenListInitExpr& list) {
        const auto* record = made.getAllocatedType()->getAsCXXRecordDecl();
        const auto values = list.getInitExprs();
        if (record == nullptr || !record->isAggregate() || record->isUnion() || record->getNumBases() != 0 || list.getArrayFiller() != nullptr || static_cast<std::size_t>(std::distance(record->field_begin(), record->field_end())) != values.size() || llvm::any_of(values, [](const clang::Expr* value) {
              return effects(*value);
            })) {
          return missing("a placement new of an aggregate whose list does not give each field a value without side effects");
        }

        const auto pointer = operand(made.getPlacementArg(0));
        if (!pointer) {
          return std::nullopt;
        }

        const auto local = pointerOf(*pointer);
        const auto& layout = context_.getASTRecordLayout(record);
        std::size_t index = 0;

        for (const auto* field : record->fields()) {
          const auto type = memType(field->getType());
          if (!type || field->isBitField() || field->getType()->isReferenceType()) {
            return missing("a placement new of an aggregate with a field that is not a scalar");
          }

          const auto value = operand(values[index++]);
          if (!value) {
            return std::nullopt;
          }

          const auto offset = context_.toCharUnitsFromBits(static_cast<std::int64_t>(layout.getFieldOffset(field->getFieldIndex()))).getQuantity();

          emit("(assign (at " + std::to_string(local) + " " + std::to_string(offset) + " " + *type + ") (use " + *value + "))");
        }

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

      // The C library's allocation functions, memcpy, memmove and memset, which tbc-heap's externals of the
      // same names give their semantics: a call of one is a call of the external, with no body to lower.
      // Clang emits memcpy as llvm.memcpy, whose ranges may not overlap unless equal; tbc-heap's may not
      // overlap. memmove's, llvm.memmove's, may. memset, llvm.memset, writes its value's low byte.
      static std::optional<std::string_view> external(const clang::FunctionDecl& callee) {
        if (!callee.isExternC() || !callee.getDeclContext()->getRedeclContext()->isTranslationUnit() || callee.getIdentifier() == nullptr) {
          return std::nullopt;
        }

        for (const std::string_view name : {"malloc", "free", "posix_memalign", "memcpy", "memmove", "memset"}) {
          if (callee.getName() == llvm::StringRef(name)) {
            return name;
          }
        }

        return std::nullopt;
      }

      // A call of a function whose body the program has, or of an external: `(call DEST ID ARGS)`,
      // `this` first, a reference argument as the address of what it designates. Its result goes to a new
      // temporary when `result` asks for one, or to the local `into`. A static method called through an
      // object evaluates the object first, as Clang does, and passes none.
      bool callStatement(const clang::CallExpr& call, std::size_t* result, const std::string& type, std::optional<std::size_t> into = std::nullopt, std::optional<std::size_t> slot = std::nullopt) {
        const auto* callee = call.getDirectCallee();
        if (callee == nullptr) {
          return fail("an indirect call");
        }

        const auto library = external(*callee);
        if (call.getBuiltinCallee() != 0 && !library) {
          return fail("the builtin " + callee->getNameAsString());
        }

        // An operator that is not a method, as a hidden friend's `a == b`, is a call of its operands in order,
        // as Clang evaluates them for the Itanium C++ ABI; but an assignment's, below.
        const auto* overloaded = llvm::isa<clang::CXXMethodDecl>(callee) ? llvm::dyn_cast<clang::CXXOperatorCallExpr>(&call) : nullptr;
        if (overloaded != nullptr && overloaded->getOperator() != clang::OO_Subscript && overloaded->getOperator() != clang::OO_Call) {
          return fail("an operator call other than a method's [] or ()");
        }

        // C++17 sequences an assignment's right operand first, so Clang evaluates `a += b`'s `b` before `a`.
        const auto* assigned = llvm::dyn_cast<clang::CXXOperatorCallExpr>(&call);
        if (assigned != nullptr && assigned->isAssignmentOp()) {
          return fail("an assignment operator that is not a method, whose right operand is evaluated first");
        }

        if (callee->isVariadic()) {
          return fail("a call of a variadic function");
        }

        // A record result is constructed at the slot the caller passes, first, before `this`.
        const auto returned = call.getCallReturnType(context_);
        if (returned->isRecordType() != slot.has_value()) {
          return fail("a call whose record result has no slot, or a slot for a result that is not a record");
        }

        llvm::SmallVector<std::string, 4> arguments;
        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(callee);

        if (slot) {
          arguments.push_back(copyOf(*slot));
        }

        if (method != nullptr && method->isExplicitObjectMemberFunction()) {
          return fail("a call of a method with an explicit object parameter");
        }

        // `a[i]` and `f(x)` of a method are member calls on their first operand, which Clang evaluates
        // first, as it does the object of `o.m(x)`.
        llvm::ArrayRef<const clang::Expr*> given{call.getArgs(), call.getNumArgs()};

        if (overloaded != nullptr && (method == nullptr || !method->isInstance() || given.empty())) {
          return fail("an operator call that is not a method's");
        }

        if (const auto* member = llvm::dyn_cast<clang::CXXMemberCallExpr>(&call); member != nullptr || overloaded != nullptr) {
          if (method == nullptr || !method->isInstance()) {
            return fail("a member call of what is not an instance method");
          }

          const auto* chosen = member == nullptr ? nullptr : llvm::dyn_cast<clang::MemberExpr>(member->getCallee()->IgnoreParens());
          if (method->isVirtual() && !method->hasAttr<clang::FinalAttr>() && !method->getParent()->hasAttr<clang::FinalAttr>() && (chosen == nullptr || !chosen->hasQualifier())) {
            return fail("a virtual call");
          }

          // A record prvalue the method is called on is materialized first, in storage of its own.
          const auto* object = member != nullptr ? member->getImplicitObjectArgument() : given.front();
          if (object == nullptr || (effects(*object) && !llvm::isa<clang::MaterializeTemporaryExpr>(bare(object)))) {
            return fail("a member call on an object whose evaluation has side effects");
          }

          const auto self = object->getType()->isPointerType() ? operand(object) : address(object);
          if (!self) {
            return false;
          }

          arguments.push_back(*self);
          if (overloaded != nullptr) {
            given = given.drop_front();
          }
        } else if (method != nullptr && method->isInstance()) {
          return fail("a call of an instance method that is not a member call");
        } else if (const auto* chosen = llvm::dyn_cast<clang::MemberExpr>(call.getCallee()->IgnoreParenImpCasts())) {
          // `p->f()` or `o.f()` of a static method: the pointer is read, the object only designated.
          const auto* base = chosen->getBase();
          if (effects(*base)) {
            return fail("a member call on an object whose evaluation has side effects");
          }

          if (chosen->isArrow()) {
            const auto self = operand(base);
            if (!self) {
              return false;
            }

            if (!localCopied(*self) && !self->starts_with("(const ") && *self != "(null)") {
              emit("(assign " + var(temporary("(ptr)")) + " (use " + *self + "))");
            }
          } else if (!object(base)) {
            return false;
          }
        }

        if (!lowerArguments(*callee, given, arguments)) {
          return false;
        }

        std::string destination = "_";

        if (into) {
          destination = var(*into);
        } else if (result != nullptr) {
          *result = temporary(type);
          destination = var(*result);
        }

        emitCall(*callee, destination, arguments);
        if (!library) {
          callees_.push_back(callee);
        }

        return true;
      }

      // The arguments of a call, after those `arguments` holds, left to right, as Clang evaluates them
      // for the Itanium ABI: what an earlier one reads is held before a later one's effects.
      bool lowerArguments(const clang::FunctionDecl& callee, llvm::ArrayRef<const clang::Expr*> given, llvm::SmallVectorImpl<std::string>& arguments) {
        if (given.size() != callee.getNumParams()) {
          return fail("a call whose arguments are not its parameters");
        }

        for (std::size_t index = 0; index < given.size(); ++index) {
          const auto* argument = given[index];

          // A default argument is its expression, evaluated at the call, as Clang does; one with effects is
          // not translated.
          if (const auto* fallback = llvm::dyn_cast<clang::CXXDefaultArgExpr>(argument)) {
            if (effects(*fallback->getExpr())) {
              return fail("a default argument with effects");
            }

            argument = fallback->getExpr();
          }

          if (effects(*argument)) {
            for (auto& earlier : arguments) {
              hold(earlier);
            }
          }

          const auto parameter = callee.getParamDecl(static_cast<unsigned>(index))->getType();
          if (!parameter->isReferenceType() && !memType(parameter)) {
            if (!recordArgument(argument, parameter, arguments)) {
              return false;
            }

            continue;
          }

          const auto value = parameter->isReferenceType() ? address(argument) : operand(argument);
          if (!value) {
            return false;
          }

          arguments.push_back(*value);
        }

        return true;
      }

      // A record passed by value, as the scalars the callee's parameter is filled with (`spill`): a prvalue
      // is constructed in storage of its own, which ends with the full-expression, as Clang's argument
      // temporary does; a trivial copy of an object reads the object's scalars, which Clang copies first.
      bool recordArgument(const clang::Expr* argument, clang::QualType parameter, llvm::SmallVectorImpl<std::string>& arguments) {
        const auto split = leaves(parameter);
        if (!split || tried()) {
          return fail("a record argument that is not a record of scalars, or one in a try block");
        }

        const auto* value = argument->IgnoreParens();
        std::size_t pointer = 0;

        if (const auto* copied = llvm::dyn_cast<clang::CXXConstructExpr>(value); copied != nullptr && copied->getConstructor()->isCopyOrMoveConstructor() && copied->getConstructor()->isTrivial() && copied->getNumArgs() == 1) {
          const auto source = address(copied->getArg(0));
          if (!source) {
            return false;
          }

          pointer = pointerOf(*source);
        } else {
          if (value->isGLValue() || value->getType().getCanonicalType().getUnqualifiedType() != parameter.getCanonicalType().getUnqualifiedType()) {
            return fail("a record argument that is neither a prvalue of its type nor a trivial copy");
          }

          const auto made = recordStorage(parameter);
          if (!construct(value, made.pointer)) {
            return false;
          }

          ending_.push_back(made.object);
          pointer = made.pointer;
        }

        for (const auto& scalar : *split) {
          arguments.push_back("(copy (at " + std::to_string(pointer) + " " + std::to_string(scalar.offset) + " " + scalar.type + "))");
        }

        return true;
      }

      // The local holding a pointer operand: its own, or a temporary.
      std::size_t pointerOf(const std::string& pointer) {
        if (const auto local = localCopied(pointer)) {
          return *local;
        }

        const auto local = temporary("(ptr)");

        emit("(assign " + var(local) + " (use " + pointer + "))");
        return local;
      }

      // `(call DEST ID ARGS)`. A call that may throw unwinds to the innermost handler, out of the
      // function, or into std::terminate out of a noexcept one.
      void emitCall(const clang::FunctionDecl& callee, const std::string& destination, llvm::ArrayRef<std::string> arguments) {
        const auto library = external(callee);
        std::string text = "(call " + destination + " " + (library ? std::string(*library) : coreIdentifier(callee, context_));

        for (const auto& argument : arguments) {
          text += " " + argument;
        }

        emit(text + ")");

        const auto* prototype = callee.getType()->getAs<clang::FunctionProtoType>();
        if (prototype == nullptr || !prototype->isNothrow()) {
          unwindTo();
        }
      }

      // The block may unwind: to the innermost handler, to std::terminate in a noexcept function, or out.
      void unwindTo() {
        if (!handlers_.empty()) {
          blocks_[current_].unwind = handlers_.back();
        } else if (terminates_) {
          blocks_[current_].unwind = terminateBlock();
        }
      }

      // The landing pad of a noexcept function: std::terminate, which runs the terminate handler and stops
      // the program.
      std::size_t terminateBlock() {
        if (!terminate_block_) {
          terminate_block_ = newBlock();
          blocks_[*terminate_block_].end = terminator{.text = "(trap \"std::terminate\")"};
          blocks_[*terminate_block_].closed = true;
        }

        return *terminate_block_;
      }

      // A branch on a condition. `full` says the condition is a statement's whole condition, a
      // full-expression, whose temporaries end before the branch.
      bool branch(const clang::Expr* condition, std::size_t yes, std::size_t no, bool full = false) {
        condition = condition->IgnoreParens();
        if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(condition); unary != nullptr && unary->getOpcode() == clang::UO_LNot) {
          return branch(unary->getSubExpr(), no, yes, full);
        }

        // `a && b` tests `b` only when `a` holds, `a || b` only when it does not, as Clang branches on them.
        if (const auto* binary = llvm::dyn_cast<clang::BinaryOperator>(condition); binary != nullptr && binary->isLogicalOp()) {
          const auto rest = newBlock();
          const bool both = binary->getOpcode() == clang::BO_LAnd;

          if (!branch(binary->getLHS(), both ? rest : yes, both ? no : rest, full)) {
            return false;
          }

          startBlock(rest);
          return branch(binary->getRHS(), yes, no, full);
        }

        // An integer tested for being 0, as tbc-heap's branch tests it.
        if (const auto* cast = llvm::dyn_cast<clang::ImplicitCastExpr>(condition); cast != nullptr && cast->getCastKind() == clang::CK_IntegralToBoolean) {
          condition = cast->getSubExpr();
        } else if (!condition->getType()->isBooleanType()) {
          return fail("a condition that is not a bool or an integer");
        }

        auto value = operand(condition);
        if (!value) {
          return false;
        }

        if (!ending_.empty()) {
          if (!full) {
            return fail("a temporary bound to a reference in a condition");
          }

          // The condition's temporaries, as the span a subscript is called on, end with it, before the
          // branch, as Clang's cleanup does: the value is read first, into a temporary of its own unless it
          // is a scalar local none of them is.
          const auto local = localCopied(*value);
          if (!value->starts_with("(const ") && (!local || std::ranges::find(ending_, *local) != ending_.end())) {
            const auto held = temporary(operandType(*value));

            emit("(assign " + var(held) + " (use " + *value + "))");
            value = copyOf(held);
          }

          endFullExpression();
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

        // A throw keeps the cleanup of the exception object it initializes, which `raise` reads.
        if (const auto* cleanups = llvm::dyn_cast<clang::ExprWithCleanups>(expression); cleanups != nullptr && cleanups->getNumObjects() == 0 && llvm::isa<clang::CXXThrowExpr>(cleanups->getSubExpr()->IgnoreParens())) {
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
          // The right operand is sequenced before the left, and a store evaluates its value first: what
          // it reads is held before the left operand's effects.
          auto value = operand(binary->getRHS());
          if (value && effects(*binary->getLHS())) {
            hold(*value);
          }

          const auto target = value ? place(binary->getLHS()) : std::nullopt;
          if (!target) {
            return false;
          }

          emit("(assign " + *target + " (use " + *value + "))");
          return true;
        }

        if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(expression); unary != nullptr && unary->isIncrementDecrementOp()) {
          return step(*unary);
        }

        if (const auto* compound = llvm::dyn_cast<clang::CompoundAssignOperator>(expression)) {
          return advance(*compound);
        }

        if (const auto* assignment = llvm::dyn_cast<clang::CXXOperatorCallExpr>(expression); assignment != nullptr && assignment->getOperator() == clang::OO_Equal) {
          return recordAssignment(*assignment);
        }

        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(expression)) {
          return callEffect(*call);
        }

        if (const auto* made = llvm::dyn_cast<clang::CXXNewExpr>(expression)) {
          return placement(*made).has_value();
        }

        if (const auto* thrown = llvm::dyn_cast<clang::CXXThrowExpr>(expression)) {
          return raise(*thrown);
        }

        return fail(std::string("the expression statement ") + expression->getStmtClassName());
      }

      // `p += n` of a pointer whose value is discarded: the right operand first, as C++17 sequences it, then
      // the pointer read and written back `n` elements further, the GEP `elementAt` computes. An integer is
      // `update`d.
      bool advance(const clang::CompoundAssignOperator& compound) {
        if (!compound.getLHS()->getType()->isPointerType()) {
          return update(compound);
        }

        const auto* left = compound.getLHS();
        const auto* right = compound.getRHS();
        const auto type = left->getType()->getPointeeType();
        if (compound.getOpcode() != clang::BO_AddAssign || type.isNull() || type->isIncompleteType() || type->isFunctionType() || type->isVoidType() || type->isVariablyModifiedType() || !right->getType()->isIntegerType() || right->getType()->isEnumeralType() || context_.getTypeSize(right->getType()) > 64) {
          return fail("a compound assignment other than a pointer advanced by an integer of at most 64 bits");
        }

        auto value = operand(right);
        if (!value) {
          return false;
        }

        if (effects(*left)) {
          hold(*value);
        }

        const auto target = place(left);
        if (!target) {
          return false;
        }

        emit("(assign " + *target + " (offset (copy " + *target + ") " + *value + " " + std::to_string(context_.getTypeSizeInChars(type).getQuantity()) + "))");
        return true;
      }

      // `x += v`, `x -= v`, `x &= v`, `x |= v` or `x ^= v` of an integer whose value is discarded, `v` of
      // the type of `x`, which the operation computes in: the right operand first, as C++17 sequences it,
      // then the place read and written back with the operation, as `arithmetic` and `bitwise` compute it.
      bool update(const clang::CompoundAssignOperator& compound) {
        const auto* left = compound.getLHS();
        const auto* right = compound.getRHS();
        const auto type = left->getType().getCanonicalType().getUnqualifiedType();
        const auto cell = memType(type);
        const auto same = [&](clang::QualType other) {
          return other.getCanonicalType().getUnqualifiedType() == type;
        };

        if (!cell || !type->isIntegerType() || type->isBooleanType() || !same(compound.getComputationLHSType()) || !same(compound.getComputationResultType()) || !same(right->getType())) {
          return fail("a compound assignment other than a pointer advanced by an integer, or an integer updated by one of its type");
        }

        std::string operation;

        switch (compound.getOpcode()) {
        case clang::BO_AddAssign:
          operation = "binop add";
          break;
        case clang::BO_SubAssign:
          operation = "binop sub";
          break;
        case clang::BO_AndAssign:
          operation = "bitop and";
          break;
        case clang::BO_OrAssign:
          operation = "bitop or";
          break;
        case clang::BO_XorAssign:
          operation = "bitop xor";
          break;
        default:
          return fail("a compound assignment other than +=, -=, &=, |= and ^=");
        }

        if (operation.starts_with("binop") && type->isSignedIntegerType() && !context_.getLangOpts().isSignedOverflowDefined()) {
          return fail("a signed compound assignment whose overflow is undefined, without -fwrapv");
        }

        auto value = operand(right);
        if (!value) {
          return false;
        }

        if (effects(*left)) {
          hold(*value);
        }

        const auto target = place(left);
        if (!target) {
          return false;
        }

        emit("(assign " + *target + " (" + operation + " " + *cell + " (copy " + *target + ") " + *value + "))");
        return true;
      }

      // `a = b` of a class whose copy or move assignment is trivial, as `representation_.heap = {...}`: Clang
      // evaluates the right operand first, into a temporary when it is a prvalue, then the left, and copies
      // the right one's bytes over the left one's with llvm.memcpy, which is tbc-heap's memcpy.
      bool recordAssignment(const clang::CXXOperatorCallExpr& assignment) {
        const auto* method = llvm::dyn_cast_or_null<clang::CXXMethodDecl>(assignment.getDirectCallee());
        if (method == nullptr || !method->isTrivial() || (!method->isCopyAssignmentOperator() && !method->isMoveAssignmentOperator()) || assignment.getNumArgs() != 2) {
          return fail("an assignment of a class whose assignment operator is not trivial");
        }

        const auto* left = assignment.getArg(0);
        const auto* right = assignment.getArg(1);
        const auto type = left->getType();
        const auto size = context_.getTypeSizeInChars(type).getQuantity();

        // Clang copies only the data of a class whose tail padding may hold another object's bytes.
        if (type.isVolatileQualified() || right->getType().isVolatileQualified() || context_.getTypeInfoDataSizeInChars(type).Width.getQuantity() != size) {
          return fail("an assignment of a volatile class, or of one whose tail padding may hold another object");
        }

        auto source = address(right);
        if (!source) {
          return false;
        }

        if (effects(*left)) {
          hold(*source);
        }

        const auto target = address(left);
        if (!target) {
          return false;
        }

        if (!emptyRecord(type)) {
          // Compiler-generated trivial copy/move assignment is well-defined for exact self-assignment
          // (`a = a`), unlike C `memcpy` which forbids overlapping ranges.
          emit("(call _ memmove " + *target + " " + *source + " (const " + std::to_string(size) + "))");
        }

        return true;
      }

      // `++x`, `x++`, `--x` or `x--` whose value is discarded: of an integer, the place read and written
      // back plus or minus 1, wrapping as `arithmetic` does; of a pointer, moved one element.
      bool step(const clang::UnaryOperator& unary) {
        const auto type = unary.getSubExpr()->getType().getCanonicalType();

        // A pointer moves one element, as `p += 1` does (`advance`), the GEP Clang emits.
        if (type->isPointerType()) {
          const auto element = type->getPointeeType();
          if (element->isIncompleteType() || element->isFunctionType() || element->isVoidType() || element->isVariablyModifiedType()) {
            return fail("an increment or decrement of a pointer to what is not a complete object type of constant size");
          }

          const auto target = place(unary.getSubExpr());
          if (!target) {
            return false;
          }

          emit("(assign " + *target + " (offset (copy " + *target + ") (const " + (unary.isIncrementOp() ? "1" : "-1") + ") " + std::to_string(context_.getTypeSizeInChars(element).getQuantity()) + "))");
          return true;
        }

        if (!type->isIntegerType() || type->isBooleanType() || type->isEnumeralType()) {
          return fail("an increment or decrement of what is not an integer");
        }

        if (type->isSignedIntegerType() && !context_.getLangOpts().isSignedOverflowDefined()) {
          return fail("a signed increment or decrement whose overflow is undefined, without -fwrapv");
        }

        const auto target = place(unary.getSubExpr());
        const auto cell = memType(type);
        if (!target || !cell) {
          return false;
        }

        emit("(assign " + *target + " (binop " + (unary.isIncrementOp() ? "add " : "sub ") + *cell + " (copy " + *target + ") (const 1)))");
        return true;
      }

      // `throw T{}` of a class whose default constructor does not throw: the exception, by its type,
      // unwinds to the innermost handler, out of the function, or into std::terminate out of a noexcept
      // one; the exception object is not modeled. `throw;` in a handler throws the exception it caught
      // on, out of the function.
      bool raise(const clang::CXXThrowExpr& thrown) {
        const auto* value = thrown.getSubExpr();
        if (value == nullptr) {
          if (catching_ == 0 || !handlers_.empty() || terminates_) {
            return fail("a rethrow outside a handler, or one a handler or std::terminate would catch");
          }

          terminate({.text = "(resume)"});
          startBlock(newBlock());
          return true;
        }

        // The exception object is constructed in place, and destroyed by the runtime once caught.
        value = value->IgnoreParens();
        if (const auto* bound = llvm::dyn_cast<clang::CXXBindTemporaryExpr>(value)) {
          value = bound->getSubExpr()->IgnoreParens();
        }

        if (const auto* cast = llvm::dyn_cast<clang::CXXFunctionalCastExpr>(value); cast != nullptr && cast->getCastKind() == clang::CK_NoOp) {
          value = cast->getSubExpr()->IgnoreParens();
        }

        const auto* made = llvm::dyn_cast<clang::CXXConstructExpr>(value);
        const auto* type = made == nullptr ? nullptr : made->getConstructor()->getType()->getAs<clang::FunctionProtoType>();
        if (made == nullptr || made->getNumArgs() != 0 || made->isElidable() || type == nullptr || !type->isNothrow()) {
          return fail("a throw of what is not a class built by a default constructor that does not throw");
        }

        // Only the library's allocation failures ds throws, `::std::bad_alloc` and `::std::bad_array_new_length`
        // of a system header, named by that canonical name: a class of the same spelling elsewhere, or one
        // derived from them, is another exception. Their construction, and their destruction when a handler
        // ends, are not lowered: the library's bodies, out of line in libc++ and inline in libstdc++'s <new>,
        // are taken to have no effect tbc-heap models.
        const auto* record = made->getConstructor()->getParent()->getDefinition();
        const bool library = record != nullptr && context_.getSourceManager().isInSystemHeader(record->getLocation()) && record->isInStdNamespace() && record->getIdentifier() != nullptr && (record->getName() == "bad_alloc" || record->getName() == "bad_array_new_length");

        if (!library) {
          return fail("a throw of a class other than the library's std::bad_alloc and std::bad_array_new_length");
        }

        unwindTo();
        terminate({.text = "(throw " + quoted("std::" + record->getName().str()) + ")"});
        startBlock(newBlock());
        return true;
      }

      bool callEffect(const clang::CallExpr& call) {
        // `__builtin_verbose_trap(category, message)`, which TELAR_CHECK expands to: the program stops.
        if (call.getBuiltinCallee() == clang::Builtin::BI__builtin_verbose_trap && call.getNumArgs() == 2) {
          const auto* category = llvm::dyn_cast<clang::StringLiteral>(call.getArg(0)->IgnoreParenImpCasts());
          const auto* message = llvm::dyn_cast<clang::StringLiteral>(call.getArg(1)->IgnoreParenImpCasts());
          if (category == nullptr || message == nullptr) {
            return fail("a verbose trap whose reason is not two string literals");
          }

          // libc++'s message begins with `FILE:LINE: `: without the line, the term holds across its versions.
          auto text = message->getString().str();
          const auto [file, rest] = message->getString().split(':');
          const auto [line, after] = rest.split(':');

          if (std::uint64_t number = 0; !line.empty() && !line.getAsInteger(10, number) && !after.empty()) {
            text = file.str() + ":" + after.str();
          }

          terminate({.text = "(trap " + quoted(category->getString().str() + ": " + text) + ")"});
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

        // `p->~T()` of a class whose destructor is trivial, as std::destroy_at's: Clang emits no code. The
        // object's lifetime ends, which tbc-heap says by ending each of its scalars, stricter than LLVM,
        // which keeps the bytes. A class that is not a record of scalars is not translated.
        if (const auto* member = llvm::dyn_cast<clang::CXXMemberCallExpr>(&call); member != nullptr && llvm::isa_and_nonnull<clang::CXXDestructorDecl>(member->getMethodDecl()) && member->getMethodDecl()->isTrivial()) {
          return trivialDestruction(*member);
        }

        if (identityArgument(&call) != nullptr) {
          return fail("a std::move or std::forward whose result is discarded");
        }

        // A call that never returns ends the path; tbc-heap has no such function to call.
        if (call.getDirectCallee() != nullptr && call.getDirectCallee()->isNoReturn()) {
          return fail("a call of a function that does not return");
        }

        // A record result is constructed at a pointer the caller passes, which a discarded one has not.
        if (call.getCallReturnType(context_)->isRecordType()) {
          return fail("a call whose record result is discarded");
        }

        return callStatement(call, nullptr, {});
      }

      bool trivialDestruction(const clang::CXXMemberCallExpr& call) {
        const auto* destructor = llvm::cast<clang::CXXDestructorDecl>(call.getMethodDecl());
        const auto* chosen = llvm::dyn_cast<clang::MemberExpr>(call.getCallee()->IgnoreParens());
        const auto split = leaves(context_.getCanonicalTagType(destructor->getParent()));
        if (chosen == nullptr || !split || effects(*chosen->getBase())) {
          return fail("a trivial destructor's call of what is not a record of scalars, or of an object whose evaluation has side effects");
        }

        std::optional<designation> designated;

        if (chosen->isArrow()) {
          if (const auto local = pointerLocal(chosen->getBase())) {
            designated = designation{.local = *local, .offset = 0, .field = false};
          }
        } else {
          designated = object(chosen->getBase());
        }

        if (!designated) {
          return false;
        }

        for (const auto& scalar : *split) {
          emit("(kill (at " + std::to_string(designated->local) + " " + std::to_string(designated->offset + scalar.offset) + " " + scalar.type + "))");
        }

        return true;
      }

      bool statement(const clang::Stmt* statement) {
        if (statement == nullptr || llvm::isa<clang::NullStmt>(statement)) {
          return true;
        }

        if (const auto* compound = llvm::dyn_cast<clang::CompoundStmt>(statement)) {
          const auto first = scoped_.size();

          ++scope_;

          const bool lowered = llvm::all_of(compound->body(), [&](const clang::Stmt* child) {
            return this->statement(child);
          });

          --scope_;
          endScope(first);
          return lowered;
        }

        // A static_assert holds at compile time and does nothing at run time.
        if (const auto* declarations = llvm::dyn_cast<clang::DeclStmt>(statement)) {
          return llvm::all_of(declarations->decls(), [&](const clang::Decl* declaration) {
            return llvm::isa<clang::StaticAssertDecl>(declaration) || variable(declaration);
          });
        }

        if (const auto* attempt = llvm::dyn_cast<clang::CXXTryStmt>(statement)) {
          return tryCatch(*attempt);
        }

        // `[[likely]]` and `[[unlikely]]` change the code's layout, not what it does, and tbc's own
        // annotations, as `[[tbc::unsafe]]`, nothing. Any other, as `[[assume]]`, which Clang emits as
        // llvm.assume and so makes undefined what tbc-heap would define, is not translated.
        if (const auto* attributed = llvm::dyn_cast<clang::AttributedStmt>(statement)) {
          for (const auto* attribute : attributed->getAttrs()) {
            const auto* annotation = llvm::dyn_cast<clang::AnnotateAttr>(attribute);
            if (!llvm::isa<clang::LikelyAttr>(attribute) && !llvm::isa<clang::UnlikelyAttr>(attribute) && (annotation == nullptr || !annotation->getAnnotation().starts_with("tbc::"))) {
              return fail(std::string("the statement attribute ") + attribute->getSpelling());
            }
          }

          return this->statement(attributed->getSubStmt());
        }

        if (const auto* returned = llvm::dyn_cast<clang::ReturnStmt>(statement)) {
          const auto* value = returned->getRetValue();

          // The named return value is constructed at the result's pointer already: Clang's return does
          // nothing more.
          const bool named = result_slot_ && value != nullptr && nrvo_ != nullptr && returned->getNRVOCandidate() == nrvo_;
          if (result_slot_ && !named) {
            if (value == nullptr || !construct(value, *result_slot_)) {
              return value == nullptr ? fail("a return of no value from a function returning a record") : false;
            }

            terminate({.text = "(ret)"});
          } else if (named || value == nullptr) {
            terminate({.text = "(ret)"});
          } else {
            // A reference is returned as the address of what it designates.
            const auto result = reference_result_ ? address(value) : operand(value);
            if (!result) {
              return false;
            }

            terminate({.text = "(ret " + *result + ")"});
          }

          // The return ends the frame's locals, its temporaries among them.
          ending_.clear();
          startBlock(newBlock());
          return true;
        }

        // An if is a scope of its own, which the variables of its init statement end with.
        if (const auto* choice = llvm::dyn_cast<clang::IfStmt>(statement)) {
          const auto first = scoped_.size();

          ++scope_;

          const bool lowered = choose(*choice);

          --scope_;
          endScope(first);
          return lowered;
        }

        if (llvm::isa<clang::WhileStmt>(statement) || llvm::isa<clang::ForStmt>(statement)) {
          return loop(*statement);
        }

        // `break` and `continue` jump out of the innermost loop, or to its next test.
        if (llvm::isa<clang::BreakStmt>(statement) || llvm::isa<clang::ContinueStmt>(statement)) {
          if (loops_.empty()) {
            return fail("a break or continue outside a loop, as a switch's");
          }

          jump(llvm::isa<clang::BreakStmt>(statement) ? loops_.back().exit : loops_.back().next);
          startBlock(newBlock());
          return true;
        }

        if (const auto* expression = llvm::dyn_cast<clang::Expr>(statement)) {
          if (!discard(expression)) {
            return false;
          }

          endFullExpression();
          return true;
        }

        return fail(std::string("the statement ") + statement->getStmtClassName());
      }

      // `if (init; condition) then else`: the init statement runs first, its variables in the if's scope.
      bool choose(const clang::IfStmt& choice) {
        if (choice.getConditionVariable() != nullptr || choice.isConsteval()) {
          return fail("an if with a condition variable or consteval");
        }

        if (choice.getInit() != nullptr && !statement(choice.getInit())) {
          return false;
        }

        // `if constexpr` keeps only the branch its constant selects, which is all its instantiation has.
        if (choice.isConstexpr()) {
          const auto known = choice.getCond()->getIntegerConstantExpr(context_);
          if (!known) {
            return fail("an if constexpr whose condition is not a constant");
          }

          return substatement(known->getBoolValue() ? choice.getThen() : choice.getElse());
        }

        const auto then_block = newBlock();
        const auto else_block = choice.getElse() == nullptr ? std::optional<std::size_t>() : newBlock();
        const auto join = newBlock();

        if (!branch(choice.getCond(), then_block, else_block.value_or(join), true)) {
          return false;
        }

        startBlock(then_block);
        if (!substatement(choice.getThen())) {
          return false;
        }

        jump(join);
        if (else_block) {
          startBlock(*else_block);
          if (!substatement(choice.getElse())) {
            return false;
          }

          jump(join);
        }

        startBlock(join);
        return true;
      }

      // A substatement is a block of its own, braced or not: `if (c) int x = 5;` ends `x` with it.
      bool substatement(const clang::Stmt* nested) {
        const auto first = scoped_.size();

        ++scope_;

        const bool lowered = statement(nested);

        --scope_;
        endScope(first);
        return lowered;
      }

      // `while (c) s` and `for (init; c; inc) s`: the init, then a head that tests the condition, the body,
      // and for a `for` the increment, back to the head. A condition the constant evaluator gives is a jump,
      // as `while (true)`, whose exit no path reaches. Variables of the init and the body are the loop's, an
      // inner block's (`scope_`), whose `live` in each iteration begins a new lifetime. Clang compiles the
      // loop without `mustprogress` under -fno-finite-loops, so a run that never leaves it is one the
      // semantics runs forever; without the flag LLVM may assume the loop ends, which the lowering rejects.
      bool loop(const clang::Stmt& statement) {
        if (finite_loops_) {
          return fail("a loop in a unit compiled without -fno-finite-loops, which LLVM may assume ends");
        }

        const auto* whileLoop = llvm::dyn_cast<clang::WhileStmt>(&statement);
        const auto* forLoop = llvm::dyn_cast<clang::ForStmt>(&statement);
        const auto* condition = whileLoop != nullptr ? whileLoop->getCond() : forLoop->getCond();
        const auto* increment = forLoop != nullptr ? forLoop->getInc() : nullptr;

        if ((whileLoop != nullptr && whileLoop->getConditionVariable() != nullptr) || (forLoop != nullptr && forLoop->getConditionVariable() != nullptr)) {
          return fail("a loop with a condition variable");
        }

        const auto first = scoped_.size();

        ++scope_;
        if (forLoop != nullptr && !this->statement(forLoop->getInit())) {
          return false;
        }

        const auto head = newBlock();
        const auto body = newBlock();
        const auto next = increment != nullptr ? newBlock() : head;
        const auto exit = newBlock();

        jump(head);
        startBlock(head);
        if (condition == nullptr) {
          jump(body);
        } else if (const auto known = condition->getIntegerConstantExpr(context_)) {
          jump(known->getBoolValue() ? body : exit);
        } else if (!branch(condition, body, exit, true)) {
          return false;
        }

        startBlock(body);
        loops_.push_back({.next = next, .exit = exit});

        const bool lowered = this->statement(whileLoop != nullptr ? whileLoop->getBody() : forLoop->getBody());

        loops_.pop_back();
        if (!lowered) {
          return false;
        }

        jump(next);
        if (increment != nullptr) {
          startBlock(next);
          if (!discard(increment)) {
            return false;
          }

          endFullExpression();
          jump(head);
        }

        --scope_;
        startBlock(exit);
        endScope(first);
        return true;
      }

      // A scalar variable: its storage begins at its declaration, as MIR's StorageLive, and holds its
      // initializer's value. Its address may be taken only when it is declared in the function's outer
      // block, where its storage lasts as long as the frame's.
      bool variable(const clang::Decl* declaration) {
        const auto* declared = llvm::dyn_cast<clang::VarDecl>(declaration);
        if (declared == nullptr || !declared->isLocalVarDecl() || declared->isStaticLocal() || declared->hasExternalStorage()) {
          return fail("a declaration that is not a scalar variable");
        }

        // `cleanup` calls a function where the variable's scope ends, which the lowering does not spell.
        if (declared->hasAttr<clang::CleanupAttr>()) {
          return fail("a variable with a cleanup function");
        }

        if (declared->isNRVOVariable()) {
          return namedResult(*declared);
        }

        // A reference is a pointer to what it designates, which names of it reach through; a temporary it
        // would extend is rejected where it is materialized.
        if (declared->getType()->isReferenceType()) {
          if (declared->getInit() == nullptr) {
            return fail("a reference variable without an initializer");
          }

          const auto bound = address(declared->getInit());
          if (!bound) {
            return false;
          }

          const auto local = temporary("(ptr)");

          emit("(assign " + var(local) + " (use " + *bound + "))");
          locals_[declared] = local;
          endFullExpression();
          return true;
        }

        if (declared->getType()->isRecordType()) {
          return recordVariable(*declared);
        }

        const auto type = memType(declared->getType());
        if (!type) {
          return fail("a declaration that is not a scalar variable");
        }

        const auto local = temporary(*type);

        // A variable of a function-try-block's block ends before its handler runs, as Clang's does.
        locals_[declared] = local;
        if (scope_ == 1 && !tried() && catching_ == 0) {
          framed_.insert(local);
        }

        const auto* initializer = declared->getInit();
        if (initializer == nullptr) {
          return true;
        }

        // One that may be used in constant expressions holds what its initializer evaluates to as a
        // constant, `std::is_constant_evaluated()` true, as Clang's EmitAutoVarInit stores it.
        if (declared->mightBeUsableInConstantExpressions(context_)) {
          if (const auto* constant = declared->evaluateValue()) {
            if (!constant->isInt()) {
              return fail("a variable constant-initialized to what is not an integer");
            }

            emit("(assign " + var(local) + " (use (const " + llvm::toString(constant->getInt(), 10) + ")))");
            return true;
          }
        }

        // A call's result goes to the variable itself.
        initializer = initializer->IgnoreParens();
        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(initializer); call != nullptr && identityArgument(call) == nullptr && memType(call->getCallReturnType(context_)) == type && !call->getCallReturnType(context_)->isReferenceType()) {
          if (!callStatement(*call, nullptr, *type, local)) {
            return false;
          }
        } else {
          const auto value = initialValue(initializer, declared->getType());
          if (!value) {
            return false;
          }

          emit("(assign " + var(local) + " (use " + *value + "))");
        }

        endFullExpression();
        return true;
      }

      // A record variable, as `const auto current = view();`: storage of its own, constructed by its
      // initializer, or left uninitialized by a trivial default construction, as Clang's alloca is. In the
      // function's outer block it lasts as long as the frame; in an inner one it ends with its block
      // (`endScope`), which only the block's end or a return leaves, as no loop is around it. Its destructor
      // must be trivial, as none is lowered.
      bool recordVariable(const clang::VarDecl& declared) {
        const auto* record = declared.getType()->getAsCXXRecordDecl();
        const auto* made = llvm::dyn_cast_or_null<clang::CXXConstructExpr>(declared.getInit());
        const bool uninitialized = declared.getInit() == nullptr || (made != nullptr && made->getNumArgs() == 0 && made->getConstructor()->isTrivial() && !made->requiresZeroInitialization());
        if (record == nullptr || !record->hasDefinition() || !record->hasTrivialDestructor() || declared.getType().isVolatileQualified() || (uninitialized && !record->hasTrivialDefaultConstructor()) || (scope_ != 1 && !loops_.empty()) || tried() || catching_ != 0) {
          return fail("a record variable in a loop or a try, or whose destructor or default construction is not trivial");
        }

        const auto storage = recordStorage(declared.getType());
        if (!uninitialized && !construct(declared.getInit(), storage.pointer)) {
          return false;
        }

        records_[&declared] = storage.pointer;
        if (scope_ != 1) {
          scoped_.push_back(storage.object);
        }

        endFullExpression();
        return true;
      }

      // The end of a block whose record variables `scoped_` holds from `first` on: their storage ends.
      void endScope(std::size_t first) {
        for (auto index = first; index < scoped_.size(); ++index) {
          emit("(dead " + std::to_string(scoped_[index]) + ")");
        }

        scoped_.resize(first);
      }

      // The variable a function returns by the named return value optimization, as Clang's code generation
      // applies it: the variable is the result itself, constructed at the caller's pointer, and every
      // return of it does nothing more. A destructor that is not trivial runs where an exception leaves the
      // function once the variable is constructed: Clang's cleanup, whose flag skips it on every return,
      // which returns the variable. It is lowered as a handler of the rest of the function (`cleanup`), for
      // a variable of the function's outer block, outside any try, of a function that may throw, whose
      // destructor does not.
      bool namedResult(const clang::VarDecl& declared) {
        const auto* record = declared.getType()->getAsCXXRecordDecl();
        const auto* destructor = record == nullptr ? nullptr : record->getDestructor();
        const auto* destroys = destructor == nullptr ? nullptr : destructor->getType()->getAs<clang::FunctionProtoType>();
        const bool cleans = record != nullptr && !record->hasTrivialDestructor();
        if (!result_slot_ || nrvo_ != nullptr || !context_.getLangOpts().ElideConstructors || record == nullptr || (cleans && (scope_ != 1 || !handlers_.empty() || catching_ != 0 || terminates_ || destroys == nullptr || !destroys->isNothrow() || destructor->isDeleted() || !destructor->hasBody()))) {
          return fail("a named return value without elision, or whose destructor is not trivial outside the function's outer block, in a try, in a noexcept function, or may throw");
        }

        nrvo_ = &declared;

        const auto* initializer = declared.getInit();
        if (initializer != nullptr && !construct(initializer, *result_slot_)) {
          return false;
        }

        endFullExpression();
        if (cleans) {
          // A block of its own, as a block unwinds to one handler: the construction's calls do not reach the
          // cleanup, which runs only once the variable is constructed.
          const auto constructed = newBlock();

          jump(constructed);
          startBlock(constructed);
          cleanup_ = newBlock();
          cleaned_ = types_.size();
          handlers_.push_back(*cleanup_);
        }

        return true;
      }

      // The cleanup of a named return value whose destructor is not trivial, if any: on an unwind, the
      // locals made after the variable end, the last first, as C++ ends them before it destroys the variable;
      // then its destructor at the result's pointer, and the exception goes on out of the function.
      void cleanup() {
        if (!cleanup_ || !result_slot_) {
          return;
        }

        const auto block = *cleanup_;
        const auto result = *result_slot_;
        const auto* destructor = nrvo_->getType()->getAsCXXRecordDecl()->getDestructor();

        handlers_.pop_back();
        startBlock(block);
        for (auto local = types_.size(); local > cleaned_; --local) {
          emit("(dead " + std::to_string(local - 1) + ")");
        }

        emitCall(*destructor, "_", {copyOf(result)});
        callees_.push_back(destructor);
        terminate({.text = "(resume)"});
      }

      // Whether a try block is around the statement: a handler other than the named return value's
      // cleanup, which only destroys the result and reads none of the frame's locals.
      [[nodiscard]] bool tried() const {
        return handlers_.size() > (cleanup_ ? 1U : 0U);
      }

      // `try { ... } catch (...) { ... }`: a call or a throw of the try block that unwinds goes to the
      // handler, which runs with the exception it caught; a handler that ends goes on after the
      // statement. Only `catch (...)` is translated: a typed handler matches by type, which tbc-heap's
      // exceptions do not carry beyond their name.
      bool tryCatch(const clang::CXXTryStmt& attempt) {
        if (attempt.getNumHandlers() != 1 || attempt.getHandler(0)->getExceptionDecl() != nullptr) {
          return fail("a try with a handler other than one catch (...)");
        }

        const auto body = newBlock();
        const auto handler = newBlock();
        const auto join = newBlock();

        jump(body);
        startBlock(body);
        handlers_.push_back(handler);

        const bool tried = statement(attempt.getTryBlock());

        handlers_.pop_back();
        if (!tried) {
          return false;
        }

        jump(join);
        startBlock(handler);
        ++catching_;

        const bool caught = statement(attempt.getHandler(0)->getHandlerBlock());

        --catching_;
        if (!caught) {
          return false;
        }

        jump(join);
        startBlock(join);
        return true;
      }

      // The record a prvalue constructs, at the pointer `slot` holds: a call of its constructor, as the
      // complete object's.
      bool construct(const clang::Expr* value, std::size_t slot) {
        // The record is constructed in place, destroyed by the caller: the temporary Clang binds around
        // it, and the cleanup it keeps, which destroys it should a later destructor throw (CWG 2176), do
        // nothing where no other temporary or variable is destroyed.
        value = value->IgnoreParens();
        if (const auto* cleanups = llvm::dyn_cast<clang::ExprWithCleanups>(value); cleanups != nullptr && cleanups->getNumObjects() == 0) {
          value = cleanups->getSubExpr()->IgnoreParens();
        }

        if (const auto* bound = llvm::dyn_cast<clang::CXXBindTemporaryExpr>(value)) {
          value = bound->getSubExpr()->IgnoreParens();
        }

        // `T{...}`, or `T(x)` of a converting constructor, as span's `iterator(data() + size())`: the
        // construction itself.
        if (const auto* cast = llvm::dyn_cast<clang::CXXFunctionalCastExpr>(value); cast != nullptr && (cast->getCastKind() == clang::CK_NoOp || cast->getCastKind() == clang::CK_ConstructorConversion)) {
          value = cast->getSubExpr()->IgnoreParens();
        }

        // A qualification added, or a converting constructor's call, which is the construction itself.
        while (const auto* cast = llvm::dyn_cast<clang::ImplicitCastExpr>(value)) {
          if (cast->getCastKind() != clang::CK_NoOp && cast->getCastKind() != clang::CK_ConstructorConversion) {
            break;
          }

          value = cast->getSubExpr()->IgnoreParens();
        }

        // A call returning the record constructs it at the slot, as guaranteed copy elision does.
        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(value); call != nullptr && !destroysTemporary(*call)) {
          if (call->getCallReturnType(context_).getCanonicalType().getUnqualifiedType() != value->getType().getCanonicalType().getUnqualifiedType()) {
            return fail("a record built by a call that returns another type");
          }

          return callStatement(*call, nullptr, {}, std::nullopt, slot);
        }

        if (const auto* list = llvm::dyn_cast<clang::InitListExpr>(value)) {
          return aggregate(*list, {.local = slot, .offset = 0, .field = false});
        }

        const auto* made = llvm::dyn_cast<clang::CXXConstructExpr>(value);
        if (made == nullptr || made->isElidable() || made->requiresZeroInitialization() || made->getConstructionKind() != clang::CXXConstructionKind::Complete || destroysTemporary(*made)) {
          return fail("a record result that is not a constructor's call");
        }

        llvm::SmallVector<std::string, 4> arguments{copyOf(slot)};

        if (!lowerArguments(*made->getConstructor(), {made->getArgs(), made->getNumArgs()}, arguments)) {
          return false;
        }

        emitCall(*made->getConstructor(), "_", arguments);
        callees_.push_back(made->getConstructor());
        return true;
      }

      // An aggregate's braces, as `Heap{.data = d, .size = s}`: each field's value, in the order the fields
      // are declared, stored at its offset from the slot, as Clang stores each once computed; a field the
      // braces omit is zero, and a field that is an aggregate takes its own braces.
      bool aggregate(const clang::InitListExpr& written, designation at) {
        const auto* list = written.isSemanticForm() ? &written : written.getSemanticForm();
        const auto* record = list == nullptr ? nullptr : list->getType()->getAsCXXRecordDecl();
        if (record == nullptr || !record->isAggregate() || record->isUnion() || record->getNumBases() != 0 || list->hasArrayFiller()) {
          return fail("braces that do not initialize an aggregate class of fields");
        }

        const auto& layout = context_.getASTRecordLayout(record);
        unsigned index = 0;

        for (const auto* field : record->fields()) {
          if (field->isBitField() || index >= list->getNumInits()) {
            return fail("braces that initialize a bit-field, or not every field");
          }

          const auto* initializer = list->getInit(index++);
          const auto offset = at.offset + static_cast<std::uint64_t>(context_.toCharUnitsFromBits(static_cast<std::int64_t>(layout.getFieldOffset(field->getFieldIndex()))).getQuantity());

          if (const auto* nested = llvm::dyn_cast<clang::InitListExpr>(initializer->IgnoreParens()); nested != nullptr && field->getType()->isRecordType()) {
            if (!aggregate(*nested, {.local = at.local, .offset = offset, .field = false})) {
              return false;
            }

            continue;
          }

          const auto type = memType(field->getType());
          if (!type || field->getType()->isReferenceType()) {
            return fail("braces that initialize a field that is neither a scalar nor an aggregate");
          }

          // A default member initializer's `this` is the object the braces build, not the function's.
          if (const auto* fallback = llvm::dyn_cast<clang::CXXDefaultInitExpr>(initializer->IgnoreParens()); fallback != nullptr && contains<clang::CXXThisExpr>(*fallback->getExpr())) {
            return fail("braces whose default member initializer names this");
          }

          const auto value = initialValue(initializer, field->getType());
          if (!value) {
            return false;
          }

          emit("(assign (at " + std::to_string(at.local) + " " + std::to_string(offset) + " " + *type + ") (use " + *value + "))");
        }

        return true;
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
      bool strict_aliasing_;
      bool finite_loops_;
      std::vector<std::string> types_;
      std::size_t params_ = 0;
      std::optional<std::size_t> this_;
      bool reference_result_ = false;
      bool terminates_ = false;
      llvm::DenseMap<const clang::ValueDecl*, std::size_t> locals_;
      // The pointer local holding the address of each record variable's storage, a parameter's or a local's.
      llvm::DenseMap<const clang::ValueDecl*, std::size_t> records_;
      std::vector<heap_block> blocks_;
      std::size_t current_ = 0;
      bool open_ = false;
      std::optional<std::size_t> terminate_block_;
      // The pointer a record result is constructed at, the caller's.
      std::optional<std::size_t> result_slot_;
      // The variable constructed at the result's pointer by the named return value optimization.
      const clang::VarDecl* nrvo_ = nullptr;
      // The handlers of the try blocks the lowering is in, innermost last, and how many handlers it is in.
      // The first may be the named return value's cleanup, which no try is around (`tried`).
      std::vector<std::size_t> handlers_;
      std::optional<std::size_t> cleanup_;
      // The first local made after the named return value's construction, which the cleanup ends.
      std::size_t cleaned_ = 0;
      std::size_t catching_ = 0;
      // How deep in blocks the statement is, 1 in the function's own; the variables declared at 1.
      std::size_t scope_ = 0;
      llvm::DenseSet<std::size_t> framed_;
      // The temporaries the current full-expression binds references to.
      std::vector<std::size_t> ending_;
      // The storage of the record variables of the inner blocks the lowering is in, innermost last.
      std::vector<std::size_t> scoped_;
      std::vector<const clang::FunctionDecl*> callees_;
      std::vector<const clang::VarDecl*> globals_;
      // The block a `continue` and a `break` of each loop the lowering is in go to, innermost last.
      std::vector<loop_targets> loops_;
      std::string error_;
    };

    // The integer cells of a constant `value` of `type` at byte `base`, as the layout places them, each
    // ` (OFFSET SCALAR VALUE)`: an integer, the fields of a record without a base, the elements of an array.
    // Anything else, a pointer, a floating value, a union, a bit-field, is not given.
    bool constantCells(const clang::APValue& value, clang::QualType type, std::uint64_t base, clang::ASTContext& context, std::string& out) {
      type = type.getCanonicalType();
      if (type->isIntegerType() && !type->isEnumeralType() && !type->isBitIntType()) {
        if (!value.isInt()) {
          return false;
        }

        out += " (" + std::to_string(base) + " (int " + std::to_string(context.getIntWidth(type)) + (type->isSignedIntegerType() ? " signed) " : " unsigned) ") + llvm::toString(value.getInt(), 10) + ")";
        return true;
      }

      if (const auto* array = context.getAsConstantArrayType(type)) {
        if (!value.isArray()) {
          return false;
        }

        const auto element = static_cast<std::uint64_t>(context.getTypeSizeInChars(array->getElementType()).getQuantity());

        for (unsigned index = 0; index < value.getArraySize(); ++index) {
          const auto& item = index < value.getArrayInitializedElts() ? value.getArrayInitializedElt(index) : value.getArrayFiller();
          if (!constantCells(item, array->getElementType(), base + (index * element), context, out)) {
            return false;
          }
        }

        return true;
      }

      const auto* record = type->getAsCXXRecordDecl();
      if (record == nullptr || record->isUnion() || record->getNumBases() != 0 || !value.isStruct()) {
        return false;
      }

      const auto& layout = context.getASTRecordLayout(record);

      for (const auto* field : record->fields()) {
        const auto offset = static_cast<std::uint64_t>(context.toCharUnitsFromBits(static_cast<std::int64_t>(layout.getFieldOffset(field->getFieldIndex()))).getQuantity());
        if (field->isBitField() || !constantCells(value.getStructField(field->getFieldIndex()), field->getType(), base + offset, context, out)) {
          return false;
        }
      }

      return true;
    }
  }

  std::string lowerToHeap(const clang::FunctionDecl& function, clang::ASTContext& context, bool strict_aliasing, bool finite_loops, std::vector<const clang::FunctionDecl*>& callees, std::vector<const clang::VarDecl*>& globals) {
    return heap_lowering(context, strict_aliasing, finite_loops).lower(function, callees, globals);
  }

  std::string lowerGlobal(const clang::VarDecl& global, clang::ASTContext& context) {
    const auto name = globalIdentifier(global, context);
    const auto display = heap_lowering::quoted(global.getQualifiedNameAsString());
    const auto* value = global.evaluateValue();
    std::string cells;

    if (value == nullptr || !constantCells(*value, global.getType(), 0, context, cells)) {
      return "(unsupported " + name + " " + display + " \"a global whose value is not integers in records and arrays\")";
    }

    return "(heapglobal " + name + " " + display + " " + std::to_string(context.getTypeSizeInChars(global.getType()).getQuantity()) + " (cells" + cells + "))";
  }

  heap_emitter::heap_emitter(std::string output)
      : output_(std::move(output)) {}

  void heap_emitter::compiledWith(const clang::CodeGenOptions& options) {
    strict_aliasing_ = !options.RelaxedAliasing;
    finite_loops_ = options.getFiniteLoops() != clang::CodeGenOptions::FiniteLoopsKind::Never;
  }

  void heap_emitter::registerMatchers(clang::ast_matchers::MatchFinder& finder) {
    using namespace clang::ast_matchers;

    finder.addMatcher(functionDecl(isDefinition(), isTemplateInstantiation(), unless(isImplicit())).bind("heap"), this);
    finder.addMatcher(functionDecl(isDefinition(), isExpansionInMainFile(), unless(isTemplateInstantiation()), unless(isImplicit())).bind("own"), this);
  }

  // A root is an instantiation whose point of instantiation is in the unit's own file, where an explicit
  // instantiation names it, wherever its template is defined, a member of a class the file instantiates
  // explicitly, or a function the file defines, as SystemAllocator's methods, which another unit's
  // instantiations call.
  void heap_emitter::run(const clang::ast_matchers::MatchFinder::MatchResult& result) {
    context_ = result.Context;

    const auto* function = result.Nodes.getNodeAs<clang::FunctionDecl>("heap");
    if (function == nullptr) {
      function = result.Nodes.getNodeAs<clang::FunctionDecl>("own");
      if (function == nullptr || function->isDependentContext()) {
        return;
      }
    } else {
      const auto& sources = context_->getSourceManager();
      const auto inMain = [&](clang::SourceLocation location) {
        return location.isValid() && sources.isInMainFile(sources.getExpansionLoc(location));
      };

      // A member of a class the file instantiates explicitly, which another member's body may have
      // instantiated first, where it calls it.
      const auto* owner = llvm::dyn_cast<clang::ClassTemplateSpecializationDecl>(function->getDeclContext());
      const bool explicitMember = owner != nullptr && owner->getSpecializationKind() == clang::TSK_ExplicitInstantiationDefinition && function->getTemplateSpecializationKind() == clang::TSK_ExplicitInstantiationDefinition && inMain(owner->getTemplateKeywordLoc());

      if (!inMain(function->getPointOfInstantiation()) && !explicitMember) {
        return;
      }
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

    std::vector<const clang::VarDecl*> globals;

    for (std::size_t index = 0; index < roots_.size(); ++index) {
      const auto* function = roots_[index];
      const auto* definition = function->getDefinition();
      std::vector<const clang::FunctionDecl*> callees;

      if (definition == nullptr || !definition->doesThisDeclarationHaveABody()) {
        out << "(unsupported " << coreIdentifier(*function, *context_) << " " << heap_lowering::quoted(heap_lowering::heapDisplay(*function, *context_)) << " \"a function whose body the unit does not have\")\n";
        continue;
      }

      out << lowerToHeap(*definition, *context_, strict_aliasing_, finite_loops_, callees, globals) << '\n';
      for (const auto* callee : callees) {
        if (found_.insert(callee->getCanonicalDecl()).second) {
          roots_.push_back(callee);
        }
      }
    }

    // Each global once, in the order the functions take its address.
    llvm::SmallPtrSet<const clang::VarDecl*, 4> emitted;

    for (const auto* global : globals) {
      if (emitted.insert(global->getCanonicalDecl()).second) {
        out << lowerGlobal(*global, *context_) << '\n';
      }
    }

    roots_.clear();
    found_.clear();
  }
}
