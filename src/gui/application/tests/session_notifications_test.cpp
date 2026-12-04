#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif

#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <span>
#include <string>
#include <string_view>

import telar.testing;
import telar.gui.tests.agent_fixture;
import telar.gui.application.tests.session_fixture;
import telar.gui.application;
import telar.gui.features.notifications;
import telar.wire.agents;
import telar.wire.layout;
import telar.base.ds;
import telar.wire.clients;
import telar.wire.pane_io;
import telar.wire.nvim;
import telar.wire.review;
import telar.wire.vocabulary;
import telar.base.memory.allocators;

namespace {

  using telar::testing::check;
  using namespace telar;
  using namespace telar::gui;
  using namespace telar::gui::features::notifications;
  using telar::gui::test::agentSnapshotEntry;
  using namespace telar::gui::application::tests::session_fixture;

  struct Clock {
    static inline std::uint64_t now_ns = 0;

    static std::uint64_t nowNanoseconds() noexcept {
      return now_ns;
    }
  };

  // A session that reads `Clock`.
  struct Client : telar::gui::application::tests::session_fixture::TestSession<SystemAllocator> {
    Client(SystemAllocator& memory, Transport& transport)
        : TestSession(memory, transport, &Clock::nowNanoseconds) {}
  };

  constexpr std::uint64_t second = 1'000'000'000;

  void wireMessagesOwnTextAndRetainStructuredActions() {
    SystemAllocator memory;
    Transport transport;
    Client client{memory, transport};

    Clock::now_ns = second;
    std::string title = "Review required";
    std::string body = "The build needs a decision";
    std::string link = "https://example.com/build";
    Notification message;

    message.level = NotificationLevel::warning;
    message.duration_ms = min_notification_duration_ms;
    message.target = {.kind = NotificationTarget::Kind::tab, .id = 2};
    message.title = title;
    message.message = body;
    message.link = link;
    check(deliver(client, message) == application::Change::notification, "a wire notification must publish a dedicated view change");
    title.assign("modified");
    body.assign("modified");
    link.assign("https://other.example");
    const auto& notice = application::notifications::center(client).items().front();

    check(notice.title.view() == "Review required" && notice.message.view() == "The build needs a decision" && notice.link.view() == "https://example.com/build", "notification text must outlive wire decoding and caller mutations");
    check(notice.level == NotificationLevel::warning && notice.target.kind == NotificationTarget::Kind::tab && notice.target.id == 2, "wire metadata must remain structured for rendering and activation");
    check(notice.expires_at_ns == second + NotificationItem::transition_duration_ns + (min_notification_duration_ms * NotificationInput::nanoseconds_per_millisecond), "wire milliseconds must become the original monotonic lifetime");
  }

  void agentTransitionsPublishOnlyAfterACommittedRevision() {
    SystemAllocator memory;
    Transport transport;
    Client client{memory, transport};
    ds::Array entries{agentSnapshotEntry()};

    entries.atMut(0).display_name = "Custom provider";
    entries.atMut(0).status = AgentStatus::blocked;
    Clock::now_ns = second;
    deliver(client, AgentSnapshot{.revision = 1, .entries = entries});
    check(application::notifications::center(client).items().empty(), "an initial blocked agent must not invent a transition");
    entries.atMut(0).status = AgentStatus::working;
    deliver(client, AgentSnapshot{.revision = 2, .entries = entries});
    entries.atMut(0).status = AgentStatus::blocked;
    Clock::now_ns = 2 * second;
    deliver(client, AgentSnapshot{.revision = 3, .entries = entries});
    check(application::notifications::center(client).items().size() == 1 && application::notifications::center(client).items().front().message.view() == "Custom provider in pane 1 is waiting for input", "committed transitions must use current provider metadata");
    const auto revision = application::notifications::revision(client);

    deliver(client, AgentSnapshot{.revision = 3, .entries = entries});
    check(application::notifications::revision(client) == revision, "stale snapshots must not extend alert lifetimes");
    client.disconnected();
    entries.atMut(0).status = AgentStatus::failed;
    deliver(client, AgentSnapshot{.revision = 1, .entries = entries});
    check(application::notifications::revision(client) == revision, "source replacement must retain old notices without comparing retired agent identities");
  }

  void routedDismissalCompletesOnceAndPreservesItsRoute() {
    SystemAllocator memory;
    Transport transport;
    Client client{memory, transport};

    Clock::now_ns = second;
    application::notifications::publish(client, {.title = "Dismiss me", .message = {}, .link = {}});
    Clock::now_ns += NotificationItem::transition_duration_ns;
    application::notifications::advance(client, Clock::now_ns);
    const auto id = application::notifications::center(client).items().front().id;
    ClientCommand command{.request_id = 1, .route = {.id = 2, .generation = 3}, .action = ClientAction::notification_dismiss, .target_id = id.value};

    check(deliver(client, command) == application::Change::notification, "routed dismissal must notify the host scheduler");
    const auto completed = transport.last<CompleteClientCommand>();

    check(completed.status == ClientCommandStatus::applied && completed.target_id == id.value && completed.route.id == command.route.id && completed.route.generation == command.route.generation, "successful dismissal must preserve the routed reply identity");
    check(application::notifications::center(client).items().front().phase == NotificationItem::Phase::exiting, "dismissal must preserve the original fade instead of deleting immediately");
    const auto revision = application::notifications::revision(client);

    ++command.request_id;
    check(deliver(client, command) == application::Change::none, "a repeated dismissal must not restart its transition");
    const auto repeated = transport.last<CompleteClientCommand>();

    check(repeated.status == ClientCommandStatus::failed && repeated.text == "NotificationNotFound" && application::notifications::revision(client) == revision, "a stale routed action must return the original bounded failure");
    Clock::now_ns += NotificationItem::transition_duration_ns;
    application::notifications::advance(client, Clock::now_ns);
    check(application::notifications::center(client).items().empty(), "a completed fade must remove its retained payload");
  }

  void activationNavigatesBySemanticTargetOnce() {
    SystemAllocator memory;
    Transport transport;
    Client client{memory, transport};

    openFirstPane(client, transport);
    const ds::Array workspaces{WorkspaceListEntry{.workspace = 1, .name = "First", .path = "/first"}, WorkspaceListEntry{.workspace = 2, .name = "Second", .path = "/second"}};

    deliver(client, WorkspaceList{.revision = 1, .entries = workspaces});
    ds::Array entries{agentSnapshotEntry()};

    entries.atMut(0).pane_id = 2;
    entries.atMut(0).location = {.workspace = {.kind = WorkspaceLocation::Kind::workspace, .id = 2}, .tab_id = 2};
    deliver(client, AgentSnapshot{.revision = 1, .entries = entries});
    Clock::now_ns = second;
    application::notifications::publish(client, {.target = {.kind = NotificationTarget::Kind::pane, .id = 2}, .title = "Open pane", .message = {}, .link = {}});
    const auto pane_notice = application::notifications::center(client).items().front().id;

    check(application::notifications::activate(client, pane_notice) && client.activeTab()->location.tab_id == 2 && client.activeTab()->focused_pane == 2, "an alert for an unseen agent must select its actual pane and workspace");
    const auto destination = entries.front().location;
    const ds::Array destination_panes{PaneDescriptor{.pane_id = 2, .lifecycle = PaneLifecycle::running, .pane_generation = 1}};

    deliver(client, TabSnapshot{.request_id = transport.last<RequestTabSnapshot>().request_id, .location = destination, .panes = destination_panes});
    const auto arrival = transport.last<OpenPane>();

    deliver(client, PaneOpened{.request_id = arrival.request_id, .pane_id = 2, .location = destination, .pane_generation = 1});
    check(!client.requestsPending(), "the unseen-pane notification must finish its canonical attachment and tab snapshot");
    const auto acknowledgements = transport.count(ClientTag::acknowledge_agent);

    check(!application::notifications::activate(client, pane_notice) && transport.count(ClientTag::acknowledge_agent) == acknowledgements, "repeated activation must not send duplicate acknowledgements");

    application::notifications::publish(client, {.target = {.kind = NotificationTarget::Kind::tab, .id = 1}, .title = "Open tab", .message = {}, .link = {}});
    check(application::notifications::activate(client, application::notifications::center(client).items().front().id) && client.activeTab()->location.tab_id == 1, "a tab target must resolve its current workspace membership");
    const auto returning = transport.last<OpenPane>();

    deliver(client, PaneOpened{.request_id = returning.request_id, .pane_id = 1, .location = client.activeTab()->location, .pane_generation = 1});
    check(!client.requestsPending(), "returning to an already loaded tab must complete its pane attachment");
    check(application::notifications::targetVisible(client, {.kind = NotificationTarget::Kind::pane, .id = 1}), "a pane already present in the active layout must be suppressed in presentation");
    application::notifications::publish(client, {.target = {.kind = NotificationTarget::Kind::workspace, .id = 2}, .title = "Open workspace", .message = {}, .link = {}});
    check(application::notifications::activate(client, application::notifications::center(client).items().front().id), "a workspace notification must be admitted once");
    const auto opening = transport.last<OpenPane>();

    check(opening.target.kind == PaneTarget::Kind::workspace && opening.target.id == destination.workspace.id, "workspace activation must request the canonical destination through the normal selection flow");
    deliver(client, PaneOpened{.request_id = opening.request_id, .pane_id = 2, .location = destination, .pane_generation = 1});
    deliver(client, TabSnapshot{.request_id = transport.last<RequestTabSnapshot>().request_id, .location = destination, .panes = destination_panes});
    const ds::Array destination_tabs{TabDescriptor{.tab_id = destination.tab_id, .pane_count = 1}};

    deliver(client, WorkspaceSnapshot{.request_id = transport.last<RequestWorkspaceSnapshot>().request_id, .workspace = destination.workspace, .name = "Second", .tabs = destination_tabs});
    check(!client.requestsPending() && client.activeTab()->location.workspace.id == destination.workspace.id, "canonical workspace arrival must complete before presenting the notification's target");
  }

  // The editor of the review tab the session asked for, `pane`, opens: what it was asked to show.
  template <typename Client>
  void openReviewTab(Client& client, Transport& transport, std::uint64_t pane, std::uint64_t tab) {
    const auto request = transport.last<CreateNvimPane>();

    deliver(client, PaneKindNotice{.pane_id = pane, .kind = PaneKind::nvim});
    deliver(client, TabCreated{.request_id = request.request_id, .location = {.workspace = request.location.workspace, .tab_id = tab}, .position = 1, .label = "", .root_pane_id = pane, .pane_generation = 1});
    deliver(client, NvimFrame{.pane_id = pane, .frame_id = 1, .cursor_grid = 1, .mode = "normal"});
  }

  // An agent whose turn is done in a workspace with changes: its card is a review of them, which
  // opens in a tab of its worktree with the explorer on its lens, and acknowledges the turn.
  void aFinishedTurnWithChangesOffersItsReview() {
    SystemAllocator memory;
    Transport transport;
    TestSession client{memory, transport};

    openFirstPane(client, transport);
    ds::Array projects{WorkspaceListEntry{.workspace = 1, .name = "project", .path = "/home/dev/project", .tab_count = 1, .branch = "main"}};
    ds::Array entries{agentSnapshotEntry()};

    deliver(client, WorkspaceList{.revision = 1, .entries = projects});
    deliver(client, AgentSnapshot{.revision = 1, .entries = entries});
    entries.atMut(0).status = AgentStatus::done;
    deliver(client, AgentSnapshot{.revision = 2, .entries = entries});
    check(application::notifications::center(client).items().front().target.kind == NotificationTarget::Kind::pane, "a turn that left no changes goes to its pane");

    projects.atMut(0).dirty = true;
    deliver(client, WorkspaceList{.revision = 2, .entries = projects});
    entries.atMut(0).status = AgentStatus::working;
    deliver(client, AgentSnapshot{.revision = 3, .entries = entries});
    entries.atMut(0).status = AgentStatus::done;
    deliver(client, AgentSnapshot{.revision = 4, .entries = entries});

    const auto& card = application::notifications::center(client).items().front();

    check(card.target.kind == NotificationTarget::Kind::review && card.target.id == 1, "a turn that left changes offers their review");

    const auto acknowledgements = transport.count(ClientTag::acknowledge_agent);
    const auto editors = transport.count(ClientTag::create_nvim_pane);

    check(application::notifications::activate(client, card.id), "the review card is admitted");
    check(transport.count(ClientTag::create_nvim_pane) == editors + 1 && transport.last<CreateNvimPane>().new_tab && transport.last<CreateNvimPane>().cwd == "/home/dev/project", "an editor in a tab of its own, at the agent's checkout");
    check(transport.count(ClientTag::acknowledge_agent) == acknowledgements + 1 && transport.last<AcknowledgeAgent>().pane_id == 1, "and the turn is acknowledged");

    openReviewTab(client, transport, 2, 2);
    check(transport.last<NvimReview>().pane_id == 2 && transport.last<NvimReview>().source == "worktree:main", "the editor reviews the agent's branch");

    const auto* editor = application::nvim::editor(client, 2);

    check(editor != nullptr && editor->explores && editor->explores_review && editor->explore.view() == "/home/dev/project", "and asks for the explorer on its checkout, in the review's lens");
  }

  // The same for an agent in another workspace: the window goes there, and the review's tab is
  // made once it shows.
  void aReviewInAnotherWorkspaceOpensThere() {
    SystemAllocator memory;
    Transport transport;
    TestSession client{memory, transport};

    openFirstPane(client, transport);
    const ds::Array workspaces{
        WorkspaceListEntry{.workspace = 1, .name = "project", .path = "/home/dev/project", .tab_count = 1, .branch = "main"},
        WorkspaceListEntry{.workspace = 2, .name = "fix-scrollback", .path = "/home/dev/fix-scrollback", .tab_count = 1, .branch = "fix-scrollback", .dirty = true},
    };
    ds::Array entries{agentSnapshotEntry()};
    const TabLocation agent_tab{.workspace = {.kind = WorkspaceLocation::Kind::workspace, .id = 2}, .tab_id = 2};

    entries.atMut(0).pane_id = 2;
    entries.atMut(0).location = agent_tab;
    entries.atMut(0).status = AgentStatus::done;
    deliver(client, WorkspaceList{.revision = 1, .entries = workspaces});
    deliver(client, AgentSnapshot{.revision = 1, .entries = entries});

    const auto editors = transport.count(ClientTag::create_nvim_pane);

    check(application::activity::review(client, 2, 1), "the review is admitted");
    check(transport.count(ClientTag::create_nvim_pane) == editors && transport.last<AcknowledgeAgent>().pane_id == 2, "the window goes to the agent's workspace first, and the turn is acknowledged");

    const auto arrival = transport.last<OpenPane>();
    const ds::Array panes{PaneDescriptor{.pane_id = 2, .lifecycle = PaneLifecycle::running, .pane_generation = 1}};
    const ds::Array tabs{TabDescriptor{.tab_id = agent_tab.tab_id, .pane_count = 1}};

    deliver(client, PaneOpened{.request_id = arrival.request_id, .pane_id = 2, .location = agent_tab, .pane_generation = 1});
    deliver(client, TabSnapshot{.request_id = transport.last<RequestTabSnapshot>().request_id, .location = agent_tab, .panes = panes});
    check(transport.count(ClientTag::create_nvim_pane) == editors, "no tab while the workspace is still arriving");
    deliver(client, WorkspaceSnapshot{.request_id = transport.last<RequestWorkspaceSnapshot>().request_id, .workspace = agent_tab.workspace, .name = "fix-scrollback", .tabs = tabs});
    check(transport.count(ClientTag::create_nvim_pane) == editors + 1 && transport.last<CreateNvimPane>().new_tab && transport.last<CreateNvimPane>().location.workspace.id == 2 && transport.last<CreateNvimPane>().cwd == "/home/dev/fix-scrollback", "once it shows, an editor in a tab of its own there, at the worktree");

    openReviewTab(client, transport, 3, 3);
    check(transport.last<NvimReview>().pane_id == 3 && transport.last<NvimReview>().source == "worktree:fix-scrollback", "which reviews the worktree's branch");
    check(application::nvim::editor(client, 3)->explores_review, "with the explorer on its lens");
  }

  // E2E-8: the runtime's count of the hunks an agent changed since a send takes the place of the
  // card its finished turn raised.
  void aReviewAgainTakesThePlaceOfTheAgentsCard() {
    SystemAllocator memory;
    Transport transport;
    Client client{memory, transport};
    ds::Array entries{agentSnapshotEntry()};

    Clock::now_ns = second;
    deliver(client, AgentSnapshot{.revision = 1, .entries = entries});
    entries.atMut(0).status = AgentStatus::done;
    deliver(client, AgentSnapshot{.revision = 2, .entries = entries});

    const auto done = application::notifications::center(client).items().front().id;
    Notification again;

    again.level = NotificationLevel::success;
    again.target = {.kind = NotificationTarget::Kind::review, .id = 1};
    again.title = "codex · pane 1";
    again.message = "Review again: 2 hunks changed since";
    deliver(client, again);

    const auto& center = application::notifications::center(client);

    check(center.find(done)->phase == NotificationItem::Phase::exiting, "the agent's done card leaves");
    check(center.items().size() == 2 && center.items().front().message.view() == "Review again: 2 hunks changed since" && center.items().front().target.kind == NotificationTarget::Kind::review, "for the card that counts what changed and opens its review");
  }

  const telar::testing::Case case_review_again{"session_notifications.a_review_again_takes_the_place_of_the_agents_card", aReviewAgainTakesThePlaceOfTheAgentsCard};
  const telar::testing::Case case_wire_messages_own_text_and_retain_structured_actions{"session_notifications.wire_messages_own_text_and_retain_structured_actions", wireMessagesOwnTextAndRetainStructuredActions};
  const telar::testing::Case case_agent_transitions_publish_only_after_a_committed_revision{"session_notifications.agent_transitions_publish_only_after_a_committed_revision", agentTransitionsPublishOnlyAfterACommittedRevision};
  const telar::testing::Case case_routed_dismissal_completes_once_and_preserves_its_route{"session_notifications.routed_dismissal_completes_once_and_preserves_its_route", routedDismissalCompletesOnceAndPreservesItsRoute};
  const telar::testing::Case case_review{"session_notifications.a_finished_turn_with_changes_offers_its_review", aFinishedTurnWithChangesOffersItsReview};
  const telar::testing::Case case_review_elsewhere{"session_notifications.a_review_in_another_workspace_opens_there", aReviewInAnotherWorkspaceOpensThere};
  const telar::testing::Case case_activation_navigates_by_semantic_target_once{"session_notifications.activation_navigates_by_semantic_target_once", activationNavigatesBySemanticTargetOnce};

}
