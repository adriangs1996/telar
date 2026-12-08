#include "tbc/view.hpp"

#include <algorithm>
#include <array>
#include <cstddef>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <variant>
#include <vector>

namespace standard {
  void observe(std::string_view text) {
    static_cast<void>(text.size());
  }

  void observeChars(const char* text) {
    static_cast<void>(text);
  }

  struct record {
    std::string_view text;
  };

  std::optional<std::string_view> lookup(std::string_view text) {
    return text;
  }

  struct node {
    int value = 0;
  };
}

// CASE: std.optional_arrow_escape
// PAIR: std.optional_arrow
// SOURCE: lib/ebnf/tests/lifetime_test.cpp :: getText
// STATUS: implemented
// CONTRACT: std::optional::operator-> points into the optional's own storage, like operator*.
// SCENARIO: The pointer into a local optional is returned.
const std::string_view* optionalArrowEscape() {
  const std::optional<std::string_view> maybe{"x"};
  return maybe.operator->(); // expected-error [tbc-dangling-borrow]
}

// END CASE

// CASE: std.optional_arrow_read
// PAIR: std.optional_arrow
// SOURCE: lib/ebnf/tests/lifetime_test.cpp :: getText
// STATUS: implemented
// CONTRACT: A member read through operator-> of a temporary optional is valid within its full expression.
// SCENARIO: The ebnf tests read getText(rule)->data(); accept.
void optionalArrowRead(std::string_view text) {
  standard::observeChars(standard::lookup(text)->data());
}

// END CASE

// CASE: std.unique_get_escape
// PAIR: std.unique_get
// SOURCE: lib/base/memory/allocators/allocators.cppm :: historical: Owned
// STATUS: implemented
// CONTRACT: unique_ptr::get points into storage that the owner releases when it dies.
// SCENARIO: The pointer from a local owner is returned.
const standard::record* uniqueGetEscape(std::string_view text) {
  const auto owner = std::make_unique<standard::record>(standard::record{text});
  return owner.get(); // expected-error [tbc-dangling-borrow]
}

// END CASE

// CASE: std.unique_get_read
// PAIR: std.unique_get
// SOURCE: lib/base/memory/allocators/allocators.cppm :: historical: Owned
// STATUS: implemented
// CONTRACT: Contents read through a smart pointer borrow what the owned object borrows.
// SCENARIO: The owned record's text outlives the owner; accept.
std::string_view uniqueGetRead(std::string_view text) {
  const auto owner = std::make_unique<standard::record>(standard::record{text});
  return owner->text;
}

// END CASE

// CASE: std.value_or_dangling
// PAIR: std.value_or
// SOURCE: src/cli/commands/hook/hook.cpp :: optionalText
// STATUS: implemented
// CONTRACT: value_or copies a contained view, keeping that view's dependency.
// SCENARIO: The contained view's source dies before the copy is read.
void valueOrDangling() {
  std::string_view result;
  {
    const std::string owner = "abc";
    const std::optional<std::string_view> maybe{owner};
    result = maybe.value_or("x");
  } // expected-error [tbc-invalidated-borrow]
  standard::observe(result);
}

// END CASE

// CASE: std.value_or_temporary
// PAIR: std.value_or
// SOURCE: src/cli/commands/hook/hook.cpp :: optionalText
// STATUS: implemented
// CONTRACT: value_or on a temporary optional does not borrow the temporary optional.
// SCENARIO: The copied view outlives the optional that held it; accept.
void valueOrTemporary(std::string_view text) {
  const auto result = standard::lookup(text).value_or("");
  standard::observe(result);
}

// END CASE

// CASE: std.iterator_invalidated
// PAIR: std.iterator
// SOURCE: lib/config/runtime/runtime.cppm :: AgentManifests::tryAdd
// STATUS: implemented
// CONTRACT: A vector iterator points into the vector's storage, which growth may reallocate.
// SCENARIO: push_back can invalidate the iterator before it is dereferenced.
void iteratorInvalidated() {
  std::vector<std::string_view> values{"a"};
  const auto first = values.begin();
  values.push_back("b"); // expected-error [tbc-invalidated-borrow]
  standard::observe(*first);
}

// END CASE

// CASE: std.iterator_range_for
// PAIR: std.iterator
// SOURCE: lib/config/runtime/runtime.cppm :: AgentManifests::tryAdd
// STATUS: implemented
// CONTRACT: Dereferencing an iterator designates the element, not the iterator object.
// SCENARIO: A range-for element and a pointer to it come from the caller's vector; accept.
const std::string_view* iteratorRangeFor(const std::vector<std::string_view>& values) {
  for (const auto& item : values) {
    standard::observe(item);
    return &item;
  }
  return nullptr;
}

// END CASE

// CASE: std.element_escape
// PAIR: std.element
// SOURCE: lib/base/text/json/json.cppm :: JsonNode::find
// STATUS: implemented
// CONTRACT: An element reference from a range-for borrows the iterated container.
// SCENARIO: A pointer to an element of a local vector is returned.
const std::string_view* elementEscape() {
  const std::vector<std::string_view> values{"a"};
  for (const auto& item : values) {
    return &item; // expected-error [tbc-dangling-borrow]
  }
  return nullptr;
}

// END CASE

// CASE: std.initializer_list_copy
// PAIR: std.element
// SOURCE: lib/base/text/json/json.cppm :: JsonNode::find
// STATUS: implemented
// CONTRACT: A container copies an initializer list instead of borrowing its backing array.
// SCENARIO: Elements built from an initializer list are read after the list's full expression; accept.
void initializerListCopy(std::string_view text) {
  const std::vector<std::string_view> values{text};
  standard::observe(*values.begin());
}

// END CASE

// CASE: std.find_escape
// PAIR: std.algorithm
// SOURCE: lib/base/diagnostics/diagnostics.cppm :: LimitLedger
// STATUS: implemented
// CONTRACT: An iterator returned by an algorithm comes from its iterator arguments.
// SCENARIO: The found element of a local vector is returned as a view.
std::string_view findEscape() {
  const std::vector<std::string> owners{"a", "b"};
  const auto found = std::find(owners.begin(), owners.end(), "b");
  return *found; // expected-error [tbc-dangling-borrow]
}

// END CASE

// CASE: std.find_parameter
// PAIR: std.algorithm
// SOURCE: lib/base/diagnostics/diagnostics.cppm :: LimitLedger
// STATUS: implemented
// CONTRACT: A needle argument does not become part of the found iterator's dependency.
// SCENARIO: The found element comes from the caller's vector and a temporary needle; accept.
std::string_view findParameter(const std::vector<std::string>& owners) {
  const auto found = std::find(owners.begin(), owners.end(), std::string{"b"});
  return found == owners.end() ? std::string_view{} : std::string_view{*found};
}

// END CASE

// CASE: std.exchange_dangling
// PAIR: std.exchange
// SOURCE: lib/base/memory/sensitive/sensitive.cppm :: SensitiveAllocation
// STATUS: implemented
// CONTRACT: std::exchange returns a copy of its object's previous value.
// SCENARIO: The previous view's source dies before it is read.
void exchangeDangling() {
  std::string_view previous;
  {
    const std::string owner = "abc";
    std::string_view slot = owner;
    previous = std::exchange(slot, "x");
  } // expected-error [tbc-invalidated-borrow]
  standard::observe(previous);
}

// END CASE

// CASE: std.exchange_live
// PAIR: std.exchange
// SOURCE: lib/base/memory/sensitive/sensitive.cppm :: SensitiveAllocation
// STATUS: implemented
// CONTRACT: An exchanged previous value may be read while its source is alive.
// SCENARIO: The source outlives the read; accept.
void exchangeLive(std::string_view text) {
  std::string_view slot = text;
  standard::observe(std::exchange(slot, "next"));
}

// END CASE

// CASE: std.get_if_escape
// PAIR: std.get_if
// SOURCE: src/runtime/traffic/proxy/authenticate/authenticate.cppm :: ProxyDecision
// STATUS: implemented
// CONTRACT: std::get_if points into the variant passed by address.
// SCENARIO: A pointer into a local variant is returned.
const std::string_view* getIfEscape() {
  const std::variant<std::string_view, int> value{"x"};
  return std::get_if<std::string_view>(&value); // expected-error [tbc-dangling-borrow]
}

// END CASE

// CASE: std.get_if_parameter
// PAIR: std.get_if
// SOURCE: src/runtime/traffic/proxy/authenticate/authenticate.cppm :: ProxyDecision
// STATUS: implemented
// CONTRACT: A pointer into a caller's variant may outlive the call.
// SCENARIO: The variant belongs to the caller; accept.
const std::string_view* getIfParameter(const std::variant<std::string_view, int>& value) {
  return std::get_if<std::string_view>(&value);
}

// END CASE

// CASE: std.map_escape
// PAIR: std.map
// SOURCE: src/cli/commands/hooks/command/command.cppm :: Object::find
// STATUS: implemented
// CONTRACT: Associative containers are tracked like other standard containers.
// SCENARIO: A view into a local map's string is returned.
std::string_view mapEscape() {
  const std::map<int, std::string> owners{{1, "a"}};
  return owners.find(1)->second; // expected-error [tbc-dangling-borrow]
}

// END CASE

// CASE: std.map_view
// PAIR: std.map
// SOURCE: src/cli/commands/hooks/command/command.cppm :: Object::find
// STATUS: implemented
// CONTRACT: A view stored in a map keeps its own source rather than the map.
// SCENARIO: The mapped view outlives the local map; accept.
std::string_view mapView(std::string_view text) {
  const std::map<int, std::string_view> values{{1, text}};
  return values.at(1);
}

// END CASE

// CASE: std.function_dangling
// PAIR: std.function
// SOURCE: src/runtime/workers/request_worker/request_worker.cppm :: RequestWorker::run
// STATUS: implemented
// CONTRACT: A std::function keeps the borrows of the callable it wraps.
// SCENARIO: The stored callback is invoked after its captured owner dies.
void functionDangling() {
  std::function<void()> callback;
  {
    const std::string owner = "abc";
    callback = [&owner] {
      standard::observe(owner);
    };
  } // expected-error [tbc-invalidated-borrow]
  callback();
}

// END CASE

// CASE: std.function_live
// PAIR: std.function
// SOURCE: src/runtime/workers/request_worker/request_worker.cppm :: RequestWorker::run
// STATUS: implemented
// CONTRACT: A stored callback may run while its captures are alive.
// SCENARIO: The owner outlives the invocation; accept.
void functionLive() {
  const std::string owner = "abc";
  const std::function<void()> callback = [&owner] {
    standard::observe(owner);
  };
  callback();
}

// END CASE

// CASE: std.converted_owner_escape
// PAIR: std.converted_owner
// SOURCE: lib/git/checkout/checkout.cppm :: LinkedWorktree
// STATUS: implemented
// CONTRACT: A wrapper whose element is a view borrows an owner converted into that element.
// SCENARIO: An optional view of a local string is returned.
std::optional<std::string_view> convertedOwnerEscape() {
  const std::string owner = "abc";
  return std::optional<std::string_view>{owner}; // expected-error [tbc-dangling-borrow]
}

// END CASE

// CASE: std.converted_owner_copied
// PAIR: std.converted_owner
// SOURCE: lib/git/checkout/checkout.cppm :: LinkedWorktree
// STATUS: implemented
// CONTRACT: An owner stored in an owning element of a pair is copied, not borrowed.
// SCENARIO: Only the first element is a view; the temporary string fills the owned second element; accept.
std::pair<std::string_view, std::string> convertedOwnerCopied(std::string_view text) {
  return std::pair<std::string_view, std::string>{text, std::string{"owned"}};
}

// END CASE

// CASE: std.range_copy
// PAIR: std.range_construction
// SOURCE: src/gui/foundation/fonts/tests/font_fixture/font_fixture.cppm :: FontFixture::read
// STATUS: implemented
// CONTRACT: A container built from an iterator range copies the designated elements, not the range's storage.
// SCENARIO: The copied views outlive the local vector they were read from; accept.
std::vector<std::string_view> rangeCopy(std::string_view text) {
  const std::vector<std::string_view> source{text};
  return std::vector<std::string_view>{source.begin(), source.end()};
}

// END CASE

// CASE: std.range_copy_dangling
// PAIR: std.range_construction
// SOURCE: src/gui/foundation/fonts/tests/font_fixture/font_fixture.cppm :: FontFixture::read
// STATUS: implemented
// CONTRACT: Copied elements keep the dependencies of the elements they copy.
// SCENARIO: The copied views point into strings owned by a local vector.
std::vector<std::string_view> rangeCopyDangling() {
  const std::vector<std::string> owners{"a"};
  std::vector<std::string_view> views;
  views.push_back(owners.front());
  return std::vector<std::string_view>{views.begin(), views.end()}; // expected-error [tbc-dangling-borrow]
}

// END CASE

// CASE: std.initializer_list_range
// PAIR: std.initializer_list_range
// SOURCE: src/runtime/resources/worktrees/tests/worktree_probe_test.cpp :: worktree
// STATUS: implemented
// CONTRACT: Elements copied out of an initializer list keep their own dependencies, not the backing array's.
// SCENARIO: Literal pointers copied by a range-for are used after the loop; accept.
void initializerListRange() {
  std::array<const char*, 2> complete{};
  std::size_t count = 0;
  for (const auto prefix : {"git", "-c"}) {
    if (count < complete.size()) {
      complete[count++] = prefix;
    }
  }
  standard::observeChars(complete[0]);
}

// END CASE

// CASE: std.initializer_list_range_dangling
// PAIR: std.initializer_list_range
// SOURCE: src/runtime/resources/worktrees/tests/worktree_probe_test.cpp :: worktree
// STATUS: implemented
// CONTRACT: A view copied out of an initializer list keeps its referent's dependency.
// SCENARIO: The listed view's string dies before the copied view is read.
void initializerListRangeDangling() {
  std::string_view last;
  {
    const std::string owner = "abc";
    for (const auto item : {std::string_view{owner}}) {
      last = item;
    }
  } // expected-error [tbc-invalidated-borrow]
  standard::observe(last);
}

// END CASE

// CASE: std.moved_into_caller_owner
// PAIR: std.moved_owner
// SOURCE: src/gui/ui/kit/cell_scene/terminal_scene.cpp :: TerminalScene
// STATUS: implemented
// CONTRACT: Moving a unique_ptr hands its object to the destination, so a raw pointer follows the new owner.
// SCENARIO: The replacement moves into the caller's owner before the raw pointer is returned; accept.
standard::node* movedIntoCallerOwner(std::unique_ptr<standard::node>& owner) {
  auto replacement = std::make_unique<standard::node>();
  auto* raw = replacement.get();
  owner = std::move(replacement);
  return raw;
}

// END CASE

// CASE: std.moved_into_container
// PAIR: std.moved_owner
// SOURCE: src/gui/application/application-session.cppm :: Session::apply(TabCreated)
// STATUS: implemented
// CONTRACT: A unique_ptr moved into a container keeps its object alive for as long as the container.
// SCENARIO: A reference to the created object outlives the moved-from local; accept.
standard::node& movedIntoContainer(std::vector<std::unique_ptr<standard::node>>& owners) {
  auto created = std::make_unique<standard::node>();
  auto& result = *created;
  owners.push_back(std::move(created));
  return result;
}

// END CASE

// CASE: std.moved_into_local_owner
// PAIR: std.moved_owner
// SOURCE: src/gui/ui/kit/cell_scene/terminal_scene.cpp :: TerminalScene
// STATUS: implemented
// CONTRACT: An object moved into a local owner dies with that owner.
// SCENARIO: The raw pointer is returned after its new local owner goes out of scope.
standard::node* movedIntoLocalOwner() {
  auto replacement = std::make_unique<standard::node>();
  auto* raw = replacement.get();
  std::unique_ptr<standard::node> owner;
  owner = std::move(replacement);
  return raw; // expected-error [tbc-dangling-borrow]
}

// END CASE

// CASE: std.emplaced_view_escape
// PAIR: std.emplaced_view
// SOURCE: src/runtime/terminal/text_reader/text_reader.cpp :: FrameSync::encode
// STATUS: implemented
// CONTRACT: A view element emplaced from a pointer and a size designates what the pointer designates.
// SCENARIO: The emplaced view points into a local string that dies before the returned vector.
std::vector<std::string_view> emplacedViewEscape() {
  const std::string text = "temporary";
  std::vector<std::string_view> views;
  views.emplace_back(text.data(), text.size());
  return views; // expected-error [tbc-dangling-borrow]
}

// END CASE

// CASE: std.emplaced_view_parameter
// PAIR: std.emplaced_view
// SOURCE: src/runtime/terminal/text_reader/text_reader.cpp :: FrameSync::encode
// STATUS: implemented
// CONTRACT: A view element emplaced from a pointer and a size designates what the pointer designates.
// SCENARIO: The emplaced view points into the caller's string; accept.
std::vector<std::string_view> emplacedViewParameter(const std::string& text) {
  std::vector<std::string_view> views;
  views.emplace_back(text.data(), text.size());
  return views;
}

// END CASE

// CASE: std.pointer_element_escape
// PAIR: std.pointer_element
// SOURCE: src/gui/foundation/system/system-runtime_endpoint.cpp :: historical: spawn
// STATUS: implemented
// CONTRACT: A pointer element, pushed or emplaced, designates the object it points to.
// SCENARIO: The stored pointers designate a local that dies before the returned vector.
std::vector<const int*> pointerElementEscape() {
  const int value = 1;
  std::vector<const int*> pointers;
  pointers.push_back(&value);
  pointers.emplace_back(&value);
  return pointers; // expected-error [tbc-dangling-borrow]
}

// END CASE

// CASE: std.pointer_element_position
// PAIR: std.pointer_element
// SOURCE: src/gui/foundation/system/system-runtime_endpoint.cpp :: historical: spawn
// STATUS: implemented
// CONTRACT: The position an insertion or an emplacement takes is not stored as an element.
// SCENARIO: The stored pointers designate the caller's object, inserted at a position of the local vector; accept.
std::vector<const int*> pointerElementPosition(const int& value) {
  std::vector<const int*> pointers;
  pointers.insert(pointers.begin(), &value);
  pointers.emplace(pointers.begin(), &value);
  return pointers;
}

// END CASE

// CASE: std.inserted_range_escape
// PAIR: std.inserted_range
// SOURCE: src/gui/foundation/fonts/fonts-row_text_layout.cppm :: RowTextLayout::appendPrimary
// STATUS: implemented
// CONTRACT: An inserted iterator range copies the elements it designates, with their dependencies.
// SCENARIO: The copied views point into a local string that dies before the returned vector.
std::vector<std::string_view> insertedRangeEscape() {
  const std::string text = "temporary";
  const std::vector<std::string_view> source{text};
  std::vector<std::string_view> views;
  views.insert(views.end(), source.begin(), source.end());
  return views; // expected-error [tbc-dangling-borrow]
}

// END CASE

// CASE: std.inserted_range_parameter
// PAIR: std.inserted_range
// SOURCE: src/gui/foundation/fonts/fonts-row_text_layout.cppm :: RowTextLayout::appendPrimary
// STATUS: implemented
// CONTRACT: An inserted iterator range copies the elements it designates, not the source container's storage.
// SCENARIO: The copied views point into the caller's string, while the local source vector dies; accept.
std::vector<std::string_view> insertedRangeParameter(const std::string& text) {
  const std::vector<std::string_view> source{text};
  std::vector<std::string_view> views;
  views.insert(views.end(), source.begin(), source.end());
  return views;
}

// END CASE

// CASE: std.ranges_find_local
// PAIR: std.ranges_find
// SOURCE: src/runtime/traffic/redirect/record/record.cppm :: PacketLog::normalize
// STATUS: implemented
// CONTRACT: std::ranges::find returns an iterator into its range, not into the value it searches for.
// SCENARIO: The searched character is a temporary of the call; the iterator into the live local array stays valid.
std::size_t rangesFindLocal(const std::array<char, 16>& input) {
  std::array<char, 16> name = input;
  const auto end = std::ranges::find(name, '\0');
  return std::string_view{name.data(), end}.size();
}

// END CASE

// CASE: std.ranges_find_escape
// PAIR: std.ranges_find
// SOURCE: src/runtime/traffic/redirect/record/record.cppm :: PacketLog::normalize
// STATUS: implemented
// CONTRACT: std::ranges::find returns an iterator into its range, not into the value it searches for.
// SCENARIO: The iterator points into a local array that dies when the function returns.
const char* rangesFindEscape() {
  std::array<char, 16> name{};
  return std::ranges::find(name, '\0'); // expected-error [tbc-dangling-borrow]
}

// END CASE

// CASE: std.release_handoff
// PAIR: std.release
// SOURCE: src/gui/ui/kit/scene/scene-scene_nodes.cppm :: adoptSceneNode
// STATUS: implemented
// CONTRACT: Releasing a unique owner hands its object to an owner the analysis does not see, as Rust's Box::into_raw does; borrows of it become unchecked.
// SCENARIO: A scene node is adopted by its parent and a reference to it is returned; accept.
namespace standard {
  struct scene_node {
    int value = 0;
  };

  struct scene_parent {
    void adopt(scene_node* child);
  };
}

standard::scene_node& stdReleaseHandoff(standard::scene_parent& parent, std::unique_ptr<standard::scene_node> child) {
  auto& result = *child;
  parent.adopt(child.release());
  return result;
}

// END CASE

// CASE: std.release_kept
// PAIR: std.release
// SOURCE: src/gui/ui/kit/scene/scene-scene_nodes.cppm :: adoptSceneNode
// STATUS: implemented
// CONTRACT: Releasing a unique owner hands its object to an owner the analysis does not see, as Rust's Box::into_raw does; borrows of it become unchecked.
// SCENARIO: Without the release, the local owner destroys the node the returned reference designates.
standard::scene_node& stdReleaseKept(std::unique_ptr<standard::scene_node> child) {
  auto& result = *child;
  return result; // expected-error [tbc-dangling-borrow]
}

// END CASE

// CASE: std.optional_owner_transfer
// PAIR: std.optional_owner
// SOURCE: src/gui/ui/app/machines_coordinator.cpp :: MachinesCoordinator::createClient
// STATUS: implemented
// CONTRACT: Moving an owner into an optional slot hands its object to the slot.
// SCENARIO: A client installed in the receiver's slot outlives the call; accept.
namespace standard {
  struct client_slots {
    std::array<std::optional<std::unique_ptr<scene_node>>, 4> slots_;

    scene_node& install(std::size_t slot) {
      if (slot >= slots_.size()) {
        slot = 0;
      }
      auto owned = std::make_unique<scene_node>();
      auto* raw = owned.get();
      slots_[slot] = std::move(owned);
      return *raw;
    }
  };
}

// END CASE

// CASE: std.optional_owner_kept
// PAIR: std.optional_owner
// SOURCE: src/gui/ui/app/machines_coordinator.cpp :: MachinesCoordinator::createClient
// STATUS: implemented
// CONTRACT: Moving an owner into an optional slot hands its object to the slot.
// SCENARIO: The client stays with the local owner, which destroys it on return.
standard::scene_node& stdOptionalOwnerKept(standard::client_slots& slots) {
  static_cast<void>(slots);
  auto owned = std::make_unique<standard::scene_node>();
  auto* raw = owned.get();
  return *raw; // expected-error [tbc-dangling-borrow]
}

// END CASE

// CASE: std.range_adaptor_view
// PAIR: std.range_adaptor
// SOURCE: src/gui/features/workbench/workbench-tabs.cppm :: TabDropSurface::at
// STATUS: implemented
// CONTRACT: A standard range adaptor over a view views the range it adapts; one that owns its range does not.
// SCENARIO: An element of a reversed span over the receiver's array is returned; accept.
namespace standard {
  struct drop_slots {
    std::array<int, 4> targets{};
    std::size_t count = 0;

    const int* last(int value) const {
      for (const auto& target : std::span{targets}.first(count) | std::views::reverse) {
        if (target == value) {
          return &target;
        }
      }
      return nullptr;
    }
  };
}

// END CASE

// CASE: std.range_adaptor_owning
// PAIR: std.range_adaptor
// SOURCE: src/gui/features/workbench/workbench-tabs.cppm :: TabDropSurface::at
// STATUS: implemented
// CONTRACT: A standard range adaptor over a view views the range it adapts; one that owns its range does not.
// SCENARIO: A reversed temporary vector is owned by the adaptor, which dies with the loop.
const int* stdRangeAdaptorOwning(int value) {
  for (const auto& target : std::vector<int>{1, 2, 3} | std::views::reverse) {
    if (target == value) {
      return &target; // expected-error [tbc-dangling-borrow]
    }
  }
  return nullptr;
}

// END CASE

// CASE: std.reference_read_after_growth
// PAIR: std.reference_read
// SOURCE: lib/config/runtime/runtime.cppm :: AgentManifests::tryAdd
// STATUS: implemented
// CONTRACT: Reading through a reference is a use of its referent, whatever the expression reads it in: a returned value or a computation needs it alive as much as a call does.
// SCENARIO: An element reference is read in the returned value, and in a computation, after growth may have moved the element; reject at each growth.
int referenceReadReturned() {
  std::vector<int> values{1, 2};
  const int& first = values.front();
  values.push_back(3); // expected-error [tbc-invalidated-borrow]
  return first;
}

int referenceReadComputed() {
  std::vector<int> values{1, 2};
  const int& first = values.front();
  values.push_back(3); // expected-error [tbc-invalidated-borrow]
  return first + 1;
}

// END CASE

// CASE: std.reference_read_before_growth
// PAIR: std.reference_read
// SOURCE: lib/config/runtime/runtime.cppm :: AgentManifests::tryAdd
// STATUS: implemented
// CONTRACT: Reading through a reference is a use of its referent, whatever the expression reads it in: a returned value or a computation needs it alive as much as a call does.
// SCENARIO: The element is read into a value before growth, which the value does not depend on; accept.
int referenceReadBeforeGrowth() {
  std::vector<int> values{1, 2};
  const int first = values.front() + 1;
  values.push_back(3);
  return first;
}

// END CASE

// CASE: standard.factory_copies
// PAIR: standard.factory
// SOURCE: src/runtime/state/memory/client_layouts/client_layouts.cpp :: Pane::Pane (a pane's observer is built from the command's directory, which it copies)
// STATUS: implemented
// CONTRACT: std::make_shared, std::allocate_shared and std::make_unique keep what their first template argument's constructor keeps of the arguments they forward, as Rust's Arc::new(T::new(..)) keeps what T keeps.
// SCENARIO: An observer built from a directory it copies outlives the directory; accept.
namespace standard {
  class copied_directory {
  public:
    explicit copied_directory(std::string_view directory)
        : directory_(directory) {}

    [[nodiscard]] std::size_t size() const noexcept {
      return directory_.size();
    }

  private:
    tbc::view<std::string, tbc::lt::a> directory_;
  };
}

std::size_t standardFactoryCopies() {
  std::shared_ptr<standard::copied_directory> observer;

  {
    const std::string directory{"/tmp"};

    observer = std::make_shared<standard::copied_directory>(directory);
  }

  return observer->size();
}

// END CASE

// CASE: standard.factory_keeps
// PAIR: standard.factory
// SOURCE: src/runtime/state/memory/client_layouts/client_layouts.cpp :: Pane::Pane (a pane's observer is built from the command's directory, which it copies)
// STATUS: implemented
// CONTRACT: std::make_shared, std::allocate_shared and std::make_unique keep what their first template argument's constructor keeps of the arguments they forward, as Rust's Arc::new(T::new(..)) keeps what T keeps.
// SCENARIO: An observer built from a directory it views is read after the directory ends; reject where the directory ends.
namespace standard {
  struct viewed_directory {
    std::string_view directory;
  };
}

std::size_t standardFactoryKeeps() {
  std::shared_ptr<standard::viewed_directory> observer;

  {
    const std::string directory{"/tmp"};

    observer = std::make_shared<standard::viewed_directory>(directory);
  } // expected-error [tbc-invalidated-borrow]

  return observer->directory.size();
}

// END CASE

// CASE: standard.reference_wrapper_growth
// PAIR: standard.reference_wrapper
// SOURCE: src/gui/ui/app/chrome/tabs/tabs_controller.cpp :: TabsController (the tabs are ordered as reference_wrappers of the workspace's tabs)
// STATUS: implemented
// CONTRACT: A std::reference_wrapper designates the object it wraps, as a `&T` does: built from it, made by std::ref or std::cref, or emplaced into a container, it borrows that object.
// SCENARIO: A wrapper of the first element is read after the vector grows; reject at the growth.
namespace standard {
  struct wrapped_item {
    int value = 0;
  };
}

int standardReferenceWrapperGrowth(std::vector<standard::wrapped_item>& items) {
  if (items.empty()) {
    return 0;
  }
  const auto kept = std::cref(items.front());

  items.push_back({}); // expected-error [tbc-invalidated-borrow]
  return kept.get().value;
}

// END CASE

// CASE: standard.reference_wrapper_list
// PAIR: standard.reference_wrapper
// SOURCE: src/gui/ui/app/chrome/tabs/tabs_controller.cpp :: TabsController (the tabs are ordered as reference_wrappers of the workspace's tabs)
// STATUS: implemented
// CONTRACT: A container of std::reference_wrapper borrows each object emplaced into it, as a Vec<&T> does.
// SCENARIO: The wrappers outlive the items they were emplaced from; reject where the items end.
int standardReferenceWrapperList() {
  std::vector<std::reference_wrapper<const standard::wrapped_item>> ordered;

  {
    const std::vector<standard::wrapped_item> items{{1}, {2}};

    for (const auto& item : items) {
      ordered.emplace_back(item);
    }
  } // expected-error [tbc-invalidated-borrow]

  return ordered.empty() ? 0 : ordered.front().get().value;
}

// END CASE

// CASE: standard.reference_wrapper_field
// PAIR: standard.reference_wrapper
// SOURCE: src/gui/ui/app/chrome/activity/activity_controller.cpp :: ListedProcess (a listed process keeps the pane it was found in)
// STATUS: implemented
// CONTRACT: A std::reference_wrapper field keeps the object it was built from, as a `&'a T` field does.
// SCENARIO: An aggregate keeps a wrapper of an element, which the vector's growth moves; reject at the growth.
namespace standard {
  struct wrapper_holder {
    std::reference_wrapper<const wrapped_item> kept;
  };
}

int standardReferenceWrapperField(std::vector<standard::wrapped_item>& items) {
  if (items.empty()) {
    return 0;
  }
  const standard::wrapper_holder held{items.front()};

  items.push_back({}); // expected-error [tbc-invalidated-borrow]
  return held.kept.get().value;
}

// END CASE

// CASE: standard.reference_wrapper_valid
// PAIR: standard.reference_wrapper
// SOURCE: src/gui/ui/app/chrome/tabs/tabs_controller.cpp :: TabsController (the tabs are ordered as reference_wrappers of the workspace's tabs)
// STATUS: implemented
// CONTRACT: A std::reference_wrapper is valid while what it wraps is.
// SCENARIO: Wrappers of the items are read while the items live and do not move; accept.
int standardReferenceWrapperValid(const std::vector<standard::wrapped_item>& items) {
  std::vector<std::reference_wrapper<const standard::wrapped_item>> ordered;

  for (const auto& item : items) {
    ordered.emplace_back(item);
  }
  int total = 0;

  for (const auto& item : ordered) {
    total += item.get().value;
  }

  return total;
}

// END CASE
