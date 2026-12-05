module;
#include <clang/AST/ASTContext.h>
#include <clang/AST/Attr.h>
#include <clang/AST/Decl.h>
#include <clang/AST/DeclCXX.h>
#include <clang/AST/DeclTemplate.h>
#include <clang/AST/ExprCXX.h>
#include <clang/AST/ExprConcepts.h>
#include <clang/AST/ExprObjC.h>
#include <clang/AST/GlobalDecl.h>
#include <clang/AST/Mangle.h>
#include <clang/AST/ParentMapContext.h>
#include <clang/AST/Type.h>
#include <clang/Analysis/CFG.h>
#include <clang/Basic/Diagnostic.h>
#include <clang/Basic/SourceManager.h>
#include <cstdint>
#include <llvm/ADT/BitVector.h>
#include <llvm/ADT/DenseMap.h>
#include <llvm/ADT/DenseSet.h>
#include <llvm/ADT/Hashing.h>
#include <llvm/ADT/STLExtras.h>
#include <llvm/ADT/SetVector.h>
#include <llvm/ADT/SmallPtrSet.h>
#include <llvm/ADT/SmallVector.h>
#include <llvm/ADT/StringMap.h>
#include <llvm/Support/raw_ostream.h>

#include <algorithm>
#include <memory>
#include <optional>
#include <string>

module telar.tbc.linter;

import :view_type;

namespace tbc_lint {
  namespace {
    enum class origin_kind : std::uint8_t {
      parameter,
      parameter_storage,
      captured_storage,
      captured_contents,
      static_storage,
      environment,
      receiver,
      receiver_region,
      local,
      temporary,
      unknown,
    };

    enum class issue : std::uint8_t {
      dangling,
      invalidated,
      contract,
      ambiguous,
      missing,
      relocated_self,
      elided_contract,
      self_borrow,
      retention,
      overlap,
      destructor_dependency,
      escaping_capture,
    };

    // How deep a borrow reaches into a variable: the variable itself, the storage it owns, such as a
    // container's element slots, and then each level owned by the one above, such as the objects those
    // slots own through pointers. Levels below the deepest one merge into it.
    enum class storage_kind : std::uint8_t {
      inherited,
      object,
      data,
      deepest = 8,
    };

    // How many levels a borrow lies below the variable itself.
    constexpr unsigned depth(storage_kind kind) {
      return std::to_underlying(std::max(kind, storage_kind::object)) - std::to_underlying(storage_kind::object);
    }

    constexpr storage_kind below(storage_kind kind, unsigned levels) {
      const unsigned level = std::to_underlying(std::max(kind, storage_kind::object)) + levels;

      return static_cast<storage_kind>(std::min<unsigned>(level, std::to_underlying(storage_kind::deepest)));
    }

    // The storage owned by an object at the given level.
    constexpr storage_kind deepen(storage_kind kind) {
      return below(kind, depth(storage_kind::data));
    }

    // The levels an operation invalidates, relative to the object it operates on.
    struct storage_range {
      storage_kind first = storage_kind::data;
      storage_kind last = storage_kind::data;

      [[nodiscard]] bool contains(storage_kind kind) const {
        return kind != storage_kind::inherited && kind >= first && kind <= last;
      }

      [[nodiscard]] storage_range widen(storage_range other) const {
        return {.first = std::min(first, other.first), .last = std::max(last, other.last)};
      }

      // The same operation on an object that lies at a given level inside its variable.
      [[nodiscard]] storage_range inside(storage_kind level) const {
        return {.first = below(first, depth(level)), .last = below(last, depth(level))};
      }
    };

    // Moving element slots leaves what they own in place; destroying elements frees everything below them.
    constexpr storage_range element_slots{.first = storage_kind::data, .last = storage_kind::data};
    constexpr storage_range owned_storage{.first = storage_kind::data, .last = storage_kind::deepest};

    // A field on the way to a place, and the level of the object that holds it. A step without a field
    // cuts the path at its level: which fields lie below it there is not known, as inside a union.
    // A dereference step moves on to the objects that what the path reached so far designates; only
    // the part of an input a borrow stands for, and positions inside what an input designates, take it.
    struct projection {
      const clang::FieldDecl* field = nullptr;
      storage_kind level = storage_kind::object;
      bool dereference = false;
      // For a step that stands for any field, the call whose returned reference it stands for, as long
      // as the borrow comes from that call's latest evaluation: every such step is the same part.
      const clang::Expr* anchor = nullptr;

      bool operator==(const projection&) const = default;
    };

    // The most steps a path records. The steps past it are not known, which keeps the places finite
    // while loops walk through nested and recursive structures. Where an object holds a borrow is
    // recorded more coarsely than where a borrow points. Fields count against these bounds;
    // dereferences have their own, which leaves room for wrappers that reach a stream through
    // references.
    enum class path_bound : std::uint8_t {
      held = 2,
      steps = 4,
      dereferences = 3,
    };

    // The fields leading from a variable to a place inside it, outermost first.
    using field_path = llvm::SmallVector<projection, 2>;

    // A step that stands for any field of its object.
    bool cut(const projection& step) {
      return step.field == nullptr && !step.dereference;
    }

    // Two steps for the same unknown part: what one evaluation of a call returned a reference to, as
    // a Rust reborrow is one place whose fields stay apart.
    bool sameAnchor(const projection& left, const projection& right) {
      return cut(left) && cut(right) && left.anchor != nullptr && left.anchor == right.anchor && left.level == right.level;
    }

    // Appends a step unless the path is full or already cut at the step's level. The deepest level
    // merges every level below it, so its fields are not recorded. A dereference starts a new object; it
    // does not follow a cut, since what an unknown field designates is not known.
    void appendStep(field_path& path, projection step, path_bound bound = path_bound::steps) {
      const auto fields = static_cast<std::size_t>(std::ranges::count_if(path, [](const projection& earlier) {
        return !earlier.dereference;
      }));

      const auto dereferences = path.size() - fields;

      if (step.dereference) {
        if (dereferences <= std::to_underlying(path_bound::dereferences) && (path.empty() || !cut(path.back()) || path.back().anchor != nullptr)) {
          path.push_back({.dereference = true});
        }

        return;
      }

      if (step.level == storage_kind::deepest || fields >= std::to_underlying(bound)) {
        return;
      }

      if (!path.empty() && !path.back().dereference && (path.back().level > step.level || (path.back().level == step.level && path.back().field == nullptr && path.back().anchor == nullptr))) {
        return;
      }

      path.push_back(step);
    }

    // The members of a union share one place.
    void appendField(field_path& path, const clang::FieldDecl& field, storage_kind level, path_bound bound = path_bound::steps) {
      appendStep(path, {.field = field.getParent()->isUnion() ? nullptr : &field, .level = level}, bound);
    }

    // Appends the steps of a path that lie at or below one level, moving that level onto another.
    void appendMoved(field_path& into, const field_path& steps, storage_kind from, storage_kind onto) {
      for (auto step : steps) {
        if (step.level < from) {
          continue;
        }

        step.level = below(onto, depth(step.level) - depth(from));
        appendStep(into, step);
      }
    }

    // A summary's level lies as many levels below its symbolic input as the result lies below the actual one.
    constexpr storage_kind relocate(storage_kind actual, storage_kind symbolic) {
      return depth(symbolic) == 0 ? actual : below(actual, depth(symbolic));
    }

    // A place inside a variable: the level of the object there, and the fields that lead to it. A
    // place inside what an input designates names that input and the part of it that designates.
    struct object_place {
      const clang::ValueDecl* variable = nullptr;
      storage_kind level = storage_kind::object;
      field_path path{};
      bool designated = false;
      field_path select{};

      bool operator==(const object_place&) const = default;
    };

    // The place a callee's place denotes once its own variable is replaced by an actual place.
    object_place rebased(object_place actual, const object_place& symbolic) {
      appendMoved(actual.path, symbolic.path, storage_kind::object, actual.level);
      actual.level = relocate(actual.level, symbolic.level);
      return actual;
    }

    // Whether two parts of one input can designate the same objects: as many dereferences, and on the
    // way to each, fields that agree as far as both are known. Inputs are assumed not to alias one
    // another, and neither do the objects reached through different dereferences of one input.
    bool sameDesignation(const field_path& left, const field_path& right) {
      std::size_t first = 0;
      std::size_t second = 0;

      while (true) {
        bool known = true;

        for (; first < left.size() && second < right.size() && !left[first].dereference && !right[second].dereference; ++first, ++second) {
          if (sameAnchor(left[first], right[second])) {
            continue;
          }

          if (known && !cut(left[first]) && !cut(right[second]) && left[first].field != right[second].field) {
            return false;
          }

          known = known && !cut(left[first]) && !cut(right[second]);
        }

        for (; first < left.size() && !left[first].dereference; ++first) {
        }

        for (; second < right.size() && !right[second].dereference; ++second) {
        }

        if (first == left.size() || second == right.size()) {
          return first == left.size() && second == right.size();
        }

        ++first;
        ++second;
      }
    }

    // Whether a borrow's place can lie inside the object at a place: on every level down to that
    // object, the fields leading to both agree as far as both are known.
    bool within(const field_path& borrow, const object_place& target) {
      for (unsigned level = 0; level <= depth(target.level); ++level) {
        const auto at = [level](const projection& step) {
          return depth(step.level) == level;
        };

        for (const auto [left, right] : llvm::zip(llvm::make_filter_range(borrow, at), llvm::make_filter_range(target.path, at))) {
          if (sameAnchor(left, right)) {
            continue;
          }

          if (left.field == nullptr || right.field == nullptr) {
            break;
          }

          if (left.field != right.field) {
            return false;
          }
        }
      }

      return true;
    }

    struct origin {
      origin_kind kind;
      storage_kind storage = storage_kind::inherited;
      field_path path{};
      // Where the object holding this borrow keeps it: the fields of that object that lead to it.
      field_path held{};
      // For a borrow that stands for what an input held, the part of the input it stands for.
      field_path select{};
      const clang::ValueDecl* variable = nullptr;
      const clang::Expr* expression = nullptr;
      const clang::Type* region = nullptr;
      const clang::Stmt* invalidated = nullptr;
      const clang::Stmt* full_expression = nullptr;
      clang::SourceLocation borrow_site{};
      bool destroyed = false;
    };

    // Where a borrow of a local or a temporary was taken, which is where its escape is reported. Other
    // borrows keep no site, so that they stay one borrow wherever they were taken.
    void markBorrowSite(origin& source, clang::SourceLocation location) {
      if (source.borrow_site.isInvalid() && (source.kind == origin_kind::local || source.kind == origin_kind::temporary)) {
        source.borrow_site = location;
      }
    }

    // Two borrows of the same storage, whatever position holds them. Every field but `held` counts.
    bool sameBorrow(const origin& left, const origin& right) {
      return left.kind == right.kind && left.storage == right.storage && left.path == right.path && left.select == right.select && left.variable == right.variable && left.expression == right.expression && left.region == right.region && left.invalidated == right.invalidated && left.destroyed == right.destroyed && left.full_expression == right.full_expression && left.borrow_site == right.borrow_site;
    }

    llvm::hash_code borrowHash(const origin& value) {
      auto path = llvm::hash_value(value.path.size());

      for (const auto& step : value.path) {
        path = llvm::hash_combine(path, step.field, std::to_underlying(step.level));
      }

      for (const auto& step : value.select) {
        path = llvm::hash_combine(path, step.field, step.dereference);
      }

      return llvm::hash_combine(std::to_underlying(value.kind), std::to_underlying(value.storage), path, value.variable, value.expression, value.region, value.invalidated, value.full_expression, value.borrow_site.getRawEncoding());
    }

    // Whether a borrow held at one position stands for the same borrow held at another: the second
    // lies inside the first, or the first is cut before they differ.
    bool covers(const field_path& outer, const field_path& inner) {
      for (std::size_t index = 0; index < outer.size(); ++index) {
        if (index < inner.size() && sameAnchor(outer[index], inner[index])) {
          continue;
        }

        if (cut(outer[index])) {
          return true;
        }

        if (index == inner.size() || inner[index].field != outer[index].field || inner[index].dereference != outer[index].dereference) {
          return false;
        }
      }

      return true;
    }

    // Whether one part of an input contains another: the second selects further fields of the same
    // object, or fields the first's cut already selects. A further dereference reaches other objects.
    bool coversSelect(const field_path& outer, const field_path& inner) {
      const auto fields = [&](std::size_t from) {
        return std::ranges::none_of(llvm::drop_begin(inner, static_cast<unsigned>(from)), [](const projection& step) {
          return step.dereference;
        });
      };

      for (std::size_t index = 0; index < outer.size(); ++index) {
        if (index == inner.size()) {
          return false;
        }

        if (cut(outer[index])) {
          return fields(index);
        }

        if (outer[index] != inner[index]) {
          return false;
        }
      }

      return fields(outer.size());
    }

    // A set of borrows. A borrow held at a position another one of it covers adds nothing, so the
    // set keeps the covering one. Large sets are matched through hashes rather than value by value.
    struct loans {
      llvm::SmallVector<origin, 2> values;

      bool add(const origin& value) {
        return merge(llvm::ArrayRef<origin>(value));
      }

      bool merge(llvm::ArrayRef<origin> incoming) {
        // The set grows while the incoming borrows are compared, so even an empty one is matched
        // quadratically against many of them.
        const bool hashed = incoming.size() > 4 && values.size() + incoming.size() > 16;
        llvm::DenseMap<llvm::hash_code, llvm::SmallVector<unsigned, 1>> index;

        if (hashed) {
          for (unsigned position = 0; position < values.size(); ++position) {
            index[borrowHash(values[position])].push_back(position);
          }
        }

        llvm::BitVector covered(static_cast<unsigned>(values.size()));
        bool changed = false;

        for (const auto& value : incoming) {
          auto* bucket = hashed ? &index[borrowHash(value)] : nullptr;
          bool redundant = false;
          const auto compare = [&](unsigned position) {
            if (covered.test(position) || !sameBorrow(values[position], value)) {
              return;
            }

            if (covers(values[position].held, value.held)) {
              redundant = true;
            } else if (covers(value.held, values[position].held)) {
              covered.set(position);
            }
          };

          if (bucket != nullptr) {
            for (const auto position : *bucket) {
              compare(position);
            }
          } else {
            for (unsigned position = 0; position < values.size(); ++position) {
              compare(position);
            }
          }

          if (redundant) {
            continue;
          }

          if (bucket != nullptr) {
            bucket->push_back(static_cast<unsigned>(values.size()));
          }

          values.push_back(value);
          covered.push_back(false);
          changed = true;
        }

        if (covered.any()) {
          llvm::SmallVector<origin, 2> kept;

          for (unsigned position = 0; position < values.size(); ++position) {
            if (!covered.test(position)) {
              kept.push_back(std::move(values[position]));
            }
          }

          values = std::move(kept);
        }

        return changed;
      }

      bool merge(const loans& other) {
        return merge(llvm::ArrayRef<origin>(other.values));
      }
    };

    // The parts of inputs a function uses. Using a part uses every part inside it, so a part another
    // one contains adds nothing.
    bool addUse(loans& uses, const origin& use) {
      const auto same = [&](const origin& other) {
        return other.kind == use.kind && other.variable == use.variable;
      };
      if (std::ranges::any_of(uses.values, [&](const origin& other) {
            return same(other) && coversSelect(other.select, use.select);
          })) {
        return false;
      }

      llvm::erase_if(uses.values, [&](const origin& other) {
        return same(other) && coversSelect(use.select, other.select);
      });

      uses.values.push_back(use);
      return true;
    }

    enum class containment : std::uint8_t {
      inside,
      covering,
      apart,
    };

    // How a position inside an object relates to the subobject at some of its fields: inside it, at
    // an unknown position that covers it, or apart from it.
    containment contain(const field_path& position, const field_path& fields) {
      for (std::size_t index = 0; index < fields.size(); ++index) {
        if (index < position.size() && sameAnchor(position[index], fields[index])) {
          continue;
        }

        if (index == position.size() || cut(position[index]) || cut(fields[index])) {
          return containment::covering;
        }

        if (position[index].field != fields[index].field || position[index].dereference != fields[index].dereference) {
          return containment::apart;
        }
      }

      return containment::inside;
    }

    // A borrow that stands for what an input held at its position, whatever input part that was.
    bool standsForInput(const origin& source) {
      return source.kind == origin_kind::parameter || source.kind == origin_kind::receiver_region || source.kind == origin_kind::captured_contents;
    }

    // What an object of a type owns one level below it: a smart pointer's object or a container's
    // elements. Null where that is not known.
    clang::QualType ownedType(clang::QualType type) {
      return smartPointer(type) ? memberType(type, "element_type") : elementType(type);
    }

    // Whether an object of one type can be the object another type designates: the same type, a base
    // or a derived class of it, raw bytes, or a type that is not known.
    bool compatible(clang::QualType expected, clang::QualType actual) {
      if (expected.isNull() || actual.isNull()) {
        return true;
      }

      expected = expected.getCanonicalType().getUnqualifiedType();
      actual = actual.getCanonicalType().getUnqualifiedType();
      if (expected == actual || expected->isVoidType() || expected->isCharType() || expected->isStdByteType() || standardType(expected, "byte")) {
        return true;
      }

      const auto* wanted = expected->getAsCXXRecordDecl();
      const auto* found = actual->getAsCXXRecordDecl();
      if (wanted == nullptr || found == nullptr) {
        return false;
      }

      if (!wanted->hasDefinition() || !found->hasDefinition()) {
        return true;
      }

      return wanted->getCanonicalDecl() == found->getCanonicalDecl() || wanted->isDerivedFrom(found) || found->isDerivedFrom(wanted);
    }

    // Whether a field belongs to a record type or one of its bases. A reference binding has no fields.
    bool memberOf(clang::QualType type, const clang::FieldDecl& field) {
      if (type->isReferenceType()) {
        return false;
      }

      const auto* record = type->getAsCXXRecordDecl();
      if (record == nullptr || !record->hasDefinition()) {
        return false;
      }

      record = record->getDefinition();
      if (field.getParent()->getCanonicalDecl() == record->getCanonicalDecl()) {
        return true;
      }

      return std::ranges::any_of(record->bases(), [&](const clang::CXXBaseSpecifier& base) {
        return memberOf(base.getType(), field);
      });
    }

    // The type of the part of an input a borrow stands for, or null where a step on the way is not known.
    // A receiver field holds its own type, which for a reference is the binding to its referent.
    clang::QualType partType(const origin& source) {
      if (source.variable == nullptr) {
        return {};
      }

      auto type = source.kind == origin_kind::receiver_region ? source.variable->getType() : source.variable->getType().getNonReferenceType();

      for (const auto& step : source.select) {
        if (type.isNull() || cut(step)) {
          return {};
        }

        if (step.dereference) {
          type = designatedType(type);
        } else if (memberOf(type, *step.field)) {
          type = step.field->getType();
        } else {
          return {};
        }
      }

      return type;
    }

    // The type of the object a borrow's place lies in, or null where a step on the way is not known. A
    // borrow standing for an input lies in what that part designates; any other lies in its variable,
    // or in its temporary.
    clang::QualType placeType(const origin& source) {
      clang::QualType type;

      if (standsForInput(source)) {
        const auto part = partType(source);

        type = part.isNull() ? clang::QualType{} : designatedType(part);
      } else if (llvm::isa_and_nonnull<clang::MaterializeTemporaryExpr>(source.expression)) {
        type = source.expression->getType().getNonReferenceType();
      } else if (source.variable != nullptr && source.kind != origin_kind::unknown) {
        type = source.variable->getType().getNonReferenceType();
      }

      auto level = storage_kind::object;
      const auto descend = [&](storage_kind to) {
        for (; !type.isNull() && level < to && level != storage_kind::deepest; level = deepen(level)) {
          type = ownedType(type);
        }
      };

      for (const auto& step : source.path) {
        descend(step.level);
        if (type.isNull() || step.field == nullptr || !memberOf(type, *step.field)) {
          return {};
        }

        type = step.field->getType().getNonReferenceType();
      }

      descend(source.storage);
      return type;
    }

    // The type of what a part of a callee's input designates, where it is known.
    clang::QualType designatedTypeOf(const clang::ValueDecl& input, field_path select) {
      auto kind = origin_kind::captured_contents;

      if (llvm::isa<clang::ParmVarDecl>(input)) {
        kind = origin_kind::parameter;
      } else if (llvm::isa<clang::FieldDecl>(input)) {
        kind = origin_kind::receiver_region;
      }

      const auto part = partType({.kind = kind, .select = std::move(select), .variable = &input});

      return part.isNull() ? clang::QualType{} : designatedType(part);
    }

    // The borrows among designations whose place can be an object of a type.
    loans ofType(const loans& designations, clang::QualType type) {
      // No borrow of a set covers another, so neither does one of its subsets.
      loans result;

      for (const auto& designation : designations.values) {
        if (compatible(type, placeType(designation))) {
          result.values.push_back(designation);
        }
      }

      return result;
    }

    // Such a borrow, moved from its position to one inside it, stands for the same part of the input.
    // Where its position is cut, which part is not known, so it never narrows again. A field the part's
    // type does not have means the borrow came from elsewhere in its holder, which is not known either.
    void narrow(origin& source, const field_path& position) {
      if (!standsForInput(source)) {
        return;
      }

      if (std::ranges::any_of(source.held, cut)) {
        appendStep(source.select, {.field = nullptr}, path_bound::held);
        return;
      }

      for (std::size_t index = source.held.size(); index < position.size(); ++index) {
        const auto& step = position[index];
        const auto type = partType(source);
        if (!step.dereference && !cut(step) && !type.isNull() && !memberOf(type, *step.field)) {
          appendStep(source.select, {.field = nullptr}, path_bound::held);
          return;
        }

        appendStep(source.select, step, path_bound::held);
      }
    }

    // Where in what an input holds a borrow's place lies: past the part it stands for, a dereference,
    // then the fields inside the designated object. Storage that object owns is not laid out in fields.
    // The input itself is followed when it designates anything, and past a field only a reference is:
    // what a pointer held in a field designates stays merged with the object that holds the pointer.
    // There is no position either where the path cannot record the dereference.
    std::optional<field_path> designatedPosition(const origin& source) {
      const auto type = partType(source);
      const bool follows = type.isNull() || (source.select.empty() ? !designatedType(type).isNull() : type->isReferenceType());
      if (!follows) {
        return std::nullopt;
      }

      auto position = source.select;

      appendStep(position, {.dereference = true});
      if (position.size() == source.select.size()) {
        return std::nullopt;
      }

      bool owned = depth(source.storage) != 0;

      for (const auto& step : source.path) {
        if (depth(step.level) != 0) {
          owned = true;
          break;
        }

        appendStep(position, step, path_bound::held);
      }

      if (owned) {
        appendStep(position, {.field = nullptr}, path_bound::held);
      }

      return position;
    }

    // What a subobject at some fields holds: the borrows held inside it, and those held at a position
    // that covers it.
    loans selected(const loans& contents, const field_path& fields) {
      llvm::SmallVector<origin, 4> kept;

      for (auto source : contents.values) {
        const auto relation = contain(source.held, fields);
        if (relation == containment::apart) {
          continue;
        }

        if (relation == containment::inside) {
          source.held.erase(source.held.begin(), source.held.begin() + static_cast<std::ptrdiff_t>(fields.size()));
        } else {
          narrow(source, fields);
          source.held.clear();
        }

        kept.push_back(std::move(source));
      }

      loans result;

      result.merge(kept);
      return result;
    }

    loans selected(const loans& contents, const clang::FieldDecl& field) {
      field_path fields;

      appendField(fields, field, storage_kind::object);
      return selected(contents, fields);
    }

    // The fields leading to a place while it lies inline in its variable, which is where the variable
    // holds what the place holds. Contents of owned storage are held where its owner lies.
    field_path inlineFields(const field_path& path) {
      field_path result;

      for (const auto& step : path) {
        if (depth(step.level) == 0) {
          result.push_back(step);
        }
      }

      return result;
    }

    // The same contents, held at some fields of a larger object.
    loans heldAt(const loans& contents, const field_path& fields) {
      if (fields.empty()) {
        return contents;
      }

      llvm::SmallVector<origin, 4> moved;

      for (auto source : contents.values) {
        field_path position;

        for (const auto& step : fields) {
          appendStep(position, step, path_bound::held);
        }

        for (const auto& step : source.held) {
          appendStep(position, step, path_bound::held);
        }

        source.held = std::move(position);
        moved.push_back(std::move(source));
      }

      loans result;

      result.merge(moved);
      return result;
    }

    // Contents whose position inside their new holder is not known, as inside a library object.
    loans unplaced(const loans& contents) {
      llvm::SmallVector<origin, 4> moved;

      for (auto source : contents.values) {
        if (standsForInput(source)) {
          appendStep(source.select, {.field = nullptr}, path_bound::held);
        }

        source.held.clear();
        moved.push_back(std::move(source));
      }

      loans result;

      result.merge(moved);
      return result;
    }

    // The fields of a record as C++ names them: the members of an anonymous struct or union are the
    // record's own, as a field of the record holding them.
    void appendNamedFields(const clang::RecordDecl& record, llvm::SmallVectorImpl<const clang::FieldDecl*>& fields) {
      for (const auto* field : record.fields()) {
        const auto* inner = field->isAnonymousStructOrUnion() ? field->getType()->getAsRecordDecl() : nullptr;
        if (inner != nullptr && inner->getDefinition() != nullptr) {
          appendNamedFields(*inner->getDefinition(), fields);
        } else {
          fields.push_back(field);
        }
      }
    }

    llvm::SmallVector<const clang::FieldDecl*, 8> namedFields(const clang::RecordDecl& record) {
      llvm::SmallVector<const clang::FieldDecl*, 8> fields;

      appendNamedFields(record, fields);
      return fields;
    }

    // The fields of a record, its bases' first.
    void recordFields(const clang::CXXRecordDecl& record, llvm::SmallVectorImpl<const clang::FieldDecl*>& fields) {
      for (const auto& base : record.bases()) {
        const auto* parent = base.getType()->getAsCXXRecordDecl();
        if (parent != nullptr && parent->hasDefinition()) {
          recordFields(*parent->getDefinition(), fields);
        }
      }

      appendNamedFields(record, fields);
    }

    // A borrow held at an unknown position that covers the fields being replaced may lie in any other
    // field on the way to them, so it moves to each of those. Fails when they cannot be listed.
    bool spread(const origin& source, clang::QualType holder, const field_path& fields, loans& into) {
      const auto cut = [](const projection& step) {
        return step.field == nullptr;
      };
      if (std::ranges::any_of(source.held, cut) || std::ranges::any_of(fields, cut)) {
        return false;
      }

      auto type = holder.getNonReferenceType();

      for (std::size_t index = 0; index < source.held.size(); ++index) {
        type = fields[index].field->getType().getNonReferenceType();
      }

      loans siblings;

      for (std::size_t index = source.held.size(); index < fields.size(); ++index) {
        const auto* record = recordOf(type);
        if (record == nullptr || !record->hasDefinition() || record->isUnion()) {
          return false;
        }

        llvm::SmallVector<const clang::FieldDecl*, 8> members;

        recordFields(*record->getDefinition(), members);
        if (std::ranges::find(members, fields[index].field) == members.end()) {
          return false;
        }

        for (const auto* member : members) {
          if (member != fields[index].field && containsViews(member->getType())) {
            field_path position(fields.begin(), fields.begin() + static_cast<std::ptrdiff_t>(index));

            appendField(position, *member, storage_kind::object, path_bound::held);
            auto copy = source;

            narrow(copy, position);
            copy.held = std::move(position);
            siblings.add(copy);
          }
        }

        type = fields[index].field->getType().getNonReferenceType();
      }

      into.merge(siblings);
      return true;
    }

    // Replaces what a holder of the given type keeps at some of its fields.
    void replaceHeld(loans& contents, clang::QualType holder, const field_path& fields, const loans& incoming) {
      llvm::SmallVector<origin, 4> kept;
      loans spreads;

      for (const auto& source : contents.values) {
        const auto relation = contain(source.held, fields);
        if (relation == containment::apart || (relation == containment::covering && !spread(source, holder, fields, spreads))) {
          kept.push_back(source);
        }
      }

      loans result;

      result.merge(kept);
      result.merge(spreads);
      result.merge(heldAt(incoming, fields));
      contents = std::move(result);
    }

    struct state {
      llvm::DenseMap<const clang::ValueDecl*, loans> values;
      llvm::DenseMap<const clang::ValueDecl*, loans> references;
      // What was written into the objects an input designates, held at positions inside what the
      // input holds, past a dereference.
      llvm::DenseMap<const clang::ValueDecl*, loans> designated;
      llvm::SmallPtrSet<const clang::ValueDecl*, 8> written;
      // Live co-owners (holders) that retain a copy of a std::shared_ptr source's control block.
      llvm::DenseMap<const clang::ValueDecl*, llvm::SmallPtrSet<const clang::ValueDecl*, 2>> co_owners;

      loans get(const clang::ValueDecl* key) const {
        return held(key);
      }

      // What a variable holds, without a copy.
      const loans& held(const clang::ValueDecl* key) const {
        static const loans nothing;
        const auto found = values.find(key);

        return found == values.end() ? nothing : found->second;
      }

      loans getReference(const clang::ValueDecl* key) const {
        const auto found = references.find(key);

        return found == references.end() ? loans{} : found->second;
      }

      bool merge(const state& other) {
        bool changed = false;

        for (const auto& entry : other.values) {
          changed = values[entry.first].merge(entry.second) || changed;
        }

        for (const auto& entry : other.references) {
          changed = references[entry.first].merge(entry.second) || changed;
        }

        for (const auto& entry : other.designated) {
          changed = designated[entry.first].merge(entry.second) || changed;
        }

        for (const auto* key : other.written) {
          changed = written.insert(key).second || changed;
        }

        for (const auto& entry : other.co_owners) {
          auto& dest = co_owners[entry.first];

          for (const auto* holder : entry.second) {
            changed = dest.insert(holder).second || changed;
          }
        }

        return changed;
      }
    };

    // The levels an operation invalidates below a place.
    struct invalidation {
      object_place target;
      storage_range range;
    };

    struct function_summary {
      loans returned;
      llvm::DenseMap<const clang::ValueDecl*, loans> writes;
      // What the function writes into the objects its inputs designate, as the state keeps it.
      llvm::DenseMap<const clang::ValueDecl*, loans> designated;
      bool invalidates_environment = false;
      llvm::SmallVector<invalidation, 2> invalidates;
      // The parts of its parameters and receiver fields whose incoming contents the function uses.
      loans uses;

      // A summary known only by its declaration states which inputs a call can invalidate, not which of
      // their fields: an input is invalidated whole, as a Rust `&mut` borrow lends the whole object.
      // Through a reference it reaches at most the object the input's first reference designates. A
      // closure's callers see its body, so its summary keeps fields, as Rust closures capture them.
      bool whole_inputs = true;

      bool invalidate(object_place target, storage_range range) {
        if (whole_inputs) {
          target.path.clear();
          target.select.erase(std::ranges::find_if(target.select, [](const projection& step) {
            return step.dereference;
          }),
              target.select.end());
        }

        const auto found = std::ranges::find_if(invalidates, [&](const invalidation& entry) {
          return entry.target == target;
        });
        if (found == invalidates.end()) {
          invalidates.push_back({.target = target, .range = range});
          return true;
        }

        const auto widened = found->range.widen(range);
        const bool changed = widened.first != found->range.first || widened.last != found->range.last;

        found->range = widened;
        return changed;
      }

      static bool mergeWrites(llvm::DenseMap<const clang::ValueDecl*, loans>& into, const llvm::DenseMap<const clang::ValueDecl*, loans>& from) {
        bool changed = false;

        for (const auto& entry : from) {
          const auto inserted = into.try_emplace(entry.first);

          changed = inserted.second || changed;
          changed = inserted.first->second.merge(entry.second) || changed;
        }

        return changed;
      }

      bool merge(const function_summary& other) {
        whole_inputs = other.whole_inputs;
        bool changed = returned.merge(other.returned);

        if (other.invalidates_environment && !invalidates_environment) {
          invalidates_environment = true;
          changed = true;
        }

        for (const auto& [target, range] : other.invalidates) {
          changed = invalidate(target, range) || changed;
        }

        for (const auto& use : other.uses.values) {
          changed = addUse(uses, use) || changed;
        }

        changed = mergeWrites(writes, other.writes) || changed;
        changed = mergeWrites(designated, other.designated) || changed;

        return changed;
      }
    };

    struct function_entry {
      const clang::FunctionDecl* definition;
      std::unique_ptr<clang::CFG> graph;
      function_summary summary;
      llvm::SmallSetVector<const clang::FunctionDecl*, 8> dependents;
      bool queued = false;
    };

    // A call whose callers see its body, as Rust checks a closure with the function that defines it and
    // derives memberwise special members: a lambda's call operator, or a member the compiler writes. Any
    // other call is known only by its declaration.
    bool transparentCallee(const clang::FunctionDecl* callee) {
      const auto* method = llvm::dyn_cast_or_null<clang::CXXMethodDecl>(callee);

      return method != nullptr && (method->getParent()->isLambda() || method->isDefaulted());
    }

    // Functions are solved in the order the translation unit declares them, so results never depend on addresses.
    struct inference_cache {
      llvm::DenseMap<const clang::FunctionDecl*, std::unique_ptr<function_entry>> functions;
      llvm::SmallVector<const clang::FunctionDecl*, 32> order;

      void clear() {
        functions.clear();
        order.clear();
      }
    };

    const clang::Expr* clean(const clang::Expr* expression) {
      if (expression == nullptr) {
        return nullptr;
      }

      expression = expression->IgnoreParens();
      if (const auto* cast = llvm::dyn_cast<clang::ImplicitCastExpr>(expression)) {
        return clean(cast->getSubExpr());
      }

      if (const auto* cleanup = llvm::dyn_cast<clang::ExprWithCleanups>(expression)) {
        return clean(cleanup->getSubExpr());
      }

      if (const auto* bound = llvm::dyn_cast<clang::CXXBindTemporaryExpr>(expression)) {
        return clean(bound->getSubExpr());
      }

      // An opaque value stands for the expression it was bound from, as in an array copy's loop.
      if (const auto* opaque = llvm::dyn_cast<clang::OpaqueValueExpr>(expression); opaque != nullptr && opaque->getSourceExpr() != nullptr) {
        return clean(opaque->getSourceExpr());
      }

      // A constant-evaluated expression borrows exactly what the expression it wraps borrows.
      if (const auto* constant = llvm::dyn_cast<clang::ConstantExpr>(expression)) {
        return clean(constant->getSubExpr());
      }

      // A structured binding names the part of the decomposed object its binding expression selects.
      if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(expression)) {
        if (const auto* binding = llvm::dyn_cast<clang::BindingDecl>(reference->getDecl()); binding != nullptr && binding->getBinding() != nullptr) {
          return clean(binding->getBinding());
        }
      }

      return expression;
    }

    // The object a member access reads a field of, past the anonymous structs and unions on the way:
    // their members are fields of the record holding them, so `this->(anonymous).value_` reads the
    // receiver's `value_`. Whether the access goes through a pointer is the outermost step's.
    struct named_base {
      const clang::Expr* object;
      bool arrow;
    };

    named_base namedBase(const clang::MemberExpr& member) {
      named_base result{.object = clean(member.getBase()), .arrow = member.isArrow()};

      while (const auto* anonymous = llvm::dyn_cast_or_null<clang::MemberExpr>(result.object)) {
        const auto* field = llvm::dyn_cast<clang::FieldDecl>(anonymous->getMemberDecl());
        if (field == nullptr || !field->isAnonymousStructOrUnion()) {
          break;
        }

        result = {.object = clean(anonymous->getBase()), .arrow = anonymous->isArrow()};
      }

      return result;
    }

    // An inheriting constructor runs the base constructor it names on the same arguments.
    const clang::CXXConstructorDecl* constructorOf(const clang::CXXConstructExpr& construction) {
      const auto* constructor = construction.getConstructor();

      while (constructor != nullptr && constructor->isInheritingConstructor()) {
        constructor = constructor->getInheritedConstructor().getConstructor();
      }

      return constructor;
    }

    const clang::ValueDecl* place(const clang::Expr* expression) {
      expression = clean(expression);
      if (expression == nullptr) {
        return nullptr;
      }

      if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(expression)) {
        return reference->getDecl();
      }

      if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(expression)) {
        if (llvm::isa<clang::CXXThisExpr>(clean(member->getBase()))) {
          return member->getMemberDecl();
        }

        return place(member->getBase());
      }

      if (const auto* operation = llvm::dyn_cast<clang::CXXOperatorCallExpr>(expression)) {
        return operation->getNumArgs() == 0 ? nullptr : place(operation->getArg(0));
      }

      if (const auto* index = llvm::dyn_cast<clang::ArraySubscriptExpr>(expression)) {
        return place(index->getBase());
      }

      if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(expression)) {
        return place(unary->getSubExpr());
      }

      return nullptr;
    }

    // The pointer whose pointee holds the object an expression designates, if any.
    const clang::Expr* dereferencedPointer(const clang::Expr* expression) {
      expression = clean(expression);
      if (expression == nullptr) {
        return nullptr;
      }

      if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(expression)) {
        return unary->getOpcode() == clang::UO_Deref ? unary->getSubExpr() : nullptr;
      }

      if (const auto* index = llvm::dyn_cast<clang::ArraySubscriptExpr>(expression)) {
        return index->getBase();
      }

      if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(expression)) {
        if (!member->isArrow()) {
          return dereferencedPointer(member->getBase());
        }

        return llvm::isa<clang::CXXThisExpr>(clean(member->getBase())) ? nullptr : member->getBase();
      }

      return nullptr;
    }

    // A member call through a pointer acts on the pointee rather than on the pointer.
    bool throughPointer(const clang::Expr& object) {
      return object.getType()->isPointerType() && !llvm::isa<clang::CXXThisExpr>(clean(&object));
    }

    clang::QualType objectType(const clang::Expr& object) {
      return throughPointer(object) ? object.getType()->getPointeeType() : object.getType();
    }

    const clang::Expr* defaultOperand(const clang::Expr* expression) {
      if (const auto* argument = llvm::dyn_cast<clang::CXXDefaultArgExpr>(expression)) {
        return argument->getExpr();
      }

      if (const auto* initializer = llvm::dyn_cast<clang::CXXDefaultInitExpr>(expression)) {
        return initializer->getExpr();
      }

      return nullptr;
    }

    class function_analysis {
    public:
      function_analysis(const clang::FunctionDecl& function, clang::ASTContext& context, bool errors, llvm::DenseSet<std::uint64_t>& reported, inference_cache& cache)
          : function_(function),
            context_(context),
            errors_(errors),
            reported_(reported),
            cache_(cache) {
        summary_.whole_inputs = !transparent(&function);
        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&function);
        if (method != nullptr && method->getParent()->isLambda()) {
          clang::FieldDecl* this_capture = nullptr;

          method->getParent()->getCaptureFields(captures_, this_capture);
          for (const auto& capture : method->getParent()->captures()) {
            if (capture.capturesVariable() && capture.getCaptureKind() == clang::LCK_ByRef) {
              captures_.erase(capture.getCapturedVar());
              by_reference_.insert(capture.getCapturedVar());
            }
          }
        }

        collectOutlivesBounds();
      }

      function_summary run(const clang::CFG& cfg, bool diagnostics = false) {
        const auto* graph = &cfg;
        llvm::SmallVector<state, 16> inputs(graph->getNumBlockIDs());
        llvm::BitVector reached(graph->getNumBlockIDs());
        llvm::BitVector queued(graph->getNumBlockIDs());
        llvm::SmallVector<const clang::CFGBlock*, 16> work;
        const auto* entry = &graph->getEntry();

        inputs[entry->getBlockID()] = initialState();
        reached.set(entry->getBlockID());
        queued.set(entry->getBlockID());
        work.push_back(entry);

        while (!work.empty()) {
          const auto* block = work.pop_back_val();

          queued.reset(block->getBlockID());
          auto output = inputs[block->getBlockID()];

          transfer(*block, output);
          // A branch on which alternative a variant holds tells each successor what it can hold there.
          const auto test = block->succ_size() == 2 ? alternativeTest(block->getLastCondition(), conditionVariable(*block)) : std::nullopt;
          bool taken = true;

          for (const auto& successor : block->succs()) {
            const auto* next = successor.getReachableBlock();
            const bool branch = std::exchange(taken, false);

            if (next == nullptr) {
              continue;
            }

            const auto id = next->getBlockID();
            bool changed = false;

            if (test) {
              auto incoming = output;

              refine(*test, branch, incoming);
              changed = inputs[id].merge(incoming);
            } else {
              changed = inputs[id].merge(output);
            }

            if ((!reached[id] || changed) && !queued[id]) {
              queued.set(id);
              work.push_back(next);
            }

            reached.set(id);
          }
        }

        // Report only after the dataflow solution stabilizes, not during speculation.
        reporting_ = diagnostics;
        collecting_ = true;
        drop_checks_.clear();
        for (const auto* block : *graph) {
          if (reached[block->getBlockID()]) {
            auto current = inputs[block->getBlockID()];

            transfer(*block, current);
          }
        }

        // Emit deferred drop-check diagnostics only when an earlier explicit use did not already
        // report tbc-invalidated-borrow at that same location.
        for (const auto& check : drop_checks_) {
          const auto inv_loc = context_.getSourceManager().getExpansionLoc(check.location);
          const auto inv_key = (static_cast<std::uint64_t>(inv_loc.getRawEncoding()) << 8U) | static_cast<std::uint8_t>(issue::invalidated);
          if (!reported_.contains(inv_key)) {
            report(issue::destructor_dependency, check.location, &check.source, check.trigger);
          }
        }

        const auto& exit = inputs[graph->getExit().getBlockID()];
        const auto escape = [&](const loans& written) {
          for (const auto& source : written.values) {
            if (source.kind == origin_kind::local || source.kind == origin_kind::temporary) {
              report(issue::dangling, source.borrow_site.isValid() ? source.borrow_site : function_.getEndLoc(), &source);
            }
          }
        };

        for (const auto* key : exit.written) {
          if (llvm::isa<clang::FieldDecl>(key) || callerVisible(key) || by_reference_.contains(key)) {
            summary_.writes[key] = exit.get(key);
            escape(summary_.writes[key]);
          }
        }

        checkSelfBorrows();
        // Objects an input designates belong to the caller. Writes into them never replace, so what an
        // object held on entry, held back where it was, tells the caller nothing.
        for (const auto& [input, written] : exit.designated) {
          auto& kept = summary_.designated[input];

          for (const auto& source : written.values) {
            if (!standsForInput(source) || source.variable != input || source.select != source.held) {
              kept.add(source);
            }
          }

          escape(kept);
        }

        return std::move(summary_);
      }

    private:
      // A constructor that stores a borrow of the new object in one of its fields makes the object
      // borrow itself. That borrow stays valid only while the object keeps its address: a copy or a
      // move leaves it pointing at the source. As Rust admits self-references only behind `Pin`, such
      // a type must be neither copyable nor movable.
      void checkSelfBorrows() {
        const auto* constructor = llvm::dyn_cast<clang::CXXConstructorDecl>(&function_);
        if (!reporting_ || constructor == nullptr || !relocatable(*constructor->getParent())) {
          return;
        }

        for (const auto* field : namedFields(*constructor->getParent())) {
          if (selfBorrowing(*field)) {
            report(issue::relocated_self, initializerLocation(*constructor, *field));
          }
        }
      }

      [[nodiscard]] static clang::SourceLocation initializerLocation(const clang::CXXConstructorDecl& constructor, const clang::FieldDecl& field) {
        for (const auto* initializer : constructor.inits()) {
          if (initializer->isWritten() && initializer->getMember() == &field) {
            return initializer->getSourceLocation();
          }
        }

        return constructor.getLocation();
      }

      // Whether an object of the record can be copied or moved into another one.
      [[nodiscard]] static bool relocatable(const clang::CXXRecordDecl& record) {
        const bool declared_move = record.hasUserDeclaredMoveConstructor() || record.hasUserDeclaredMoveAssignment();
        if ((record.needsImplicitCopyConstructor() && !declared_move && !record.defaultedCopyConstructorIsDeleted()) || (record.needsImplicitMoveConstructor() && !record.defaultedMoveConstructorIsDeleted())) {
          return true;
        }

        for (const auto* method : record.methods()) {
          const auto* constructor = llvm::dyn_cast<clang::CXXConstructorDecl>(method);
          const bool special = constructor != nullptr ? constructor->isCopyOrMoveConstructor() : method->isCopyAssignmentOperator() || method->isMoveAssignmentOperator();
          if (special && !method->isDeleted()) {
            return true;
          }
        }

        // An implicit assignment is deleted for a reference or a const member; other causes need Sema.
        const bool implicit_assignment = (record.needsImplicitCopyAssignment() && !declared_move) || record.needsImplicitMoveAssignment();

        return implicit_assignment && llvm::none_of(namedFields(record), [](const auto* field) {
          return field->getType()->isReferenceType() || field->getType().isConstQualified();
        });
      }

      const clang::FunctionDecl& function_;
      clang::ASTContext& context_;
      bool errors_;
      llvm::DenseSet<std::uint64_t>& reported_;
      inference_cache& cache_;
      function_summary summary_;
      llvm::DenseMap<const clang::CallExpr*, loans> call_results_;
      llvm::DenseMap<const clang::ValueDecl*, clang::FieldDecl*> captures_;
      llvm::SmallPtrSet<const clang::ValueDecl*, 4> by_reference_;
      // Explicit directional outlives edges (longer, shorter) declared via [[tbc_outlives]] or tbc::outlives.
      llvm::SmallVector<std::pair<std::string, std::string>, 4> outlives_names_;
      llvm::SmallVector<std::pair<const clang::Type*, const clang::Type*>, 4> outlives_types_;

      struct pending_drop_check {
        clang::SourceLocation location;
        origin source;
        const clang::Stmt* trigger = nullptr;
      };

      llvm::SmallVector<pending_drop_check, 4> drop_checks_;
      bool reporting_ = false;

      static std::string regionTagName(const clang::Type* region) {
        const auto* record = region != nullptr ? region->getAsCXXRecordDecl() : nullptr;

        return record != nullptr && record->getIdentifier() != nullptr ? record->getName().str() : std::string{};
      }

      void parseOutlivesExpr(const clang::Expr* expr) {
        if (expr == nullptr) {
          return;
        }

        expr = expr->IgnoreParenImpCasts();
        if (const auto* binary = llvm::dyn_cast<clang::BinaryOperator>(expr); binary != nullptr && binary->getOpcode() == clang::BO_LAnd) {
          parseOutlivesExpr(binary->getLHS());
          parseOutlivesExpr(binary->getRHS());
          return;
        }

        if (const auto* concept_spec = llvm::dyn_cast<clang::ConceptSpecializationExpr>(expr)) {
          const auto* named = concept_spec->getNamedConcept();
          if (named != nullptr && named->getIdentifier() != nullptr && named->getName() == "outlives" && inNamespace(*named, "tbc")) {
            const auto args = concept_spec->getTemplateArguments();
            if (args.size() == 2 && args[0].getKind() == clang::TemplateArgument::Type && args[1].getKind() == clang::TemplateArgument::Type) {
              outlives_types_.emplace_back(args[0].getAsType().getCanonicalType().getTypePtr(), args[1].getAsType().getCanonicalType().getTypePtr());
            }
          }
        }
      }

      void collectOutlivesBounds() {
        for (const auto* redecl : function_.redecls()) {
          for (const auto* attr : redecl->specific_attrs<clang::AnnotateAttr>()) {
            auto text = attr->getAnnotation();
            if (text.consume_front("tbc::outlives:")) {
              const auto [longer, shorter] = text.split(':');
              if (!longer.empty() && !shorter.empty()) {
                outlives_names_.emplace_back(longer.str(), shorter.str());
              }
            }
          }

          if (const auto req = redecl->getTrailingRequiresClause(); req.ConstraintExpr != nullptr) {
            parseOutlivesExpr(req.ConstraintExpr);
          }

          if (const auto* tmpl = redecl->getDescribedFunctionTemplate()) {
            if (const auto* params = tmpl->getTemplateParameters(); params != nullptr && params->getRequiresClause() != nullptr) {
              parseOutlivesExpr(params->getRequiresClause());
            }
          }
        }
      }

      // Whether `longer` is proven to outlive `shorter` (reflexive, static outlives all, plus transitive
      // closure over explicit outlives declarations).
      [[nodiscard]] bool regionOutlives(const clang::Type* longer, const clang::Type* shorter) const {
        if (longer == nullptr || shorter == nullptr) {
          return false;
        }

        if (longer == shorter || staticRegion(longer)) {
          return true;
        }

        if (outlives_types_.empty() && outlives_names_.empty()) {
          return false;
        }

        llvm::SmallVector<const clang::Type*, 8> type_queue{longer};
        llvm::SmallPtrSet<const clang::Type*, 8> visited_types{longer};

        while (!type_queue.empty()) {
          const auto* curr = type_queue.pop_back_val();

          for (const auto& [from, to] : outlives_types_) {
            if (from == curr) {
              if (to == shorter) {
                return true;
              }

              if (visited_types.insert(to).second) {
                type_queue.push_back(to);
              }
            }
          }
        }

        const auto start_name = regionTagName(longer);
        const auto target_name = regionTagName(shorter);
        if (!start_name.empty() && !target_name.empty()) {
          llvm::SmallVector<std::string, 8> name_queue{start_name};
          llvm::SmallVector<std::string, 8> seen_names{start_name};

          while (!name_queue.empty()) {
            const auto curr = name_queue.pop_back_val();

            for (const auto& [from, to] : outlives_names_) {
              if (from == curr) {
                if (to == target_name) {
                  return true;
                }

                if (!llvm::is_contained(seen_names, to)) {
                  seen_names.push_back(to);
                  name_queue.push_back(to);
                }
              }
            }
          }
        }

        return false;
      }

      // Effective region a field carries for its class: inner_region when two-level (`&'b Stream<'a>`),
      // otherwise its single region.
      [[nodiscard]] const clang::Type* fieldRegion(const clang::FieldDecl& field) const {
        const auto mark = viewAnnotation(field.getType(), context_);

        return mark.inner_region != nullptr ? mark.inner_region : mark.region;
      }

      // Whether a field's class region holds only what its referent holds (tbc::holds or two-level view).
      [[nodiscard]] bool fieldHoldsOnly(const clang::FieldDecl& field) const {
        const auto mark = viewAnnotation(field.getType(), context_);

        return mark.held || mark.inner_region != nullptr;
      }

      bool collecting_ = false;
      // Where the statement being transferred writes, for what a store reports.
      clang::SourceLocation write_site_{};
      // The expression the statement being transferred belongs to, and the calls in it whose effects have
      // been applied. Reading their arguments again reads what was read before they ran.
      const clang::Stmt* evaluating_ = nullptr;
      llvm::SmallVector<const clang::Stmt*, 2> applied_;
      // What each receiver held when the call being resolved began; null outside such a call.
      llvm::DenseMap<std::pair<const clang::Expr*, const state*>, loans>* receiver_contents_ = nullptr;

      // While one call's effects are resolved, each receiver's contents, which every receiver field of
      // the summary selects from, are read once, as they were at the call. The outermost scope owns them.
      class receiver_reads {
      public:
        explicit receiver_reads(function_analysis& analysis)
            : analysis_(analysis),
              owner_(analysis.receiver_contents_ == nullptr) {
          if (owner_) {
            analysis_.receiver_contents_ = &contents_;
          }
        }

        ~receiver_reads() {
          if (owner_) {
            analysis_.receiver_contents_ = nullptr;
          }
        }

        receiver_reads(const receiver_reads&) = delete;
        receiver_reads& operator=(const receiver_reads&) = delete;

      private:
        function_analysis& analysis_;
        bool owner_;
        llvm::DenseMap<std::pair<const clang::Expr*, const state*>, loans> contents_;
      };

      const clang::Stmt* fullExpression(const clang::Stmt* statement) const {
        auto node = clang::DynTypedNode::create(*statement);
        const clang::Stmt* last = statement;

        while (true) {
          const auto parents = context_.getParents(node);
          if (parents.empty()) {
            return last;
          }

          const auto& parent = parents[0];
          if (const auto* parent_statement = parent.get<clang::Stmt>()) {
            if (llvm::isa<clang::CompoundStmt>(parent_statement)) {
              return last;
            }

            if (!llvm::isa<clang::Expr>(parent_statement) && !llvm::isa<clang::DeclStmt>(parent_statement)) {
              return parent_statement;
            }

            last = parent_statement;
          } else if (parent.get<clang::VarDecl>() == nullptr) {
            return last;
          }

          node = parent;
        }
      }

      // A factory marked [[tbc::constructs]], whose callers rely on the constructor it forwards to, or one of
      // the standard library's, which forward their pack to their first template argument's constructor
      // as Rust's Arc::new(T::new(..)) keeps what T keeps.
      [[nodiscard]] static bool constructs(const clang::FunctionDecl& function) {
        return isConstructsFunction(function) || standardFunction(&function, "make_unique") || standardFunction(&function, "make_shared") || standardFunction(&function, "allocate_shared");
      }

      // What a [[tbc::constructs]] factory returns: what its first template argument's constructor keeps of the
      // arguments the trailing pack forwards, and a borrow of each argument before the pack.
      std::optional<loans> forwardedConstruction(const clang::FunctionDecl& callee, const clang::CallExpr& call, const state& current) {
        const auto* arguments = callee.getTemplateSpecializationArgs();
        const auto* pattern = callee.getPrimaryTemplate() != nullptr ? callee.getPrimaryTemplate()->getTemplatedDecl() : nullptr;
        if (!constructs(callee) || pattern == nullptr || arguments == nullptr || arguments->size() == 0 || arguments->get(0).getKind() != clang::TemplateArgument::Type) {
          return std::nullopt;
        }

        const auto offset = argumentOffset(call);
        const unsigned leading = pattern->getNumParams() == 0 ? 0 : pattern->getNumParams() - 1;
        loans result;
        llvm::SmallVector<const clang::Expr*, 4> forwarded;

        // The standard library's allocate_shared copies its allocator into what it builds, so that keeps
        // what the allocator holds; a project factory keeps the arguments before its pack by reference.
        const bool standard = standardDeclaration(callee);

        for (unsigned index = offset; index < call.getNumArgs(); ++index) {
          if (index - offset < leading) {
            result.merge(standard ? copiedValue(call.getArg(index), current) : reference(call.getArg(index), current));
          } else {
            forwarded.push_back(call.getArg(index));
          }
        }

        result.merge(constructorRetention(recordOf(arguments->get(0).getAsType()), forwarded, current));
        return result;
      }

      // A view parameter given an owner it is converted from, as the forwarded arguments of a factory are.
      [[nodiscard]] static bool viewOfOwner(const clang::ParmVarDecl& parameter, const clang::Expr& argument) {
        const auto type = argument.getType().getNonReferenceType();

        return viewType(parameter.getType().getNonReferenceType()) && !parameter.getType()->isReferenceType() && !viewType(type) && !type->isPointerType();
      }

      // A constructor marked [[tbc::constructs]] builds its class's first template argument in place from its
      // trailing pack, as std::optional's in_place one does, so it keeps what that type's constructors
      // keep of the pack.
      std::optional<loans> inPlaceConstruction(const clang::CXXConstructorDecl& constructor, llvm::ArrayRef<const clang::Expr*> arguments, const state& current) {
        const auto* specialization = llvm::dyn_cast<clang::ClassTemplateSpecializationDecl>(constructor.getParent());
        if (!constructs(constructor) || specialization == nullptr || specialization->getTemplateArgs().size() == 0 || specialization->getTemplateArgs()[0].getKind() != clang::TemplateArgument::Type) {
          return std::nullopt;
        }

        // The parameters before the pack, which an instantiation has expanded.
        const auto* pattern = constructor.getPrimaryTemplate() != nullptr ? constructor.getPrimaryTemplate()->getTemplatedDecl() : &constructor;
        const unsigned leading = pattern->getNumParams() == 0 ? 0 : pattern->getNumParams() - 1;

        return arguments.size() > leading ? constructorRetention(recordOf(specialization->getTemplateArgs()[0].getAsType()), arguments.drop_front(leading), current) : loans{};
      }

      // What constructing a record from some arguments keeps: what each constructor that can take them
      // keeps by its declaration, or, for an aggregate, what each argument holds.
      loans constructorRetention(const clang::CXXRecordDecl* record, llvm::ArrayRef<const clang::Expr*> arguments, const state& current) {
        loans result;
        const auto* definition = record != nullptr ? record->getDefinition() : nullptr;
        bool matched = false;
        const bool labeled = definition != nullptr && llvm::any_of(namedFields(*definition), [](const clang::FieldDecl* field) {
          return lifetimeField(*field);
        });

        // A value of the record's own type selects its copy or move constructor, as overload resolution
        // does, so the new object holds what that value holds; no constructor template that takes a
        // forwarding reference, such as std::string_view's from a range, competes with it.
        if (definition != nullptr && arguments.size() == 1) {
          const auto* argument = recordOf(arguments.front()->getType());
          if (argument != nullptr && argument->getCanonicalDecl() == definition->getCanonicalDecl()) {
            return copiedValue(arguments.front(), current);
          }
        }

        // A library type keeps what a construction of it keeps by the argument-shape model, as no
        // declaration of it states more: a view views what it is made from, and any other type keeps a
        // copy of what each argument holds, as std::variant does of the alternative it is given.
        if (definition != nullptr && libraryRecord(context_.getCanonicalTagType(definition))) {
          const bool view = viewType(context_.getCanonicalTagType(definition));

          for (const auto* argument : arguments) {
            result.merge(view ? storage(argument, current) : copiedValue(argument, current));
          }

          return unplaced(result);
        }

        llvm::SmallVector<const clang::CXXConstructorDecl*, 4> constructors;

        if (definition != nullptr) {
          constructors.append(definition->ctor_begin(), definition->ctor_end());
          // A constructor template keeps by its declaration too, whatever it is instantiated with.
          for (const auto* declaration : definition->decls()) {
            if (const auto* generic = llvm::dyn_cast<clang::FunctionTemplateDecl>(declaration)) {
              if (const auto* constructor = llvm::dyn_cast<clang::CXXConstructorDecl>(generic->getTemplatedDecl())) {
                constructors.push_back(constructor);
              }
            }
          }
        }

        for (const auto* constructor : constructors) {
          if (constructor->isDeleted() || constructor->getMinRequiredArguments() > arguments.size() || (!constructor->isVariadic() && constructor->getNumParams() < arguments.size())) {
            continue;
          }

          // A value of the record's own type was handled above, so a copy or move constructor is not the
          // one a value of another type selects; an aggregate built from it is not matched by arity.
          if (constructor->isCopyOrMoveConstructor()) {
            continue;
          }

          matched = true;

          if (auto built = inPlaceConstruction(*constructor, arguments, current)) {
            result.merge(*built);
            continue;
          }

          for (unsigned index = 0; index < arguments.size() && index < constructor->getNumParams(); ++index) {
            const auto* parameter = constructor->getParamDecl(index);

            if (labeled) {
              const auto* region = parameterAnnotation(*parameter, context_).region;
              if (region != nullptr && !outputParameter(*parameter) && receiverHasRegion(*constructor, region)) {
                result.merge(viewOfOwner(*parameter, *arguments[index]) ? storage(arguments[index], current) : retainedArgument(*constructor, *definition, *parameter, *arguments[index], region, current));
              }

              continue;
            }

            if (!lends(*parameter)) {
              continue;
            }

            result.merge(viewOfOwner(*parameter, *arguments[index]) ? storage(arguments[index], current) : lent(*constructor, *parameter, *arguments[index], current));
            if (parameter->getType()->isReferenceType()) {
              result.merge(reference(arguments[index], current));
            }
          }
        }

        if (!matched) {
          const auto fields = definition == nullptr ? llvm::SmallVector<const clang::FieldDecl*, 8>{} : namedFields(*definition);
          const bool references = definition == nullptr || llvm::any_of(fields, [](const clang::FieldDecl* field) {
            return field->getType()->isReferenceType() || field->getType()->isPointerType();
          });

          for (std::size_t index = 0; index < arguments.size(); ++index) {
            const auto* argument = arguments[index];
            const auto type = argument->getType().getNonReferenceType();

            result.merge(copiedValue(argument, current));
            if (references) {
              result.merge(reference(argument, current));
            }

            // A view member built from an owner views the owner's storage, as a std::string_view built
            // from a std::string does.
            if (index < fields.size() && viewType(fields[index]->getType()) && !viewType(type) && !type->isPointerType()) {
              result.merge(storage(argument, current));
            }
          }
        }

        return unplaced(result);
      }

      // A standard function, or a library function whose body is visible, follows the argument-shape model.
      [[nodiscard]] bool libraryFunction(const clang::FunctionDecl& callee) const {
        return standardDeclaration(callee) || (context_.getSourceManager().isInSystemHeader(callee.getLocation()) && callee.hasBody());
      }

      // A call or construction into code the project does not control.
      [[nodiscard]] bool foreign(const clang::Expr& expression) const {
        const clang::FunctionDecl* callee = nullptr;

        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(&expression)) {
          callee = call->getDirectCallee();
        } else if (const auto* construction = llvm::dyn_cast<clang::CXXConstructExpr>(&expression)) {
          callee = construction->getConstructor();
        }

        return callee != nullptr && (context_.getSourceManager().isInSystemHeader(callee->getLocation()) || ownerMember(*callee));
      }

      static std::string unsupportedName(const clang::Expr* expression) {
        if (const auto* call = llvm::dyn_cast_or_null<clang::CallExpr>(expression)) {
          const auto* callee = call->getDirectCallee();

          return callee == nullptr ? "an indirect call" : callee->getQualifiedNameAsString();
        }

        if (const auto* construction = llvm::dyn_cast_or_null<clang::CXXConstructExpr>(expression)) {
          return "the constructor of " + construction->getType().getAsString();
        }

        return expression == nullptr ? "an unsupported expression" : std::string("an unsupported ") + expression->getStmtClassName();
      }

      void report(issue kind, clang::SourceLocation location, const origin* source = nullptr, const clang::Stmt* use = nullptr) {
        if (!reporting_ || location.isInvalid()) {
          return;
        }

        location = context_.getSourceManager().getExpansionLoc(location);
        const auto key = (static_cast<std::uint64_t>(location.getRawEncoding()) << 8U) | static_cast<std::uint8_t>(kind);
        if (!reported_.insert(key).second) {
          return;
        }

        auto& diagnostics = context_.getDiagnostics();
        const auto severity = errors_ ? clang::DiagnosticsEngine::Error : clang::DiagnosticsEngine::Warning;
        unsigned id = 0;

        switch (kind) {
        case issue::dangling:
          id = diagnostics.getCustomDiagID(severity, "borrow can outlive its referent [tbc-dangling-borrow]");
          break;
        case issue::invalidated:
          id = diagnostics.getCustomDiagID(severity, "operation invalidates a borrow used later [tbc-invalidated-borrow]");
          break;
        case issue::contract:
          id = diagnostics.getCustomDiagID(severity, "borrow origin does not satisfy the declared region [tbc-contract-violation]");
          break;
        case issue::ambiguous:
          id = diagnostics.getCustomDiagID(severity, "borrowed result has no unambiguous input region [tbc-ambiguous-lifetime]");
          break;
        case issue::missing:
          id = diagnostics.getCustomDiagID(severity, "borrow-sensitive call to %0 has no supported lifetime summary [tbc-missing-contract]");
          break;
        case issue::elided_contract:
          id = diagnostics.getCustomDiagID(severity, "callers without this body assume the result borrows only from the receiver, or from the one parameter that can lend; state another source on the declaration [tbc-contract-violation]");
          break;
        case issue::relocated_self:
          id = diagnostics.getCustomDiagID(severity, "object keeps a borrow of itself but can be copied or moved [tbc-dangling-borrow]");
          break;
        case issue::self_borrow:
          id = diagnostics.getCustomDiagID(severity, "object keeps a borrow of itself; label the field tbc::lt::self and pin the type, or keep an index [tbc-dangling-borrow]");
          break;
        case issue::overlap:
          id = diagnostics.getCustomDiagID(severity, "argument overlaps another one the call can mutate; pass disjoint objects or an index [tbc-invalidated-borrow]");
          break;
        case issue::retention:
          id = diagnostics.getCustomDiagID(severity, "stores a borrow its declaration does not let it keep; label the input and the place that keeps it with one region [tbc-contract-violation]");
          break;
        case issue::destructor_dependency:
          id = diagnostics.getCustomDiagID(severity, "destructor depends on borrowed storage that does not outlive the owner [tbc-destructor-dependency]");
          break;
        case issue::escaping_capture:
          id = diagnostics.getCustomDiagID(severity, "retained callback captures borrowed storage that does not outlive its execution [tbc-escaping-capture]");
          break;
        }

        {
          auto diagnostic = diagnostics.Report(location, id);

          if (kind == issue::missing) {
            diagnostic << unsupportedName(source == nullptr ? nullptr : source->expression);
          }
        }

        if (source != nullptr) {
          clang::SourceLocation note;

          if (source->variable != nullptr) {
            note = source->variable->getLocation();
          } else if (source->expression != nullptr) {
            note = source->expression->getBeginLoc();
          }

          if (note.isValid() && note != location) {
            const auto note_id = diagnostics.getCustomDiagID(clang::DiagnosticsEngine::Note, "borrowed storage originates here");

            diagnostics.Report(note, note_id);
          }
        }

        if (use != nullptr) {
          const auto note_id = diagnostics.getCustomDiagID(clang::DiagnosticsEngine::Note, "invalidated borrow is used here");

          diagnostics.Report(use->getBeginLoc(), note_id);
        }
      }

      // A test of which alternative a variant holds, as `std::holds_alternative<T>(v)` or
      // `std::get_if<T>(&v)` performs it.
      struct alternative_test {
        const clang::Expr* variant = nullptr;
        // Whether the expression points to the variant rather than designating it.
        bool through_pointer = false;
        clang::QualType alternative{};
        // Whether the variant holds the alternative when the test is true.
        bool holds = true;
      };

      static const clang::VarDecl* conditionVariable(const clang::CFGBlock& block) {
        const auto* terminator = block.getTerminatorStmt();
        if (const auto* branch = llvm::dyn_cast_or_null<clang::IfStmt>(terminator)) {
          return branch->getConditionVariable();
        }

        if (const auto* loop = llvm::dyn_cast_or_null<clang::WhileStmt>(terminator)) {
          return loop->getConditionVariable();
        }

        if (const auto* loop = llvm::dyn_cast_or_null<clang::ForStmt>(terminator)) {
          return loop->getConditionVariable();
        }

        return nullptr;
      }

      // The alternatives of a std::variant, in order.
      static llvm::SmallVector<clang::QualType, 4> alternatives(clang::QualType type) {
        llvm::SmallVector<clang::QualType, 4> result;
        const auto* record = llvm::dyn_cast_or_null<clang::ClassTemplateSpecializationDecl>(recordOf(type));
        if (record == nullptr || !standardType(type, "variant")) {
          return result;
        }

        const auto& arguments = record->getTemplateArgs();
        if (arguments.size() != 1 || arguments[0].getKind() != clang::TemplateArgument::Pack) {
          return result;
        }

        for (const auto& argument : arguments[0].pack_elements()) {
          result.push_back(argument.getAsType());
        }

        return result;
      }

      // Also negated, or through the variable a condition declares and tests.
      static std::optional<alternative_test> alternativeTest(const clang::Expr* condition, const clang::VarDecl* declared) {
        condition = clean(condition);
        if (condition == nullptr) {
          return std::nullopt;
        }

        if (const auto* negation = llvm::dyn_cast<clang::UnaryOperator>(condition); negation != nullptr && negation->getOpcode() == clang::UO_LNot) {
          auto test = alternativeTest(negation->getSubExpr(), declared);
          if (test) {
            test->holds = !test->holds;
          }

          return test;
        }

        if (const auto* reference = llvm::dyn_cast<clang::DeclRefExpr>(condition)) {
          return declared != nullptr && reference->getDecl() == declared && declared->hasInit() ? alternativeTest(declared->getInit(), nullptr) : std::nullopt;
        }

        const auto* call = llvm::dyn_cast<clang::CallExpr>(condition);
        const auto* callee = call == nullptr ? nullptr : call->getDirectCallee();
        const auto* name = callee == nullptr ? nullptr : callee->getIdentifier();
        if (name == nullptr || call->getNumArgs() != 1 || !standardDeclaration(*callee) || (name->getName() != "holds_alternative" && name->getName() != "get_if")) {
          return std::nullopt;
        }

        const auto* arguments = callee->getTemplateSpecializationArgs();
        if (arguments == nullptr || arguments->size() == 0) {
          return std::nullopt;
        }

        alternative_test test{.variant = clean(call->getArg(0))};

        if (name->getName() == "get_if") {
          const auto* address = llvm::dyn_cast<clang::UnaryOperator>(test.variant);

          test.through_pointer = address == nullptr || address->getOpcode() != clang::UO_AddrOf;
          test.variant = test.through_pointer ? test.variant : clean(address->getSubExpr());
        }

        const auto type = test.through_pointer ? test.variant->getType()->getPointeeType() : test.variant->getType();
        const auto& chosen = arguments->get(0);
        if (chosen.getKind() == clang::TemplateArgument::Type) {
          test.alternative = chosen.getAsType();
        } else if (chosen.getKind() == clang::TemplateArgument::Integral) {
          const auto choices = alternatives(type);
          const auto index = chosen.getAsIntegral().getZExtValue();
          if (index < choices.size()) {
            test.alternative = choices[index];
          }
        }

        if (test.alternative.isNull()) {
          return std::nullopt;
        }

        return test;
      }

      // On a branch where every alternative the variant can hold cannot borrow, it holds nothing borrowed.
      void refine(const alternative_test& test, bool taken, state& branch) {
        const auto choices = alternatives(test.through_pointer ? test.variant->getType()->getPointeeType() : test.variant->getType());
        if (choices.empty()) {
          return;
        }

        const bool holds = taken == test.holds;

        for (const auto& choice : choices) {
          if (holds == sameType(choice, test.alternative) && containsViews(choice)) {
            return;
          }
        }

        const auto where = writeTargets(test.through_pointer ? value(test.variant, branch) : reference(test.variant, branch), {});
        if (!where.replaces) {
          return;
        }

        for (const auto& target : where.places) {
          replaceHeld(branch.values[target.variable], target.variable->getType(), target.fields, {});
        }
      }

      [[nodiscard]] state initialState() const {
        state initial;

        for (const auto* parameter : function_.parameters()) {
          const auto type = parameter->getType();
          if (containsViews(type.getNonReferenceType())) {
            initial.values[parameter].add({.kind = origin_kind::parameter, .variable = parameter});
          }

          if (type->isReferenceType()) {
            initial.references[parameter].add({.kind = origin_kind::parameter_storage, .storage = storage_kind::object, .variable = parameter});
          }
        }

        // A constructor's fields hold nothing on entry: its initializers give them their first values.
        if (const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&function_); method != nullptr && !llvm::isa<clang::CXXConstructorDecl>(method)) {
          for (const auto* field : namedFields(*method->getParent())) {
            if (containsViews(field->getType())) {
              const auto* region = fieldRegion(*field);

              initial.values[field].add({.kind = origin_kind::receiver_region, .storage = field->getType()->isReferenceType() ? storage_kind::object : storage_kind::inherited, .variable = field, .region = region});
            }
          }
        }

        for (const auto* variable : by_reference_) {
          if (containsViews(variable->getType().getNonReferenceType())) {
            initial.values[variable].add({.kind = origin_kind::captured_contents, .variable = variable});
          }

          if (variable->getType()->isReferenceType()) {
            initial.references[variable].add({.kind = origin_kind::captured_storage, .storage = storage_kind::object, .variable = variable});
          }
        }

        return initial;
      }

      [[nodiscard]] loans capturedStorage(const clang::ValueDecl& variable, const state& current) const {
        const auto* local = llvm::dyn_cast<clang::VarDecl>(&variable);

        return local != nullptr && local->getType()->isReferenceType() ? current.getReference(&variable) : localStorage(&variable);
      }

      // The variable an expression moves from, as in std::move(owner).
      [[nodiscard]] const clang::ValueDecl* movedFrom(const clang::Expr* expression) const {
        expression = clean(expression);
        if (const auto* temporary = llvm::dyn_cast_or_null<clang::MaterializeTemporaryExpr>(expression)) {
          return movedFrom(temporary->getSubExpr());
        }

        if (const auto* construction = llvm::dyn_cast_or_null<clang::CXXConstructExpr>(expression)) {
          const bool moves = construction->getConstructor()->isMoveConstructor() && construction->getNumArgs() != 0;

          return moves ? movedFrom(construction->getArg(0)) : nullptr;
        }

        const auto* call = llvm::dyn_cast_or_null<clang::CallExpr>(expression);
        const auto* callee = call == nullptr ? nullptr : call->getDirectCallee();
        if (standardFunction(callee, "move") && call->getNumArgs() == 1) {
          return place(call->getArg(0));
        }

        return nullptr;
      }

      void releaseOwnership(const clang::ValueDecl& owner, state& current) {
        for (auto* map : {&current.values, &current.references, &current.designated}) {
          for (auto& entry : *map) {
            for (auto& source : entry.second.values) {
              if (source.variable == &owner && source.storage >= storage_kind::data && source.invalidated == nullptr) {
                source = {.kind = origin_kind::static_storage, .storage = source.storage, .held = source.held};
              }
            }
          }
        }
      }

      // After a move, borrows of the source's allocation belong to the destination, at the given level below it.
      // A container keeps a moved element's allocation below its element slots, across its own reallocations.
      void transferOwnership(const clang::ValueDecl* from, llvm::ArrayRef<const clang::ValueDecl*> destinations, storage_kind level, state& current) {
        if (from == nullptr) {
          return;
        }

        loans owners;

        for (const auto* destination : destinations) {
          if (destination != from) {
            owners.merge(capturedStorage(*destination, current));
          }
        }

        if (owners.values.empty()) {
          return;
        }

        for (auto* map : {&current.values, &current.references, &current.designated}) {
          for (auto& entry : *map) {
            loans kept;
            bool moved = false;

            for (const auto& source : entry.second.values) {
              if (source.variable != from || source.storage < storage_kind::data || source.invalidated != nullptr) {
                kept.add(source);
                continue;
              }

              moved = true;
              for (auto owner : owners.values) {
                const auto slot = below(owner.storage, depth(level));

                appendMoved(owner.path, source.path, storage_kind::data, slot);
                owner.storage = below(slot, depth(source.storage) - depth(storage_kind::data));
                markBorrowSite(owner, source.borrow_site);
                kept.add(owner);
              }
            }

            if (moved) {
              entry.second = std::move(kept);
            }
          }
        }
      }

      // A swap exchanges two owners' allocations without moving the elements inside them.
      void exchangeOwnership(const clang::ValueDecl* left, const clang::ValueDecl* right, state& current) {
        if (left == nullptr || right == nullptr || left == right) {
          return;
        }

        const auto left_owner = capturedStorage(*left, current);
        const auto right_owner = capturedStorage(*right, current);

        for (auto* map : {&current.values, &current.references, &current.designated}) {
          for (auto& entry : *map) {
            loans exchanged;

            for (const auto& source : entry.second.values) {
              const bool data = source.storage >= storage_kind::data && source.invalidated == nullptr;
              const loans* owners = nullptr;

              if (data && source.variable == left) {
                owners = &right_owner;
              } else if (data && source.variable == right) {
                owners = &left_owner;
              }

              if (owners == nullptr) {
                exchanged.add(source);
                continue;
              }

              for (auto owner : owners->values) {
                appendMoved(owner.path, source.path, storage_kind::data, deepen(owner.storage));
                owner.storage = below(owner.storage, depth(source.storage));
                markBorrowSite(owner, source.borrow_site);
                exchanged.add(owner);
              }
            }

            entry.second = std::move(exchanged);
          }
        }
      }

      // A by-value parameter is the callee's own copy; writes through a reference reach the caller, and
      // writes through a pointer or iterator land in what it designates.
      static bool callerVisible(const clang::ValueDecl* variable) {
        const auto* parameter = llvm::dyn_cast<clang::ParmVarDecl>(variable);

        return parameter != nullptr && parameter->getType()->isReferenceType();
      }

      // A by-reference capture is the caller's own variable when the enclosing function calls the lambda.
      [[nodiscard]] bool visibleVariable(const clang::ValueDecl* variable) const {
        return by_reference_.contains(variable) || variable->getDeclContext() == &function_;
      }

      loans readPlace(const clang::ValueDecl* key, const state& current) const {
        const auto* variable = llvm::dyn_cast_or_null<clang::VarDecl>(key);
        if (variable == nullptr || !variable->getType()->isReferenceType()) {
          return current.get(key);
        }

        loans result;

        for (const auto& binding : current.getReference(key).values) {
          if (binding.variable == nullptr) {
            result.merge(current.get(key));
          } else if (standsForInput(binding)) {
            result.merge(designatedContents(binding, current));
          } else {
            result.merge(selected(current.get(binding.variable), inlineFields(binding.path)));
          }
        }

        return result;
      }

      // What the objects an input designates hold: a further part of that input, what they held on
      // entry, and what was written into them since. What a part not known to designate anything
      // designates stays merged with the input's own contents.
      static loans designatedContents(const origin& designation, const state& current) {
        const auto position = designatedPosition(designation);
        if (!position) {
          return selected(current.held(designation.variable), inlineFields(designation.path));
        }

        loans result;

        result.add({.kind = designation.kind, .select = *position, .variable = designation.variable, .region = designation.region});
        if (const auto found = current.designated.find(designation.variable); found != current.designated.end()) {
          result.merge(selected(found->second, *position));
        }

        return result;
      }

      // Variables a pointer can designate; an untracked pointee keeps the pointer's own place.
      llvm::SmallVector<const clang::ValueDecl*, 2> pointees(const clang::Expr* pointer, const state& current) {
        llvm::SmallVector<const clang::ValueDecl*, 2> result;

        for (const auto& source : value(pointer, current).values) {
          if (source.variable == nullptr) {
            return targets(pointer, current);
          }

          if (std::ranges::find(result, source.variable) == result.end()) {
            result.push_back(source.variable);
          }
        }

        return result.empty() ? targets(pointer, current) : result;
      }

      // Inside a lambda, a captured variable is the closure field that holds or refers to it.
      [[nodiscard]] const clang::FieldDecl* captured(const clang::ValueDecl* variable) const {
        const auto found = captures_.find(variable);

        return found == captures_.end() ? nullptr : found->second;
      }

      // Where an operation on an object lands: each place that can hold it.
      llvm::SmallVector<object_place, 2> invalidationTargets(const clang::Expr& object, const state& current) {
        llvm::SmallVector<object_place, 2> result;
        const auto designated = objectReference(object, current);

        // A pointer that borrows nothing, as a raw one, designates no place the checker follows, as a Rust
        // FFI `*mut T` does not: an operation through it lands in none.
        if (designated.values.empty() && throughPointer(object)) {
          return result;
        }

        for (const auto& source : designated.values) {
          if (source.variable == nullptr) {
            result.clear();
            break;
          }

          result.push_back({.variable = source.variable, .level = source.storage, .path = source.path, .designated = standsForInput(source), .select = source.select});
        }

        if (!result.empty()) {
          return result;
        }

        for (const auto* target : targets(&object, current)) {
          result.push_back({.variable = target});
        }

        return result;
      }

      // A write to an object lands in each variable that can hold it, at the fields that lead to it there.
      struct write_target {
        const clang::ValueDecl* variable = nullptr;
        field_path fields{};
        // Whether the write lands in what the variable, an input, designates.
        bool designated = false;
      };

      struct write_targets {
        llvm::SmallVector<write_target, 2> places;
        // The write replaces what the object held only when the object has one place, inline in its
        // variable, and every field on the way to it is known.
        bool replaces = false;
      };

      static bool exactPlace(const origin& source) {
        const bool place = source.kind == origin_kind::local || source.kind == origin_kind::static_storage || source.kind == origin_kind::receiver || source.kind == origin_kind::parameter_storage || source.kind == origin_kind::captured_storage;
        const bool known = std::ranges::none_of(source.path, [](const projection& step) {
          return step.field == nullptr;
        }) && source.path.size() < std::to_underlying(path_bound::steps);

        return place && known && source.storage == storage_kind::object;
      }

      // Without a place for the object, the write lands anywhere in the variables that can hold it.
      static write_targets writeTargets(const loans& places, llvm::ArrayRef<const clang::ValueDecl*> fallback) {
        write_targets result;
        bool exact = true;

        for (const auto& source : places.values) {
          if (source.variable == nullptr) {
            result.places.clear();
            break;
          }

          // An object an input designates lies outside the function, past a dereference of that input.
          if (const auto position = standsForInput(source) ? designatedPosition(source) : std::nullopt) {
            exact = false;
            write_target target{.variable = source.variable, .fields = *position, .designated = true};
            const auto same = [&](const write_target& other) {
              return other.variable == target.variable && other.fields == target.fields && other.designated;
            };
            if (std::ranges::none_of(result.places, same)) {
              result.places.push_back(std::move(target));
            }

            continue;
          }

          auto fields = exactPlace(source) || source.storage > storage_kind::object ? inlineFields(source.path) : field_path{};

          exact = exact && exactPlace(source) && fields.size() <= std::to_underlying(path_bound::held);
          fields.truncate(std::min<std::size_t>(fields.size(), std::to_underlying(path_bound::held)));
          write_target target{.variable = source.variable, .fields = std::move(fields)};
          const auto same = [&](const write_target& other) {
            return other.variable == target.variable && other.fields == target.fields && !other.designated;
          };
          if (std::ranges::none_of(result.places, same)) {
            result.places.push_back(std::move(target));
          }
        }

        if (result.places.empty()) {
          for (const auto* variable : fallback) {
            result.places.push_back({.variable = variable});
          }

          return result;
        }

        result.replaces = exact && result.places.size() == 1;
        return result;
      }

      // A type a template's parameters spell, as `T`, `const T &` or `Args &&...`: what it holds belongs to
      // the template argument, which carries its own borrows into whatever keeps it, as `T: 'a` does.
      [[nodiscard]] bool spelledByTemplate(clang::QualType type) const {
        for (unsigned steps = 0; steps < 16 && !type.isNull(); ++steps) {
          const auto* node = type.getTypePtr();
          if (llvm::isa<clang::SubstTemplateTypeParmType, clang::SubstTemplateTypeParmPackType>(node)) {
            return true;
          }

          if (const auto* reference = llvm::dyn_cast<clang::ReferenceType>(node)) {
            type = reference->getPointeeTypeAsWritten();
          } else if (const auto* pointer = llvm::dyn_cast<clang::PointerType>(node)) {
            type = pointer->getPointeeType();
          } else if (const auto next = type.getSingleStepDesugaredType(context_); next != type) {
            type = next;
          } else {
            return false;
          }
        }

        return false;
      }

      // A type a class template's own parameters spell, as `T` of `Vector<T>`: only such an argument can be
      // kept by an object of that class, as a Rust struct keeps a `T` only in a field of type `T`. A member
      // template's parameter, as a callback's type, names nothing the object holds.
      [[nodiscard]] bool spelledByClass(clang::QualType type, const clang::CXXRecordDecl& record) const {
        const auto* canonical = record.getCanonicalDecl();

        for (unsigned steps = 0; steps < 16 && !type.isNull(); ++steps) {
          const auto* node = type.getTypePtr();
          const clang::Decl* associated = nullptr;

          if (const auto* substitution = llvm::dyn_cast<clang::SubstTemplateTypeParmType>(node)) {
            associated = substitution->getAssociatedDecl();
          } else if (const auto* pack = llvm::dyn_cast<clang::SubstTemplateTypeParmPackType>(node)) {
            associated = pack->getAssociatedDecl();
          }

          if (associated != nullptr) {
            const auto* owner = llvm::dyn_cast<clang::CXXRecordDecl>(associated);

            return owner != nullptr && owner->getCanonicalDecl() == canonical;
          }

          if (const auto* reference = llvm::dyn_cast<clang::ReferenceType>(node)) {
            type = reference->getPointeeTypeAsWritten();
          } else if (const auto* pointer = llvm::dyn_cast<clang::PointerType>(node)) {
            type = pointer->getPointeeType();
          } else if (const auto next = type.getSingleStepDesugaredType(context_); next != type) {
            type = next;
          } else {
            return false;
          }
        }

        return false;
      }

      // A parameter of the class's own type shares its regions, as `Self` does.
      [[nodiscard]] static bool ownType(const clang::ParmVarDecl& parameter, const clang::FunctionDecl& function) {
        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&function);
        const auto* record = recordOf(parameter.getType().getNonReferenceType());

        return method != nullptr && record != nullptr && record->getCanonicalDecl() == method->getParent()->getCanonicalDecl();
      }

      // Callers know only the declaration, so a body keeps no borrow it does not declare: an input's
      // borrow stays where it lands only when the input and that place share a region, or in a new
      // object whose class declares none, which callers assume keeps every argument that lends. An
      // object never keeps a borrow of itself but in a field labeled `lt::self`.
      void checkRetention(const clang::ValueDecl& target, const loans& incoming, clang::SourceLocation where) {
        if (!reporting_ || where.isInvalid() || !declarationOnly()) {
          return;
        }

        // A shared type's implementation is audited, as a Rust type with interior mutability is unsafe code.
        if (const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&function_); method != nullptr && sharedRecord(*method->getParent())) {
          return;
        }

        const auto* field = llvm::dyn_cast<clang::FieldDecl>(&target);
        const auto* output = llvm::dyn_cast<clang::ParmVarDecl>(&target);
        if (field == nullptr && (output == nullptr || output->getDeclContext() != &function_)) {
          return;
        }

        // What a template argument receives, as a callback invoked with borrows, is part of its type.
        if (output != nullptr && spelledByTemplate(output->getType())) {
          return;
        }

        const auto* region = field != nullptr ? fieldRegion(*field) : parameterAnnotation(*output, context_).region;
        const auto* constructor = llvm::dyn_cast<clang::CXXConstructorDecl>(&function_);
        const bool elided = field != nullptr && constructor != nullptr && llvm::none_of(namedFields(*constructor->getParent()), [](const clang::FieldDecl* member) {
          return lifetimeField(*member);
        });

        for (const auto& source : incoming.values) {
          if (source.invalidated != nullptr || staticInput(source)) {
            continue;
          }

          if (source.kind == origin_kind::receiver) {
            // A sibling of a shared type tolerates every alias, as does a shared object a sibling
            // holds; their object only has to keep its address.
            const auto* sibling = llvm::dyn_cast_or_null<clang::FieldDecl>(source.variable);
            const auto* record = llvm::dyn_cast<clang::CXXMethodDecl>(&function_) != nullptr ? llvm::cast<clang::CXXMethodDecl>(function_).getParent() : nullptr;
            if (sibling != nullptr && (sharedType(sibling->getType()) || withinShared(source)) && record != nullptr) {
              if (relocatable(*record)) {
                report(issue::relocated_self, where, &source);
              }

              continue;
            }

            if (field == nullptr || !selfBorrowing(*field)) {
              report(issue::self_borrow, where, &source);
            }

            continue;
          }

          if (source.kind == origin_kind::receiver_region) {
            if (field == nullptr && source.variable != &target && (region == nullptr || !regionOutlives(source.region, region))) {
              report(issue::retention, where, &source);
            }

            continue;
          }

          if (!parameterOrigin(source) || source.variable == &target || elided) {
            continue;
          }

          const auto* parameter = llvm::dyn_cast<clang::ParmVarDecl>(source.variable);
          if (parameter == nullptr || parameter->getDeclContext() != &function_) {
            continue;
          }

          // What a template argument or a value of the same type holds is part of its type.
          const bool contents = source.kind == origin_kind::parameter;
          const bool same_type = output != nullptr && sameType(output->getType().getNonReferenceType(), parameter->getType().getNonReferenceType());
          const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&function_);
          const bool generic = field != nullptr && method != nullptr ? spelledByClass(parameter->getType(), *method->getParent()) : spelledByTemplate(parameter->getType());
          if (contents && (generic || ownType(*parameter, function_) || same_type || carriesRegion(parameter->getType(), region))) {
            continue;
          }

          const auto source_annotation = parameterAnnotation(*parameter, context_);
          const auto* source_region = (contents && source_annotation.inner_region != nullptr) ? source_annotation.inner_region : source_annotation.region;

          // A two-level reference field (`tbc::holds` or `tbc::view<Ref, outer, inner>`) may bind a
          // reference whose outer lifetime is the parameter itself while its held borrows match `region`.
          if (field != nullptr && fieldHoldsOnly(*field) && !contents && (source_region == region || source_annotation.inner_region == region || carriesRegion(parameter->getType(), region))) {
            continue;
          }

          // A `&Pane<'a>` lets its holder keep what the pane holds, never the pane.
          if (source_annotation.held && !contents) {
            report(issue::retention, where, &source);
            continue;
          }

          // A self field may carry what the object already keeps in a region of its own, as one that
          // reads bytes a sibling allocates there: the object lives within that region anyway.
          if (field != nullptr && selfBorrowing(*field) && source_region != nullptr && receiverHasRegion(function_, source_region)) {
            continue;
          }

          // Invariance through &mut: writing into a mutable output parameter requires source_region to
          // outlive target region (or match it).
          if (region == nullptr || !regionOutlives(source_region, region)) {
            report(issue::retention, where, &source);
          }
        }
      }

      // A C struct a system header declares, as a codec's stream or a header list entry: its pointers are
      // raw, like Rust's `*const T` in an FFI struct, and carry no lifetime.
      [[nodiscard]] bool foreignRecord(const clang::CXXRecordDecl& record) const {
        const auto& sources = context_.getSourceManager();

        return record.isCLike() && sources.isInSystemHeader(sources.getExpansionLoc(record.getLocation()));
      }

      [[nodiscard]] bool rawForeignRecord(clang::QualType type) const {
        const auto* record = type.isNull() || type->isReferenceType() || type->isPointerType() ? nullptr : type->getAsCXXRecordDecl();

        return record != nullptr && record->hasDefinition() && foreignRecord(*record);
      }

      // Storing in a pointer field of such a struct keeps no borrow.
      [[nodiscard]] bool rawForeignPointer(const field_path& fields) const {
        if (fields.empty() || fields.back().field == nullptr || !fields.back().field->getType()->isPointerType()) {
          return false;
        }

        const auto* record = llvm::dyn_cast<clang::CXXRecordDecl>(fields.back().field->getParent());

        return record != nullptr && foreignRecord(*record);
      }

      // A field labeled lt::self keeps borrows internal to its object, which are never the object's
      // own: once retention is checked, its borrows of the receiver are not tracked, so no call
      // through the object invalidates them, as a pinned self-reference is unchecked in Rust.
      [[nodiscard]] static loans withoutInternal(const clang::ValueDecl& target, loans incoming) {
        const auto* field = llvm::dyn_cast<clang::FieldDecl>(&target);
        if (field != nullptr && selfBorrowing(*field)) {
          llvm::erase_if(incoming.values, [](const origin& source) {
            return source.kind == origin_kind::receiver;
          });
        }

        return incoming;
      }

      void store(const write_targets& where, const loans& incoming, state& current) {
        for (const auto& target : where.places) {
          if (rawForeignPointer(target.fields)) {
            continue;
          }

          // A parameter passed by value is the callee's own copy: writing it, not what it designates,
          // keeps nothing for the caller.
          const bool local_copy = llvm::isa<clang::ParmVarDecl>(target.variable) && !target.designated && !target.variable->getType()->isReferenceType();
          if (!local_copy) {
            checkRetention(*target.variable, incoming, write_site_);
          }

          const auto kept = withoutInternal(*target.variable, incoming);

          if (target.designated) {
            current.designated[target.variable].merge(heldAt(kept, target.fields));
            continue;
          }

          auto& contents = current.values[target.variable];

          if (where.replaces) {
            replaceHeld(contents, target.variable->getType(), target.fields, kept);
          } else {
            contents.merge(heldAt(kept, target.fields));
          }

          current.written.insert(target.variable);
        }
      }

      llvm::SmallVector<const clang::ValueDecl*, 2> objectTargets(const clang::Expr& object, const state& current) {
        return throughPointer(object) ? pointees(&object, current) : targets(&object, current);
      }

      llvm::SmallVector<const clang::ValueDecl*, 2> targets(const clang::Expr* expression, const state& current) {
        if (const auto* pointer = dereferencedPointer(expression)) {
          return pointees(pointer, current);
        }

        llvm::SmallVector<const clang::ValueDecl*, 2> result;
        const auto* key = place(expression);
        if (key == nullptr) {
          return result;
        }

        if (const auto* field = captured(key)) {
          result.push_back(field);
          return result;
        }

        const auto* variable = llvm::dyn_cast<clang::VarDecl>(key);
        if (variable != nullptr && variable->getType()->isReferenceType()) {
          for (const auto& binding : current.getReference(key).values) {
            if (binding.variable != nullptr && std::ranges::find(result, binding.variable) == result.end()) {
              result.push_back(binding.variable);
            }
          }
        }

        if (result.empty()) {
          result.push_back(key);
        }

        return result;
      }

      loans localStorage(const clang::ValueDecl* variable) const {
        loans result;

        if (by_reference_.contains(variable)) {
          result.add({.kind = origin_kind::captured_storage, .storage = storage_kind::object, .variable = variable});
          return result;
        }

        if (const auto* local = llvm::dyn_cast_or_null<clang::VarDecl>(variable)) {
          if (local->hasLocalStorage()) {
            result.add({.kind = origin_kind::local, .storage = storage_kind::object, .variable = variable});
          } else {
            result.add({.kind = origin_kind::static_storage, .storage = storage_kind::object, .variable = variable});
          }
        } else if (llvm::isa_and_nonnull<clang::FieldDecl, clang::IndirectFieldDecl>(variable)) {
          result.add({.kind = origin_kind::receiver, .storage = storage_kind::object, .variable = variable});
        } else if (variable != nullptr) {
          // A function, or a template parameter object: storage that outlives every program object.
          result.add({.kind = origin_kind::static_storage, .storage = storage_kind::object, .variable = variable});
        }

        return result;
      }

      [[nodiscard]] loans anchorDefault(loans result, const clang::Expr& wrapper) const {
        for (auto& source : result.values) {
          if (source.kind == origin_kind::temporary) {
            source.full_expression = fullExpression(&wrapper);
          }
        }

        return result;
      }

      loans reference(const clang::Expr* expression, const state& current) {
        expression = clean(expression);
        if (expression == nullptr) {
          return {};
        }

        if (const auto* operand = defaultOperand(expression)) {
          return anchorDefault(reference(operand, current), *expression);
        }

        if (const auto* temporary = llvm::dyn_cast<clang::MaterializeTemporaryExpr>(expression)) {
          return temporaryStorage(*temporary);
        }

        if (llvm::isa<clang::CXXThisExpr>(expression)) {
          loans result;

          result.add({.kind = origin_kind::receiver, .storage = storage_kind::object});
          return result;
        }

        if (const auto* ref = llvm::dyn_cast<clang::DeclRefExpr>(expression)) {
          if (const auto* field = captured(ref->getDecl())) {
            return field->getType()->isReferenceType() ? current.get(field) : localStorage(field);
          }

          const auto* variable = llvm::dyn_cast<clang::VarDecl>(ref->getDecl());
          if (variable != nullptr && variable->getType()->isReferenceType()) {
            return current.getReference(variable);
          }

          return localStorage(ref->getDecl());
        }

        if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(expression)) {
          if (const auto* field = llvm::dyn_cast<clang::FieldDecl>(member->getMemberDecl())) {
            return field->getType()->isReferenceType() ? fieldContents(*member, *field, current) : fieldPlace(*member, *field, current);
          }

          if (const auto* pointer = dereferencedPointer(member)) {
            return value(pointer, current);
          }

          if (const auto* root = place(member)) {
            const auto* variable = llvm::dyn_cast<clang::VarDecl>(root);

            return variable != nullptr && variable->getType()->isReferenceType() ? current.getReference(root) : localStorage(root);
          }
        }

        if (const auto* pointer = dereferencedPointer(expression)) {
          return value(pointer, current);
        }

        if (const auto* operation = llvm::dyn_cast<clang::CXXOperatorCallExpr>(expression)) {
          if (operation->getOperator() == clang::OO_Subscript && operation->getNumArgs() != 0) {
            return storage(operation->getArg(0), current);
          }
        }

        // A member pointer selects one field of its object, which lies in that object's storage.
        if (const auto* operation = llvm::dyn_cast<clang::BinaryOperator>(expression); operation != nullptr && operation->isPtrMemOp()) {
          return operation->getOpcode() == clang::BO_PtrMemD ? reference(operation->getLHS(), current) : value(operation->getLHS(), current);
        }

        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(expression)) {
          const auto* callee = call->getDirectCallee();
          if (standardFunction(callee, "move") || standardFunction(callee, "forward")) {
            return reference(call->getArg(0), current);
          }

          return callResult(*call, current);
        }

        if (const auto* conditional = llvm::dyn_cast<clang::ConditionalOperator>(expression)) {
          auto result = reference(conditional->getTrueExpr(), current);

          result.merge(reference(conditional->getFalseExpr(), current));
          return result;
        }

        return storage(expression, current);
      }

      [[nodiscard]] loans temporaryStorage(const clang::MaterializeTemporaryExpr& temporary) const {
        if (const auto* extended = temporary.getExtendingDecl()) {
          // A temporary extended alongside a declaration, like an initializer list's array, is a separate object.
          if (!sameType(extended->getType(), temporary.getType())) {
            loans result;

            result.add({.kind = origin_kind::local, .storage = storage_kind::object, .variable = extended, .expression = &temporary});
            return result;
          }

          return localStorage(extended);
        }

        loans result;

        result.add({.kind = origin_kind::temporary, .storage = storage_kind::object, .expression = &temporary, .full_expression = fullExpression(&temporary)});
        return result;
      }

      // A field lies inside the object it is selected from, at that object's level. The receiver's fields
      // are variables of their own, and the members of a union share one place.
      static void project(origin& source, const clang::FieldDecl& field) {
        if (source.kind == origin_kind::receiver && source.variable == nullptr && source.storage <= storage_kind::object && !field.getParent()->isUnion()) {
          source.variable = &field;
          return;
        }

        if (source.variable != nullptr) {
          appendField(source.path, field, std::max(source.storage, storage_kind::object));
        }
      }

      // A receiver field's place, relative to the receiver object.
      static object_place receiverPlace(const object_place& target) {
        object_place result{.level = target.level};

        appendField(result.path, *llvm::cast<clang::FieldDecl>(target.variable), storage_kind::object);
        appendMoved(result.path, target.path, storage_kind::object, storage_kind::object);
        return result;
      }

      // The place a callee's place denotes inside an object an actual borrow designates. A field of the
      // caller's own receiver is a variable of its own.
      static std::optional<object_place> placeWithin(origin actual, const object_place& symbolic) {
        auto steps = symbolic.path;
        if (actual.variable == nullptr && !steps.empty() && depth(steps.front().level) == 0 && steps.front().field != nullptr) {
          project(actual, *steps.front().field);
          steps.erase(steps.begin());
        }

        if (actual.variable == nullptr) {
          return std::nullopt;
        }

        return rebased({.variable = actual.variable, .level = actual.storage, .path = actual.path, .designated = standsForInput(actual), .select = actual.select}, {.level = symbolic.level, .path = steps});
      }

      // Inside a lambda, `this` is the object the closure captured. A field of the closure is its own.
      static bool capturedReceiver(const clang::FunctionDecl& callee, const clang::ValueDecl* field) {
        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&callee);

        return method != nullptr && method->getParent()->isLambda() && (field == nullptr || llvm::cast<clang::FieldDecl>(field)->getParent() != method->getParent());
      }

      // What a receiver holds at one of a callee's fields. Inside a lambda, a field of the enclosing
      // class belongs to the object the closure captured.
      loans receiverField(const clang::FunctionDecl& callee, const clang::Expr& object, const clang::FieldDecl& field, const state& current) {
        if (capturedReceiver(callee, &field)) {
          return selected(referencedContents(capturedThis(callee, object, current), current), field);
        }

        if (llvm::isa<clang::CXXThisExpr>(clean(&object))) {
          return current.get(&field);
        }

        if (receiver_contents_ == nullptr) {
          return selected(receiverContents(object, current), field);
        }

        const auto key = std::make_pair(&object, &current);
        auto found = receiver_contents_->find(key);
        if (found == receiver_contents_->end()) {
          found = receiver_contents_->try_emplace(key, receiverContents(object, current)).first;
        }

        return selected(found->second, field);
      }

      // What a closure's captured `this` designates: the captured pointer's object, or the copy of `*this`
      // the closure holds.
      loans capturedThis(const clang::FunctionDecl& callee, const clang::Expr& object, const state& current) {
        llvm::DenseMap<const clang::ValueDecl*, clang::FieldDecl*> fields;
        clang::FieldDecl* this_field = nullptr;

        llvm::cast<clang::CXXMethodDecl>(callee).getParent()->getCaptureFields(fields, this_field);
        if (this_field == nullptr) {
          return {};
        }

        if (!this_field->getType()->isPointerType()) {
          auto result = objectReference(object, current);

          for (auto& source : result.values) {
            project(source, *this_field);
          }

          return result;
        }

        return selected(receiverContents(object, current), *this_field);
      }

      loans fieldPlace(const clang::MemberExpr& member, const clang::FieldDecl& field, const state& current) {
        const auto [base, arrow] = namedBase(member);
        if (llvm::isa<clang::CXXThisExpr>(base)) {
          return localStorage(&field);
        }

        auto result = arrow ? value(base, current) : reference(base, current);

        for (auto& source : result.values) {
          project(source, field);
        }

        return result;
      }

      // What a field holds is what its object holds at that field.
      loans fieldContents(const clang::MemberExpr& member, const clang::FieldDecl& field, const state& current) {
        const auto [base, arrow] = namedBase(member);
        if (llvm::isa<clang::CXXThisExpr>(base)) {
          return readPlace(&field, current);
        }

        return selected(arrow ? pointeeContents(member, base, true, current) : value(base, current), field);
      }

      // Each initializer of an aggregate's fields holds its contents at that field.
      loans aggregateContents(const clang::InitListExpr& list, const state& current) {
        const auto* initializer = list.isSyntacticForm() && list.getSemanticForm() != nullptr ? list.getSemanticForm() : &list;
        llvm::SmallVector<const clang::Expr*, 8> inits(initializer->inits().begin(), initializer->inits().end());

        return aggregateContents(initializer->getType(), inits, current);
      }

      // An aggregate initialized with parentheses, as C++20 allows: its fields are bound as braces bind
      // them, but a temporary a reference member binds is not extended, so it dies with the full
      // expression.
      loans aggregateContents(const clang::CXXParenListInitExpr& list, const state& current) {
        llvm::SmallVector<const clang::Expr*, 8> inits(list.getInitExprs().begin(), list.getInitExprs().end());

        return aggregateContents(list.getType(), inits, current);
      }

      loans aggregateContents(clang::QualType type, llvm::ArrayRef<const clang::Expr*> inits, const state& current) {
        const auto* record = recordOf(type);
        llvm::SmallVector<const clang::FieldDecl*, 8> fields;

        if (record != nullptr && !record->isUnion() && record->getNumBases() == 0) {
          for (const auto* field : record->fields()) {
            if (!field->isUnnamedBitField()) {
              fields.push_back(field);
            }
          }
        }

        const bool positioned = fields.size() == inits.size();
        loans result;

        for (unsigned index = 0; index < inits.size(); ++index) {
          // A reference member holds where its referent lies, as a constructor's initializer gives it.
          const bool binds = positioned && fields[index]->getType()->isReferenceType();
          auto contents = binds ? reference(inits[index], current) : value(inits[index], current);

          if (positioned && staticField(*fields[index])) {
            checkStatic(contents, inits[index]->getBeginLoc());
            continue;
          }

          if (positioned) {
            field_path at;

            appendField(at, *fields[index], storage_kind::object);
            contents = heldAt(contents, at);
          }

          result.merge(contents);
        }

        return positioned ? result : unplaced(result);
      }

      // What a static field receives must outlive every caller.
      void checkStatic(const loans& incoming, clang::SourceLocation where) {
        for (const auto& source : incoming.values) {
          if (source.kind != origin_kind::static_storage && source.kind != origin_kind::unknown && !staticInput(source)) {
            report(issue::contract, where, &source);
          }
        }
      }

      // A parameter labeled static, whose callers pass only what outlives every caller.
      [[nodiscard]] bool staticInput(const origin& source) const {
        // What a field labeled static holds outlives every caller, as what a static input is given does.
        if (const auto* field = llvm::dyn_cast_or_null<clang::FieldDecl>(source.variable); field != nullptr && (source.kind == origin_kind::receiver || source.kind == origin_kind::receiver_region) && staticField(*field)) {
          return true;
        }

        const auto* parameter = parameterOrigin(source) ? llvm::dyn_cast<clang::ParmVarDecl>(source.variable) : nullptr;
        const auto input = parameter == nullptr ? annotation{} : parameterAnnotation(*parameter, context_);

        return input.present && staticRegion(input.region);
      }

      // The storage an object owns lies one level below the object's place.
      static loans ownedBy(loans places) {
        for (auto& source : places.values) {
          source.storage = deepen(source.storage);
        }

        return places;
      }

      // What an expression lends of its own: an object lends the storage it owns, while a view or a
      // pointer lends what it designates.
      loans storage(const clang::Expr* expression, const state& current) {
        expression = clean(expression);
        if (expression == nullptr) {
          return {};
        }

        if (const auto* operand = defaultOperand(expression)) {
          return anchorDefault(storage(operand, current), *expression);
        }

        if (llvm::isa<clang::StringLiteral>(expression) || llvm::isa<clang::CXXNullPtrLiteralExpr>(expression)) {
          return {};
        }

        const bool designates = viewType(expression->getType()) || expression->getType()->isPointerType();

        if (const auto* temporary = llvm::dyn_cast<clang::MaterializeTemporaryExpr>(expression)) {
          return viewType(temporary->getType()) ? value(temporary->getSubExpr(), current) : ownedBy(temporaryStorage(*temporary));
        }

        if (const auto* ref = llvm::dyn_cast<clang::DeclRefExpr>(expression)) {
          if (const auto* field = captured(ref->getDecl())) {
            if (designates) {
              return current.get(field);
            }

            return ownedBy(field->getType()->isReferenceType() ? current.get(field) : localStorage(field));
          }

          const auto* variable = llvm::dyn_cast<clang::VarDecl>(ref->getDecl());
          if (variable != nullptr && (viewType(variable->getType()) || variable->getType().getNonReferenceType()->isPointerType())) {
            return readPlace(variable, current);
          }

          if (variable != nullptr && variable->getType()->isReferenceType()) {
            return ownedBy(current.getReference(variable));
          }

          return ownedBy(localStorage(ref->getDecl()));
        }

        if (const auto* operation = llvm::dyn_cast<clang::BinaryOperator>(expression); operation != nullptr && operation->isPtrMemOp()) {
          return designates ? value(expression, current) : ownedBy(reference(expression, current));
        }

        if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(expression)) {
          const auto* field = llvm::dyn_cast<clang::FieldDecl>(member->getMemberDecl());

          if (designates) {
            return value(member, current);
          }

          if (field != nullptr) {
            return ownedBy(reference(member, current));
          }

          if (const auto* pointer = dereferencedPointer(member)) {
            return ownedBy(value(pointer, current));
          }

          if (const auto* root = place(member)) {
            const auto* variable = llvm::dyn_cast<clang::VarDecl>(root);

            return ownedBy(variable != nullptr && variable->getType()->isReferenceType() ? current.getReference(root) : localStorage(root));
          }
        }

        if (const auto* pointer = dereferencedPointer(expression)) {
          return designates ? value(expression, current) : ownedBy(value(pointer, current));
        }

        if (llvm::isa<clang::CXXThisExpr>(expression)) {
          loans result;

          result.add({.kind = origin_kind::receiver, .storage = storage_kind::object});
          return result;
        }

        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(expression)) {
          const auto* callee = call->getDirectCallee();
          if (standardFunction(callee, "move") || standardFunction(callee, "forward")) {
            return storage(call->getArg(0), current);
          }

          // A pointer or view lends what it designates, even when a call returns a reference to it.
          if (designates) {
            return value(call, current);
          }

          return call->isGLValue() ? ownedBy(callResult(*call, current)) : callResult(*call, current);
        }

        return value(expression, current);
      }

      bool receiverHasRegion(const clang::FunctionDecl& callee, const clang::Type* region) const {
        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&callee);
        if (method == nullptr) {
          return false;
        }

        for (const auto* field : namedFields(*method->getParent())) {
          if (fieldRegion(*field) == region && containsViews(field->getType())) {
            return true;
          }
        }

        return false;
      }

      [[nodiscard]] const clang::Expr* receiver(const clang::CallExpr& call) const {
        if (const auto* member = llvm::dyn_cast<clang::CXXMemberCallExpr>(&call)) {
          return member->getImplicitObjectArgument();
        }

        if (const auto* operation = llvm::dyn_cast<clang::CXXOperatorCallExpr>(&call)) {
          const auto* method = llvm::dyn_cast_or_null<clang::CXXMethodDecl>(call.getDirectCallee());
          if (method != nullptr && operation->getNumArgs() != 0) {
            return operation->getArg(0);
          }
        }

        return nullptr;
      }

      [[nodiscard]] unsigned argumentOffset(const clang::CallExpr& call) const {
        return llvm::isa<clang::CXXOperatorCallExpr>(call) && llvm::isa_and_nonnull<clang::CXXMethodDecl>(call.getDirectCallee()) ? 1U : 0U;
      }

      // A labeled reference or pointer to a non-const object that can hold borrows, which a call fills.
      [[nodiscard]] bool outputParameter(const clang::ParmVarDecl& parameter) const {
        const auto type = parameter.getType();
        const auto object = type->isPointerType() ? type->getPointeeType() : type.getNonReferenceType();

        return parameterAnnotation(parameter, context_).present && (type->isReferenceType() || type->isPointerType()) && !object.isConstQualified() && containsViews(object) && !viewType(object) && !object->isPointerType();
      }

      function_entry* knownDeclaration(const clang::FunctionDecl* callee) {
        if (callee == nullptr) {
          return nullptr;
        }

        const auto found = cache_.functions.find(callee->getCanonicalDecl());
        if (found == cache_.functions.end()) {
          return nullptr;
        }

        found->second->dependents.insert(function_.getCanonicalDecl());
        return found->second.get();
      }

      [[nodiscard]] static bool transparent(const clang::FunctionDecl* callee) {
        return transparentCallee(callee);
      }

      // The summary of a call whose body its callers see. Every other call is known by its declaration
      // alone, as a Rust call is by its signature.
      function_entry* transparentFunction(const clang::CallExpr& call) {
        return transparent(call.getDirectCallee()) ? knownDeclaration(call.getDirectCallee()) : nullptr;
      }

      // A summary's borrow lies at its symbolic place inside the actual borrow that replaces its input,
      // and is held where the symbolic borrow was, at the actual borrow's own position below it.
      static void locate(origin& borrow, const origin& symbolic) {
        field_path position;

        for (const auto& step : symbolic.held) {
          appendStep(position, step, path_bound::held);
        }

        for (const auto& step : borrow.held) {
          appendStep(position, step, path_bound::held);
        }

        borrow.held = std::move(position);
        const auto* field = llvm::dyn_cast_or_null<clang::FieldDecl>(symbolic.variable);
        if (field != nullptr && symbolic.kind == origin_kind::receiver) {
          project(borrow, *field);
        }

        // A borrow of no variable, like an unknown result, is never invalidated by its place.
        if (borrow.variable == nullptr) {
          return;
        }

        appendMoved(borrow.path, symbolic.path, storage_kind::object, borrow.storage);
        borrow.storage = relocate(borrow.storage, symbolic.storage);
      }

      static bool parameterOrigin(const origin& source) {
        return source.kind == origin_kind::parameter || source.kind == origin_kind::parameter_storage;
      }

      // Substitutes one argument for a summary's symbolic parameter origin.
      loans argumentLoans(const origin& source, const clang::Expr& argument, const state& current) {
        return source.kind == origin_kind::parameter ? value(&argument, current) : reference(&argument, current);
      }

      // What a call reads of one input: what the input stands for, and what each leading part of it,
      // up to a dereference, designates. The parts of one input that a summary names share their
      // leading steps, so each is read once.
      struct input_reads {
        explicit input_reads(std::optional<loans> input)
            : actual(std::move(input)) {}

        std::optional<loans> actual;
        llvm::DenseMap<llvm::hash_code, llvm::SmallVector<std::pair<field_path, loans>, 1>> designated;
      };

      // The part of an actual input that a summary's borrow stands for, through the objects it designates.
      loans selectedAlong(loans actual, const field_path& select, const state& current) {
        field_path fields;

        for (const auto& step : select) {
          if (!step.dereference) {
            fields.push_back(step);
            continue;
          }

          actual = referencedContents(selected(actual, fields), current);
          fields.clear();
        }

        return selected(actual, fields);
      }

      loans selectedAlong(input_reads& reads, const loans& input, const field_path& select, const state& current) {
        const loans* actual = &input;
        field_path fields;

        for (std::size_t index = 0; index < select.size(); ++index) {
          if (!select[index].dereference) {
            fields.push_back(select[index]);
            continue;
          }

          const field_path prefix(select.begin(), select.begin() + static_cast<std::ptrdiff_t>(index) + 1);
          const auto key = pathHash(prefix);
          const auto matches = [&](const auto& entry) {
            return entry.first == prefix;
          };
          if (llvm::none_of(reads.designated[key], matches)) {
            auto designated = referencedContents(selected(*actual, fields), current);

            reads.designated[key].emplace_back(prefix, std::move(designated));
          }

          actual = &llvm::find_if(reads.designated[key], matches)->second;
          fields.clear();
        }

        return selected(*actual, fields);
      }

      static llvm::hash_code pathHash(const field_path& path) {
        auto hash = llvm::hash_value(path.size());

        for (const auto& step : path) {
          hash = llvm::hash_combine(hash, step.field, std::to_underlying(step.level), step.dereference);
        }

        return hash;
      }

      using field_writes = llvm::SmallVector<std::pair<const clang::FieldDecl*, loans>, 4>;

      // What one construction writes to each field of the new object, its bases' fields included, or
      // nothing when its constructor has no summary.
      std::optional<field_writes> constructedFields(const clang::CXXConstructExpr& construction, const state& current) {
        const auto* constructor = constructorOf(construction);
        const auto* known = transparent(constructor) ? knownDeclaration(constructor) : nullptr;
        if (known == nullptr) {
          return std::nullopt;
        }

        field_writes result;

        for (const auto& write : known->summary.writes) {
          const auto* field = llvm::dyn_cast<clang::FieldDecl>(write.first);
          if (field == nullptr) {
            continue;
          }

          loans written;

          for (const auto& source : write.second.values) {
            loans actual;

            if (parameterOrigin(source)) {
              const auto index = llvm::cast<clang::ParmVarDecl>(source.variable)->getFunctionScopeIndex();
              if (index < construction.getNumArgs()) {
                actual = argumentLoans(source, *construction.getArg(index), current);
              }
            } else if (source.kind == origin_kind::static_storage || source.kind == origin_kind::environment) {
              written.add(source);
              continue;
            } else if (source.kind == origin_kind::receiver) {
              // A borrow of the new object itself lives exactly as long as the object; its constructor
              // reports a type that could carry it away by a copy or a move.
              continue;
            } else {
              actual.add({.kind = origin_kind::unknown, .expression = &construction});
            }

            if (!source.select.empty()) {
              actual = selectedAlong(actual, source.select, current);
            }

            for (auto& borrow : actual.values) {
              locate(borrow, source);
            }

            written.merge(actual);
          }

          result.emplace_back(field, std::move(written));
        }

        return result;
      }

      loans constructionResult(const clang::CXXConstructExpr& construction, const state& current) {
        loans result;
        const auto fields = constructedFields(construction, current);
        if (!fields) {
          if (const auto* constructor = constructorOf(construction)) {
            if (auto built = inPlaceConstruction(*constructor, llvm::ArrayRef(construction.getArgs(), construction.getNumArgs()), current)) {
              return unplaced(*built);
            }
          }

          if (!declaredRetention(construction, current, result) && !elidedRetention(construction, current, result)) {
            result.add({.kind = origin_kind::unknown, .expression = &construction});
          }

          return result;
        }

        // What a constructor writes to one of its fields is held at that field of the new object.
        for (const auto& [field, written] : *fields) {
          field_path at;

          appendField(at, *field, storage_kind::object);
          result.merge(heldAt(written, at));
        }

        return result;
      }

      // A constructor without a visible body retains what its signature promises: every argument whose
      // parameter shares a region with a field of the class, as a mutating method does. Fails when no
      // field of the class carries a region, so that the signature promises nothing.
      bool declaredRetention(const clang::CXXConstructExpr& construction, const state& current, loans& retained) {
        const auto* constructor = constructorOf(construction);
        if (constructor == nullptr || llvm::none_of(namedFields(*constructor->getParent()), [](const auto* field) {
              return lifetimeField(*field);
            })) {
          return false;
        }

        for (unsigned index = 0; index < constructor->getNumParams() && index < construction.getNumArgs(); ++index) {
          const auto* parameter = constructor->getParamDecl(index);
          const auto mark = parameterAnnotation(*parameter, context_);
          const auto* region = mark.inner_region != nullptr ? mark.inner_region : mark.region;
          if (region != nullptr && receiverHasRegion(*constructor, region)) {
            retained.merge(retainedArgument(*constructor, *constructor->getParent(), *parameter, *construction.getArg(index), region, current));
          }
        }

        retained = unplaced(retained);
        return true;
      }

      // A project constructor whose body and fields state nothing may retain any argument that can
      // lend. A Rust struct always declares its lifetimes; without such a declaration, assuming every
      // one of them is sound and asks the caller only what the arguments already need.
      bool elidedRetention(const clang::CXXConstructExpr& construction, const state& current, loans& retained) {
        const auto* constructor = constructorOf(construction);
        const auto& sources = context_.getSourceManager();
        if (constructor == nullptr || sources.isInSystemHeader(sources.getExpansionLoc(constructor->getLocation()))) {
          return false;
        }

        for (unsigned index = 0; index < constructor->getNumParams() && index < construction.getNumArgs(); ++index) {
          if (lends(*constructor->getParamDecl(index))) {
            retained.merge(lent(*constructor, *constructor->getParamDecl(index), *construction.getArg(index), current));
            if (constructor->getParamDecl(index)->getType()->isReferenceType()) {
              retained.merge(reference(construction.getArg(index), current));
            }
          }
        }

        retained = unplaced(retained);
        return true;
      }

      // A base or delegated construction inside a constructor writes the fields of the object under
      // construction, which an unsummarized one leaves unknown.
      void initializeSubobject(const clang::CXXCtorInitializer& initializer, state& current) {
        const auto* construction = llvm::dyn_cast<clang::CXXConstructExpr>(clean(initializer.getInit()));
        const auto fields = construction != nullptr ? constructedFields(*construction, current) : std::nullopt;
        if (fields) {
          for (const auto& [field, written] : *fields) {
            current.values[field] = written;
            current.written.insert(field);
          }

          return;
        }

        const auto* record = initializer.isBaseInitializer() ? initializer.getBaseClass()->getAsCXXRecordDecl() : llvm::cast<clang::CXXMethodDecl>(function_).getParent();
        if (record == nullptr || !record->hasDefinition()) {
          return;
        }

        // The subobject keeps what its constructor's declaration lets it retain, in any field that can.
        loans retained;
        if (construction == nullptr || (!declaredRetention(*construction, current, retained) && !elidedRetention(*construction, current, retained))) {
          retained.add({.kind = origin_kind::unknown, .expression = initializer.getInit()});
        }

        llvm::SmallVector<const clang::FieldDecl*, 8> members;

        recordFields(*record->getDefinition(), members);
        for (const auto* field : members) {
          if (containsViews(field->getType())) {
            current.values[field] = retained;
            current.written.insert(field);
          }
        }
      }

      // What a summary's symbolic input stands for at a call, before the part a borrow selects. Nothing
      // for an argument the call does not pass.
      std::optional<loans> actualInputFor(const origin& source, const clang::CallExpr& call, const state& current) {
        loans actual;

        if (parameterOrigin(source)) {
          const auto index = llvm::cast<clang::ParmVarDecl>(source.variable)->getFunctionScopeIndex() + argumentOffset(call);
          if (index >= call.getNumArgs()) {
            return std::nullopt;
          }

          actual = argumentLoans(source, *call.getArg(index), current);
        } else if (source.kind == origin_kind::receiver_region) {
          if (const auto* object = receiver(call)) {
            actual = receiverField(*call.getDirectCallee(), *object, *llvm::cast<clang::FieldDecl>(source.variable), current);
          }
        } else if (source.kind == origin_kind::receiver) {
          if (const auto* object = receiver(call)) {
            actual = capturedReceiver(*call.getDirectCallee(), source.variable) ? capturedThis(*call.getDirectCallee(), *object, current) : objectReference(*object, current);
          }
        } else if (source.kind == origin_kind::captured_storage || source.kind == origin_kind::captured_contents) {
          const auto* object = receiver(call);

          if (visibleVariable(source.variable)) {
            actual = source.kind == origin_kind::captured_contents ? readPlace(source.variable, current) : capturedStorage(*source.variable, current);
          } else if (object != nullptr) {
            actual = receiverContents(*object, current);
          }
        } else {
          actual.add({.kind = origin_kind::unknown, .expression = &call});
        }

        return actual;
      }

      loans instantiate(const loans& symbolic, const clang::CallExpr& call, const state& current) {
        const receiver_reads reads(*this);
        // Each input is read once, and borrows of one part of one input share what that part stands for.
        llvm::SmallVector<std::tuple<origin_kind, const clang::ValueDecl*, input_reads>, 4> inputs;
        llvm::DenseMap<llvm::hash_code, llvm::SmallVector<std::pair<const origin*, std::optional<loans>>, 1>> resolved;
        llvm::SmallVector<origin, 8> incoming;

        for (const auto& source : symbolic.values) {
          // Static storage and the environment are the same places at every call.
          if (source.kind == origin_kind::static_storage || source.kind == origin_kind::environment || source.kind == origin_kind::unknown) {
            incoming.push_back(source);
            continue;
          }

          const auto key = llvm::hash_combine(std::to_underlying(source.kind), source.variable, pathHash(source.select));
          const auto same = [&](const auto& entry) {
            return entry.first->kind == source.kind && entry.first->variable == source.variable && entry.first->select == source.select;
          };
          if (llvm::none_of(resolved[key], same)) {
            auto input = llvm::find_if(inputs, [&](const auto& entry) {
              return std::get<0>(entry) == source.kind && std::get<1>(entry) == source.variable;
            });
            if (input == inputs.end()) {
              inputs.emplace_back(source.kind, source.variable, input_reads(actualInputFor(source, call, current)));
              input = std::prev(inputs.end());
            }

            auto& read = std::get<2>(*input);
            auto actual = read.actual && !source.select.empty() ? std::optional<loans>(selectedAlong(read, *read.actual, source.select, current)) : read.actual;

            resolved[key].emplace_back(&source, std::move(actual));
          }

          const auto& found = *llvm::find_if(resolved[key], same);
          if (!found.second) {
            continue;
          }

          for (auto borrow : found.second->values) {
            locate(borrow, source);
            if (source.invalidated != nullptr) {
              borrow.invalidated = source.invalidated;
            }

            incoming.push_back(std::move(borrow));
          }
        }

        loans result;

        result.merge(incoming);
        return result;
      }

      loans referencedContents(const loans& binding, const state& current) {
        // Borrows of one place, which differ only in where they are held, share what it holds.
        llvm::DenseMap<llvm::hash_code, llvm::SmallVector<std::pair<const origin*, field_path>, 1>> visited;
        const auto first = [&](const origin& source, field_path at) {
          auto& bucket = visited[llvm::hash_combine(std::to_underlying(source.kind), source.variable, pathHash(source.select), std::to_underlying(source.storage), pathHash(at))];
          const auto same = [&](const auto& entry) {
            return entry.first->kind == source.kind && entry.first->variable == source.variable && entry.first->select == source.select && entry.first->storage == source.storage && entry.second == at;
          };
          if (llvm::any_of(bucket, same)) {
            return false;
          }

          bucket.emplace_back(&source, std::move(at));
          return true;
        };

        // What each place holds is gathered first and merged once, so the result is not indexed again
        // for every place.
        llvm::SmallVector<origin, 8> incoming;
        const auto gather = [&](const loans& contents) {
          incoming.append(contents.values.begin(), contents.values.end());
        };

        for (const auto& source : binding.values) {
          // An extended temporary is identified by its expression; its variable only bounds its lifetime.
          const bool extended_temporary = source.kind == origin_kind::local && llvm::isa_and_nonnull<clang::MaterializeTemporaryExpr>(source.expression);

          if (source.kind == origin_kind::unknown) {
            incoming.push_back(source);
          } else if (standsForInput(source)) {
            if (first(source, source.path)) {
              gather(designatedContents(source, current));
            }
          } else if (source.variable != nullptr && !extended_temporary) {
            if (first(source, inlineFields(source.path))) {
              gather(selected(readPlace(source.variable, current), inlineFields(source.path)));
            }
          } else if (source.expression != nullptr) {
            gather(value(source.expression, current));
          } else if (source.kind == origin_kind::receiver) {
            if (const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&function_)) {
              for (const auto* field : namedFields(*method->getParent())) {
                gather(current.get(field));
              }
            }
          }
        }

        loans result;

        result.merge(incoming);
        return result;
      }

      // A project declaration without a contract follows Rust's lifetime elision: a result borrows from
      // the receiver, or from the only parameter that can lend, or, with neither, from nothing. Several
      // lending parameters leave the source unknown. The definition is checked against the same rule.
      [[nodiscard]] static bool hasReceiver(const clang::FunctionDecl& function) {
        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&function);

        return method != nullptr && method->isInstance();
      }

      [[nodiscard]] static bool lends(const clang::ParmVarDecl& parameter) {
        const auto type = parameter.getType();

        return type->isReferenceType() || type->isPointerType() || containsViews(type);
      }

      // The parameter an elided result borrows from, or null for none; false when several can lend.
      [[nodiscard]] static std::optional<const clang::ParmVarDecl*> elidedParameter(const clang::FunctionDecl& function) {
        const clang::ParmVarDecl* selected = nullptr;

        for (const auto* parameter : function.parameters()) {
          if (!lends(*parameter)) {
            continue;
          }

          if (selected != nullptr) {
            return std::nullopt;
          }

          selected = parameter;
        }

        return selected;
      }

      std::optional<loans> elidedResult(const clang::FunctionDecl& callee, const clang::CallExpr& call, const clang::Expr* object, const state& current) {
        const auto& sources = context_.getSourceManager();
        // An owner the project marks is read as the standard library's, whose results its model knows.
        if (sources.isInSystemHeader(sources.getExpansionLoc(callee.getLocation())) || ownerMember(callee)) {
          return std::nullopt;
        }

        if (hasReceiver(callee)) {
          return object != nullptr ? std::optional<loans>(receiverLent(callee, *object, current, &call)) : std::nullopt;
        }

        const auto parameter = elidedParameter(callee);
        if (!parameter) {
          return std::nullopt;
        }

        if (*parameter == nullptr) {
          return loans{};
        }

        const auto index = (*parameter)->getFunctionScopeIndex() + argumentOffset(call);
        if (index >= call.getNumArgs()) {
          return std::nullopt;
        }

        return lent(callee, **parameter, *call.getArg(index), current, &call);
      }

      // A reference a call returns designates some part of what it borrows, at fields its declaration
      // does not name: the same part for every borrow of one evaluation of `call`, its anchor.
      static loans somewhereInside(loans result, const clang::Expr* call = nullptr) {
        for (auto& source : result.values) {
          if (source.variable != nullptr) {
            appendStep(source.path, {.field = nullptr, .level = std::max(source.storage, storage_kind::object), .anchor = call});
          }
        }

        return result;
      }

      // What an argument lends through its parameter to a call's result. A returned reference designates
      // part of the object a reference binds, or of what a pointer designates. A value borrows what that
      // object owns, and, as Rust's implied bounds require, what it holds; what a view or a pointer
      // passed by value designates; or what an object passed by value holds, never the copy itself.
      loans lent(const clang::FunctionDecl& callee, const clang::ParmVarDecl& parameter, const clang::Expr& argument, const state& current, const clang::Expr* call = nullptr) {
        return lentThrough(parameter.getType(), parameterAnnotation(parameter, context_).held, callee.getReturnType()->isReferenceType(), argument, current, call);
      }

      // What an argument lends through a parameter of `type` to a result, a reference or not.
      loans lentThrough(clang::QualType type, bool held_only, bool returns_reference, const clang::Expr& argument, const state& current, const clang::Expr* call) {
        // A `&Pane<'a>` lends what the pane holds, never the pane.
        if (held_only) {
          const auto held = value(&argument, current);

          return returns_reference ? somewhereInside(held, call) : held;
        }

        if (returns_reference) {
          return somewhereInside(type->isReferenceType() ? reference(&argument, current) : value(&argument, current), call);
        }

        if (!type->isReferenceType()) {
          return value(&argument, current);
        }

        auto result = storage(&argument, current);

        if (containsViews(type.getNonReferenceType()) && !viewType(type.getNonReferenceType()) && !type.getNonReferenceType()->isPointerType()) {
          result.merge(value(&argument, current));
        }

        return result;
      }

      // What a receiver lends to a call's result: part of the object for a returned reference, otherwise
      // the storage it owns and, as Rust's implied bounds require, what it holds.
      loans receiverLent(const clang::FunctionDecl& callee, const clang::Expr& object, const state& current, const clang::Expr* call = nullptr) {
        if (callee.getReturnType()->isReferenceType()) {
          return somewhereInside(objectStorage(object, current), call);
        }

        auto result = objectStorage(object, current);

        if (!viewType(objectType(object)) && containsViews(objectType(object))) {
          result.merge(receiverContents(object, current));
        }

        return result;
      }

      // Whether callers know this function only by its declaration, which every call does but those to a
      // closure or to a member the compiler writes. An override of a library virtual takes its contract
      // from the library, whose callers are not checked.
      [[nodiscard]] bool declarationOnly() const {
        if (transparent(&function_) || constructs(function_)) {
          return false;
        }

        const auto& sources = context_.getSourceManager();
        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&function_);

        return method == nullptr || llvm::none_of(method->overridden_methods(), [&](const clang::CXXMethodDecl* base) {
          return sources.isInSystemHeader(sources.getExpansionLoc(base->getLocation()));
        });
      }

      // Whether a returned borrow comes from where the elided contract of an unannotated declaration says.
      [[nodiscard]] bool elidedAllows(const origin& source) const {
        if (source.kind == origin_kind::static_storage || source.kind == origin_kind::environment || source.kind == origin_kind::unknown) {
          return true;
        }

        if (source.kind == origin_kind::receiver || source.kind == origin_kind::receiver_region) {
          return hasReceiver(function_);
        }

        if (hasReceiver(function_) || !parameterOrigin(source)) {
          return false;
        }

        const auto parameter = elidedParameter(function_);

        // Several lending parameters leave callers with an unknown source, which they never trust.
        return !parameter || (*parameter != nullptr && source.variable == *parameter);
      }

      loans callResult(const clang::CallExpr& call, const state& current) {
        if (const auto cached = call_results_.find(&call); cached != call_results_.end()) {
          return cached->second;
        }

        const auto* callee = call.getDirectCallee();
        if (callee == nullptr) {
          if (auto typed = pointerResult(call, current)) {
            return std::move(*typed);
          }

          if (call.getType()->isPointerType() && call.getCallee()->getType()->isFunctionPointerType()) {
            return pointeeArguments(call, current);
          }

          loans result;

          if (containsViews(call.getType()) || call.isGLValue()) {
            result.add({.kind = origin_kind::unknown, .expression = &call});
          }

          return result;
        }

        if (!containsViews(call.getType()) && !callee->getReturnType()->isReferenceType()) {
          return {};
        }

        const auto* object = receiver(call);
        const auto name = callee->getNameAsString();
        if (name == "getenv" && context_.getSourceManager().isInSystemHeader(callee->getLocation())) {
          loans result;

          result.add({.kind = origin_kind::environment, .expression = &call});
          return result;
        }

        if (call.getType()->isPointerType() && foreignFunction(*callee)) {
          return pointeeArguments(call, current);
        }

        // `tbc::raw` makes a raw pointer, as Rust's `as *mut T` does: it carries no borrow.
        if (rawFunction(*callee)) {
          return {};
        }

        if (standardFunction(callee, "move") || standardFunction(callee, "forward")) {
          return call.getNumArgs() == 0 ? loans{} : reference(call.getArg(0), current);
        }

        // `std::ref` and `std::cref` wrap their argument itself, as `&argument` does, or copy a wrapper.
        if ((standardFunction(callee, "ref") || standardFunction(callee, "cref")) && call.getNumArgs() == 1) {
          return standardType(call.getArg(0)->getType(), "reference_wrapper") ? value(call.getArg(0), current) : reference(call.getArg(0), current);
        }

        if (object != nullptr && libraryRecord(objectType(*object)) && !standardType(objectType(*object), "function")) {
          if (const auto modeled = standardMember(call, *callee, *object, current)) {
            return unplaced(*modeled);
          }
        }

        if (standardType(call.getType(), "basic_string") && !callee->getReturnType()->isReferenceType()) {
          return {};
        }

        if (auto constructed = forwardedConstruction(*callee, call, current)) {
          return std::move(*constructed);
        }

        if (object == nullptr && libraryFunction(*callee) && !callee->getReturnType()->isReferenceType()) {
          return unplaced(standardArguments(call, 0, current));
        }

        // A pointer or a reference a shared type hands out, as an allocator's block or a cache's entry, is
        // storage the shared object keeps valid, unchecked like a `new` expression's — unless the shared
        // object is a movable value field of an enclosing record, which mutating that record may replace.
        if (object != nullptr && (call.getType()->isPointerType() || callee->getReturnType()->isReferenceType()) && sharedType(objectType(*object))) {
          const auto* member = llvm::dyn_cast<clang::MemberExpr>(clean(object));
          const auto* field = member == nullptr ? nullptr : llvm::dyn_cast<clang::FieldDecl>(member->getMemberDecl());
          const auto* shared_record = field != nullptr && !field->getType()->isReferenceType() && !field->getType()->isPointerType() ? recordOf(field->getType()) : nullptr;
          if (shared_record == nullptr || !sharedRecord(*shared_record) || isPinnedRecord(*shared_record)) {
            return {};
          }

          return objectStorage(*object, current);
        }

        const auto result_annotation = returnAnnotation(*callee, context_);
        // A static result's referent outlives every caller and borrows from none of the inputs.
        if (staticRegion(result_annotation.region)) {
          return {};
        }

        if (result_annotation.region == nullptr) {
          if (const auto* known = transparentFunction(call)) {
            return instantiate(known->summary.returned, call, current);
          }

          if (callee->getReturnType()->isReferenceType() && context_.getSourceManager().isInSystemHeader(callee->getLocation()) && (object == nullptr || !standardType(objectType(*object), "function"))) {
            auto result = referenceArguments(call, current);

            if (object != nullptr) {
              result.merge(objectReference(*object, current));
            }

            return result;
          }

          if (!result_annotation.present) {
            if (auto elided = elidedResult(*callee, call, object, current)) {
              return std::move(*elided);
            }

            loans result;

            result.add({.kind = origin_kind::unknown, .expression = &call});
            return result;
          }
        }

        const auto offset = argumentOffset(call);
        loans result;
        const clang::Type* selected_region = result_annotation.region;
        const clang::ParmVarDecl* elided = nullptr;
        bool ambiguous = false;

        for (unsigned index = 0; index < callee->getNumParams() && index + offset < call.getNumArgs(); ++index) {
          const auto* parameter = callee->getParamDecl(index);
          const auto annotation = parameterAnnotation(*parameter, context_);
          // An output parameter receives borrows; it also lends when the result names its region, as
          // `fn f<'a>(store: &'a mut Store) -> &'a Entry` lends the store.
          if (!annotation.present || (outputParameter(*parameter) && (selected_region == nullptr || annotation.region != selected_region))) {
            continue;
          }

          if (selected_region != nullptr) {
            if (annotation.region == selected_region) {
              result.merge(lent(*callee, *parameter, *call.getArg(index + offset), current, &call));
            }
          } else if (object == nullptr) {
            if (elided != nullptr && (annotation.region == nullptr || annotation.region != parameterAnnotation(*elided, context_).region)) {
              ambiguous = true;
            }

            elided = parameter;
            result.merge(lent(*callee, *parameter, *call.getArg(index + offset), current, &call));
          }
        }

        if (selected_region == nullptr && object != nullptr) {
          return receiverLent(*callee, *object, current, &call);
        }

        if (ambiguous) {
          report(issue::ambiguous, call.getExprLoc());
        }

        // A receiver field with the result's region is another input that can supply it.
        if (selected_region != nullptr && object != nullptr && receiverHasRegion(*callee, selected_region)) {
          auto contents = receiverContents(*object, current);

          // The receiver's one field in the region that refers to a shared object holds it, as for an
          // argument below.
          if (const auto* field = sharedRegionField(objectType(*object), selected_region, callee->getReturnType())) {
            for (auto& source : contents.values) {
              if (standsForInput(source) && source.select.empty()) {
                source.select.push_back({.field = field, .level = storage_kind::object});
              }
            }
          }

          if (!hasMatchingParameter(*callee, selected_region)) {
            return contents;
          }

          result.merge(contents);
        }

        // A region also comes from what the arguments of a type that carries it hold.
        if (selected_region != nullptr) {
          for (unsigned index = 0; index < callee->getNumParams() && index + offset < call.getNumArgs(); ++index) {
            const auto* parameter = callee->getParamDecl(index);
            if (parameterAnnotation(*parameter, context_).present || !carriesRegion(parameter->getType(), selected_region)) {
              continue;
            }

            const auto* argument = call.getArg(index + offset);
            auto contents = parameter->getType()->isPointerType() ? referencedContents(value(argument, current), current) : value(argument, current);

            // A shared object in the region is what the one field there that refers to one holds, as a
            // `&'a Memory` copied out of a `State<'a>` is that field's: the borrow keeps its type, so what
            // mutates other parts of the input leaves it.
            if (const auto* field = sharedRegionField(parameter->getType(), selected_region, callee->getReturnType())) {
              for (auto& source : contents.values) {
                if (standsForInput(source) && source.select.empty()) {
                  source.select.push_back({.field = field, .level = storage_kind::object});
                }
              }
            }

            result.merge(contents);
          }
        }

        if (result.values.empty() && ((selected_region != nullptr && !hasMatchingParameter(*callee, selected_region)) || (selected_region == nullptr && elided == nullptr))) {
          result.add({.kind = origin_kind::unknown, .expression = &call});
        }

        return result;
      }

      // A view lends its referent, an iterator its pointee, and an owner its storage or a copy of its contents.
      std::optional<loans> standardMember(const clang::CallExpr& call, const clang::FunctionDecl& callee, const clang::Expr& object, const state& current) {
        const auto type = objectType(object);
        const bool reference_result = callee.getReturnType()->isReferenceType();
        const auto* record = recordOf(type);
        if (record != nullptr && record->getDefinition() != nullptr && record->getDefinition()->isEmpty()) {
          return reference_result ? referenceArguments(call, current) : standardArguments(call, argumentOffset(call), current);
        }

        if (reference_result && sameType(callee.getReturnType(), type)) {
          return objectReference(object, current);
        }

        if (viewType(type)) {
          const bool copy = !reference_result && containsViews(call.getType()) && callee.getNameAsString() != "data" && !llvm::isa<clang::CXXConversionDecl>(callee);

          return copy ? receiverContents(object, current) : objectStorage(object, current);
        }

        if (iteratorRecord(type)) {
          return receiverContents(object, current);
        }

        // Releasing transfers ownership, which remains an explicit boundary: the standard library's
        // `release`, or Rust's `into_raw` on an owner the project marks.
        if (callee.getNameAsString() == "release" || callee.getNameAsString() == "intoRaw") {
          return std::nullopt;
        }

        const auto element = elementType(type);
        // A container returns its elements by value as copies, not as views of its storage.
        const bool element_copy = !reference_result && !element.isNull() && sameType(call.getType(), element);
        // An owner of views returns copies of them; an owner of plain data can only view its storage.
        const bool lends_storage = viewType(call.getType()) && (llvm::isa<clang::CXXConversionDecl>(callee) || !containsViews(type));

        // A smart pointer's object is one level below the place where the pointer itself lives.
        if (smartPointer(type) && (reference_result || pointsIntoStorage(call.getType()))) {
          return ownedBy(objectReference(object, current));
        }

        if (!element_copy && (reference_result || pointsIntoStorage(call.getType()) || lends_storage)) {
          // Outside the standard library, only a container is known to point into its own storage.
          if (!standardRecord(type) && element.isNull()) {
            return std::nullopt;
          }

          return objectStorage(object, current);
        }

        auto result = receiverContents(object, current);

        for (unsigned index = argumentOffset(call); index < call.getNumArgs(); ++index) {
          const auto argument = call.getArg(index)->getType();
          if (sameType(argument, call.getType()) || (!element.isNull() && sameType(argument, element))) {
            result.merge(copiedValue(call.getArg(index), current));
          }
        }

        return result;
      }

      // An opaque standard function's iterator or pointer comes from an argument of its type, a range
      // argument that yields it, or the address of an argument. Any other result copies its arguments.
      loans standardArguments(const clang::CallExpr& call, unsigned offset, const state& current) {
        loans result;

        if (!pointsIntoStorage(call.getType())) {
          for (unsigned index = offset; index < call.getNumArgs(); ++index) {
            result.merge(copiedValue(call.getArg(index), current));
          }

          return result;
        }

        bool matched = false;

        for (unsigned index = offset; index < call.getNumArgs(); ++index) {
          if (sameType(call.getArg(index)->getType(), call.getType())) {
            matched = true;
            result.merge(value(call.getArg(index), current));
          }
        }

        if (matched) {
          return result;
        }

        // A range that yields the result supplies it, so a value of its element type, like the one
        // std::ranges::find searches for, is not where the iterator points.
        bool ranged = false;

        for (unsigned index = offset; index < call.getNumArgs(); ++index) {
          ranged = ranged || yields(*call.getArg(index), call.getType());
        }

        for (unsigned index = offset; index < call.getNumArgs(); ++index) {
          const auto* argument = call.getArg(index);
          if (pointerLike(argument->getType())) {
            result.merge(value(argument, current));
          } else if (!ranged && call.getType()->isPointerType() && sameType(call.getType()->getPointeeType(), argument->getType())) {
            result.merge(reference(argument, current));
          } else if (yields(*argument, call.getType())) {
            result.merge(storage(argument, current));
          }
        }

        return result;
      }

      [[nodiscard]] static bool rawFunction(const clang::FunctionDecl& callee) {
        return isRawFunction(callee);
      }

      // A C library function: declared by the system, with no body to analyze.
      [[nodiscard]] bool foreignFunction(const clang::FunctionDecl& callee) const {
        const auto& sources = context_.getSourceManager();

        return !callee.hasBody() && !llvm::isa<clang::CXXMethodDecl>(callee) && sources.isInSystemHeader(sources.getExpansionLoc(callee.getLocation()));
      }

      // A pointer from a C function or a function pointer is, like a raw pointer from Rust's FFI, not
      // borrow-checked, unless it can point into an argument of its own pointee type, as strchr,
      // memchr or fgets do. Otherwise it names a resource of its own: a DIR, a mapping, a library row.
      // What a call through a function pointer returns, by the pointer's own signature, as Rust reads a
      // `fn(&'a T) -> &'a U`: a result labeled with a region borrows what the parameters of that region
      // lend; an unlabeled one borrows what its one lending parameter lends, or nothing when none lends.
      // Several lending parameters leave it unknown, as Rust asks for a lifetime.
      std::optional<loans> pointerResult(const clang::CallExpr& call, const state& current) {
        if (llvm::isa<clang::CXXMemberCallExpr>(call) || llvm::isa<clang::CXXOperatorCallExpr>(call)) {
          return std::nullopt;
        }

        auto type = call.getCallee()->IgnoreParenImpCasts()->getType();

        if (type->isPointerType()) {
          type = type->getPointeeType();
        } else if (type->isReferenceType()) {
          type = type.getNonReferenceType();
        }

        const auto* prototype = type->getAs<clang::FunctionProtoType>();
        if (prototype == nullptr) {
          return std::nullopt;
        }

        const auto returned = prototype->getReturnType();
        const auto result_annotation = viewAnnotation(returned, context_);
        if (staticRegion(result_annotation.region)) {
          return loans{};
        }

        const bool reference = returned->isReferenceType();
        const auto count = std::min<unsigned>(prototype->getNumParams(), call.getNumArgs());
        loans result;

        if (result_annotation.region != nullptr) {
          for (unsigned index = 0; index < count; ++index) {
            const auto parameter = prototype->getParamType(index);
            const auto annotation = viewAnnotation(parameter, context_);

            if (annotation.region == result_annotation.region) {
              result.merge(lentThrough(parameter, annotation.held, reference, *call.getArg(index), current, &call));
            }
          }

          return result;
        }

        if (result_annotation.present || (!containsViews(returned) && !reference && !returned->isPointerType())) {
          return std::nullopt;
        }

        std::optional<unsigned> lending;

        for (unsigned index = 0; index < count; ++index) {
          const auto parameter = prototype->getParamType(index);
          if (!parameter->isReferenceType() && !parameter->isPointerType() && !containsViews(parameter)) {
            continue;
          }

          if (lending) {
            return std::nullopt;
          }

          lending = index;
        }

        if (!lending) {
          return result;
        }

        const auto parameter = prototype->getParamType(*lending);

        return lentThrough(parameter, viewAnnotation(parameter, context_).held, reference, *call.getArg(*lending), current, &call);
      }

      loans pointeeArguments(const clang::CallExpr& call, const state& current) {
        loans result;
        const auto pointee = call.getType()->getPointeeType().getCanonicalType().getUnqualifiedType();

        for (unsigned index = argumentOffset(call); index < call.getNumArgs(); ++index) {
          // The argument as converted to its parameter, so memchr's const void * matches its void * result.
          const auto argument = call.getArg(index)->getType();
          if (argument->isPointerType() && argument->getPointeeType().getCanonicalType().getUnqualifiedType() == pointee) {
            result.merge(value(call.getArg(index), current));
          }
        }

        return result;
      }

      loans referenceArguments(const clang::CallExpr& call, const state& current) {
        loans result;
        const auto* callee = call.getDirectCallee();
        const auto offset = argumentOffset(call);

        for (unsigned index = 0; callee != nullptr && index < callee->getNumParams() && index + offset < call.getNumArgs(); ++index) {
          if (callee->getParamDecl(index)->getType()->isReferenceType()) {
            result.merge(reference(call.getArg(index + offset), current));
          }
        }

        return result;
      }

      // A container copies the elements of an initializer list rather than borrowing its backing array.
      loans copiedValue(const clang::Expr* argument, const state& current) {
        if (const auto* list = llvm::dyn_cast_or_null<clang::CXXStdInitializerListExpr>(clean(argument))) {
          return value(list->getSubExpr(), current);
        }

        if (const auto* temporary = llvm::dyn_cast_or_null<clang::MaterializeTemporaryExpr>(clean(argument))) {
          return copiedValue(temporary->getSubExpr(), current);
        }

        // An owner adopting a new-expression holds the new object's contents.
        if (const auto* allocation = llvm::dyn_cast_or_null<clang::CXXNewExpr>(clean(argument))) {
          return allocation->getInitializer() == nullptr ? loans{} : copiedValue(allocation->getInitializer(), current);
        }

        return value(argument, current);
      }

      // Reading through a pointer needs a live pointee and yields the pointee's contents.
      loans pointeeContents(const clang::Expr& use, const clang::Expr* pointer, bool borrowed, const state& current) {
        const auto pointee = value(pointer, current);

        checkUse(pointee, use);
        return borrowed ? referencedContents(pointee, current) : loans{};
      }

      loans objectReference(const clang::Expr& object, const state& current) {
        return throughPointer(object) ? value(&object, current) : reference(&object, current);
      }

      loans objectStorage(const clang::Expr& object, const state& current) {
        if (!throughPointer(object)) {
          return storage(&object, current);
        }

        if (viewType(objectType(object))) {
          return receiverContents(object, current);
        }

        return ownedBy(value(&object, current));
      }

      loans receiverContents(const clang::Expr& object, const state& current) {
        if (throughPointer(object)) {
          return containsViews(objectType(object)) ? referencedContents(value(&object, current), current) : loans{};
        }

        if (!llvm::isa<clang::CXXThisExpr>(clean(&object))) {
          return value(&object, current);
        }

        loans result;

        if (const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&function_)) {
          for (const auto* field : namedFields(*method->getParent())) {
            result.merge(current.get(field));
          }
        }

        return result;
      }

      // Whether a parameter's object has a field in a region, which is then a region of its type, as the
      // lifetime parameter of a Rust `Record<'a>` is.
      [[nodiscard]] bool carriesRegion(clang::QualType type, const clang::Type* region) const {
        type = type.getNonReferenceType();
        if (type->isPointerType()) {
          type = type->getPointeeType();
        }

        const auto* record = recordOf(type);
        if (region == nullptr || record == nullptr || !record->hasDefinition()) {
          return false;
        }

        llvm::SmallVector<const clang::FieldDecl*, 8> fields;

        recordFields(*record->getDefinition(), fields);
        return llvm::any_of(fields, [&](const clang::FieldDecl* field) {
          return fieldRegion(*field) == region;
        });
      }

      // The one field of a type in a region that refers to an object of a shared type a result designates,
      // or null where none or several do.
      [[nodiscard]] const clang::FieldDecl* sharedRegionField(clang::QualType type, const clang::Type* region, clang::QualType result) const {
        type = type.getNonReferenceType();
        if (type->isPointerType()) {
          type = type->getPointeeType();
        }

        const auto* record = recordOf(type);
        if (region == nullptr || record == nullptr || !record->hasDefinition() || (!result->isReferenceType() && !result->isPointerType()) || !sharedType(result)) {
          return nullptr;
        }

        const auto designated = designatedType(result);
        llvm::SmallVector<const clang::FieldDecl*, 8> fields;
        const clang::FieldDecl* found = nullptr;

        recordFields(*record->getDefinition(), fields);
        for (const auto* field : fields) {
          const auto field_type = field->getType();
          if (viewAnnotation(field_type, context_).region != region || (!field_type->isReferenceType() && !field_type->isPointerType()) || !sharedType(field_type) || !compatible(designatedType(field_type), designated)) {
            continue;
          }

          if (found != nullptr) {
            return nullptr;
          }

          found = field;
        }

        return found;
      }

      // Whether an object of a type keeps no input but a shared one, as a string keeps its allocator and
      // copies the text it is given. A body stores an input's borrow only in a labeled field or in what a
      // type argument holds, so a record that labels its fields, all of them shared, and whose type
      // arguments hold no borrows but shared ones, keeps nothing else, as a Rust type without a lifetime
      // parameter cannot.
      [[nodiscard]] bool keepsOnlySharedInputs(clang::QualType type) const {
        const auto* record = recordOf(type);
        if (record == nullptr || libraryRecord(type) || record->getDefinition() == nullptr) {
          return false;
        }

        if (const auto* specialization = llvm::dyn_cast<clang::ClassTemplateSpecializationDecl>(record)) {
          for (const auto& argument : specialization->getTemplateArgs().asArray()) {
            if (argument.getKind() == clang::TemplateArgument::Pack || (argument.getKind() == clang::TemplateArgument::Type && containsViews(argument.getAsType()) && !sharedType(argument.getAsType()))) {
              return false;
            }
          }
        }

        llvm::SmallVector<const clang::FieldDecl*, 8> fields;
        bool labeled = false;

        recordFields(*record->getDefinition(), fields);
        for (const auto* field : fields) {
          if (!viewAnnotation(field->getType(), context_).present) {
            continue;
          }

          if (!sharedType(field->getType())) {
            return false;
          }

          labeled = true;
        }

        return labeled;
      }

      // Whether a record keeps references in a region: a field there that is a reference, a pointer or a
      // view. Its other fields in the region hold copies of what they are given.
      [[nodiscard]] bool keepsReferences(const clang::CXXRecordDecl& record, const clang::Type* region) const {
        llvm::SmallVector<const clang::FieldDecl*, 8> fields;

        if (const auto* definition = record.getDefinition()) {
          recordFields(*definition, fields);
        }

        return llvm::any_of(fields, [&](const clang::FieldDecl* field) {
          const auto type = field->getType();

          return fieldRegion(*field) == region && !fieldHoldsOnly(*field) && (type->isReferenceType() || type->isPointerType() || viewType(type.getNonReferenceType()));
        });
      }

      // What an object keeps of an argument for a region it shares with the parameter: the argument
      // itself where the region keeps references, or a copy of what it holds.
      loans retainedArgument(const clang::FunctionDecl& callee, const clang::CXXRecordDecl& record, const clang::ParmVarDecl& parameter, const clang::Expr& argument, const clang::Type* region, const state& current) {
        // An object keeps a shared type, such as an allocator, by reference, inside whatever uses it.
        if (!keepsReferences(record, region) && !viewType(parameter.getType().getNonReferenceType()) && !parameter.getType()->isPointerType() && !sharedType(parameter.getType())) {
          return copiedValue(&argument, current);
        }

        auto result = lent(callee, parameter, argument, current);

        if (parameter.getType()->isReferenceType() && !parameterAnnotation(parameter, context_).held) {
          result.merge(reference(&argument, current));
        }

        return result;
      }

      // Whether a parameter can supply a result in the region, an output parameter included.
      bool hasMatchingParameter(const clang::FunctionDecl& callee, const clang::Type* region) const {
        for (const auto* parameter : callee.parameters()) {
          const auto annotation = parameterAnnotation(*parameter, context_);
          if (annotation.present && annotation.region == region) {
            return true;
          }
        }

        return false;
      }

      loans value(const clang::Expr* expression, const state& current) {
        // A C struct a system header declares holds raw pointers, as Rust's FFI structs do.
        if (expression != nullptr && rawForeignRecord(expression->getType())) {
          return {};
        }

        if (expression != nullptr && expression->getType()->isPointerType()) {
          const auto* unwrapped = clean(expression);
          if (unwrapped != nullptr && unwrapped->getType()->isArrayType()) {
            return storage(unwrapped, current);
          }
        }

        expression = clean(expression);
        if (expression == nullptr || expression->getType().isNull()) {
          return {};
        }

        if (const auto* operand = defaultOperand(expression)) {
          return anchorDefault(value(operand, current), *expression);
        }

        if (const auto* temporary = llvm::dyn_cast<clang::MaterializeTemporaryExpr>(expression)) {
          return value(temporary->getSubExpr(), current);
        }

        // A C array member copied element by element, as an implicit copy constructor copies it, holds
        // what the array it copies holds.
        if (const auto* loop = llvm::dyn_cast<clang::ArrayInitLoopExpr>(expression); loop != nullptr && loop->getCommonExpr()->getSourceExpr() != nullptr) {
          return value(loop->getCommonExpr()->getSourceExpr(), current);
        }

        if (llvm::isa<clang::ImplicitValueInitExpr>(expression) || llvm::isa<clang::CXXScalarValueInitExpr>(expression)) {
          return {};
        }

        if (const auto* ref = llvm::dyn_cast<clang::DeclRefExpr>(expression)) {
          if (const auto* field = captured(ref->getDecl())) {
            return containsViews(expression->getType()) ? current.get(field) : loans{};
          }

          if (const auto* variable = llvm::dyn_cast<clang::VarDecl>(ref->getDecl())) {
            if (variable->getType()->isReferenceType()) {
              checkUse(current.getReference(variable), *expression);
            }
          }

          return containsViews(expression->getType()) ? readPlace(ref->getDecl(), current) : loans{};
        }

        // Which field a member pointer selects is not known, so its object's contents stand in for it.
        if (const auto* operation = llvm::dyn_cast<clang::BinaryOperator>(expression); operation != nullptr && operation->isPtrMemOp()) {
          if (!containsViews(operation->getType())) {
            return {};
          }

          return operation->getOpcode() == clang::BO_PtrMemD ? value(operation->getLHS(), current) : pointeeContents(*operation, operation->getLHS(), true, current);
        }

        if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(expression)) {
          const auto* field = llvm::dyn_cast<clang::FieldDecl>(member->getMemberDecl());
          const bool borrowed = containsViews(member->getType()) || (field != nullptr && field->getType()->isReferenceType());

          // A reference field holds where its referent lies; reading it needs a live referent and yields
          // what the referent holds.
          if (field != nullptr && field->getType()->isReferenceType()) {
            const auto binding = fieldContents(*member, *field, current);

            checkUse(binding, *member);
            return containsViews(member->getType()) ? referencedContents(binding, current) : loans{};
          }

          if (field != nullptr && borrowed) {
            return fieldContents(*member, *field, current);
          }

          if (const auto* pointer = dereferencedPointer(member)) {
            return pointeeContents(*member, pointer, borrowed, current);
          }

          if (!borrowed) {
            return {};
          }

          if (const auto* root = place(member)) {
            checkUse(current.getReference(root), *member);
            return readPlace(root, current);
          }

          return value(member->getBase(), current);
        }

        if (const auto* construction = llvm::dyn_cast<clang::CXXConstructExpr>(expression)) {
          if (standardType(construction->getType(), "basic_string")) {
            return {};
          }

          loans result;

          if (viewType(construction->getType()) && construction->getNumArgs() != 0) {
            // A reference_wrapper designates its argument itself, as `&argument` does.
            if (standardType(construction->getType(), "reference_wrapper") && !construction->getConstructor()->isCopyOrMoveConstructor()) {
              return reference(construction->getArg(0), current);
            }

            return storage(construction->getArg(0), current);
          }

          if (containsViews(construction->getType())) {
            if (!libraryRecord(construction->getType()) && !construction->getConstructor()->isCopyOrMoveConstructor() && !construction->getConstructor()->isDefaulted()) {
              return constructionResult(*construction, current);
            }

            const bool converting = standardRecord(construction->getType()) && !construction->getConstructor()->isCopyOrMoveConstructor();
            const auto element = elementType(construction->getType());

            for (unsigned index = 0; index < construction->getNumArgs(); ++index) {
              const auto* argument = construction->getArg(index);
              // A container built from an iterator range copies the elements the iterators designate; a
              // view element made from an owner views that owner's storage.
              if (!element.isNull() && pointerLike(argument->getType()) && !sameType(element, argument->getType())) {
                const auto designated = designatedType(argument->getType());
                if (viewType(element) && !designated.isNull() && !viewType(designated) && !designated->isPointerType()) {
                  result.merge(ownedBy(value(argument, current)));
                }

                result.merge(referencedContents(value(argument, current), current));
              } else {
                result.merge(copiedValue(argument, current));
              }

              if (converting && viewsInto(*construction, index)) {
                result.merge(storage(construction->getArg(index), current));
              }
            }
          }

          // A library object keeps what it takes in its own layout.
          return libraryRecord(construction->getType()) ? unplaced(result) : result;
        }

        if (const auto* call = llvm::dyn_cast<clang::CallExpr>(expression)) {
          const auto* callee = call->getDirectCallee();
          auto result = callResult(*call, current);

          if (callee != nullptr && callee->getReturnType()->isReferenceType()) {
            checkUse(result, *call);
            return containsViews(call->getType()) ? referencedContents(result, current) : loans{};
          }

          return result;
        }

        if (const auto* list = llvm::dyn_cast<clang::CXXStdInitializerListExpr>(expression)) {
          auto result = storage(list->getSubExpr(), current);

          result.merge(value(list->getSubExpr(), current));
          return result;
        }

        // A closure holds copies of its by-value captures and borrows its by-reference captures.
        if (const auto* lambda = llvm::dyn_cast<clang::LambdaExpr>(expression)) {
          llvm::DenseMap<const clang::ValueDecl*, clang::FieldDecl*> fields;
          clang::FieldDecl* this_field = nullptr;

          lambda->getLambdaClass()->getCaptureFields(fields, this_field);
          loans result;

          for (const auto [capture, initializer] : llvm::zip(lambda->captures(), lambda->capture_inits())) {
            if (initializer == nullptr) {
              continue;
            }

            loans captured_contents;

            if (capture.getCaptureKind() == clang::LCK_ByRef) {
              captured_contents.merge(reference(initializer, current));
            }

            captured_contents.merge(copiedValue(initializer, current));
            const auto* field = capture.capturesThis() ? this_field : fields.lookup(capture.capturesVariable() ? capture.getCapturedVar() : nullptr);
            field_path at;

            if (field != nullptr) {
              appendField(at, *field, storage_kind::object);
            }

            result.merge(field == nullptr ? unplaced(captured_contents) : heldAt(captured_contents, at));
          }

          return result;
        }

        if (const auto* initializer = llvm::dyn_cast<clang::InitListExpr>(expression)) {
          return aggregateContents(*initializer, current);
        }

        if (const auto* initializer = llvm::dyn_cast<clang::CXXParenListInitExpr>(expression)) {
          return aggregateContents(*initializer, current);
        }

        if (const auto* conditional = llvm::dyn_cast<clang::ConditionalOperator>(expression)) {
          auto result = value(conditional->getTrueExpr(), current);

          result.merge(value(conditional->getFalseExpr(), current));
          return result;
        }

        if (const auto* operation = llvm::dyn_cast<clang::BinaryOperator>(expression)) {
          if (operation->isAssignmentOp() || operation->getOpcode() == clang::BO_Comma) {
            return value(operation->getRHS(), current);
          }

          if (expression->getType()->isPointerType()) {
            auto result = value(operation->getLHS(), current);

            result.merge(value(operation->getRHS(), current));
            return result;
          }
        }

        if (const auto* pointer = dereferencedPointer(expression)) {
          return pointeeContents(*expression, pointer, containsViews(expression->getType()), current);
        }

        if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(expression)) {
          return unary->getOpcode() == clang::UO_AddrOf ? reference(unary->getSubExpr(), current) : value(unary->getSubExpr(), current);
        }

        if (const auto* cast = llvm::dyn_cast<clang::ExplicitCastExpr>(expression)) {
          return value(cast->getSubExpr(), current);
        }

        if (llvm::isa<clang::CXXThisExpr>(expression)) {
          return reference(expression, current);
        }

        // A new expression's pointer owns a fresh object no variable holds, like a released owner's:
        // unchecked, as a raw owning pointer is in Rust. A selector names static storage, and an
        // Objective-C message is foreign code whose results are unchecked like a C function's.
        if (llvm::isa<clang::CXXNewExpr, clang::ObjCSelectorExpr, clang::ObjCMessageExpr>(expression)) {
          return {};
        }

        // An Objective-C property access stands for the call or expression it is written as.
        if (const auto* pseudo = llvm::dyn_cast<clang::PseudoObjectExpr>(expression); pseudo != nullptr && pseudo->getResultExpr() != nullptr) {
          return value(pseudo->getResultExpr(), current);
        }

        loans result;

        if (containsViews(expression->getType())) {
          result.add({.kind = origin_kind::unknown, .expression = expression});
        }

        return result;
      }

      // Reading or writing through a pointer needs a live pointee wherever the access appears, not
      // only where a borrow flows on: a condition or an arithmetic read can dangle too. The CFG lists
      // only block-level expressions, so each full expression is searched once, from its root.
      void checkPointerAccesses(const clang::Stmt& node, const state& current) {
        if (llvm::isa<clang::Expr>(node)) {
          const auto parents = context_.getParents(clang::DynTypedNode::create(node));
          const auto* parent = parents.empty() ? nullptr : parents[0].get<clang::Stmt>();
          if (parent == nullptr || llvm::isa<clang::Expr>(parent) || llvm::isa<clang::DeclStmt>(parent) || llvm::isa<clang::ReturnStmt>(parent)) {
            return;
          }
        }

        llvm::SmallVector<const clang::Stmt*, 16> pending{&node};

        while (!pending.empty()) {
          const auto* next = pending.pop_back_val();
          if (next == nullptr || llvm::isa<clang::LambdaExpr>(next)) {
            continue;
          }

          if (const auto* access = llvm::dyn_cast<clang::Expr>(next)) {
            if (const auto* pointer = dereferencedPointer(access); pointer != nullptr && pointer->getType()->isPointerType()) {
              checkUse(value(pointer, current), *access);
            }

            // Reading through a reference variable, as `first + 1` does, reads its referent.
            if (const auto* read = llvm::dyn_cast<clang::ImplicitCastExpr>(access); read != nullptr && read->getCastKind() == clang::CK_LValueToRValue) {
              const auto* name = llvm::dyn_cast<clang::DeclRefExpr>(read->getSubExpr()->IgnoreParens());
              const auto* variable = name == nullptr ? nullptr : llvm::dyn_cast<clang::VarDecl>(name->getDecl());
              if (variable != nullptr && variable->getType()->isReferenceType()) {
                checkUse(value(name, current), *access);
              }
            }
          }

          for (const auto* child : next->children()) {
            pending.push_back(child);
          }
        }
      }

      // The outermost expression, or declaration, that a statement is evaluated as part of.
      [[nodiscard]] const clang::Stmt* expressionRoot(const clang::Stmt& statement) const {
        auto node = clang::DynTypedNode::create(statement);
        const clang::Stmt* last = &statement;

        while (true) {
          const auto parents = context_.getParents(node);
          if (parents.empty()) {
            return last;
          }

          const auto& parent = parents[0];
          if (const auto* parent_statement = parent.get<clang::Stmt>()) {
            if (!llvm::isa<clang::Expr>(parent_statement) && !llvm::isa<clang::DeclStmt>(parent_statement)) {
              return last;
            }

            last = parent_statement;
          } else if (parent.get<clang::VarDecl>() == nullptr) {
            return last;
          }

          node = parent;
        }
      }

      // Whether an expression is part of a statement: the statement itself or one of its subexpressions.
      [[nodiscard]] bool partOf(const clang::Stmt& node, const clang::Stmt* statement) const {
        clang::DynTypedNode next = clang::DynTypedNode::create(node);

        while (true) {
          if (next.get<clang::Stmt>() == statement) {
            return true;
          }

          const auto parents = context_.getParents(next);
          if (parents.empty()) {
            return false;
          }

          next = parents[0];
        }
      }

      void checkUse(const loans& borrow, const clang::Stmt& use) {
        for (const auto& source : borrow.values) {
          // What a caller passed in is used here, so a call to this function uses that part of it. Handing
          // on where a parameter lies lets the receiver read all of it.
          if (source.variable != nullptr && (parameterOrigin(source) || source.kind == origin_kind::receiver_region)) {
            addUse(summary_.uses, {.kind = source.kind, .select = source.select, .variable = source.variable});
          }

          if (source.invalidated != nullptr) {
            if (llvm::is_contained(applied_, source.invalidated) && partOf(use, source.invalidated)) {
              continue;
            }

            report(issue::invalidated, source.invalidated->getEndLoc(), &source, &use);
          } else if (source.kind == origin_kind::temporary && source.full_expression != fullExpression(&use)) {
            report(issue::dangling, source.borrow_site.isValid() ? source.borrow_site : use.getBeginLoc(), &source);
          } else if (source.kind == origin_kind::unknown && !context_.getSourceManager().isInSystemMacro(source.expression->getExprLoc()) && !foreign(*source.expression)) {
            // The project can neither annotate nor rewrite an expression spelled by a system macro or code it does not control.
            report(issue::missing, source.expression->getExprLoc(), &source);
          }
        }
      }

      [[nodiscard]] bool allowed(const origin& source, annotation output) const {
        // Callers pass a static input only what outlives every caller, so it supplies a static result, as
        // a Rust `&'static` parameter does. The environment can be replaced while its storage is in use.
        if (staticRegion(output.region)) {
          return source.kind == origin_kind::static_storage || staticInput(source);
        }

        if (source.kind == origin_kind::receiver || source.kind == origin_kind::receiver_region) {
          if (output.region != nullptr) {
            // What a field in the region owns lives in the region too, as a field of `&'a self` does.
            const auto* field = llvm::dyn_cast_or_null<clang::FieldDecl>(source.variable);
            const bool owned = source.kind == origin_kind::receiver && field != nullptr && regionOutlives(fieldRegion(*field), output.region);

            return owned || (source.kind == origin_kind::receiver_region && regionOutlives(source.region, output.region));
          }

          return llvm::isa<clang::CXXMethodDecl>(function_);
        }

        if (source.kind == origin_kind::static_storage || source.kind == origin_kind::environment) {
          return true;
        }

        if (!parameterOrigin(source)) {
          return false;
        }

        const auto* parameter = llvm::dyn_cast<clang::ParmVarDecl>(source.variable);
        if (parameter == nullptr) {
          return false;
        }

        const auto input = parameterAnnotation(*parameter, context_);

        if (output.region != nullptr) {
          // A `&Pane<'a>` supplies what the pane holds, not the pane.
          if (input.held && source.kind != origin_kind::parameter) {
            return false;
          }

          const auto* input_region = (source.kind == origin_kind::parameter && input.inner_region != nullptr) ? input.inner_region : input.region;

          return (regionOutlives(input_region, output.region) && input.present) || (source.kind == origin_kind::parameter && !input.present && carriesRegion(parameter->getType(), output.region));
        }

        if (llvm::isa<clang::CXXMethodDecl>(function_)) {
          return false;
        }

        const clang::ParmVarDecl* selected = nullptr;

        for (const auto* candidate : function_.parameters()) {
          const auto annotation = parameterAnnotation(*candidate, context_);
          if (!annotation.present) {
            continue;
          }

          if (selected != nullptr && (annotation.region == nullptr || annotation.region != parameterAnnotation(*selected, context_).region)) {
            return false;
          }

          selected = candidate;
        }

        return selected != nullptr && (selected == parameter || (input.region != nullptr && input.region == parameterAnnotation(*selected, context_).region));
      }

      void checkReturn(const clang::ReturnStmt& statement, const state& current) {
        const auto output = returnAnnotation(function_, context_);

        if (statement.getRetValue() == nullptr) {
          return;
        }

        if (!output.present && !containsViews(function_.getReturnType())) {
          // A result that borrows nothing still reads what it is computed from, as `return first;`
          // reads through a reference, so that must be alive. What an aggregate writes to its static
          // fields is checked as it is computed.
          checkUse(value(statement.getRetValue(), current), statement);
          return;
        }

        const auto result = function_.getReturnType()->isReferenceType() ? reference(statement.getRetValue(), current) : value(statement.getRetValue(), current);

        if (collecting_) {
          summary_.returned.merge(result);
        }

        checkUse(result, statement);
        for (const auto& source : result.values) {
          if (source.invalidated != nullptr || (source.kind == origin_kind::temporary && source.full_expression != fullExpression(&statement))) {
            continue;
          }

          // A declared contract, elided or labeled, is what callers without the body rely on.
          if (source.kind == origin_kind::local || source.kind == origin_kind::temporary) {
            if (hasCustomDeleterDependency(function_.getReturnType())) {
              report(issue::destructor_dependency, statement.getReturnLoc(), &source);
            } else if (standardType(function_.getReturnType(), "function") || (recordOf(function_.getReturnType()) != nullptr && recordOf(function_.getReturnType())->isLambda())) {
              report(issue::escaping_capture, statement.getReturnLoc(), &source);
            } else {
              report(issue::dangling, statement.getReturnLoc(), &source);
            }
          } else if (output.present && source.kind != origin_kind::unknown && !allowed(source, output)) {
            report(issue::contract, statement.getReturnLoc(), &source);
          } else if (!output.present && declarationOnly() && !elidedAllows(source)) {
            report(issue::elided_contract, statement.getReturnLoc(), &source);
          }
        }
      }

      // A place an operation invalidates, and the levels of a range below the object there.
      struct invalidation {
        object_place target;
        storage_range range = owned_storage;
      };

      static llvm::hash_code placeHash(const invalidation& place) {
        const auto& target = place.target;

        return llvm::hash_combine(target.variable, std::to_underlying(target.level), target.designated, pathHash(target.path), pathHash(target.select), std::to_underlying(place.range.first), std::to_underlying(place.range.last));
      }

      // Invalidates the levels of a range below an object, which lies at a place inside its variable.
      void invalidate(const object_place& target, const clang::Stmt* trigger, state& current, bool destroyed = false, storage_range range = owned_storage) {
        const invalidation place{.target = target, .range = range};

        invalidateAll(llvm::ArrayRef<invalidation>(place), trigger, current, destroyed);
      }

      // Invalidates every place one operation reaches in a single pass over the state, matching each
      // borrow against the places inside its own variable.
      void invalidateAll(llvm::ArrayRef<invalidation> places, const clang::Stmt* trigger, state& current, bool destroyed = false, const clang::ValueDecl* borrower = nullptr) {
        if (trigger == nullptr) {
          return;
        }

        llvm::SmallDenseMap<const clang::ValueDecl*, llvm::SmallVector<const invalidation*, 2>, 4> owners;
        // Many of a callee's places land on the same actual place.
        llvm::DenseMap<llvm::hash_code, llvm::SmallVector<const invalidation*, 1>> seen;

        for (const auto& place : places) {
          const auto* owner = place.target.variable;
          if (owner == nullptr) {
            continue;
          }

          // A constant with static storage cannot change, whatever reaches it, and neither can what a
          // reference to const designates, as a Rust `&T` parameter cannot.
          if (constantGlobal(owner) || constantReferent(*owner, place.target)) {
            continue;
          }

          // An object of a shared type, such as an allocator, keeps what it handed out valid whatever is
          // done to the inputs that reach it, also when an object that keeps it designates it — unless
          // it is a movable/assignable value field of an enclosing object that is being mutated.
          const auto* owner_record = recordOf(owner->getType());
          const bool movable_shared_field = llvm::isa<clang::FieldDecl>(owner) && !owner->getType()->isReferenceType() && !owner->getType()->isPointerType() && owner_record != nullptr && sharedRecord(*owner_record) && !isPinnedRecord(*owner_record);
          if ((!movable_shared_field && sharedType(owner->getType()) && !insideShared(*owner, place.target)) || throughShared(*owner, place.target)) {
            continue;
          }

          auto& same = seen[placeHash(place)];
          if (llvm::any_of(same, [&](const invalidation* earlier) {
                return earlier->target == place.target && earlier->range.first == place.range.first && earlier->range.last == place.range.last;
              })) {
            continue;
          }

          same.push_back(&place);
          if (!destroyed && (llvm::isa<clang::ParmVarDecl>(owner) || llvm::isa<clang::FieldDecl>(owner) || by_reference_.contains(owner) || (llvm::isa<clang::VarDecl>(owner) && llvm::cast<clang::VarDecl>(owner)->hasGlobalStorage()))) {
            summary_.invalidate(place.target, place.range);
          }

          owners[owner].push_back(&place);
        }

        if (owners.empty()) {
          return;
        }

        // A place an input designates is reached only through the same part of that input.
        const auto reaches = [](const origin& source, const invalidation& place) {
          const auto& target = place.target;
          if (standsForInput(source) != target.designated || (target.designated && !sameDesignation(source.select, target.select))) {
            return false;
          }

          return place.range.inside(target.level).contains(source.storage) && within(source.path, target);
        };

        for (auto* map : {&current.values, &current.references, &current.designated}) {
          for (auto& entry : *map) {
            if (entry.first == borrower) {
              continue;
            }

            for (auto& source : entry.second.values) {
              // A borrow of a shared object an input refers to, or of storage it handed out, stays valid
              // whatever is done to the input, as a `&'a Memory` copied out of a `&mut State<'a>` does.
              if (source.invalidated != nullptr || (standsForInput(source) && source.variable != nullptr && throughShared(*source.variable, source.select, source.path))) {
                continue;
              }

              const auto found = owners.find(source.variable);
              if (found != owners.end() && (destroyed || llvm::any_of(found->second, [&](const invalidation* place) {
                    return reaches(source, *place);
                  }))) {
                source.invalidated = trigger;
                source.destroyed = destroyed;
              }
            }
          }
        }
      }

      // Whether a place lies inside the shared object a variable holds or designates, along the object's
      // own fields, rather than in storage it handed out. A borrow of the object held elsewhere is also
      // found through it: a place past a field no step names, or past another type's field, is not the
      // object's.
      [[nodiscard]] static bool insideShared(const clang::ValueDecl& owner, const object_place& target) {
        const auto type = owner.getType().getNonReferenceType();
        const auto* record = recordOf(type->isPointerType() ? type->getPointeeType() : type);

        return record != nullptr && insideRecord(*record, target.path, target.select);
      }

      // Whether a place past a shared object, at `path` inside what `select` designates, lies along that
      // object's own fields.
      [[nodiscard]] static bool insideRecord(const clang::CXXRecordDecl& record, llvm::ArrayRef<projection> path, llvm::ArrayRef<projection> select) {
        const auto unknown = [](const projection& step) {
          return step.field == nullptr && !step.dereference;
        };
        if (std::ranges::any_of(path, unknown) || std::ranges::any_of(select, unknown)) {
          return false;
        }

        const auto named = [](const projection& step) {
          return step.field != nullptr;
        };

        const auto first = path.empty() ? std::ranges::find_if(select, named) : path.begin();
        if (first == (path.empty() ? select.end() : path.end())) {
          return false;
        }

        const auto* parent = llvm::dyn_cast<clang::CXXRecordDecl>(first->field->getParent());
        if (record.getDefinition() == nullptr || parent == nullptr) {
          return false;
        }

        const auto* definition = record.getDefinition();

        return parent == definition || definition->isDerivedFrom(parent);
      }

      // Whether a place an input designates lies past a field of it that refers to an object of a shared
      // type, outside that object's own fields: the object, or storage it handed out, which a shared
      // object keeps valid whatever is done to what holds the reference.
      [[nodiscard]] static bool throughShared(const clang::ValueDecl& owner, const object_place& target) {
        return target.designated && throughShared(owner, target.select, target.path);
      }

      // Whether a borrow lies in a shared object one of the fields along its place holds, which tolerates
      // every alias, as a shared sibling does.
      [[nodiscard]] static bool withinShared(const origin& source) {
        const auto shared = [](const projection& step) {
          return step.field != nullptr && sharedType(step.field->getType());
        };

        return llvm::any_of(source.select, shared) || llvm::any_of(source.path, shared);
      }

      // Borrows of what an input designates past a reference to a shared object reach nothing a call can
      // invalidate through them: what that object handed out belongs to whoever holds it.
      [[nodiscard]] static loans withoutShared(const loans& contents) {
        loans result;

        for (const auto& source : contents.values) {
          if (!standsForInput(source) || source.variable == nullptr || !throughShared(*source.variable, source.select, source.path)) {
            result.values.push_back(source);
          }
        }

        return result;
      }

      [[nodiscard]] static bool throughShared(const clang::ValueDecl& owner, llvm::ArrayRef<projection> select, llvm::ArrayRef<projection> path) {
        auto type = owner.getType().getNonReferenceType();

        for (std::size_t index = 0; index < select.size(); ++index) {
          const auto& step = select[index];
          if (type.isNull() || cut(step)) {
            return false;
          }

          if (step.dereference) {
            type = designatedType(type);
            continue;
          }

          if (!memberOf(type, *step.field)) {
            return false;
          }

          type = step.field->getType();
          if ((type->isReferenceType() || type->isPointerType()) && sharedType(type)) {
            const auto* record = recordOf(designatedType(type));

            return record != nullptr && !insideRecord(*record, path, select.drop_front(index + 1));
          }
        }

        return false;
      }

      void invalidateEnvironment(const clang::CallExpr& call, state& current) {
        summary_.invalidates_environment = true;
        for (auto& entry : current.values) {
          for (auto& source : entry.second.values) {
            if (source.kind == origin_kind::environment && source.invalidated == nullptr) {
              source.invalidated = &call;
            }
          }
        }
      }

      // A library object's assignment, or a memberwise one, replaces what the object held without reading it.
      [[nodiscard]] bool overwrites(const clang::FunctionDecl& callee) const {
        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&callee);

        return method != nullptr && method->getOverloadedOperator() == clang::OO_Equal && (method->isDefaulted() || standardDeclaration(*method) || context_.getSourceManager().isInSystemHeader(method->getLocation()));
      }

      // A sequence container's structural operations move, copy, or destroy its elements without reading
      // what they borrow. An associative container compares its keys, so it reads them.
      static bool structural(const clang::FunctionDecl& callee, clang::QualType type) {
        if (!libraryRecord(type) || viewType(type) || iteratorRecord(type) || elementType(type).isNull() || declaresMember(type, "key_type")) {
          return false;
        }

        const auto name = callee.getNameAsString();

        for (const char* operation : {"size", "empty", "capacity", "max_size", "reserve", "shrink_to_fit", "clear", "resize", "reset", "has_value", "swap", "append", "prepend", "assign", "insert", "erase", "push_back", "push_front", "emplace", "emplace_back", "emplace_front", "pop_back", "pop_front"}) {
          if (name == operation) {
            return true;
          }
        }

        return false;
      }

      // Evaluating a call again returns a reference to a part that may differ from the one its earlier
      // evaluation returned, so what that one lent stands for an unknown part from now on.
      static void forgetAnchor(const clang::CallExpr& call, state& current) {
        const auto forget = [&](field_path& path) {
          for (auto& step : path) {
            if (step.anchor == &call) {
              step.anchor = nullptr;
            }
          }
        };

        for (auto* map : {&current.values, &current.references, &current.designated}) {
          for (auto& entry : *map) {
            for (auto& source : entry.second.values) {
              forget(source.path);
              forget(source.held);
              forget(source.select);
            }
          }
        }
      }

      void applyCall(const clang::CallExpr& call, state& current) {
        const auto* callee = call.getDirectCallee();
        if (callee == nullptr) {
          applyIndirectCall(call, current);
          return;
        }

        // Summaries describe the result in terms of entry state, so read it before this call's writes.
        const receiver_reads reads(*this);

        forgetAnchor(call, current);
        call_results_.erase(&call);
        auto result = callResult(call, current);

        call_results_[&call] = std::move(result);
        const auto* object = receiver(call);
        // An assigned object is overwritten rather than read: only the place it is written to must be live,
        // as for a container's structural operations.
        const bool overwritten = object != nullptr && overwrites(*callee);
        // A call uses everything it is given, as a Rust call does; only a member the compiler writes is
        // known to use less.
        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(callee);
        const auto* summarized = method != nullptr && method->getParent()->isLambda() ? nullptr : transparentFunction(call);

        // Calling a member function needs a live object. What it reads of the object's contents depends on
        // the function.
        if (object != nullptr) {
          checkUse(objectReference(*object, current), call);
          if (summarized == nullptr && !overwritten && !structural(*callee, objectType(*object))) {
            checkUse(receiverContents(*object, current), call);
          }
        }

        const auto offset = argumentOffset(call);

        for (unsigned index = 0; index < call.getNumArgs(); ++index) {
          const auto* argument = call.getArg(index);
          if (overwritten && argument == object) {
            continue;
          }

          // Reading an argument checks the places it reads through, whether or not its contents are used.
          // A variadic argument reaches no parameter a summary describes.
          const auto contents = value(argument, current);

          if (summarized == nullptr || (index >= offset && index - offset >= summarized->definition->getNumParams())) {
            checkUse(contents, call);
          }

          // A parameter labeled static takes only what outlives every caller, as a Rust `&'static` does.
          // A std::function / callable parameter labeled static or bound to another parameter's region
          // checks that captured borrows do not escape their required lifetime (`tbc-escaping-capture`).
          if (index >= offset && index - offset < callee->getNumParams()) {
            const auto* param = callee->getParamDecl(index - offset);
            const auto input = parameterAnnotation(*param, context_);
            const bool is_callable = standardType(param->getType(), "function") || (recordOf(argument->getType()) != nullptr && recordOf(argument->getType())->isLambda());

            if (input.present && staticRegion(input.region)) {
              if (is_callable) {
                for (const auto& source : contents.values) {
                  if (source.kind != origin_kind::static_storage && source.kind != origin_kind::unknown && !staticInput(source)) {
                    report(issue::escaping_capture, call.getEndLoc(), &source);
                  }
                }
              } else {
                checkStatic(contents, argument->getExprLoc());
              }
            } else if (is_callable && input.present && input.region != nullptr) {
              // Context-bound callback (e.g. enqueueBound(ref_a<Context>, val_a<function>)):
              // captured borrows must be static, or come from an argument sharing the same region,
              // or outlive all arguments in that region (parameters outlive locals).
              llvm::SmallPtrSet<const clang::ValueDecl*, 4> context_vars;
              bool context_is_parameter = false;

              for (unsigned other = 0; other < callee->getNumParams() && other + offset < call.getNumArgs(); ++other) {
                if (other == index - offset) {
                  continue;
                }

                const auto other_mark = parameterAnnotation(*callee->getParamDecl(other), context_);
                if (other_mark.present && other_mark.region == input.region) {
                  for (const auto& ctx_src : reference(call.getArg(other + offset), current).values) {
                    if (ctx_src.variable != nullptr) {
                      context_vars.insert(ctx_src.variable);
                      if (parameterOrigin(ctx_src)) {
                        context_is_parameter = true;
                      }
                    }
                  }
                }
              }

              if (context_is_parameter || !context_vars.empty()) {
                for (const auto& source : contents.values) {
                  if (source.kind == origin_kind::static_storage || source.kind == origin_kind::unknown || staticInput(source)) {
                    continue;
                  }

                  if (source.kind == origin_kind::temporary) {
                    report(issue::escaping_capture, call.getEndLoc(), &source);
                  } else if (source.kind == origin_kind::local) {
                    if (context_is_parameter || (source.variable != nullptr && !context_vars.contains(source.variable))) {
                      report(issue::escaping_capture, call.getEndLoc(), &source);
                    }
                  }
                }
              }
            }
          }

          // A foreign extern "C" function declared in project code with no body and no tbc annotation
          // taking a borrowed view or complete-type pointer is an unverified boundary (`tbc-missing-contract`).
          const auto callee_loc = callee->getLocation().isValid() ? context_.getSourceManager().getExpansionLoc(callee->getLocation()) : clang::SourceLocation{};
          const auto is_third_party_header = [&]() {
            if (callee_loc.isInvalid() || context_.getSourceManager().isInSystemHeader(callee_loc)) {
              return true;
            }

            const auto filename = context_.getSourceManager().getFilename(callee_loc);

            return filename.contains("/vendor/") || filename.contains("/_deps/") || filename.contains("/.dependencies-cache/");
          };

          if (callee->isExternC() && callee->getBuiltinID() == 0 && !callee->hasBody() && !is_third_party_header() && !isRawFunction(*callee)) {
            if (index >= offset && index - offset < callee->getNumParams()) {
              const auto* param = callee->getParamDecl(index - offset);
              const auto mark = parameterAnnotation(*param, context_);
              const auto ptype = param->getType();
              const bool opaque_c_ptr = ptype->isPointerType() && ptype->getPointeeType()->isIncompleteType();
              if (!mark.present && !opaque_c_ptr && (viewType(ptype) || ptype->isPointerType())) {
                origin unknown_call{.kind = origin_kind::unknown, .expression = &call};

                report(issue::missing, call.getExprLoc(), &unknown_call);
              }
            }
          }

          // A project function the checker cannot see may also read what a pointer argument designates.
          if (summarized == nullptr && !libraryFunction(*callee) && pointerLike(argument->getType())) {
            checkUse(referencedContents(contents, current), call);
          }
        }

        if (summarized != nullptr) {
          checkUse(instantiate(summarized->summary.uses, call, current), call);
        }

        // A project call known by its declaration may replace the environment, as `setenv` does: Rust
        // hands out no borrow of it at all.
        const auto name = callee->getNameAsString();
        const auto* known = transparentFunction(call);
        if ((known != nullptr && known->summary.invalidates_environment) || declaredCall(*callee) || ((name == "getenv" || name == "setenv" || name == "unsetenv" || name == "putenv") && context_.getSourceManager().isInSystemHeader(callee->getLocation()))) {
          invalidateEnvironment(call, current);
        }

        const auto inputs = callInputs(call, current);
        const bool swaps_ownership = isSwapsFunction(*callee);

        if (swaps_ownership) {
          if (object != nullptr && call.getNumArgs() > offset) {
            const auto mine = objectTargets(*object, current);
            const auto theirs = targets(call.getArg(offset), current);
            if (mine.size() == 1 && theirs.size() == 1) {
              exchangeOwnership(mine.front(), theirs.front(), current);
            }
          } else if (object == nullptr && call.getNumArgs() >= 2) {
            const auto left = targets(call.getArg(0), current);
            const auto right = targets(call.getArg(1), current);
            if (left.size() == 1 && right.size() == 1) {
              exchangeOwnership(left.front(), right.front(), current);
            }
          }

          applied_.push_back(&call);
          checkOverlap(call, inputs, current);
          return;
        }

        // Record shared_ptr co-ownership when a mutating method of a receiver holding a shared_ptr
        // field receives a shared_ptr argument (e.g. ReplyQueue::push(view, shared_owner)).
        if (object != nullptr && method != nullptr && !method->isConst()) {
          const bool receiver_holds_shared_ptr = llvm::any_of(namedFields(*method->getParent()), [](const clang::FieldDecl* field) {
            return standardType(field->getType(), "shared_ptr");
          });
          if (receiver_holds_shared_ptr) {
            const auto receivers = objectTargets(*object, current);

            for (unsigned arg_idx = offset; arg_idx < call.getNumArgs(); ++arg_idx) {
              const auto* arg = clean(call.getArg(arg_idx));

              if (!standardType(call.getArg(arg_idx)->getType(), "shared_ptr")) {
                continue;
              }

              // Unwrap implicit converting copy/move constructors (e.g. shared_ptr<T> -> shared_ptr<const void>).
              while (arg != nullptr) {
                if (const auto* temp = llvm::dyn_cast<clang::MaterializeTemporaryExpr>(arg)) {
                  arg = clean(temp->getSubExpr());
                } else if (const auto* ctor = llvm::dyn_cast<clang::CXXConstructExpr>(arg); ctor != nullptr && ctor->getNumArgs() >= 1) {
                  arg = clean(ctor->getArg(0));
                } else {
                  break;
                }
              }

              if (const auto* owner_var = place(arg)) {
                for (const auto* holder : receivers) {
                  if (holder != owner_var) {
                    current.co_owners[owner_var].insert(holder);
                  }
                }
              }
            }
          }
        }

        applyInferredInvalidations(call, current);
        // The call's arguments were read before it ran, and checked then; resolving its effects, and the
        // expression around it, reads them again from the state it left.
        applied_.push_back(&call);
        checkOverlap(call, inputs, current);
        const auto type = object == nullptr ? clang::QualType{} : objectType(*object);
        if (object != nullptr && libraryRecord(type) && !viewType(type) && !iteratorRecord(type)) {
          // The standard container modifiers that store their arguments.
          const bool insertion = name == "append" || name == "prepend" || name == "push_back" || name == "push_front" || name == "emplace_back" || name == "emplace_front" || name == "emplace" || name == "emplace_hint" || name == "insert" || name == "insert_or_assign" || name == "try_emplace" || name == "assign";
          const bool contiguous = standardType(type, "basic_string") || standardType(type, "vector");
          // Destroying elements frees everything below them. Growth moves the element slots, and with them
          // whatever an element owns inline.
          const bool destroys = name == "clear" || name == "assign" || name == "operator=" || name == "resize";
          const bool grows = name == "append" || name == "reserve" || insertion;
          const auto element = elementType(type);
          const bool slots_only = grows && !destroys && !element.isNull() && ownsNothingInline(element);

          if (contiguous && (destroys || grows)) {
            for (const auto& target : invalidationTargets(*object, current)) {
              invalidate(target, &call, current, false, slots_only ? element_slots : owned_storage);
            }
          }

          // Resetting or reassigning a unique owner destroys its object. Only the owner itself is invalidated,
          // never an enclosing object that it was merged into.
          // Releasing a unique owner hands its object to an owner the analysis does not see, as Rust's
          // Box::into_raw does: borrows of that object become unchecked, like a raw foreign pointer's.
          if (uniqueOwner(type) && (name == "release" || name == "intoRaw")) {
            for (const auto* target : objectTargets(*object, current)) {
              if (sameType(target->getType(), type)) {
                releaseOwnership(*target, current);
              }
            }
          }

          if (uniqueOwner(type) && (name == "reset" || name == "operator=")) {
            for (const auto* target : objectTargets(*object, current)) {
              if (sameType(target->getType(), type)) {
                invalidate({.variable = target}, &call, current, false, owned_storage);
              }
            }
          }

          // A cleared container holds no elements, so it keeps none of its previous loans.
          if (name == "clear") {
            const auto cleared = writeTargets(objectReference(*object, current), objectTargets(*object, current));
            if (cleared.replaces) {
              store(cleared, {}, current);
            }
          }

          if (insertion) {
            for (unsigned index = offset; index < call.getNumArgs(); ++index) {
              if (transfersAllocation(call.getArg(index)->getType())) {
                transferOwnership(movedFrom(call.getArg(index)), objectTargets(*object, current), deepen(storage_kind::data), current);
              }
            }
          }

          if (name == "swap" && transfersAllocation(type) && call.getNumArgs() > offset) {
            const auto mine = objectTargets(*object, current);
            const auto theirs = targets(call.getArg(offset), current);
            if (mine.size() == 1 && theirs.size() == 1) {
              exchangeOwnership(mine.front(), theirs.front(), current);
            }
          }

          // Emplacement forwards to the element's constructor, which only a standard element or a pointer is
          // known to keep.
          const bool forwarded = name.starts_with("emplace") || name == "try_emplace";
          if (insertion && !element.isNull() && containsViews(element) && (!forwarded || libraryRecord(element) || viewType(element) || element->isPointerType())) {
            loans incoming;

            for (unsigned index = offset; index < call.getNumArgs(); ++index) {
              const auto* argument = call.getArg(index);
              // Where to insert is a position in the container itself.
              if (index == offset && positionIn(type, argument->getType())) {
                continue;
              }

              // An iterator range inserts copies of the elements it designates. Any other argument is the
              // element itself or what the element's constructor receives, a pointer included.
              if (pointerLike(argument->getType()) && !forwarded && !sameType(argument->getType(), element)) {
                incoming.merge(referencedContents(value(argument, current), current));
              } else if (forwarded && standardType(element, "reference_wrapper") && !sameType(argument->getType(), element)) {
                // A reference_wrapper emplaced from an object designates that object.
                incoming.merge(reference(argument, current));
              } else {
                incoming.merge(copiedValue(argument, current));
              }
            }

            auto where = writeTargets(objectReference(*object, current), objectTargets(*object, current));

            where.replaces = false;
            store(where, unplaced(incoming), current);
          }
        }

        if (object == nullptr && name == "swap" && standardDeclaration(*callee) && call.getNumArgs() == 2 && transfersAllocation(call.getArg(0)->getType())) {
          const auto left = targets(call.getArg(0), current);
          const auto right = targets(call.getArg(1), current);
          if (left.size() == 1 && right.size() == 1) {
            exchangeOwnership(left.front(), right.front(), current);
          }
        }

        if (const auto* operation = llvm::dyn_cast<clang::CXXOperatorCallExpr>(&call)) {
          if (operation->getOperator() == clang::OO_Equal && operation->getNumArgs() == 2) {
            assign(*operation, current);
          }
        }

        for (unsigned index = 0; index < callee->getNumParams() && index + offset < call.getNumArgs(); ++index) {
          const auto* parameter = callee->getParamDecl(index);
          if (!outputParameter(*parameter)) {
            continue;
          }

          const auto region = parameterAnnotation(*parameter, context_).region;
          const auto written = parameter->getType()->isPointerType() ? parameter->getType()->getPointeeType() : parameter->getType().getNonReferenceType();
          const bool shared_only = keepsOnlySharedInputs(written);
          loans incoming;

          for (unsigned other = 0; other < callee->getNumParams() && other + offset < call.getNumArgs(); ++other) {
            const auto* input = callee->getParamDecl(other);
            const auto annotation = parameterAnnotation(*input, context_);
            const auto* argument = call.getArg(other + offset);

            if (shared_only && !sharedType(input->getType())) {
              continue;
            }

            if (other != index && annotation.present && annotation.region == region && !outputParameter(*input)) {
              incoming.merge(lent(*callee, *input, *argument, current));
            } else if (other != index && !annotation.present && carriesRegion(input->getType(), region)) {
              incoming.merge(input->getType()->isPointerType() ? referencedContents(value(argument, current), current) : value(argument, current));
            }
          }

          stampTemporary(incoming, call.getExprLoc());
          const auto* argument = call.getArg(index + offset);

          if (parameter->getType()->isPointerType()) {
            auto where = writeTargets(value(argument, current), pointees(argument, current));

            where.replaces = false;
            store(where, incoming, current);
          } else {
            store(writeTargets(reference(argument, current), targets(argument, current)), incoming, current);
          }
        }

        // A parameter region shared with a receiver field lets a mutating call retain that argument.
        // Earlier arguments may still be retained, so the receiver accumulates loans.
        if (object != nullptr && method != nullptr && !method->isConst()) {
          loans retained;

          for (unsigned index = 0; index < callee->getNumParams() && index + offset < call.getNumArgs(); ++index) {
            const auto* parameter = callee->getParamDecl(index);
            const auto region = parameterAnnotation(*parameter, context_).region;
            if (region != nullptr && !outputParameter(*parameter) && receiverHasRegion(*callee, region)) {
              retained.merge(retainedArgument(*callee, *method->getParent(), *parameter, *call.getArg(index + offset), region, current));
            } else if (!transparent(callee) && !libraryRecord(objectType(*object)) && !context_.getSourceManager().isInSystemHeader(context_.getSourceManager().getExpansionLoc(callee->getLocation())) && spelledByClass(parameter->getType(), *method->getParent())) {
              retained.merge(copiedValue(call.getArg(index + offset), current));
            }
          }

          if (!retained.values.empty()) {
            auto where = writeTargets(objectReference(*object, current), objectTargets(*object, current));

            where.replaces = false;
            stampTemporary(retained, call.getExprLoc());
            store(where, retained, current);
          }
        }

        applyInferredWrites(call, current);
      }

      // A call through a function pointer or a function reference has the effects its pointee type
      // declares, as a call through a Rust `fn` pointer does: it uses every argument, and may mutate,
      // whole, what an argument bound to a mutable reference designates.
      void applyIndirectCall(const clang::CallExpr& call, state& current) {
        const auto* target = call.getCallee();
        if (target == nullptr || llvm::isa<clang::CXXMemberCallExpr>(call) || llvm::isa<clang::CXXOperatorCallExpr>(call)) {
          return;
        }

        auto type = target->getType();
        if (type->isPointerType() || type->isReferenceType()) {
          type = type->getPointeeType();
        }

        const auto* prototype = type->getAs<clang::FunctionProtoType>();
        if (prototype == nullptr) {
          return;
        }

        for (unsigned index = 0; index < call.getNumArgs(); ++index) {
          const auto* argument = call.getArg(index);

          checkUse(value(argument, current), call);
          if (index >= prototype->getNumParams()) {
            continue;
          }

          const auto parameter = prototype->getParamType(index);
          if (parameter->isReferenceType() && !parameter.getNonReferenceType().isConstQualified() && !sharedType(parameter)) {
            for (const auto& place : invalidationTargets(*argument, current)) {
              invalidate(place, &call, current);
            }
          } else if (parameter->isPointerType() && !parameter->getPointeeType().isConstQualified() && !parameter->getPointeeType()->isFunctionType() && !sharedType(parameter)) {
            // A mutable pointer argument may be written through, whole, as a mutable reference is.
            for (const auto& source : value(argument, current).values) {
              if (source.variable != nullptr) {
                invalidate({.variable = source.variable, .level = source.storage, .path = source.path, .designated = standsForInput(source), .select = source.select}, &call, current);
              }
            }
          }
        }
      }

      // A by-reference capture of an enclosing parameter is not one of the lambda's own parameters.
      static bool calleeParameter(const clang::ParmVarDecl& parameter, const function_entry& callee) {
        return parameter.getDeclContext() == callee.definition;
      }

      void applyInferredInvalidations(const clang::CallExpr& call, state& current) {
        const auto* callee = call.getDirectCallee();
        const auto* known = transparentFunction(call);
        if (known == nullptr || overridable(*callee)) {
          applyDeclaredInvalidations(call, current);
          return;
        }

        const receiver_reads reads(*this);
        // The call's places are found in the state it was entered with, then invalidated together.
        llvm::SmallVector<invalidation, 8> places;
        // Many places lie in the same part of one input, which the call resolves once, and the parts of
        // one input share what their leading steps designate.
        llvm::SmallVector<std::pair<const clang::ValueDecl*, input_reads>, 4> inputs;
        llvm::DenseMap<llvm::hash_code, llvm::SmallVector<std::tuple<const clang::ValueDecl*, field_path, loans>, 1>> designations;
        const auto designated = [&](const object_place& target) -> const loans& {
          auto& bucket = designations[llvm::hash_combine(target.variable, pathHash(target.select))];
          const auto found = llvm::find_if(bucket, [&](const auto& entry) {
            return std::get<0>(entry) == target.variable && std::get<1>(entry) == target.select;
          });
          if (found != bucket.end()) {
            return std::get<2>(*found);
          }

          auto input = llvm::find_if(inputs, [&](const auto& entry) {
            return entry.first == target.variable;
          });
          if (input == inputs.end()) {
            inputs.emplace_back(target.variable, input_reads(actualInput(*target.variable, call, *known, current)));
            input = std::prev(inputs.end());
          }

          auto& read = input->second;
          // Only an object of the type the callee's part designates can be what it invalidated.
          const auto type = designatedTypeOf(*target.variable, target.select);
          auto contents = read.actual ? ofType(selectedAlong(read, *read.actual, target.select, current), type) : loans{};

          return std::get<2>(bucket.emplace_back(target.variable, target.select, std::move(contents)));
        };

        // What the receiver designates through its own fields it borrows exclusively, as a Rust `&mut`
        // field is: a call through it invalidates other borrows of those objects, not the receiver's.
        llvm::SmallVector<invalidation, 8> borrowed_places;
        // The receiver's own fields where another variable reaches it: a call through that variable
        // reborrows it, as a Rust `&mut` does, so it ends other borrows, not the variable's.
        llvm::SmallVector<invalidation, 8> received;

        for (const auto& [target, range] : known->summary.invalidates) {
          // A place the callee's input designates lies where the same part of the actual input designates.
          if (target.designated) {
            auto& into = llvm::isa<clang::FieldDecl>(target.variable) ? borrowed_places : places;

            for (const auto& designation : designated(target).values) {
              if (const auto place = placeWithin(designation, target)) {
                into.push_back({.target = *place, .range = range});
              } else if (designation.kind == origin_kind::receiver && designation.variable == nullptr && target.path.empty()) {
                // The whole object `this` designates: each of its fields.
                if (const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&function_); method != nullptr && method->getParent()->getDefinition() != nullptr) {
                  llvm::SmallVector<const clang::FieldDecl*, 8> fields;

                  recordFields(*method->getParent()->getDefinition(), fields);
                  for (const auto* field : fields) {
                    places.push_back({.target = {.variable = field}, .range = range});
                  }
                }
              }
            }

            continue;
          }

          const auto* parameter = llvm::dyn_cast<clang::ParmVarDecl>(target.variable);
          if (parameter != nullptr && sharedType(parameter->getType())) {
            continue;
          }

          if (parameter != nullptr && calleeParameter(*parameter, *known)) {
            const auto index = parameter->getFunctionScopeIndex() + argumentOffset(call);
            if (index >= call.getNumArgs()) {
              continue;
            }

            for (const auto& actual : invalidationTargets(*call.getArg(index), current)) {
              places.push_back({.target = rebased(actual, target), .range = range});
            }
          } else if (const auto* field = llvm::dyn_cast<clang::FieldDecl>(target.variable)) {
            const auto* object = receiver(call);
            if (object == nullptr) {
              continue;
            }

            if (capturedReceiver(*call.getDirectCallee(), field)) {
              for (const auto& actual : capturedThis(*call.getDirectCallee(), *object, current).values) {
                if (const auto place = placeWithin(actual, receiverPlace(target))) {
                  received.push_back({.target = *place, .range = range});
                }
              }
            } else if (llvm::isa<clang::CXXThisExpr>(clean(object))) {
              places.push_back({.target = target, .range = range});
            } else {
              for (const auto& actual : invalidationTargets(*object, current)) {
                received.push_back({.target = rebased(actual, receiverPlace(target)), .range = range});
              }
            }
          } else {
            places.push_back({.target = target, .range = range});
          }
        }

        const auto* holder = receiverVariable(call);
        const auto* borrower = holder != nullptr ? holder : receiverBorrower(call);

        invalidateAll(places, &call, current);
        if (!received.empty()) {
          invalidateAll(received, &call, current, false, borrower);
        }

        if (!borrowed_places.empty()) {
          invalidateAll(borrowed_places, &call, current, false, borrower);
        }
      }

      // The variable a call's receiver is, when it is an object of its own: a local or a field of `this`
      // held by value. A reference names another object's borrows, so it is never one.
      [[nodiscard]] const clang::ValueDecl* receiverVariable(const clang::CallExpr& call) const {
        return ownVariable(receiver(call));
      }

      // The variable a call's receiver is reached through, along fields, dereferences, the methods that
      // lend parts of it and the functions of one argument: `item` in `item.mutate()`, `slot` in
      // `slot->graphics.stage()`, `client` in `client.roster()->open()`, or a field of this object. A call through it reborrows that
      // variable, as a Rust `&mut` does, so it never ends the variable's own borrows.
      [[nodiscard]] const clang::ValueDecl* receiverBorrower(const clang::CallExpr& call) const {
        return borrowerOf(receiver(call));
      }

      // The variable an object is reached through, as receiverBorrower walks it.
      [[nodiscard]] const clang::ValueDecl* borrowerOf(const clang::Expr* object) const {
        while (object != nullptr) {
          object = clean(object);
          if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(object)) {
            if (llvm::isa<clang::CXXThisExpr>(clean(member->getBase()))) {
              return llvm::dyn_cast<clang::FieldDecl>(member->getMemberDecl());
            }

            object = member->getBase();
          } else if (const auto* unary = llvm::dyn_cast<clang::UnaryOperator>(object); unary != nullptr && unary->getOpcode() == clang::UO_Deref) {
            object = unary->getSubExpr();
          } else if (const auto* lent = llvm::dyn_cast<clang::CXXMemberCallExpr>(object)) {
            object = lent->getImplicitObjectArgument();
          } else if (const auto* access = llvm::dyn_cast<clang::CXXOperatorCallExpr>(object); access != nullptr && (access->getOperator() == clang::OO_Arrow || access->getOperator() == clang::OO_Star) && access->getNumArgs() != 0) {
            object = access->getArg(0);
          } else if (const auto* checked = llvm::dyn_cast<clang::CallExpr>(object); checked != nullptr && !llvm::isa<clang::CXXOperatorCallExpr>(checked) && checked->getDirectCallee() != nullptr && checked->getNumArgs() == 1) {
            // A function of one argument lends its result from it, as Rust's elision gives the result
            // the one input's lifetime: `client` in `held(client.roster()).open()`.
            object = checked->getArg(0);
          } else {
            break;
          }
        }

        const auto* name = object == nullptr ? nullptr : llvm::dyn_cast<clang::DeclRefExpr>(clean(object));

        return name == nullptr ? nullptr : llvm::dyn_cast<clang::VarDecl>(name->getDecl());
      }

      // The variable an argument or a receiver is, when it is an object of its own.
      [[nodiscard]] const clang::ValueDecl* ownVariable(const clang::Expr* object) const {
        if (object == nullptr) {
          return nullptr;
        }

        // What a sole owner, as a unique_ptr or an optional, holds is that owner's own object.
        if (const auto* access = llvm::dyn_cast<clang::CXXOperatorCallExpr>(clean(object)); access != nullptr && (access->getOperator() == clang::OO_Arrow || access->getOperator() == clang::OO_Star) && access->getNumArgs() != 0) {
          const auto owner = clean(access->getArg(0))->getType();
          if (standardType(owner, "unique_ptr") || standardType(owner, "optional")) {
            object = access->getArg(0);
          }
        }

        const clang::ValueDecl* variable = nullptr;

        if (const auto* name = llvm::dyn_cast<clang::DeclRefExpr>(clean(object))) {
          variable = llvm::dyn_cast<clang::VarDecl>(name->getDecl());
        } else if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(clean(object)); member != nullptr && llvm::isa<clang::CXXThisExpr>(clean(member->getBase()))) {
          variable = llvm::dyn_cast<clang::FieldDecl>(member->getMemberDecl());
        }

        return variable != nullptr && !variable->getType()->isReferenceType() ? variable : nullptr;
      }

      // Where invalidating a call's whole receiver lands: every field of this object, or each place the
      // receiver object can have.
      void receiverPlaces(const clang::CallExpr& call, storage_range range, const state& current, llvm::SmallVectorImpl<invalidation>& places) {
        const auto* object = receiver(call);
        const auto* method = llvm::dyn_cast_or_null<clang::CXXMethodDecl>(call.getDirectCallee());
        if (object == nullptr || method == nullptr || sharedType(objectType(*object))) {
          return;
        }

        if (llvm::isa<clang::CXXThisExpr>(clean(object))) {
          llvm::SmallVector<const clang::FieldDecl*, 8> fields;

          if (const auto* record = method->getParent()->getDefinition()) {
            recordFields(*record, fields);
          }

          for (const auto* field : fields) {
            places.push_back({.target = {.variable = field}, .range = range});
          }

          return;
        }

        for (const auto& actual : invalidationTargets(*object, current)) {
          places.push_back({.target = actual, .range = range});
        }
      }

      // The objects a project call receives by reference or through a pointer, before it runs, and
      // whether it may mutate each. The receiver comes first.
      struct call_input {
        const clang::Expr* argument = nullptr;
        llvm::SmallVector<object_place, 2> places;
        bool exclusive = false;
      };

      llvm::SmallVector<call_input, 4> callInputs(const clang::CallExpr& call, const state& current) {
        llvm::SmallVector<call_input, 4> result;
        const auto* callee = call.getDirectCallee();
        const auto& sources = context_.getSourceManager();
        if (callee == nullptr || transparent(callee) || sources.isInSystemHeader(sources.getExpansionLoc(callee->getLocation())) || libraryFunction(*callee)) {
          return result;
        }

        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(callee);
        if (const auto* object = receiver(call); object != nullptr && method != nullptr && method->isInstance() && !sharedType(objectType(*object))) {
          call_input input{.argument = object, .places = {}, .exclusive = !method->isConst()};

          if (llvm::isa<clang::CXXThisExpr>(clean(object))) {
            // `this` is every field of the object, as a method of it borrows each.
            if (const auto* record = method->getParent()->getDefinition()) {
              llvm::SmallVector<const clang::FieldDecl*, 8> fields;

              recordFields(*record, fields);
              for (const auto* field : fields) {
                input.places.push_back({.variable = field});
              }
            }
          } else {
            input.places = invalidationTargets(*object, current);
          }

          result.push_back(std::move(input));
        }

        const auto offset = argumentOffset(call);

        for (unsigned index = 0; index < callee->getNumParams() && index + offset < call.getNumArgs(); ++index) {
          const auto* parameter = callee->getParamDecl(index);
          const auto type = parameter->getType();
          if ((!type->isReferenceType() && !type->isPointerType()) || sharedType(type)) {
            continue;
          }

          const auto* argument = call.getArg(index + offset);
          call_input input{.argument = argument, .places = {}, .exclusive = exclusiveParameter(*parameter)};

          if (type->isReferenceType()) {
            input.places = invalidationTargets(*argument, current);
          } else {
            for (const auto& source : value(argument, current).values) {
              if (source.variable != nullptr) {
                input.places.push_back({.variable = source.variable, .level = source.storage, .path = source.path, .designated = standsForInput(source), .select = source.select});
              }
            }
          }

          result.push_back(std::move(input));
        }

        return result;
      }

      // Whether one place lies inside the object at another.
      static bool inside(const object_place& inner, const object_place& outer) {
        if (inner.variable != outer.variable || inner.designated != outer.designated || (inner.designated && !sameDesignation(inner.select, outer.select))) {
          return false;
        }

        return std::max(inner.level, storage_kind::object) >= std::max(outer.level, storage_kind::object) && within(inner.path, outer);
      }

      // A callee assumes that what it may mutate overlaps none of its other inputs, which Rust guarantees
      // by lending one exclusive borrow at a time. Nor may a view it receives point into storage that the
      // call itself invalidates.
      void checkOverlap(const clang::CallExpr& call, llvm::ArrayRef<call_input> inputs, const state& current) {
        // Once per pair, at the later argument, which is never the receiver.
        for (std::size_t first = 0; first < inputs.size(); ++first) {
          for (std::size_t second = first + 1; second < inputs.size(); ++second) {
            if (!inputs[first].exclusive && !inputs[second].exclusive) {
              continue;
            }

            for (const auto& outer : inputs[first].places) {
              // A constant with static storage cannot change through any argument, as a Rust `&'static T`
              // cannot, so it overlaps nothing.
              if (constantGlobal(outer.variable)) {
                continue;
              }

              for (const auto& inner : inputs[second].places) {
                if (inside(inner, outer) || inside(outer, inner)) {
                  report(issue::overlap, inputs[second].argument->getExprLoc());
                }
              }
            }
          }
        }

        if (inputs.empty()) {
          return;
        }

        const auto offset = argumentOffset(call);

        for (unsigned index = offset; index < call.getNumArgs(); ++index) {
          for (const auto& source : value(call.getArg(index), current).values) {
            if (source.invalidated == &call) {
              report(issue::overlap, call.getArg(index)->getExprLoc(), &source);
            }
          }
        }
      }

      // A place inside the object a reference to const designates, reached through no further reference.
      [[nodiscard]] static bool constantReferent(const clang::ValueDecl& variable, const object_place& place) {
        const auto type = variable.getType();
        if (!type->isReferenceType() || !type.getNonReferenceType().isConstQualified()) {
          return false;
        }

        const auto direct = [](const projection& step) {
          return !step.dereference;
        };

        return std::ranges::all_of(place.path, direct) && std::ranges::all_of(place.select, direct);
      }

      [[nodiscard]] static bool constantGlobal(const clang::ValueDecl* variable) {
        const auto* global = llvm::dyn_cast_or_null<clang::VarDecl>(variable);

        return global != nullptr && global->hasGlobalStorage() && global->getType().isConstQualified() && !global->getType()->isReferenceType();
      }

      // A virtual call may reach any override, which the declaration describes for all of them.
      [[nodiscard]] static bool overridable(const clang::FunctionDecl& callee) {
        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(&callee);

        return method != nullptr && method->isVirtual() && !method->hasAttr<clang::FinalAttr>() && !method->getParent()->hasAttr<clang::FinalAttr>() && !method->getParent()->isLambda();
      }

      // Objects of a shared type, such as an allocator, keep every borrow they hand out valid whatever
      // is done through them, as a Rust type with interior mutability does through `&self`.
      [[nodiscard]] static bool sharedType(clang::QualType type) {
        const auto* record = recordOf(type.getNonReferenceType()->isPointerType() ? type.getNonReferenceType()->getPointeeType() : type.getNonReferenceType());

        return record != nullptr && sharedRecord(*record);
      }

      // Whether a reference or a pointer lets its holder mutate what it designates: a non-const object of
      // a type that is not shared. An opaque C object, whose type is never complete, is held as Rust's FFI
      // `*mut T` is: what is done through one handle to it invalidates nothing another handle borrows.
      [[nodiscard]] static bool mutableReferent(clang::QualType type) {
        clang::QualType pointee;

        if (type->isReferenceType()) {
          pointee = type.getNonReferenceType();
        } else if (type->isPointerType()) {
          pointee = type->getPointeeType();
        } else {
          return false;
        }

        return !pointee.isConstQualified() && !pointee->isFunctionType() && !sharedType(pointee) && !opaqueRecord(pointee);
      }

      // A record type no unit completes, as a C library's handle such as `lua_State`.
      [[nodiscard]] static bool opaqueRecord(clang::QualType type) {
        const auto* record = type->getAsRecordDecl();

        return record != nullptr && record->getDefinition() == nullptr;
      }

      // Whether a parameter lets the callee mutate what the argument designates.
      [[nodiscard]] static bool exclusiveParameter(const clang::ParmVarDecl& parameter) {
        return mutableReferent(parameter.getType());
      }

      // The fields through which a mutable borrow of an object reaches other objects it may mutate, as a
      // Rust `&mut T` reaches what a `&'a mut U` field of `T` designates.
      static void mutableReferenceFields(clang::QualType type, llvm::SmallVectorImpl<const clang::FieldDecl*>& output) {
        const auto* record = recordOf(type.getNonReferenceType());
        if (record == nullptr || !record->hasDefinition()) {
          return;
        }

        llvm::SmallVector<const clang::FieldDecl*, 8> fields;

        recordFields(*record->getDefinition(), fields);
        for (const auto* field : fields) {
          if (mutableReferent(field->getType())) {
            output.push_back(field);
          }
        }
      }

      // What an exclusive input reaches through its mutable references, past the part `select` names,
      // as a Rust `&mut` reaches through each `&mut` field in turn, up to the dereference bound.
      void reachedThrough(const loans& actual, const field_path& select, clang::QualType holder, const object_place& input, unsigned depth, const state& current, llvm::SmallVectorImpl<invalidation>& output) {
        llvm::SmallVector<const clang::FieldDecl*, 4> fields;

        mutableReferenceFields(holder, fields);
        for (const auto* field : fields) {
          auto step = select;

          step.push_back({.field = field, .level = storage_kind::object});
          auto target = input;

          target.select = step;
          for (const auto& designation : ofType(selectedAlong(actual, step, current), designatedTypeOf(*input.variable, step)).values) {
            if (const auto place = placeWithin(designation, target)) {
              output.push_back({.target = *place, .range = owned_storage});
            }
          }

          if (depth > 1) {
            const auto type = field->getType();

            step.push_back({.level = storage_kind::object, .dereference = true});
            reachedThrough(actual, step, type->isPointerType() ? type->getPointeeType() : type.getNonReferenceType(), input, depth - 1, current, output);
          }
        }
      }

      // Whether a call initializes a range loop's `begin` iterator.
      [[nodiscard]] bool rangeBegin(const clang::CallExpr& call) const {
        auto parents = context_.getParents(call);

        // The call reaches its variable through the compiler's temporaries.
        while (parents.size() == 1) {
          const auto* expression = parents[0].get<clang::Expr>();
          if (expression == nullptr || !(llvm::isa<clang::ImplicitCastExpr>(expression) || llvm::isa<clang::ExprWithCleanups>(expression) || llvm::isa<clang::MaterializeTemporaryExpr>(expression) || llvm::isa<clang::CXXBindTemporaryExpr>(expression) || llvm::isa<clang::CXXConstructExpr>(expression))) {
            break;
          }

          parents = context_.getParents(*expression);
        }

        const auto* variable = parents.size() == 1 ? parents[0].get<clang::VarDecl>() : nullptr;
        if (variable == nullptr) {
          return false;
        }

        const auto declarations = context_.getParents(*variable);
        const auto* declaration = declarations.size() == 1 ? declarations[0].get<clang::DeclStmt>() : nullptr;
        if (declaration == nullptr) {
          return false;
        }

        const auto loops = context_.getParents(*declaration);
        const auto* loop = loops.size() == 1 ? loops[0].get<clang::CXXForRangeStmt>() : nullptr;

        return loop != nullptr && loop->getBeginStmt() == declaration;
      }

      // A project function known by its declaration alone: any but a closure or a member the compiler
      // writes, whose bodies their callers see.
      [[nodiscard]] bool declaredCall(const clang::FunctionDecl& callee) const {
        const auto& sources = context_.getSourceManager();

        return !transparent(&callee) && !rawFunction(callee) && !sources.isInSystemHeader(sources.getExpansionLoc(callee.getLocation())) && !libraryFunction(callee);
      }

      // A project call whose body its callers do not see may free or move what its exclusive inputs own,
      // as a Rust callee may through each `&mut` it receives. A method of a library type other than the
      // standard library's, whose types are modeled, lends its receiver the same way, which a
      // copy-on-write type's detach needs; what the library's functions do to their other inputs stays
      // outside the analysis.
      void applyDeclaredInvalidations(const clang::CallExpr& call, state& current) {
        const auto* callee = call.getDirectCallee();
        const auto& sources = context_.getSourceManager();

        if (callee == nullptr || standardDeclaration(*callee) || rawFunction(*callee)) {
          return;
        }

        const bool library = sources.isInSystemHeader(sources.getExpansionLoc(callee->getLocation())) || libraryFunction(*callee);
        // A copy-on-write container detaches on its first non-const access, so the `end` a range loop
        // or a lookup asks for after `begin` or `find` moves nothing.
        if (library && callee->getIdentifier() != nullptr && (callee->getName() == "end" || callee->getName() == "cend")) {
          return;
        }

        // A range loop calls `begin` before `end`, though clang's CFG lists the `begin` after: the
        // detach it may do comes before the `end` exists.
        if (library && rangeBegin(call)) {
          return;
        }

        llvm::SmallVector<invalidation, 8> places;
        // The receiver's own places. A call through a reference or a pointer reborrows what it designates,
        // as a Rust `&mut` does, so it invalidates other borrows of those objects, not that variable's.
        llvm::SmallVector<invalidation, 8> received;
        // What the receiver reaches through its own mutable references it borrows exclusively, as a Rust
        // `&mut` field is: the call may invalidate other borrows of those objects, not the receiver's.
        llvm::SmallVector<invalidation, 8> reached;
        llvm::SmallVector<const clang::FieldDecl*, 4> fields;
        const auto* method = llvm::dyn_cast<clang::CXXMethodDecl>(callee);
        if (const auto* object = receiver(call); object != nullptr && method != nullptr && method->isInstance() && !method->isConst() && !sharedType(objectType(*object))) {
          receiverPlaces(call, owned_storage, current, received);
          if (!library) {
            mutableReferenceFields(objectType(*object), fields);
          }

          for (const auto* field : fields) {
            const object_place target{.variable = field, .designated = true};
            const auto contents = withoutShared(receiverField(*callee, *object, *field, current));
            const auto type = field->getType();

            for (const auto& designation : ofType(contents, designatedTypeOf(*field, {})).values) {
              if (const auto place = placeWithin(designation, target)) {
                reached.push_back({.target = *place, .range = owned_storage});
              }
            }

            const field_path deeper{{.level = storage_kind::object, .dereference = true}};

            reachedThrough(contents, deeper, type->isPointerType() ? type->getPointeeType() : type.getNonReferenceType(), target, std::to_underlying(path_bound::dereferences) - 1, current, reached);
          }
        }

        if (library) {
          invalidateAll(received, &call, current);
          return;
        }

        const auto offset = argumentOffset(call);
        // What each pointer argument designates, with the variable it is lent through.
        llvm::SmallVector<std::pair<llvm::SmallVector<invalidation, 4>, const clang::ValueDecl*>, 2> lent_places;

        for (unsigned index = 0; index < callee->getNumParams() && index + offset < call.getNumArgs(); ++index) {
          const auto* parameter = callee->getParamDecl(index);
          if (!exclusiveParameter(*parameter)) {
            continue;
          }

          const auto* argument = call.getArg(index + offset);
          const auto actual = withoutShared(value(argument, current));
          const bool by_reference = parameter->getType()->isReferenceType();

          if (by_reference) {
            for (const auto& target : invalidationTargets(*argument, current)) {
              places.push_back({.target = target, .range = owned_storage});
            }
          } else {
            // A pointer lent by a variable reborrows it, as a receiver reached through it does: the
            // call ends other borrows of what it designates, never that variable's own.
            auto& lent = lent_places.emplace_back(llvm::SmallVector<invalidation, 4>{}, borrowerOf(argument)).first;

            for (const auto& source : actual.values) {
              if (source.variable != nullptr) {
                lent.push_back({.target = {.variable = source.variable, .level = source.storage, .path = source.path, .designated = standsForInput(source), .select = source.select}, .range = owned_storage});
              }
            }
          }

          // What the argument designates through its mutable references, as a callee that mutates through
          // them invalidates it: a pointer is dereferenced first. Like the receiver, the argument keeps
          // its own borrows of those objects, as a Rust `&mut` reborrows what its fields lend.
          llvm::SmallVector<invalidation, 4> designated;
          field_path select;

          if (!by_reference) {
            select.push_back({.level = storage_kind::object, .dereference = true});
          }

          const auto type = parameter->getType();

          reachedThrough(actual, select, by_reference ? type.getNonReferenceType() : type->getPointeeType(), {.variable = parameter, .level = storage_kind::inherited, .designated = true}, std::to_underlying(path_bound::dereferences), current, designated);

          if (!designated.empty()) {
            invalidateAll(designated, &call, current, false, by_reference ? ownVariable(argument) : borrowerOf(argument));
          }
        }

        if (!received.empty()) {
          invalidateAll(received, &call, current, false, receiverBorrower(call));
        }

        invalidateAll(places, &call, current);
        for (const auto& [lent, lender] : lent_places) {
          invalidateAll(lent, &call, current, false, lender);
        }

        if (!reached.empty()) {
          const auto* holder = receiverVariable(call);

          invalidateAll(reached, &call, current, false, holder != nullptr ? holder : receiverBorrower(call));
        }
      }

      // What a callee's input holds at a call: the argument for a parameter, or what the receiver holds at
      // a field. A variable the caller shares, like a by-reference capture, is the caller's own.
      std::optional<loans> actualInput(const clang::ValueDecl& input, const clang::CallExpr& call, const function_entry& callee, const state& current) {
        if (const auto* parameter = llvm::dyn_cast<clang::ParmVarDecl>(&input); parameter != nullptr && calleeParameter(*parameter, callee)) {
          const auto index = parameter->getFunctionScopeIndex() + argumentOffset(call);
          if (index >= call.getNumArgs()) {
            return std::nullopt;
          }

          return value(call.getArg(index), current);
        }

        if (const auto* field = llvm::dyn_cast<clang::FieldDecl>(&input)) {
          const auto* object = receiver(call);
          if (object == nullptr) {
            return std::nullopt;
          }

          return receiverField(*call.getDirectCallee(), *object, *field, current);
        }

        if (visibleVariable(&input)) {
          return readPlace(&input, current);
        }

        return std::nullopt;
      }

      // The objects a position inside what an input holds designates, through each of its dereferences.
      loans designatedBy(const loans& actual, const field_path& position, const state& current) {
        loans designations;
        auto contents = actual;
        field_path fields;
        bool designates = false;

        for (const auto& step : position) {
          if (!step.dereference) {
            fields.push_back(step);
            continue;
          }

          if (designates) {
            contents = referencedContents(designations, current);
          }

          designations = selected(contents, fields);
          fields.clear();
          designates = true;
        }

        return designations;
      }

      // Stores borrows held at positions inside what a callee's input holds, past at least one
      // dereference, into the objects those positions designate, which must have the type the callee's
      // part designates. Borrows that share the way there are stored together.
      void storeThrough(const loans& actual, const clang::ValueDecl& input, llvm::ArrayRef<origin> incoming, state& current) {
        llvm::SmallVector<std::pair<field_path, loans>, 4> groups;

        for (auto borrow : incoming) {
          std::size_t split = 0;

          for (std::size_t index = 0; index < borrow.held.size(); ++index) {
            split = borrow.held[index].dereference ? index + 1 : split;
          }

          if (split == 0) {
            continue;
          }

          field_path way(borrow.held.begin(), borrow.held.begin() + static_cast<std::ptrdiff_t>(split));

          borrow.held.erase(borrow.held.begin(), borrow.held.begin() + static_cast<std::ptrdiff_t>(split));
          auto found = std::ranges::find_if(groups, [&](const auto& group) {
            return group.first == way;
          });
          if (found == groups.end()) {
            found = groups.insert(groups.end(), {std::move(way), loans{}});
          }

          found->second.add(borrow);
        }

        for (const auto& [way, group] : groups) {
          const auto type = designatedTypeOf(input, field_path(way.begin(), std::prev(way.end())));
          auto where = writeTargets(ofType(designatedBy(actual, way, current), type), {});

          where.replaces = false;
          store(where, group, current);
        }
      }

      static void stampTemporary(loans& borrow, clang::SourceLocation location) {
        for (auto& source : borrow.values) {
          if (source.kind == origin_kind::temporary && source.borrow_site.isInvalid()) {
            source.borrow_site = location;
          }
        }
      }

      void applyInferredWrites(const clang::CallExpr& call, state& current) {
        const auto* known = transparentFunction(call);
        if (known == nullptr) {
          return;
        }

        // Several summary writes can land on one place, which then receives all of them.
        llvm::SmallVector<std::pair<write_targets, loans>, 2> updates;
        const auto update = [&](const write_targets& where, const loans& incoming) {
          for (const auto& target : where.places) {
            const auto found = std::ranges::find_if(updates, [&](const auto& entry) {
              return entry.first.places.front().variable == target.variable && entry.first.places.front().fields == target.fields;
            });
            if (found == updates.end()) {
              updates.emplace_back(write_targets{.places = {target}, .replaces = where.replaces}, incoming);
            } else {
              found->first.replaces = found->first.replaces && where.replaces;
              found->second.merge(incoming);
            }
          }
        };

        const auto whole = [](const clang::ValueDecl* variable) {
          return write_targets{.places = {{.variable = variable}}, .replaces = true};
        };

        for (const auto& write : known->summary.writes) {
          const auto* parameter = llvm::dyn_cast<clang::ParmVarDecl>(write.first);
          if (parameter != nullptr && calleeParameter(*parameter, *known)) {
            // An explicit in/out contract is handled above, including an empty loan set.
            if (outputParameter(*parameter)) {
              continue;
            }

            const auto index = parameter->getFunctionScopeIndex() + argumentOffset(call);
            if (index < call.getNumArgs()) {
              update(writeTargets(reference(call.getArg(index), current), targets(call.getArg(index), current)), instantiate(write.second, call, current));
            }
          } else if (llvm::isa<clang::VarDecl>(write.first)) {
            if (visibleVariable(write.first)) {
              update(whole(write.first), instantiate(write.second, call, current));
            }
          } else if (const auto* object = receiver(call)) {
            if (llvm::isa<clang::CXXThisExpr>(clean(object))) {
              update(whole(write.first), instantiate(write.second, call, current));
            } else if (const auto* field = llvm::dyn_cast<clang::FieldDecl>(write.first)) {
              // The receiver's field lies at that field of each place the receiver can have.
              const bool captured = capturedReceiver(*call.getDirectCallee(), field);
              auto places = captured ? capturedThis(*call.getDirectCallee(), *object, current) : objectReference(*object, current);

              for (auto& source : places.values) {
                project(source, *field);
              }

              update(writeTargets(places, captured ? llvm::ArrayRef<const clang::ValueDecl*>{} : llvm::ArrayRef<const clang::ValueDecl*>{objectTargets(*object, current)}), instantiate(write.second, call, current));
            }
          }
        }

        for (auto& [where, incoming] : updates) {
          stampTemporary(incoming, call.getExprLoc());
          store(where, incoming, current);
        }

        // What the callee wrote into objects its inputs designate lands in what the actual inputs designate.
        for (const auto& [input, written] : known->summary.designated) {
          const auto actual = actualInput(*input, call, *known, current);
          if (!actual) {
            continue;
          }

          auto incoming = instantiate(written, call, current);

          stampTemporary(incoming, call.getExprLoc());
          storeThrough(*actual, *input, incoming.values, current);
        }
      }

      void assign(const clang::Expr& expression, state& current) {
        const auto* binary = llvm::dyn_cast<clang::BinaryOperator>(&expression);
        const auto* operation = llvm::dyn_cast<clang::CXXOperatorCallExpr>(&expression);
        if (binary == nullptr && (operation == nullptr || operation->getNumArgs() != 2)) {
          return;
        }

        const auto* left = binary != nullptr ? binary->getLHS() : operation->getArg(0);
        const auto* right = binary != nullptr ? binary->getRHS() : operation->getArg(1);

        if (transfersAllocation(left->getType())) {
          transferOwnership(movedFrom(right), targets(left, current), storage_kind::data, current);
        }

        if (const auto* member = llvm::dyn_cast<clang::MemberExpr>(clean(left))) {
          if (const auto* field = llvm::dyn_cast<clang::FieldDecl>(member->getMemberDecl()); field != nullptr && staticField(*field)) {
            checkStatic(value(right, current), right->getBeginLoc());
            return;
          }
        }

        if (!containsViews(left->getType())) {
          return;
        }

        auto incoming = viewType(left->getType()) ? value(right, current) : copiedValue(right, current);

        for (auto& source : incoming.values) {
          markBorrowSite(source, right->getBeginLoc());
        }

        // A library object keeps what it is assigned in its own layout.
        store(writeTargets(reference(left, current), targets(left, current)), operation != nullptr && libraryRecord(left->getType()) ? unplaced(incoming) : incoming, current);
      }

      void transfer(const clang::CFGBlock& block, state& current) {
        evaluating_ = nullptr;
        applied_.clear();

        for (const auto& element : block) {
          if (const auto initialized = element.getAs<clang::CFGInitializer>()) {
            const auto* initializer = initialized->getInitializer();
            // A member of an anonymous union or struct is initialized as the record's own field.
            if (initializer->isMemberInitializer() || initializer->isIndirectMemberInitializer()) {
              const auto* field = initializer->isMemberInitializer() ? initializer->getMember() : initializer->getIndirectMember()->getAnonField();
              if (staticField(*field)) {
                checkStatic(value(initializer->getInit(), current), initializer->getSourceLocation());
              } else if (containsViews(field->getType())) {
                auto incoming = field->getType()->isReferenceType() ? reference(initializer->getInit(), current) : value(initializer->getInit(), current);

                for (auto& source : incoming.values) {
                  markBorrowSite(source, initializer->getInit()->getBeginLoc());
                }

                checkRetention(*field, incoming, initializer->getSourceLocation());
                current.values[field] = withoutInternal(*field, std::move(incoming));
                current.written.insert(field);
              }

              if (transfersAllocation(field->getType())) {
                transferOwnership(movedFrom(initializer->getInit()), {field}, storage_kind::data, current);
              }
            } else if (initializer->isBaseInitializer() || initializer->isDelegatingInitializer()) {
              initializeSubobject(*initializer, current);
            }
          }

          if (const auto lifetime = element.getAs<clang::CFGLifetimeEnds>()) {
            const auto* variable = lifetime->getVarDecl();
            if (!llvm::isa<clang::ParmVarDecl>(variable)) {
              const auto* trigger = lifetime->getTriggerStmt();
              if (trigger == nullptr) {
                trigger = function_.getBody();
              }

              invalidate({.variable = variable}, trigger, current, true);
            }
          }

          if (const auto destructor = element.getAs<clang::CFGAutomaticObjDtor>()) {
            const auto* var = destructor->getVarDecl();
            const auto* trigger = destructor->getTriggerStmt();
            if (trigger == nullptr) {
              trigger = function_.getBody();
            }

            // Drop check (BC-40..42): a non-trivial destructor observing borrowed data requires those
            // borrows to remain valid until destruction runs (deferred until after explicit uses report).
            if (reporting_ && hasDestructorDependency(var->getType())) {
              const auto& sources = context_.getSourceManager();
              const auto var_loc = sources.getExpansionLoc(var->getLocation());

              for (const auto& source : current.held(var).values) {
                const bool container_realloc = source.storage >= storage_kind::data && source.variable != nullptr && (transfersAllocation(source.variable->getType()) || standardType(source.variable->getType(), "basic_string"));
                if (source.invalidated != nullptr && (source.destroyed || container_realloc)) {
                  drop_checks_.push_back({.location = source.invalidated->getEndLoc(), .source = source, .trigger = trigger});
                } else if (source.kind == origin_kind::local && source.variable != nullptr && source.variable != var) {
                  if (const auto* target_var = llvm::dyn_cast<clang::VarDecl>(source.variable);
                      target_var != nullptr && !llvm::isa<clang::ParmVarDecl>(target_var) && !target_var->hasGlobalStorage()) {
                    const auto target_loc = sources.getExpansionLoc(target_var->getLocation());
                    if (var_loc.isValid() && target_loc.isValid() && sources.isBeforeInTranslationUnit(var_loc, target_loc)) {
                      drop_checks_.push_back({.location = trigger->getEndLoc(), .source = source, .trigger = trigger});
                    }
                  }
                }
              }
            }

            // If a std::shared_ptr has live co-owners (e.g. retained in a queue), transfer its heap
            // allocation borrows to those co-owners before destroying this handle.
            if (standardType(var->getType(), "shared_ptr")) {
              if (const auto found = current.co_owners.find(var); found != current.co_owners.end() && !found->second.empty()) {
                llvm::SmallVector<const clang::ValueDecl*, 4> destinations(found->second.begin(), found->second.end());

                transferOwnership(var, destinations, storage_kind::data, current);
              }
            }

            invalidate({.variable = var}, trigger, current, true);
            // Remove this destroyed variable as a co-owner of any other shared_ptr.
            for (auto& entry : current.co_owners) {
              entry.second.erase(var);
            }
          }

          const auto statement = element.getAs<clang::CFGStmt>();
          if (!statement) {
            continue;
          }

          const auto* node = statement->getStmt();

          write_site_ = node->getBeginLoc();
          if (const auto* root = expressionRoot(*node); root != evaluating_) {
            evaluating_ = root;
            applied_.clear();
          }

          checkPointerAccesses(*node, current);
          if (const auto* declaration = llvm::dyn_cast<clang::DeclStmt>(node)) {
            for (const auto* entry : declaration->decls()) {
              const auto* variable = llvm::dyn_cast<clang::VarDecl>(entry);
              if (variable == nullptr || !variable->hasInit()) {
                continue;
              }

              if (variable->getType()->isReferenceType()) {
                current.references[variable] = reference(variable->getInit(), current);
                stampTemporary(current.references[variable], variable->getLocation());
              }

              auto incoming = value(variable->getInit(), current);

              stampTemporary(incoming, variable->getLocation());
              current.values[variable] = incoming;
              if (transfersAllocation(variable->getType())) {
                transferOwnership(movedFrom(variable->getInit()), {variable}, storage_kind::data, current);
              }

              if (standardType(variable->getType(), "shared_ptr")) {
                if (const auto* source_owner = place(variable->getInit()); source_owner != nullptr && source_owner != variable && standardType(source_owner->getType(), "shared_ptr")) {
                  current.co_owners[source_owner].insert(variable);
                }
              }
            }
          } else if (const auto* returned = llvm::dyn_cast<clang::ReturnStmt>(node)) {
            checkReturn(*returned, current);
          } else if (const auto* construction = llvm::dyn_cast<clang::CXXConstructExpr>(node)) {
            for (const auto* argument : construction->arguments()) {
              checkUse(value(argument, current), *construction);
            }
          } else if (const auto* call = llvm::dyn_cast<clang::CallExpr>(node)) {
            applyCall(*call, current);
          } else if (const auto* thrown = llvm::dyn_cast<clang::CXXThrowExpr>(node)) {
            // Unwinding destroys all locals declared inside enclosing scopes up to the innermost try block.
            auto parent_node = clang::DynTypedNode::create(*thrown);
            llvm::SmallVector<const clang::CompoundStmt*, 4> scopes;

            while (true) {
              const auto parents = context_.getParents(parent_node);
              if (parents.empty()) {
                break;
              }

              parent_node = parents[0];
              if (const auto* compound = parent_node.get<clang::CompoundStmt>()) {
                scopes.push_back(compound);
              }

              if (parent_node.get<clang::CXXTryStmt>() != nullptr) {
                for (const auto* scope : scopes) {
                  for (const auto* child : scope->body()) {
                    if (const auto* decl_stmt = llvm::dyn_cast<clang::DeclStmt>(child)) {
                      for (const auto* entry : decl_stmt->decls()) {
                        if (const auto* local_var = llvm::dyn_cast<clang::VarDecl>(entry); local_var != nullptr && !local_var->hasGlobalStorage()) {
                          invalidate({.variable = local_var}, thrown, current, true);
                        }
                      }
                    }
                  }
                }

                break;
              }
            }
          } else if (const auto* operation = llvm::dyn_cast<clang::BinaryOperator>(node)) {
            if (operation->isAssignmentOp()) {
              assign(*operation, current);
            }
          }
        }
      }
    };
  }

  struct lifetime_analysis::implementation {
    inference_cache cache;
  };

  lifetime_analysis::lifetime_analysis(lifetime_options options)
      : implementation_(std::make_unique<implementation>()),
        errors_(options.errors),
        check_lifetime_(options.check_lifetime),
        check_bounds_(options.check_bounds),
        check_safety_(options.check_safety) {}

  lifetime_analysis::~lifetime_analysis() = default;

  void lifetime_analysis::beginTranslationUnit() {
    reported_.clear();
    implementation_->cache.clear();
    clearTypeCaches();
  }

  void lifetime_analysis::analyze(const clang::FunctionDecl& function, clang::ASTContext& context) {
    if (const auto* definition = function.getDefinition()) {
      add(*definition, context);
    }
  }

  namespace {
    bool containsTryStmt(const clang::Stmt* root) {
      if (root == nullptr) {
        return false;
      }

      llvm::SmallVector<const clang::Stmt*, 32> stack{root};

      while (!stack.empty()) {
        const auto* current = stack.pop_back_val();
        if (current == nullptr || llvm::isa<clang::LambdaExpr>(current)) {
          continue;
        }

        if (llvm::isa<clang::CXXTryStmt>(current)) {
          return true;
        }

        for (const auto* child : current->children()) {
          if (child != nullptr) {
            stack.push_back(child);
          }
        }
      }

      return false;
    }
  }

  void lifetime_analysis::add(const clang::FunctionDecl& definition, clang::ASTContext& context) {
    if (definition.getBody() == nullptr || definition.isDependentContext()) {
      return;
    }

    clang::CFG::BuildOptions options;

    options.AddInitializers = true;
    options.AddImplicitDtors = true;
    options.AddTemporaryDtors = true;
    options.AddLifetime = true;
    options.AddEHEdges = containsTryStmt(definition.getBody());
    auto graph = clang::CFG::buildCFG(&definition, definition.getBody(), &context, options);
    if (!graph) {
      if (containsViews(definition.getReturnType())) {
        auto& diagnostics = context.getDiagnostics();
        const auto id = diagnostics.getCustomDiagID(errors_ ? clang::DiagnosticsEngine::Error : clang::DiagnosticsEngine::Warning, "cannot analyze borrowed result [tbc-missing-contract]");

        diagnostics.Report(definition.getLocation(), id);
      }

      return;
    }

    auto entry = std::make_unique<function_entry>();

    entry->definition = &definition;
    entry->graph = std::move(graph);
    auto& cache = implementation_->cache;
    if (cache.functions.try_emplace(definition.getCanonicalDecl(), std::move(entry)).second) {
      cache.order.push_back(definition.getCanonicalDecl());
    }
  }

  void lifetime_analysis::finishTranslationUnit(clang::ASTContext& context) {
    auto& cache = implementation_->cache;
    // Calls reach closures and compiler-written members the matcher never visits, such as a defaulted
    // member of a class a module exports. Their callers see their bodies, so each is analyzed; any
    // other callee is known by its declaration. The order grows while it is walked, so discovery is
    // transitive.
    const auto& sources = context.getSourceManager();
    llvm::DenseMap<const clang::FunctionDecl*, llvm::SmallVector<const clang::FunctionDecl*, 4>> calls;

    for (std::size_t index = 0; index < cache.order.size(); ++index) {
      const auto* caller = cache.order[index];
      const auto& graph = *cache.functions.find(caller)->second->graph;

      for (const auto* block : graph) {
        for (const auto& element : *block) {
          const auto statement = element.getAs<clang::CFGStmt>();
          if (!statement) {
            continue;
          }

          const clang::FunctionDecl* callee = nullptr;

          if (const auto* call = llvm::dyn_cast<clang::CallExpr>(statement->getStmt())) {
            callee = call->getDirectCallee();
          } else if (const auto* construct = llvm::dyn_cast<clang::CXXConstructExpr>(statement->getStmt())) {
            callee = constructorOf(*construct);
          }

          const auto* definition = callee != nullptr ? callee->getDefinition() : nullptr;
          if (definition != nullptr && transparentCallee(definition) && !cache.functions.contains(definition->getCanonicalDecl()) && !sources.isInSystemHeader(sources.getExpansionLoc(definition->getLocation()))) {
            add(*definition, context);
          }

          if (definition != nullptr && cache.functions.contains(definition->getCanonicalDecl())) {
            calls[caller].push_back(definition->getCanonicalDecl());
          }
        }
      }
    }

    // Callees first: a caller analyzed after the summaries it reads is rarely requeued, and every
    // requeue repeats its whole analysis. A cycle is entered at an arbitrary member.
    llvm::SmallVector<const clang::FunctionDecl*, 32> postorder;
    llvm::DenseSet<const clang::FunctionDecl*> seen;
    llvm::SmallVector<std::pair<const clang::FunctionDecl*, unsigned>, 32> path;

    for (const auto* root : cache.order) {
      if (!seen.insert(root).second) {
        continue;
      }

      path.emplace_back(root, 0U);
      while (!path.empty()) {
        const auto [node, next] = path.back();
        const auto found = calls.find(node);
        if (found != calls.end() && next < found->second.size()) {
          ++path.back().second;
          if (const auto* callee = found->second[next]; seen.insert(callee).second) {
            path.emplace_back(callee, 0U);
          }

          continue;
        }

        postorder.push_back(node);
        path.pop_back();
      }
    }

    // Only the summaries of closures and compiler-written members are read by their callers, so only
    // they are solved before the functions that call them are checked.
    llvm::SmallVector<const clang::FunctionDecl*, 32> work;

    for (const auto* key : llvm::reverse(postorder)) {
      auto& entry = *cache.functions.find(key)->second;
      if (transparentCallee(entry.definition)) {
        work.push_back(key);
        entry.queued = true;
      }
    }

    // Summaries grow monotonically; dependency requeueing also solves recursive calls.
    while (!work.empty()) {
      const auto* key = work.pop_back_val();
      auto& entry = *cache.functions.find(key)->second;

      entry.queued = false;
      function_analysis analysis(*entry.definition, context, errors_, reported_, cache);
      const auto inferred = analysis.run(*entry.graph);
      if (entry.summary.merge(inferred)) {
        for (const auto* dependent : entry.dependents) {
          auto& next = *cache.functions.find(dependent)->second;
          if (!next.queued && transparentCallee(next.definition)) {
            next.queued = true;
            work.push_back(dependent);
          }
        }
      }
    }

    llvm::SmallVector<function_entry*, 32> ordered;

    for (const auto* key : cache.order) {
      ordered.push_back(cache.functions.find(key)->second.get());
    }

    std::ranges::stable_sort(ordered, [&](const auto* left, const auto* right) {
      return context.getSourceManager().isBeforeInTranslationUnit(left->definition->getBeginLoc(), right->definition->getBeginLoc());
    });

    for (const auto* entry : ordered) {
      if (check_lifetime_) {
        function_analysis analysis(*entry->definition, context, errors_, reported_, cache);

        analysis.run(*entry->graph, true);
        checkAccessValidity(*entry->definition, *entry->graph, context, {.errors = errors_, .check_bounds = check_bounds_, .safe_subset = check_safety_}, reported_);
        checkExclusiveBorrowsAndMoves(*entry->definition, *entry->graph, context, errors_, reported_, check_safety_);
      } else if (check_bounds_) {
        checkAccessValidity(*entry->definition, *entry->graph, context, {.errors = errors_, .check_bounds = true, .safe_subset = check_safety_}, reported_);
      }
    }
  }
}
