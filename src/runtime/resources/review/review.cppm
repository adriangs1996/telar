export module telar.runtime.resources.review;

import std;
import telar.wire.agents;
import telar.tbc;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.config.runtime;
import telar.runtime.dispatch;
import telar.runtime.nvim.editor;
import telar.runtime.resources.agents;
import telar.runtime.resources.review.sessions;
import telar.runtime.resources.review.worker;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.layout;
import telar.wire.pane_io;
import telar.wire.review;
import telar.wire.runtime;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources {

  // The review: its worker, and what it asks and hands out. It reads the panes, their agents and
  // the worktrees; it writes to the editors, launches a reviewer's tab and prompts an agent through
  // the views the loop lends (panes::Editors, workspaces::Tabs, agents::Prompts).
  class Review {
  public:
    static constexpr std::string_view owner = "review";
    static constexpr dispatch::Place place = dispatch::Place::memory;

    Review(tbc::mut_a<ConcurrentMemory> memory, const review::ReviewOptions& options);

    // What a review reads of the other resources.
    struct Sight {
      tbc::ref_a<PaneStore> panes;
      tbc::ref_a<resources::Agents> agents;
      tbc::ref_a<AgentManifests> manifests;
      tbc::ref_a<runtime::Worktrees> worktrees;
    };

    // Asks the worker, with what the panes and their agents show. A request it has no room for is
    // told to who asked: its editor, or its client.
    template <typename Editors>
    [[tbc::generic]] inline void ask(review::ReviewRequest&& request, const Sight& sight, Editors& editors, state::memory::Clients& clients) {
      const auto pane = request.pane;
      const auto client = request.client;
      const auto request_id = request.request_id;

      if (submit(std::move(request), sight)) {
        return;
      }

      constexpr std::string_view busy = "The review is busy; try again.";

      if (pane != 0) {
        notice(editors, pane, busy);
      } else if (auto* asker = clients.find(client)) {
        asker->connection.send(RequestFailed{.request_id = request_id, .code = FailureCode::resource_limit, .message = busy});
      }
    }

    // Hands out what the worker answered: calls to the editors, cards to the windows that drive
    // them, the reply to the client that asked, and comments to the agent they go to.
    template <typename Editors, typename Tabs, typename Prompts>
    [[tbc::generic]] inline void reviewed(review::ReviewResult& result, const Sight& sight, Editors& editors, state::memory::Clients& clients, Tabs& tabs, Prompts& prompts) {
      const std::string_view calls{result.editor.data(), result.editor.size()};
      std::size_t start = 0;

      for (std::size_t index = 0; index < result.editor_ends.size(); ++index) {
        const auto end = result.editor_ends[index];

        tell(editors, result.editor_panes[index], calls.substr(start, end - start));
        start = end;
      }

      // A card goes to the window that drives its editor, while it shows it.
      start = 0;
      for (std::size_t index = 0; index < result.card_ends.size(); ++index) {
        const auto end = result.card_ends[index];
        const auto editor = asNvim(sight.panes.find(result.card_panes[index]));
        auto* driver = editor ? clients.find(editor->body.driver) : nullptr;

        if (driver != nullptr && driver->attachment(editor->core.id) != nullptr) {
          driver->connection.sendPayload(result.cards.view().subspan(start, end - start));
        }

        start = end;
      }

      if (!result.reply.empty()) {
        if (auto* client = clients.find(result.client)) {
          client->connection.sendPayload(result.reply.view());
        }
      }

      tellInteractive(clients, result);
      if (result.delivery) {
        deliver(result.pane, *result.delivery, sight, editors, clients, tabs, prompts);
      }

      askNext(result, sight, editors, clients);
    }

    // Asks for the review of each turn an agent finished: a ready sound is a turn that went from
    // working to done.
    template <typename Editors>
    [[tbc::generic]] inline void askFinishedTurns(const Sight& sight, Editors& editors, state::memory::Clients& clients) {
      for (const auto sound : sight.agents.sounds()) {
        if (sound.sound == AgentSound::ready) {
          ask(finishedTurn(sound), sight, editors, clients);
        }
      }
    }

    // Tells the editors the agents, once they or the workspaces changed.
    template <typename Editors>
    [[tbc::generic]] inline void tellEditorsAgents(const Sight& sight, std::uint64_t workspace_revision, Editors& editors) {
      ds::String<ConcurrentMemory> json{memory_};

      if (agentsChanged(sight, workspace_revision, json)) {
        editors.tellEach([&](NvimEditor& editor) {
          return editor.agents(json.view());
        });
      }
    }

    // Gives the worker a hunk an agent's tool wrote, for the turn that wrote it.
    void noteWrite(const PaneStore& panes, std::uint64_t pane_id, std::string_view event);

    [[nodiscard]] int descriptor() const noexcept;

    template <typename Consumer>
    [[tbc::generic]] inline void collect(Consumer&& consume) {
      worker_.collect(std::forward<Consumer>(consume));
    }

  private:
    // Fills in what the request says of the panes, their agents and their builds, and gives it to
    // the worker; false when the worker has no room.
    bool submit(review::ReviewRequest&& request, const Sight& sight);

    static void addEvidence(review::ReviewRequest& request, const PaneStore& panes);

    [[nodiscard]] review::ReviewRequest finishedTurn(const AgentSoundNotification& sound);

    // Whether the agents or the workspaces changed since the editors were told; `json` is then the
    // list the editors show.
    bool agentsChanged(const Sight& sight, std::uint64_t workspace_revision, ds::String<ConcurrentMemory>& json);

    static void tellInteractive(state::memory::Clients& clients, const review::ReviewResult& result);

    // Whether the editor's review asks a next thing, which `request` then asks.
    static bool next(const review::ReviewResult& result, const PaneStore& panes, review::ReviewRequest& request);

    template <typename Editors>
    [[tbc::generic]] inline void askNext(const review::ReviewResult& result, const Sight& sight, Editors& editors, state::memory::Clients& clients) {
      review::ReviewRequest request{memory_};

      if (next(result, sight.panes, request)) {
        ask(std::move(request), sight, editors, clients);
      }
    }

    template <typename Editors>
    [[tbc::generic]] inline static void tell(Editors& editors, std::uint64_t pane_id, std::string_view json) {
      editors.tell(pane_id, [&](NvimEditor& editor) {
        return editor.review(json);
      });
    }

    template <typename Editors>
    [[tbc::generic]] inline void notice(Editors& editors, std::uint64_t pane_id, std::string_view message) {
      tell(editors, pane_id, noticeJson(message).view());
    }

    // `{"kind":"notify","message":…,"level":"warn"}`, which the review module shows with vim.notify.
    [[nodiscard]] ds::String<ConcurrentMemory> noticeJson(std::string_view message) const;

    // Sends the comments of the editor's review to the agent they go to: a new one, launched in a
    // tab, or one a pane runs, prompted.
    template <typename Editors, typename Tabs, typename Prompts>
    [[tbc::generic]] inline void deliver(std::uint64_t editor, const review::ReviewDelivery& delivery, const Sight& sight, Editors& editors, state::memory::Clients& clients, Tabs& tabs, Prompts& prompts) {
      const auto editor_pane = asNvim(sight.panes.find(editor));
      const auto* driver = editor_pane ? clients.find(editor_pane->body.driver) : nullptr;

      if (driver == nullptr) {
        notice(editors, editor, "No window shows this editor; comments stay pending.");
        return;
      }

      std::uint64_t pane = delivery.pane;

      if (!delivery.program.empty()) {
        const auto started = startReviewer(editor, delivery, sight, editors, tabs);
        if (!started) {
          return;
        }

        pane = *started;
      } else if (!promptReviewer(editor, editor_pane->body.driver, delivery, editors, prompts)) {
        return;
      }

      ask(delivered(editor, pane, delivery, sight.panes), sight, editors, clients);
    }

    // The receipt the worker marks the comments sent by, with whom they went to.
    [[nodiscard]] review::ReviewRequest delivered(std::uint64_t editor, std::uint64_t pane, const review::ReviewDelivery& delivery, const PaneStore& panes);

    // The tab a new reviewer is launched in: the provider's program, from its manifest, with the
    // prompt as its argument, in the worktree's workspace, or the editor's.
    struct Reviewer {
      explicit Reviewer(ConcurrentMemory& memory);

      ds::String<ConcurrentMemory> label;
      ds::String<ConcurrentMemory> program;
      std::uint64_t workspace = 0;
    };

    // False when no manifest names the delivery's program.
    static bool reviewer(std::uint64_t editor, const review::ReviewDelivery& delivery, const Sight& sight, Reviewer& reviewer);

    template <typename Editors, typename Tabs>
    [[tbc::generic]] inline ds::Option<std::uint64_t> startReviewer(std::uint64_t editor, const review::ReviewDelivery& delivery, const Sight& sight, Editors& editors, Tabs& tabs) {
      // Its tab's size until a window shows it.
      constexpr std::uint16_t columns = 120;
      constexpr std::uint16_t rows = 40;
      Reviewer started{memory_};

      if (!reviewer(editor, delivery, sight, started)) {
        notice(editors, editor, "telar does not know how to start that agent.");
        return ds::none;
      }

      ds::Vec<std::string_view, ConcurrentMemory> arguments{memory_};

      arguments.push(started.program.view());
      for (const auto& argument : delivery.arguments.view()) {
        arguments.push(argument.view());
      }

      arguments.push(delivery.text.view());
      try {
        return tabs.launch(LaunchTab{.request_id = 1, .workspace = started.workspace, .label = started.label.view(), .size = {.cols = columns, .rows = rows, .cell_width_px = 0, .cell_height_px = 0}, .launch = {.cwd = delivery.directory.view(), .arguments = arguments.view()}});
      } catch (const RequestError& error) {
        notice(editors, editor, error.what());
        return ds::none;
      }
    }

    template <typename Editors, typename Prompts>
    [[tbc::generic]] inline bool promptReviewer(std::uint64_t editor, std::uint64_t driver, const review::ReviewDelivery& delivery, Editors& editors, Prompts& prompts) { // NOLINT(bugprone-easily-swappable-parameters): the editor that asked, then the pane of the agent that reviews
      // shortcut: the runtime asks as the editor's window, which is told this request's completion
      // under an id no window uses; a full input queue is told only to it.
      const SendPaneText request{.request_id = std::numeric_limits<std::uint64_t>::max(), .pane_id = delivery.pane, .pane_generation = delivery.generation, .mode = PaneTextMode::prompt, .text = delivery.text.view()};

      try {
        prompts.send(driver, request);
        return true;
      } catch (const RequestError& error) {
        notice(editors, editor, refusal(error.code(), delivery).view());
        return false;
      }
    }

    // What the editor is told when the agent refused its comments.
    [[nodiscard]] ds::String<ConcurrentMemory> refusal(FailureCode code, const review::ReviewDelivery& delivery) const;

    tbc::mut_a<ConcurrentMemory> memory_;
    tbc::val_a<review::Worker> worker_;
    std::uint64_t editors_agents_revision_ = 0;
    std::uint64_t editors_workspace_revision_ = 0;
  };

}

export namespace telar::runtime::resources::review {

  // The review's worker answered.
  struct Reviewed {};

}
