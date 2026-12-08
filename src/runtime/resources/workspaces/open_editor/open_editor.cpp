module telar.runtime.resources.workspaces.open_editor;

namespace telar::runtime::resources::workspaces {

  void OpenEditor::fail(resources::Clients& clients, std::uint64_t client, std::uint64_t request_id, FailureCode code, std::string_view message) { // NOLINT(bugprone-easily-swappable-parameters): the client, then its request, as RequestFailed names them
    if (auto* asker = clients.find(client)) {
      asker->connection.send(RequestFailed{.request_id = request_id, .code = code, .message = message});
    }
  }

}
