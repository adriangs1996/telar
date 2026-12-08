#include "tbc/view.hpp"

#include <cstdint>
#include <memory>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <variant>
#include <vector>

namespace places {
  void observe(int value) {
    static_cast<void>(value);
  }

  void observeText(std::string_view text) {
    static_cast<void>(text.size());
  }

  struct pane {
    std::vector<int> cells;

    void detach() {
      cells.clear();
    }
  };

  struct tree {
    std::vector<tree> children;

    tree& add() {
      children.emplace_back();
      return children.back();
    }
  };

  // The launcher owns its strings; views of them live outside it, as a Rust struct cannot view itself.
  struct launcher {
    std::vector<std::string> storage;
    std::vector<std::string> history;

    void keep(std::string_view argument) {
      storage.emplace_back(argument);
    }

    void remember(std::string_view entry) {
      history.emplace_back(entry);
    }
  };

  struct message {
    std::vector<std::string> headers;
    std::string method;
  };

  struct stream {
    message request;
    message response;
  };

  message& half(stream& target, bool child) {
    return child ? target.request : target.response;
  }

  void clearResponse(stream& target) {
    target.response.headers.clear();
  }

  struct tab {
    std::vector<int> panes;
    std::string title;
  };

  struct frame_header {
    std::span<const int> spans;
    std::string_view metadata;
  };

  void observeHeader(const frame_header& header) {
    static_cast<void>(header.spans.size() + header.metadata.size());
  }

  struct query {
    std::string_view text;
    std::string_view scope;
  };

  struct arguments {
    std::vector<std::string_view> names;
    std::vector<std::string_view> defaults;
  };

  using scope_value = std::variant<std::monostate, std::string_view, std::uint64_t>;

  struct scoped_query {
    std::string_view text;
    scope_value scope;
  };

  void observeQuery(const scoped_query& query) {
    observeText(query.text);
    if (const auto* text = std::get_if<std::string_view>(&query.scope)) {
      observeText(*text);
    }
  }

  // A frame keeps a view of cells its caller owns.
  struct frame_sync {
    tbc::view<std::string_view, tbc::lt::a> span;

    void prepare(tbc::view<const std::vector<char>&, tbc::lt::a> cells) {
      span = std::string_view{cells.data(), cells.size()};
    }

    [[nodiscard]] std::size_t first() const {
      return span.size();
    }
  };

  struct slots {
    std::vector<int> occupied;

    template <typename Visitor>
    void forEach(Visitor&& visit) const {
      for (const auto index : occupied) {
        visit(index);
      }
    }
  };

  struct service {
    slots indexes;
    std::vector<std::string> names;
    std::vector<int> released;

    void releaseAll() {
      indexes.forEach([this](int index) {
        released.push_back(index);
      });
    }
  };
}

// CASE: place.owned_object_mutation
// PAIR: place.owned_object
// SOURCE: src/gui/application/application-session.cppm :: historical: Session::panes_
// STATUS: implemented
// CONTRACT: Mutating an object owned through a container element does not invalidate the container's elements.
// SCENARIO: Each owned pane is detached, through a mutable reference to its owner as Rust's `iter_mut` gives, while the range loop keeps iterating the vector; accept.
void placeOwnedObjectMutation(std::vector<std::unique_ptr<places::pane>>& panes) {
  for (auto& pane : panes) {
    pane->detach();
  }
}

// END CASE

// CASE: place.owned_object_destroyed
// PAIR: place.owned_object
// SOURCE: src/gui/application/application-session.cppm :: historical: Session::panes_
// STATUS: implemented
// CONTRACT: Clearing a container of owners destroys the objects they own.
// SCENARIO: A pointer to an owned pane is read after the vector is cleared.
void placeOwnedObjectDestroyed(std::vector<std::unique_ptr<places::pane>>& panes) {
  const auto* raw = panes.front().get();
  panes.clear(); // expected-error [tbc-invalidated-borrow]
  places::observe(raw->cells.front());
}

// END CASE

// CASE: place.owned_object_survives_growth
// PAIR: place.growth
// SOURCE: src/runtime/plugins/service/service.cppm :: historical: PluginService::workers_
// STATUS: implemented
// CONTRACT: Growing a container of owners moves the owners, not the objects they own.
// SCENARIO: A pointer to an owned pane is read after another pane is appended; accept.
void placeOwnedObjectSurvivesGrowth(std::vector<std::unique_ptr<places::pane>>& panes) {
  const auto* raw = panes.front().get();
  panes.push_back(std::make_unique<places::pane>());
  places::observe(raw->cells.front());
}

// END CASE

// CASE: place.element_slot_growth
// PAIR: place.growth
// SOURCE: src/runtime/plugins/service/service.cppm :: historical: PluginService::workers_
// STATUS: implemented
// CONTRACT: Growing a container can move its elements, so a pointer to an element slot is invalidated.
// SCENARIO: A pointer to the owner stored in the vector is read after growth.
void placeElementSlotGrowth(std::vector<std::unique_ptr<places::pane>>& panes) {
  const auto* slot = &panes.front();
  panes.push_back(std::make_unique<places::pane>()); // expected-error [tbc-invalidated-borrow]
  places::observe((*slot)->cells.front());
}

// END CASE

// CASE: place.nested_child_mutation
// PAIR: place.nested
// SOURCE: src/cli/commands/integration/settings/settings.cppm :: HookSettings::installEvents
// STATUS: implemented
// CONTRACT: Growing a child's own children leaves the child where it is inside its parent.
// SCENARIO: A child node is extended twice through the same reference; accept.
void placeNestedChildMutation(places::tree& root) {
  auto& child = root.add();
  child.add();
  child.add();
}

// END CASE

// CASE: place.sibling_iteration_mutation
// PAIR: place.nested
// SOURCE: src/cli/commands/integration/settings/settings.cppm :: HookSettings::installEvents
// STATUS: implemented
// CONTRACT: Growing one node's children leaves its siblings, and the iteration over them, in place.
// SCENARIO: Every child of a node gains a child while the range loop iterates the children; accept.
void placeSiblingIterationMutation(places::tree& root) {
  for (auto& child : root.children) {
    child.add();
  }
}

// END CASE

// CASE: place.nested_grandchild_growth
// PAIR: place.nested
// SOURCE: src/cli/commands/integration/settings/settings.cppm :: HookSettings::installEvents
// STATUS: implemented
// CONTRACT: Growing a child's children can move them, so a reference to a grandchild is invalidated.
// SCENARIO: A grandchild reference is used after another grandchild is added.
void placeNestedGrandchildGrowth(places::tree& root) {
  auto& child = root.add();
  auto& grandchild = child.add();
  child.add(); // expected-error [tbc-invalidated-borrow]
  grandchild.add();
}

// END CASE

// CASE: place.inline_element_growth
// PAIR: place.inline_element
// SOURCE: lib/base/text/json/json.cppm :: JsonNode::ensure
// STATUS: implemented
// CONTRACT: An element that keeps its contents inline, like a short string, moves them when the container grows.
// SCENARIO: A view of a string element is read after the vector grows.
void placeInlineElementGrowth(std::vector<std::string>& names) {
  const std::string_view first = names.front();
  names.emplace_back("next"); // expected-error [tbc-invalidated-borrow]
  places::observeText(first);
}

// END CASE

// CASE: place.detached_element_growth
// PAIR: place.inline_element
// SOURCE: lib/base/text/json/json.cppm :: JsonNode::ensure
// STATUS: implemented
// CONTRACT: An element that owns its contents through an allocation leaves them in place when the container grows.
// SCENARIO: A view of a uniquely owned string is read after the vector grows; accept.
void placeDetachedElementGrowth(std::vector<std::unique_ptr<std::string>>& names) {
  const std::string_view first = *names.front();
  names.push_back(std::make_unique<std::string>("next"));
  places::observeText(first);
}

// END CASE

// CASE: place.moved_owner_cleared
// PAIR: place.moved_owner
// SOURCE: src/gui/application/application-session.cppm :: Session::apply(TabCreated)
// STATUS: implemented
// CONTRACT: An object moved into a container's element is destroyed when the container is cleared.
// SCENARIO: A pointer to the moved object is read after the vector is cleared.
void placeMovedOwnerCleared(std::vector<std::unique_ptr<places::pane>>& panes) {
  auto created = std::make_unique<places::pane>();
  const auto* raw = created.get();
  panes.push_back(std::move(created));
  panes.clear(); // expected-error [tbc-invalidated-borrow]
  places::observe(raw->cells.front());
}

// END CASE

// CASE: place.moved_owner_survives_growth
// PAIR: place.moved_owner
// SOURCE: src/gui/application/application-session.cppm :: Session::apply(TabCreated)
// STATUS: implemented
// CONTRACT: An object moved into a container's element survives the container's reallocation.
// SCENARIO: A pointer to the moved object is read after another element is appended; accept.
void placeMovedOwnerSurvivesGrowth(std::vector<std::unique_ptr<places::pane>>& panes) {
  auto created = std::make_unique<places::pane>();
  const auto* raw = created.get();
  panes.push_back(std::move(created));
  panes.push_back(std::make_unique<places::pane>());
  places::observe(raw->cells.front());
}

// END CASE

// CASE: place.sibling_field_mutation
// PAIR: place.sibling_field
// SOURCE: src/gui/application/application-session.cppm :: historical: Session::launch_arguments_
// STATUS: implemented
// CONTRACT: Mutating one field of an object leaves borrows of its other fields valid, including the object's views of itself.
// SCENARIO: A closure reads views of the launcher's strings after its history field grows; accept.
void placeSiblingFieldMutation() {
  places::launcher client;
  client.keep("shell");
  const std::vector<std::string_view> arguments(client.storage.begin(), client.storage.end());
  const auto observe = [&] {
    places::observeText(arguments.front());
  };
  client.history.emplace_back("echo");
  observe();
}

// END CASE

// CASE: place.viewed_field_growth
// PAIR: place.sibling_field
// SOURCE: src/gui/application/application-session.cppm :: historical: Session::launch_arguments_
// STATUS: implemented
// CONTRACT: Growing the field that views borrow invalidates those views.
// SCENARIO: The arguments are read after the strings they view are reallocated.
void placeViewedFieldGrowth() {
  places::launcher client;
  client.keep("shell");
  const std::vector<std::string_view> arguments(client.storage.begin(), client.storage.end());
  client.storage.emplace_back("other"); // expected-error [tbc-invalidated-borrow]
  places::observeText(arguments.front());
}

// END CASE

// CASE: place.rebuilt_views
// PAIR: place.sibling_field
// SOURCE: src/gui/application/application-session.cppm :: historical: Session::launch_arguments_
// STATUS: implemented
// CONTRACT: A method borrows its whole receiver, as `&mut self` does, so it may mutate any field.
// SCENARIO: The arguments are read after a method that grows only the history; reject at the call.
void placeRebuiltViews() {
  places::launcher client;
  client.keep("shell");
  const std::vector<std::string_view> arguments(client.storage.begin(), client.storage.end());
  client.remember("echo"); // expected-error [tbc-invalidated-borrow]
  places::observeText(arguments.front());
}

// END CASE

// CASE: place.owned_sibling_mutation
// PAIR: place.owned_sibling
// SOURCE: src/runtime/traffic/proxy/runtime/runtime.cppm :: Http2EndpointConnection::streams_
// STATUS: implemented
// CONTRACT: Mutating one field of an object owned through a pointer leaves borrows of its other fields valid.
// SCENARIO: The request method is read after the response headers of the same stream are cleared; accept.
void placeOwnedSiblingMutation(std::vector<std::unique_ptr<places::stream>>& streams) {
  auto* active = streams.front().get();
  const std::string_view method = active->request.method;
  active->response.headers.clear();
  places::observeText(method);
}

// END CASE

// CASE: place.owned_field_mutation
// PAIR: place.owned_sibling
// SOURCE: src/runtime/traffic/proxy/runtime/runtime.cppm :: Http2EndpointConnection::streams_
// STATUS: implemented
// CONTRACT: Reassigning the field a view borrows invalidates the view.
// SCENARIO: The request method is read after it is reassigned.
void placeOwnedFieldMutation(std::vector<std::unique_ptr<places::stream>>& streams) {
  auto* active = streams.front().get();
  const std::string_view method = active->request.method;
  active->request.method.assign("OPTIONS"); // expected-error [tbc-invalidated-borrow]
  places::observeText(method);
}

// END CASE

// CASE: place.returned_half_mutation
// PAIR: place.returned_half
// SOURCE: src/runtime/traffic/proxy/runtime/runtime.cppm :: Http2EndpointConnection::Endpoint::half
// STATUS: implemented
// CONTRACT: A borrow last used before a mutation through a returned reference is not affected by it.
// SCENARIO: The request method is read before the headers of whichever half is selected are cleared; accept.
void placeReturnedHalfMutation(std::vector<std::unique_ptr<places::stream>>& streams, bool child) {
  auto* active = streams.front().get();
  const std::string_view method = active->request.method;
  places::observeText(method);
  places::half(*active, child).headers.clear();
}

// END CASE

// CASE: place.returned_half_headers
// PAIR: place.returned_half
// SOURCE: src/runtime/traffic/proxy/runtime/runtime.cppm :: Http2EndpointConnection::Endpoint::half
// STATUS: implemented
// CONTRACT: A returned reference designates some part of its argument the declaration does not name, so mutating through it may invalidate any borrow of that argument, as Rust's `&mut` result does.
// SCENARIO: A request header is read after the headers of whichever half is selected are cleared.
void placeReturnedHalfHeaders(std::vector<std::unique_ptr<places::stream>>& streams, bool child) {
  auto* active = streams.front().get();
  const std::string_view header = active->request.headers.front();
  places::half(*active, child).headers.clear(); // expected-error [tbc-invalidated-borrow]
  places::observeText(header);
}

// END CASE

// CASE: place.callee_sibling_mutation
// PAIR: place.callee_field
// SOURCE: src/runtime/traffic/proxy/runtime/runtime.cppm :: Http2EndpointConnection::streams_
// STATUS: implemented
// CONTRACT: A callee known by its declaration borrows its whole argument, as a Rust `&mut` does, so it may mutate any field.
// SCENARIO: The request method is read after a helper clears only the response headers; reject at the call.
void placeCalleeSiblingMutation(std::vector<std::unique_ptr<places::stream>>& streams) {
  auto* active = streams.front().get();
  const std::string_view method = active->request.method;
  places::clearResponse(*active); // expected-error [tbc-invalidated-borrow]
  places::observeText(method);
}

// END CASE

// CASE: place.direct_sibling_mutation
// PAIR: place.callee_field
// SOURCE: src/runtime/traffic/http1/head/head.cppm :: historical: Http1Session::response_
// STATUS: implemented
// CONTRACT: Mutating one field directly leaves borrows of the object's other fields valid.
// SCENARIO: The request method is read after the response headers are cleared in place; accept.
void placeDirectSiblingMutation(std::vector<std::unique_ptr<places::stream>>& streams) {
  auto* active = streams.front().get();
  const std::string_view method = active->request.method;
  active->response.headers.clear();
  places::observeText(method);
}

// END CASE

// CASE: place.callee_field_mutation
// PAIR: place.callee_field
// SOURCE: src/runtime/traffic/proxy/runtime/runtime.cppm :: Http2EndpointConnection::streams_
// STATUS: implemented
// CONTRACT: A callee that mutates a field of its argument invalidates borrows of that field.
// SCENARIO: A response header is read after a helper clears the response headers.
void placeCalleeFieldMutation(std::vector<std::unique_ptr<places::stream>>& streams) {
  auto* active = streams.front().get();
  const std::string_view header = active->response.headers.front();
  places::clearResponse(*active); // expected-error [tbc-invalidated-borrow]
  places::observeText(header);
}

// END CASE

// CASE: place.element_sibling_mutation
// PAIR: place.element_field
// SOURCE: src/runtime/server/composition/composition.cppm :: historical: WorkspaceService
// STATUS: implemented
// CONTRACT: Mutating one field of a container element leaves borrows of the element's other fields valid.
// SCENARIO: The last tab's title is read after a pane is added to the same tab; accept.
void placeElementSiblingMutation(std::vector<places::tab>& tabs) {
  const std::string_view title = tabs.back().title;
  tabs.back().panes.push_back(1);
  places::observeText(title);
}

// END CASE

// CASE: place.element_field_mutation
// PAIR: place.element_field
// SOURCE: src/runtime/server/composition/composition.cppm :: historical: WorkspaceService
// STATUS: implemented
// CONTRACT: Mutating a field of a container element invalidates borrows of that field.
// SCENARIO: The last tab's title is read after it is reassigned.
void placeElementFieldMutation(std::vector<places::tab>& tabs) {
  const std::string_view title = tabs.back().title;
  tabs.back().title.assign("renamed"); // expected-error [tbc-invalidated-borrow]
  places::observeText(title);
}

// END CASE

// CASE: place.element_member_growth
// PAIR: place.element_member
// SOURCE: src/runtime/server/composition/composition.cppm :: historical: WorkspaceService
// STATUS: implemented
// CONTRACT: A pointer to a field of a container element is invalidated when the container moves its elements.
// SCENARIO: A pointer to the last tab's title is read after another tab is appended.
void placeElementMemberGrowth(std::vector<places::tab>& tabs) {
  const auto* title = &tabs.back().title;
  tabs.emplace_back(); // expected-error [tbc-invalidated-borrow]
  places::observeText(*title);
}

// END CASE

// CASE: place.owned_member_growth
// PAIR: place.element_member
// SOURCE: src/runtime/server/composition/composition.cppm :: historical: WorkspaceService
// STATUS: implemented
// CONTRACT: A pointer to a field of an object owned by a container element survives the container's growth.
// SCENARIO: A pointer to the last owned tab's title is read after another tab is appended; accept.
void placeOwnedMemberGrowth(std::vector<std::unique_ptr<places::tab>>& tabs) {
  const auto* title = &tabs.back()->title;
  tabs.push_back(std::make_unique<places::tab>());
  places::observeText(*title);
}

// END CASE

// CASE: place.field_overwrite
// PAIR: place.field_overwrite
// SOURCE: src/runtime/terminal/text_reader/text_reader.cpp :: FrameSync::encode
// STATUS: implemented
// CONTRACT: Assigning one field of a local aggregate replaces what that field borrowed.
// SCENARIO: The spans field is pointed at the new storage after the old storage is cleared; accept.
void placeFieldOverwrite(std::vector<int>& spans, std::string_view metadata) {
  places::frame_header header{.spans = spans, .metadata = metadata};
  spans.clear();
  spans.push_back(1);
  header.spans = spans;
  places::observeHeader(header);
}

// END CASE

// CASE: place.sibling_overwrite
// PAIR: place.field_overwrite
// SOURCE: src/runtime/terminal/text_reader/text_reader.cpp :: FrameSync::encode
// STATUS: implemented
// CONTRACT: Assigning one field of an aggregate leaves what its other fields borrow.
// SCENARIO: Only the metadata field is reassigned, so the header still views the cleared spans.
void placeSiblingOverwrite(std::vector<int>& spans, std::string_view metadata) {
  places::frame_header header{.spans = spans, .metadata = metadata};
  spans.clear(); // expected-error [tbc-invalidated-borrow]
  header.metadata = metadata;
  places::observeHeader(header);
}

// END CASE

// CASE: place.copied_field_overwrite
// PAIR: place.copied_field
// SOURCE: src/gui/features/history/history-browser.cppm :: HistoryBrowser::prepareQuery
// STATUS: implemented
// CONTRACT: Reassigning one field of a copied aggregate replaces that field's borrow and keeps the others.
// SCENARIO: The query's text is replaced by a copy, so the caller may reuse its string; accept.
void placeCopiedFieldOverwrite() {
  std::string text = "compiler errors";
  const std::string copy = text;
  places::query criteria{.text = text, .scope = "/work"};
  criteria.text = copy;
  text.assign("reused query storage");
  places::observeText(criteria.text);
}

// END CASE

// CASE: place.copied_field_kept
// PAIR: place.copied_field
// SOURCE: src/gui/features/history/history-browser.cppm :: HistoryBrowser::prepareQuery
// STATUS: implemented
// CONTRACT: A field copied from an argument and not reassigned still borrows what the argument's field borrowed.
// SCENARIO: The query still views the caller's scope string after it is reassigned.
void placeCopiedFieldKept() {
  std::string scope = "/work/project";
  const std::string copy = "compiler errors";
  places::query criteria{.text = "compiler errors", .scope = scope};
  criteria.text = copy;
  scope.assign("/reused/directory"); // expected-error [tbc-invalidated-borrow]
  places::observeText(criteria.scope);
}

// END CASE

// CASE: place.cleared_field
// PAIR: place.cleared_field
// SOURCE: src/gui/application/application-session.cppm :: Session::launch
// STATUS: implemented
// CONTRACT: Clearing a container field forgets only the borrows its elements held.
// SCENARIO: The cleared names viewed the local string, which is then reassigned; accept.
void placeClearedField(std::string_view fallback) {
  places::arguments arguments;
  std::string shell = "zsh";
  arguments.names.push_back(shell);
  arguments.defaults.push_back(fallback);
  arguments.names.clear();
  shell.assign("bash");
  places::observeText(arguments.defaults.front());
}

// END CASE

// CASE: place.cleared_sibling
// PAIR: place.cleared_field
// SOURCE: src/gui/application/application-session.cppm :: Session::launch
// STATUS: implemented
// CONTRACT: Clearing one container field keeps the borrows held by the object's other fields.
// SCENARIO: The defaults still view the local string after the names are cleared and the string is reassigned.
void placeClearedSibling(std::string_view fallback) {
  places::arguments arguments;
  std::string shell = "zsh";
  arguments.defaults.push_back(shell);
  arguments.names.push_back(fallback);
  arguments.names.clear();
  shell.assign("bash"); // expected-error [tbc-invalidated-borrow]
  places::observeText(arguments.defaults.front());
}

// END CASE

// CASE: place.reassigned_result
// PAIR: place.assignment
// SOURCE: src/runtime/workers/request_worker/request_worker.cppm :: ObservationWorker::run
// STATUS: implemented
// CONTRACT: Assigning an object replaces what it borrowed without reading it.
// SCENARIO: An optional view of an invalidated element is reassigned before it is read; accept.
void placeReassignedResult(std::vector<std::string>& names) {
  std::optional<std::string_view> result = names.front();
  names.emplace_back("next");
  result = names.back();
  places::observeText(*result);
}

// END CASE

// CASE: place.assigned_through_dangling
// PAIR: place.assignment
// SOURCE: src/runtime/workers/request_worker/request_worker.cppm :: ObservationWorker::run
// STATUS: implemented
// CONTRACT: Writing through a pointer needs the object it designates to be live.
// SCENARIO: A string is assigned through a pointer to an element the vector has moved.
void placeAssignedThroughDangling(std::vector<std::string>& names) {
  auto* slot = &names.front();
  names.emplace_back("next"); // expected-error [tbc-invalidated-borrow]
  *slot = "renamed";
}

// END CASE

// CASE: place.captured_receiver_sibling
// PAIR: place.captured_receiver
// SOURCE: src/runtime/traffic/proxy/runtime/runtime.cppm :: ProxyService::run
// STATUS: implemented
// CONTRACT: Inside a lambda, `this` is the captured object, so a field it mutates belongs to that object, not to the closure; a closure's caller sees which fields, as Rust closures capture them.
// SCENARIO: A name is read after a closure defined in the same method releases a slot; accept.
namespace places {
  struct named_service {
    std::vector<std::string> names;
    std::vector<int> released;

    void releaseFirst() {
      const auto release = [this](int index) {
        released.push_back(index);
      };
      const std::string_view name = names.front();
      release(0);
      observeText(name);
    }
  };
}

// END CASE

// CASE: place.captured_receiver_field
// PAIR: place.captured_receiver
// SOURCE: src/runtime/traffic/proxy/runtime/runtime.cppm :: ProxyService::run
// STATUS: implemented
// CONTRACT: A field a lambda mutates through its captured `this` is invalidated in the captured object.
// SCENARIO: A pointer to a released slot is read after the callback grows the released slots.
void placeCapturedReceiverField(places::service& service) {
  const auto* first = &service.released.front();
  service.releaseAll(); // expected-error [tbc-invalidated-borrow]
  places::observe(*first);
}

// END CASE

// CASE: place.rebuilt_before_read
// PAIR: place.used_inputs
// SOURCE: src/runtime/terminal/text_reader/text_reader.cppm :: FrameSync::prepare
// STATUS: implemented
// CONTRACT: Assigning an object replaces what it held without using it, so stale views it held are not used.
// SCENARIO: The frame's view of resized cells is replaced by assignment before it is prepared again; accept.
void placeRebuiltBeforeRead() {
  std::vector<char> cells(8);
  places::frame_sync sync;
  sync.prepare(cells);
  cells.resize(16);
  sync = {};
  sync.prepare(cells);
  places::observe(static_cast<int>(sync.first()));
}

// END CASE

// CASE: place.read_before_rebuild
// PAIR: place.used_inputs
// SOURCE: src/runtime/terminal/text_reader/text_reader.cppm :: FrameSync::prepare
// STATUS: implemented
// CONTRACT: A call uses everything its receiver holds, as a Rust call needs every borrow its inputs carry.
// SCENARIO: The frame is used after the cells it views are resized.
void placeReadBeforeRebuild() {
  std::vector<char> cells(8);
  places::frame_sync sync;
  sync.prepare(cells);
  cells.resize(16); // expected-error [tbc-invalidated-borrow]
  places::observe(static_cast<int>(sync.first()));
}

// END CASE

// CASE: place.counted_stale_views
// PAIR: place.structural_use
// SOURCE: src/runtime/terminal/text_reader/text_reader.cppm :: FrameSync::prepare
// STATUS: implemented
// CONTRACT: Counting, clearing, or growing a sequence container does not read what its elements borrow.
// SCENARIO: The number of views is read after the strings they view are reallocated; accept.
void placeCountedStaleViews(std::vector<std::string>& names) {
  std::vector<std::string_view> views{names.front()};
  names.emplace_back("next");
  places::observe(static_cast<int>(views.size()));
}

// END CASE

// CASE: place.read_stale_views
// PAIR: place.structural_use
// SOURCE: src/runtime/terminal/text_reader/text_reader.cppm :: FrameSync::prepare
// STATUS: implemented
// CONTRACT: Reading an element of a container reads what it borrows.
// SCENARIO: The first view is read after the strings it views are reallocated.
void placeReadStaleViews(std::vector<std::string>& names) {
  std::vector<std::string_view> views{names.front()};
  names.emplace_back("next"); // expected-error [tbc-invalidated-borrow]
  places::observeText(views.front());
}

// END CASE

// CASE: place.variant_rebound
// PAIR: place.variant_alternative
// SOURCE: src/gui/features/history/history-browser.cppm :: HistoryBrowser::prepareQuery
// STATUS: implemented
// CONTRACT: A variant whose other alternatives cannot borrow holds nothing borrowed once a test rules out the one that can.
// SCENARIO: The scope view is rebound to a copy when it holds a view and otherwise holds no view; accept.
void placeVariantRebound() {
  std::string directory = "/work/project";
  std::string scope_path;
  places::scoped_query criteria{.text = "query", .scope = std::string_view{directory}};
  if (const auto* path = std::get_if<std::string_view>(&criteria.scope)) {
    scope_path = *path;
  }
  if (std::holds_alternative<std::string_view>(criteria.scope)) {
    criteria.scope = std::string_view{scope_path};
  }
  directory.assign("/reused/directory");
  places::observeQuery(criteria);
}

// END CASE

// CASE: place.variant_kept
// PAIR: place.variant_alternative
// SOURCE: src/gui/features/history/history-browser.cppm :: HistoryBrowser::prepareQuery
// STATUS: implemented
// CONTRACT: Ruling out an alternative that cannot borrow says nothing about the one that can.
// SCENARIO: Only an integer scope is cleared, so a scope view of the caller's string is returned.
void placeVariantKept() {
  std::string directory = "/work/project";
  places::scoped_query criteria{.text = "query", .scope = std::string_view{directory}};
  if (std::holds_alternative<std::uint64_t>(criteria.scope)) {
    criteria.scope = std::monostate{};
  }
  directory.assign("/reused/directory"); // expected-error [tbc-invalidated-borrow]
  places::observeQuery(criteria);
}

// END CASE

// CASE: place.variant_negated
// PAIR: place.variant_alternative
// SOURCE: src/gui/features/history/history-browser.cppm :: HistoryBrowser::prepareQuery
// STATUS: implemented
// CONTRACT: A negated alternative test tells each branch which alternatives remain.
// SCENARIO: The query is read early only when its scope holds no view, and is cleared otherwise; accept.
void placeVariantNegated(bool reuse) {
  std::string directory = "/work/project";
  places::scoped_query criteria{.text = "query", .scope = std::string_view{directory}};
  if (!std::holds_alternative<std::string_view>(criteria.scope)) {
    directory.assign("/reused/directory");
    places::observeQuery(criteria);
    return;
  }
  criteria.scope = std::monostate{};
  if (reuse) {
    directory.assign("/reused/directory");
  }
  places::observeQuery(criteria);
}

// END CASE

// CASE: place.variant_bound_view
// PAIR: place.variant_alternative
// SOURCE: src/gui/features/history/history-browser.cppm :: HistoryBrowser::prepareQuery
// STATUS: implemented
// CONTRACT: A condition that declares `std::get_if` of an alternative tests that alternative.
// SCENARIO: A scope view is copied and rebound inside the branch, and the other branch holds no view; accept.
void placeVariantBoundView() {
  std::string directory = "/work/project";
  std::string scope_path;
  places::scoped_query criteria{.text = "query", .scope = std::string_view{directory}};
  if (const auto* path = std::get_if<std::string_view>(&criteria.scope)) {
    scope_path = *path;
    criteria.scope = std::string_view{scope_path};
  }
  directory.assign("/reused/directory");
  places::observeQuery(criteria);
}

// END CASE

// CASE: place.variant_other_condition
// PAIR: place.variant_alternative
// SOURCE: src/gui/features/history/history-browser.cppm :: HistoryBrowser::prepareQuery
// STATUS: implemented
// CONTRACT: A branch on any other standard call, such as an operator, is not an alternative test.
// SCENARIO: The query is read when an optional flag it comes with is set; accept.
void placeVariantOtherCondition(const places::scoped_query& query, const std::optional<bool>& enabled) {
  if (*enabled) {
    places::observeQuery(query);
  }
}

// END CASE

// CASE: place.reborrow_fields
// PAIR: place.reborrow
// SOURCE: src/gui/ui/app/machines_coordinator.cpp :: MachinesCoordinator::configure (each client's session is reached through the Option boxes holding it)
// STATUS: implemented
// CONTRACT: The reference one evaluation of a call returns designates one part of what it borrows, so the fields reached through it stay apart, as those of a Rust reborrow do; another call, or a later evaluation of the same one, may return another part.
// SCENARIO: One field of the lists a call returns is read while another grows; accept.
namespace places {
  struct menu_lists {
    std::vector<int> all;
    std::vector<int> chosen;
  };

  class menu_holder {
  public:
    menu_lists& lists();

  private:
    menu_lists lists_;
  };
}

void placeReborrowFields(places::menu_holder& holder) {
  auto& lists = holder.lists();

  for (const int value : lists.all) {
    lists.chosen.push_back(value);
  }
}

// END CASE

// CASE: place.reborrow_twice
// PAIR: place.reborrow
// SOURCE: src/gui/ui/app/machines_coordinator.cpp :: MachinesCoordinator::configure (each client's session is reached through the Option boxes holding it)
// STATUS: implemented
// CONTRACT: The reference one evaluation of a call returns designates one part of what it borrows, so the fields reached through it stay apart, as those of a Rust reborrow do; another call, or a later evaluation of the same one, may return another part.
// SCENARIO: The lists are asked for twice, and the second one grows while the first is read; reject at the growth.
void placeReborrowTwice(places::menu_holder& holder) {
  for (const int value : holder.lists().all) {
    holder.lists().chosen.push_back(value); // expected-error [tbc-invalidated-borrow]
  }
}

// END CASE

// CASE: place.reborrow_repeated
// PAIR: place.reborrow
// SOURCE: src/gui/ui/app/machines_coordinator.cpp :: MachinesCoordinator::configure (each client's session is reached through the Option boxes holding it)
// STATUS: implemented
// CONTRACT: The reference one evaluation of a call returns designates one part of what it borrows, so the fields reached through it stay apart, as those of a Rust reborrow do; another call, or a later evaluation of the same one, may return another part.
// SCENARIO: A list kept from an earlier round is read after the call lends the lists again, as Rust's second `&mut` borrow does; reject at the call.
void placeReborrowRepeated(places::menu_holder& holder) {
  const std::vector<int>* earlier = nullptr;

  for (int round = 0; round < 2; ++round) {
    auto& lists = holder.lists(); // expected-error [tbc-invalidated-borrow]

    if (earlier != nullptr) {
      lists.all.push_back(round);
      places::observe(static_cast<int>(earlier->size()));
    }

    earlier = &lists.chosen;
  }
}

// END CASE

// CASE: place.write_through_merged
// PAIR: place.write_through
// SOURCE: src/runtime/server/composition/composition.cpp :: historical: AgentService::report (an agent found in the registry, or made for its pane)
// STATUS: implemented
// CONTRACT: A call through a reference or a pointer reborrows what it designates, as a Rust `&mut` does: it invalidates other borrows of those objects, never the variable's own, even when the variable borrows two places at once.
// SCENARIO: An entry is found in a field, or made through the object holding it, then changed through the one reference and reported; accept.
namespace places {
  struct registry_entry {
    std::vector<int> values;
    bool change(int by);
  };

  struct entry_table {
    registry_entry* findMut(int id) noexcept;
  };

  void report(const registry_entry& entry);

  class entry_service {
  public:
    registry_entry& ensure(int id);
    void update(int id);
    int updateKept(int id);

  private:
    entry_table entries_;
  };
}

void places::entry_service::update(int id) {
  auto* existing = entries_.findMut(id);
  if (existing == nullptr) {
    existing = &ensure(id);
  }

  auto& entry = *existing;
  if (entry.change(1)) {
    report(entry);
  }
}

// END CASE

// CASE: place.write_through_inner
// PAIR: place.write_through
// SOURCE: src/runtime/server/composition/composition.cpp :: historical: AgentService::report (an agent found in the registry, or made for its pane)
// STATUS: implemented
// CONTRACT: A call through a reference or a pointer reborrows what it designates, as a Rust `&mut` does: it invalidates other borrows of those objects, never the variable's own, even when the variable borrows two places at once.
// SCENARIO: A value inside the entry is kept across the change, which may replace it; reject at the change.
int places::entry_service::updateKept(int id) {
  auto* existing = entries_.findMut(id);
  if (existing == nullptr) {
    existing = &ensure(id);
  }

  auto& entry = *existing;
  if (entry.values.empty()) {
    return 0;
  }
  const int& first = entry.values[0];
  entry.change(1); // expected-error [tbc-invalidated-borrow]
  return first;
}

// END CASE

// CASE: place.write_through_reached
// PAIR: place.write_through_holder
// SOURCE: src/gui/ui/app/machine_roster.cpp :: MachineRoster (a client's session, whose effects it reaches by reference, is told it disconnected)
// STATUS: implemented
// CONTRACT: A call through a reference reborrows what the reference designates and what that object's own mutable references reach, as a Rust `&mut` does: it ends other borrows of those objects, never the reference's own.
// SCENARIO: A session that reaches its effects through a reference field is changed twice through the one reference to the client holding it; accept.
namespace places {
  struct host_effects {
    virtual void notify(int value) = 0;
  };

  struct session_state {
    void disconnected();
    bool settle();

    host_effects& effects;
  };

  struct machine_client {
    session_state session;
    int phase = 0;
  };

  struct client_store {
    machine_client& client(int slot);
  };
}

void placeWriteThroughReached(places::client_store& store, int slot) {
  auto& client = store.client(slot);

  client.session.disconnected();
  static_cast<void>(client.session.settle());
  client.phase = 0;
}

// END CASE

// CASE: place.write_through_holder_kept
// PAIR: place.write_through_holder
// SOURCE: src/gui/ui/app/machine_roster.cpp :: MachineRoster (a client's session, whose effects it reaches by reference, is told it disconnected)
// STATUS: implemented
// CONTRACT: A call through a reference reborrows what the reference designates and what that object's own mutable references reach, as a Rust `&mut` does: it ends other borrows of those objects, never the reference's own.
// SCENARIO: A value the session's log reference reaches is kept in another variable across the call; reject at the call.
namespace places {
  struct logged_session {
    void disconnected();

    std::vector<int>& log;
  };

  struct logged_client {
    logged_session session;
  };
}

int placeWriteThroughHolderKept(places::logged_client& client) {
  if (client.session.log.empty()) {
    return 0;
  }
  const int& first = client.session.log[0];

  client.session.disconnected(); // expected-error [tbc-invalidated-borrow]
  return first;
}

// END CASE

// CASE: place.write_through_lent
// PAIR: place.write_through_method
// SOURCE: src/gui/main.cpp :: main (the launch is configured through the roster the window controller lends)
// STATUS: implemented
// CONTRACT: A call through what a method of a variable lends reborrows that variable, as Rust's `client.roster_mut().configure()` does: it ends other borrows of what it reaches, never the variable's own.
// SCENARIO: A controller built on an arena configures its roster through the accessor, then is used again; accept.
namespace places {
  struct launch_arena {
    std::vector<int> blocks;
  };

  struct launch_roster {
    void configure(int value);

    launch_arena& arena;
  };

  class launch_controller {
  public:
    explicit launch_controller(launch_arena& arena);

    launch_roster* roster() noexcept;
    void open(int value);
  };
}

void placeWriteThroughLent(places::launch_arena& arena) {
  places::launch_controller controller{arena};

  controller.roster()->configure(1);
  controller.open(2);
}

// END CASE

// CASE: place.write_through_lent_other
// PAIR: place.write_through_method
// SOURCE: src/gui/main.cpp :: main (the launch is configured through the roster the window controller lends)
// STATUS: implemented
// CONTRACT: A call through what a method of a variable lends reborrows that variable, as Rust's `client.roster_mut().configure()` does: it ends other borrows of what it reaches, never the variable's own.
// SCENARIO: A value inside the lent part is kept in another variable while the part grows through the accessor; reject at the growth.
namespace places {
  struct lent_part {
    void grow();

    std::vector<int> values;
  };

  struct lent_owner {
    lent_part& part();
  };
}

int placeWriteThroughLentOther(places::lent_owner& owner) {
  auto& part = owner.part();
  if (part.values.empty()) {
    return 0;
  }
  const int& first = part.values[0];

  owner.part().grow(); // expected-error [tbc-invalidated-borrow]
  return first;
}

// END CASE

// CASE: place.write_through_checked
// PAIR: place.write_through_local
// SOURCE: src/gui/main.cpp :: main (the roster the window controller lends goes through a checked accessor before it is configured)
// STATUS: implemented
// CONTRACT: A call through what a function of one argument returns from a part a variable lends reborrows that variable, as Rust's elision lends the result from the one input and `held(client.roster_mut()).configure()` reborrows `client`: it ends other borrows of what it reaches, never the variable's own.
// SCENARIO: The roster the controller lends passes through a function of that pointer alone, which checks it and returns it as a reference, then is configured, and the controller is used again; accept.
namespace places {
  struct held_arena {
    std::vector<int> blocks;
  };

  struct held_roster {
    void configure(int value);
  };

  class held_controller {
  public:
    explicit held_controller(tbc::mut_a<held_arena> arena) noexcept
        : arena_(&arena) {}

    held_roster* roster() noexcept {
      return &roster_;
    }

    void open(int value);

  private:
    tbc::val_a<held_arena*> arena_;
    held_roster roster_;
  };

  template <typename Object>
  Object& checkedPart(Object* object) noexcept {
    if (object == nullptr) {
      __builtin_trap();
    }

    return *object;
  }
}

void placeWriteThroughChecked() {
  places::held_arena arena;
  places::held_controller controller{arena};

  places::checkedPart(controller.roster()).configure(1);
  controller.open(2);
}

// END CASE

// CASE: place.write_through_held_other
// PAIR: place.write_through_local
// SOURCE: src/gui/main.cpp :: main (the roster the window controller lends is held in a local and checked before it is configured)
// STATUS: implemented
// CONTRACT: A call through a local pointer to what a method of a variable lends ends the borrows other variables keep of what it reaches.
// SCENARIO: A value inside the lent part is kept in another variable while the part grows through the local pointer; reject at the growth.
namespace places {
  struct held_owner {
    lent_part* part() noexcept;
  };
}

int placeWriteThroughHeldOther(places::held_owner& owner) {
  auto* const part = owner.part();
  if (part == nullptr || part->values.empty()) {
    return 0;
  }
  const int& first = part->values[0];

  part->grow(); // expected-error [tbc-invalidated-borrow]
  return first;
}

// END CASE

// CASE: place.write_through_checked_other
// PAIR: place.write_through_local
// SOURCE: src/gui/main.cpp :: main (the roster the window controller lends goes through a checked accessor before it is configured)
// STATUS: implemented
// CONTRACT: A call through what a function of one argument returns from a part a variable lends reborrows only that variable: it ends the borrows other variables keep of what it reaches.
// SCENARIO: A value inside the lent part is kept in another variable while the part grows through a function of the accessor's result alone; reject at the growth.
int placeWriteThroughCheckedOther(places::held_owner& owner) {
  auto* const part = owner.part();
  if (part == nullptr || part->values.empty()) {
    return 0;
  }
  const int& first = part->values[0];

  places::checkedPart(owner.part()).grow(); // expected-error [tbc-invalidated-borrow]
  return first;
}

// END CASE

// CASE: place.write_through_pointer_to_holder
// PAIR: place.write_through_local
// SOURCE: lib/tbc/docs/rust-parity.md :: G1 (a cursor that keeps a mutable pointer to a container and a view of its elements)
// STATUS: implemented
// CONTRACT: An aggregate that keeps a mutable pointer to a place and a view of the same place holds two conflicting borrows, as Rust rejects `Cursor { owner: &mut values, rest: &values }`; a declared call through a local pointer to it ends the borrows the aggregate itself keeps of what it reaches.
// SCENARIO: A callee known by its declaration resizes the container through the pointer field while the view field is read after it; reject the aggregate and the call.
namespace places {
  struct cursor {
    std::vector<int>* owner;
    std::span<const int> rest;
  };

  void advance(cursor* at);
}

int placeWriteThroughPointerToHolder(std::vector<int>& values) {
  if (values.empty()) {
    return 0;
  }

  places::cursor at{&values, values}; // expected-error [tbc-conflicting-borrow]
  auto* const pointer = &at;

  places::advance(pointer); // expected-error [tbc-invalidated-borrow]
  return at.rest.front();
}

// END CASE

// CASE: place.write_through_callback
// PAIR: place.write_through_inferred
// SOURCE: lib/base/text/json/json.cppm :: JsonValue::eachElement (each element is handed to the caller's consumer)
// STATUS: implemented
// CONTRACT: A call through a reference to an object whose callee the checker reads, as a lambda's call operator, reborrows that reference, as Rust calls an `&mut impl FnMut` again and again: it ends other borrows, never the reference's own.
// SCENARIO: A generic walk hands each element to a consumer it takes by forwarding reference, which counts into a capture; accept.
namespace places {
  struct element_list {
    template <typename Consumer>
    void each(Consumer&& consume) const {
      for (const int value : values) {
        consume(value);
      }
    }

    std::vector<int> values;
  };
}

int placeWriteThroughCallback(const places::element_list& list) {
  int total = 0;

  list.each([&](int value) {
    total += value;
  });
  return total;
}

// END CASE

// CASE: place.write_through_callback_grows
// PAIR: place.write_through_inferred
// SOURCE: lib/base/text/json/json.cppm :: JsonValue::eachElement (each element is handed to the caller's consumer)
// STATUS: implemented
// CONTRACT: A call through a reference to an object whose callee the checker reads, as a lambda's call operator, reborrows that reference, as Rust calls an `&mut impl FnMut` again and again: it ends other borrows, never the reference's own.
// SCENARIO: The consumer grows a list while another variable keeps one of its values across the call; reject at the call.
int placeWriteThroughCallbackGrows(std::vector<int>& values) {
  if (values.empty()) {
    return 0;
  }
  const int& first = values[0];
  auto grow = [&](int value) {
    values.push_back(value);
  };

  grow(1); // expected-error [tbc-invalidated-borrow]
  return first;
}

// END CASE

// CASE: place.write_through_callback_this
// PAIR: place.write_through_inferred
// SOURCE: src/cli/commands/hooks/command/command.cpp :: historical: Event (a workspace root is kept from each element of a list)
// STATUS: implemented
// CONTRACT: A call through a reference to an object whose callee the checker reads, as a lambda's call operator, reborrows that reference, as Rust calls an `&mut impl FnMut` again and again: it ends other borrows, never the reference's own.
// SCENARIO: A method hands each element to a consumer that captures this object and changes one of its fields; accept.
namespace places {
  class root_reader {
  public:
    void read(const element_list& roots) {
      roots.each([&](int root) {
        if (first_ == 0) {
          first_ = root;
        }
      });
    }

  private:
    int first_ = 0;
  };
}

void placeWriteThroughCallbackThis(const places::element_list& roots) {
  places::root_reader reader;

  reader.read(roots);
}

// END CASE
