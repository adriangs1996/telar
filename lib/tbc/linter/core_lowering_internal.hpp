#ifndef TBC_LINTER_CORE_LOWERING_INTERNAL_HPP
#define TBC_LINTER_CORE_LOWERING_INTERNAL_HPP

#include "core_lowering.hpp"

#include <clang/AST/ASTContext.h>
#include <clang/AST/DeclCXX.h>
#include <clang/AST/Expr.h>
#include <clang/AST/ExprCXX.h>
#include <clang/AST/Stmt.h>
#include <clang/Basic/LangOptions.h>
#include <llvm/ADT/ArrayRef.h>
#include <llvm/ADT/DenseMap.h>
#include <llvm/ADT/DenseSet.h>
#include <llvm/ADT/SmallPtrSet.h>
#include <llvm/ADT/SmallVector.h>

#include <cstddef>
#include <cstdint>
#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace tbc_lint::core_lowering_detail {
  // A field of `this` as the chain of fields that names it, `this->a.b` as {a, b}.
  using field_path = std::vector<const clang::FieldDecl*>;

  // The type of an opaque object or non-integer value: a zero-bit integer, which holds only 0,
  // so its storage, initialization, borrows and destructor calls are all tbc-core tracks of it.
  constexpr std::string_view object_type = "(int 0 unsigned)";

  class lowering {
  public:
    explicit lowering(clang::ASTContext& context)
        : context_(context) {}

    std::string lower(const clang::FunctionDecl& function);

    // The function's mangled name, which tells overloads apart and spells nothing tbc-core's reader
    // treats specially; `main` and a C function keep their own. `main` and a function of internal
    // linkage share it with others of other units, and so does a weak definition, one candidate the
    // linker may replace with another unit's: their identifier names the unit too, in characters
    // tbc-core's reader keeps in one atom.
    std::string identifier(const clang::FunctionDecl& function);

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
      std::string core_type;

      [[nodiscard]] bool isConst() const noexcept {
        return tag == kind::constant;
      }

      [[nodiscard]] bool isCopy() const noexcept {
        return tag == kind::copy;
      }

      [[nodiscard]] std::optional<std::string_view> copyType() const noexcept {
        if (isCopy() && !core_type.empty()) {
          return core_type;
        }

        return std::nullopt;
      }

      [[nodiscard]] std::string format() const {
        return tag == kind::constant ? "(const " + constant_text + ")" : "(copy " + source.format() + ")";
      }

      [[nodiscard]] static operand constant(std::string value, std::string type = {}) {
        return {.tag = kind::constant, .constant_text = std::move(value), .source = {}, .core_type = std::move(type)};
      }

      [[nodiscard]] static operand copy(place target, std::string type) {
        return {.tag = kind::copy, .constant_text = {}, .source = target, .core_type = std::move(type)};
      }
    };

    // Shared caller/callee decision for an instance method's `this` parameter(s).
    struct this_signature {
      bool has_self = false;
      bool exploded = false;
      std::vector<std::pair<field_path, std::string>> fields;
      std::string self_kind;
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

    // Prepares a reference argument before any borrows are emitted: returns a tracked place
    // (to borrow in pass 2) OR a pre-materialized local slot (also to borrow in pass 2).
    struct prepared_ref {
      std::optional<place> target;
      local_id materialized_slot{};
    };

    struct catch_target {
      std::size_t block = 0;
      std::size_t depth = 0;
    };

    // Text serialization, IR emission, and function entry (core_lowering.cpp).
    static std::string sanitizeAtom(std::string text);

    // Text between quotes, which tbc-core's reader ends at the next quote.
    static std::string quoted(std::string text);

    void lowerFunction(const clang::FunctionDecl& function);

    bool fail(std::string reason);

    std::nullopt_t missing(std::string reason);

    unsigned addLocal(std::string type);

    unsigned addRefLocal(std::string_view kind, std::string target_type); // NOLINT(bugprone-easily-swappable-parameters)

    [[nodiscard]] std::string placeCoreType(const place& target) const;

    [[nodiscard]] operand copyPlace(const place& target) const;

    [[nodiscard]] operand copyLocal(unsigned local) const;

    std::size_t newBlock();

    void emit(std::string statement);

    void terminate(std::string terminator);

    void startBlock(std::size_t index);

    enum class precision_state : std::uint8_t {
      unreviewed,
      exact,
      approximate,
    };

    void markApproximate(std::string_view reason);

    void commitExactIfClean();

    // Lossy placeholder: any lowering path that invents storage, discards state, or substitutes a
    // value must use this helper so the function becomes approximate by construction.
    operand approximateZero(std::string_view reason);

    unsigned emitOpaqueCall(std::string_view callee, const std::string& result_type, const std::string& args);

    // Emits `(assign target_place ...)` with guaranteed type match to `target_type`.
    void emitAssign(const std::string& target_place, const std::string& target_type, const operand& val_operand);

    static std::string var(unsigned local);

    static std::string deref(unsigned local);

    operand temporary(const std::string& core_type, const std::string& rvalue); // NOLINT(bugprone-easily-swappable-parameters)

    // Classifies owning standard containers from Clang's AST (independent of libc++ vs libstdc++
    // mangling) so tbc-verify's call audit does not rely on ABI-specific symbol prefixes.
    [[nodiscard]] static bool isBannedStdContainerCallee(const clang::FunctionDecl& callee);

    [[nodiscard]] std::string calleeSymbol(const clang::FunctionDecl& callee);

    // Storage, type classification, and place resolution (core_lowering_places.cpp).
    // A method of the same object a call on `this` reaches, whose body is known and which no override
    // replaces: an override could touch fields the call does not pass.
    static const clang::CXXMethodDecl* thisCallee(const clang::CXXMemberCallExpr& call);

    static std::optional<field_path> fieldPath(const clang::MemberExpr& member);

    bool thisFields(const clang::CXXMethodDecl& method, std::vector<field_path>& fields, llvm::SmallPtrSetImpl<const clang::CXXMethodDecl*>& visited);

    std::optional<std::vector<field_path>> thisFields(const clang::CXXMethodDecl& method);

    this_signature thisSignature(const clang::FunctionDecl& function);

    static std::string fieldKind(const clang::CXXMethodDecl& method, const field_path& path);

    // Whether a value type has a non-trivial destructor that must run on scope exit.
    static std::string destructorName(clang::QualType type);

    // Field path rooted at a non-pointer parameter `param.a.b`.
    static std::optional<field_path> paramFieldPathFor(const clang::MemberExpr& member, const clang::ParmVarDecl* target_param);

    // Collects all accessed plain fields of a non-pointer struct parameter `param` if every use of
    // `param` in `body` is a field access with no prefix overlap.
    std::optional<std::vector<field_path>> paramFields(const clang::Stmt* body, const clang::ParmVarDecl* param) const;

    // Shared caller/callee signature decision for exploded record parameters: returns the ordered
    // list of (field_path, borrow_kind) if `function` explodes `parameter`, or nullopt otherwise.
    std::optional<std::vector<std::pair<field_path, std::string>>> explodedParamFields(const clang::FunctionDecl& function, const clang::ParmVarDecl* parameter) const;

    [[nodiscard]] std::optional<std::string> intType(clang::QualType type) const;

    static std::optional<unsigned> intTypeBits(std::string_view ty);

    // A record of plain data: used by the fast path for call-free frame certification.
    static bool plainRecord(const clang::CXXRecordDecl& record, unsigned depth = 0);

    [[nodiscard]] std::optional<std::string> plainObjectType(clang::QualType type) const;

    // Only IEEE-754 binary64 matches tbc-core's Float representation; float and long double fall
    // through to opaque calls so their rounding is not silently misrepresented.
    [[nodiscard]] std::optional<std::string> floatType(clang::QualType type) const;

    [[nodiscard]] std::optional<std::string> plainValueType(clang::QualType type) const;

    // Any non-void, non-reference type: integer or float when known, opaque object otherwise.
    [[nodiscard]] std::string generalValueType(clang::QualType type) const;

    // The kind of a reference or a pointer to a non-volatile object (for tracked local pointers).
    static std::optional<std::string> refKind(clang::QualType type);

    // Collects all leaf integer/enum fields of a plain, non-empty, non-polymorphic struct.
    bool collectFlatFields(const clang::CXXRecordDecl& record, field_path& prefix, std::vector<field_path>& out) const;

    [[nodiscard]] std::optional<std::pair<const clang::VarDecl*, field_path>> localFieldPath(const clang::MemberExpr& member) const;

    // Pre-scans the function body to identify:
    // 1. Plain local structs safe to flatten into per-field locals (`flattenable_locals_`).
    // 2. Local pointers that cannot be represented as tracked `(ref ...)` locals (`opaque_pointers_`).
    void analyzeBodyLocals(const clang::Stmt* body);

    static std::optional<std::string> generalRefKind(clang::QualType type);

    std::optional<unsigned> findLocal(const clang::VarDecl* variable) const;

    static const clang::Expr* withoutNoOp(const clang::Expr* expression);

    // Whether `expression` designates a tracked tbc-core place (local, ref local, tracked pointer
    // deref, or exploded `this` field). Returns nullopt if it designates external/member/global memory.
    std::optional<place> trackedPlace(const clang::Expr* expression);

    // Tries to lower `value` as a tracked local-borrowing pointer assignment.
    bool tryPointerValue(unsigned target, const std::string& kind, const clang::Expr* value);

    // Unwraps cleanups, temporary bindings, and implicit conversion wrappers around a view initializer.
    static const clang::Expr* unwrapViewExpr(const clang::Expr* expr);

    // Whether a view type only grants read-only access (string_view, span<const T>, etc.).
    static bool isReadOnlyViewType(clang::QualType type);

    // Lowers a local view (`auto v = vec.view()`, `tbc::ref_a` / `ds::` view) as a real `tbc-core`
    // `(ref shared)` / `(ref unique)` borrow of its tracked owner local so Tree Borrows catches
    // owner mutation or scope-exit while the view is still live.
    bool tryViewBorrowInit(const clang::VarDecl& variable);

    // Whether a local integer pointer's initializer is a tracked local borrow.
    bool isTrackedPointerInit(const clang::VarDecl& variable);

    void readFlatLocal(const clang::VarDecl* variable);

    bool initFlatFields(const std::map<field_path, unsigned>& map, const clang::CXXRecordDecl& record, field_path& prefix, const clang::InitListExpr* init_list, bool zero_missing = true);

    // Expression evaluation, calls, and assignment sequencing (core_lowering_expr.cpp).
    // Traps on out-of-range shift counts at their original width before narrowing to the LHS type.
    void guardShiftCount(const operand& count, const std::string& count_type, const std::string& lhs_type);

    static std::optional<std::string> binaryOp(clang::BinaryOperatorKind kind, bool& swap);

    static bool callsAtRuntime(const clang::Stmt& statement);

    // Evaluate any expression into an operand of its generalValueType (integer or opaque object).
    std::optional<operand> evalAny(const clang::Expr* expression);

    // Evaluate an expression as an integer operand of `expected_type`.
    std::optional<operand> evalInt(const clang::Expr* expression, const std::string& expected_type);

    std::optional<prepared_ref> prepareReferenceArgument(const clang::Expr* argument, bool materialized_temp = false);

    std::string finishReferenceArgument(const prepared_ref& prep, const std::string& kind);

    // Marks approximate when FP contraction, fast-math, or non-default FP environment can diverge from strict IEEE-754 binary64.
    void checkStrictFloat(clang::FPOptions fp);

    std::optional<std::string> callArguments(const clang::FunctionDecl* callee, const clang::Expr* receiver, const std::string& receiver_kind, llvm::ArrayRef<const clang::Expr*> passed, bool* signature_mismatch = nullptr, bool rhs_first = false);

    std::optional<unsigned> callInto(const clang::CallExpr& call);

    std::optional<operand> callValue(const clang::CallExpr& call);

    static bool leavesIndeterminate(const clang::CXXConstructExpr& construct);

    std::optional<unsigned> constructObject(const clang::CXXConstructExpr& construct);

    std::optional<operand> conversion(const clang::CastExpr& cast);

    std::optional<operand> binaryValue(const clang::BinaryOperator& binary);

    std::optional<operand> unaryValue(const clang::UnaryOperator& unary);

    std::optional<operand> assignValue(const clang::BinaryOperator& binary);

    std::optional<operand> compoundAssignValue(const clang::CompoundAssignOperator& compound);

    // `condition ? yes : no` into a temporary; a missing branch is `true` or `false` of `&&`/`||`.
    std::optional<operand> choice(const clang::Expr* condition, const clang::Expr* yes, const clang::Expr* no, clang::QualType type); // NOLINT(bugprone-easily-swappable-parameters)

    bool branch(const clang::Expr* condition, std::size_t yes, std::size_t no);

    [[nodiscard]] std::string convert(const operand& value, const std::string& from, clang::QualType to) const;

    // Declarations, scopes, and control flow (core_lowering_stmt.cpp).
    bool declaration(const clang::VarDecl& variable);

    void leaveScopes(std::size_t depth);

    void popScope();

    std::size_t labelBlock(const clang::LabelDecl* label);

    bool loopBody(const clang::Stmt* body, std::size_t next, std::size_t exit);

    bool lowerSwitch(const clang::SwitchStmt& sw);

    bool statement(const clang::Stmt* stmt);

    clang::ASTContext& context_;
    clang::QualType return_type_;
    bool is_consteval_ = false;
    precision_state precision_ = precision_state::unreviewed;
    std::vector<std::string> approx_reasons_;
    llvm::DenseMap<const clang::LabelDecl*, std::size_t> label_depths_;
    llvm::DenseMap<const clang::OpaqueValueExpr*, unsigned> opaque_values_;
    std::vector<std::string> types_;
    llvm::DenseMap<unsigned, std::string> ref_target_types_;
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

#endif
