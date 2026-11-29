export module telar.gui.ui.app.panes.attachments:attachments_controller;

import std;
import telar.gui.qt;
import :attachment_shelf;
import telar.gui.ui.kit.store;
import telar.gui.ui.kit.machines;
import telar.gui.foundation.core;
import telar.gui.foundation.keys;
import telar.gui.foundation.model;
import telar.gui.application;
import telar.base.ds;

export namespace telar::gui::qt {

  // The clipboard images pasted into an agent's prompt: the shelf under the focused pane that
  // lists them, and the modal that shows one.
  //
  // The shelf follows one machine: the active one once its focused pane is an agent that takes
  // images, and the one before while the active one shows none, so that a machine without an
  // agent leaves the shelf of the other alone. It reserves rows under the agent's pane and
  // writes the markers the agent reads. An agent on this computer reads the clipboard itself; one
  // on another machine reads that machine's, so its Ctrl+V is held while the image is taken here,
  // and the image is staged there and its path pasted to the agent. It reads the store and the
  // display the window pushes. The window takes the input away from the panes while the modal is
  // open.
  class [[qt::object, qt_qml_named("AttachmentsController"), qt_qml_uncreatable("Use the window's attachments")]] AttachmentsController final : public QObject {
  public:
    static const QMetaObject staticMetaObject;
    [[nodiscard]] const QMetaObject* metaObject() const override;
    void* qt_metacast(const char* name) override;
    int qt_metacall(QMetaObject::Call call, int id, void** args) override;
    static void qt_static_metacall(QObject* object, QMetaObject::Call call, int id, void** args);
    enum class QmlIsUncreatable : quint8 {
      yes = 1,
    };
    void qt_qmlMarker_uncreatable();

    AttachmentsController(Store& store, ApplicationAllocator& memory, QObject* parent = nullptr);
    ~AttachmentsController() override = default;
    AttachmentsController(const AttachmentsController&) = delete;
    AttachmentsController& operator=(const AttachmentsController&) = delete;
    AttachmentsController(AttachmentsController&&) = delete;
    AttachmentsController& operator=(AttachmentsController&&) = delete;

    [[nodiscard]] AttachmentShelf* shelf() noexcept;
    [[nodiscard]] QVariantMap geometry() const;
    [[nodiscard]] QVariantMap modalGeometry() const;
    [[nodiscard]] bool modalOpen() const noexcept;

    // Follows the local session's focused agent: its prompt, and the rows the shelf reserves.
    void synchronize();
    // Notifies the geometries when what they are measured from moved.
    void publishGeometry();
    void setDisplay(const application::window::DisplayMetrics& display);
    // A key the window received while the modal is open belongs to it.
    bool interceptKey(QKeyEvent& event);
    // A key a pane is about to receive: the Ctrl+V of an agent on another machine is taken, to
    // stage the clipboard's image there, and given back to the pane when the clipboard holds none.
    bool takeKey(std::uint64_t pane_id, const QKeyEvent& event);
    // A key a pane received: Ctrl+V takes the clipboard's image, and editing keys move the
    // markers the shelf tracks.
    void key(std::uint64_t pane_id, const TerminalKey& key);
    // The local pane drew a frame: the markers the agent reads are read again from it.
    void reconcileFrame(std::uint64_t pane_id);

    [[qt::signal]] void geometryChanged();
    // The shelf or its modal changed what it shows.
    [[qt::signal]] void changed();
    // The modal opened or closed; while it is open the panes take no input.
    [[qt::signal]] void modalChanged(bool open);
    [[qt::signal]] void failed(const QString& message);

  private:
    // What the geometries are measured from.
    struct Inputs {
      WorkbenchGeometry host;
      Rect terminal;
      CellRectangle reserved;
      double density = 1;
      bool shelf = false;

      [[tbc::hot_path]] inline bool operator==(const Inputs& other) const {
        return host == other.host && terminal == other.terminal && reserved == other.reserved && std::equal_to<>{}(density, other.density) && shelf == other.shelf;
      }
    };

    // A Ctrl+V taken from the agent of a pane on another machine while the image is captured.
    struct HeldPaste {
      application::machines::MachineClientKey source;
      AttachmentTarget target;
      TerminalKey key;
    };

    void shelfChanged();
    void dismiss(std::uint64_t identity);
    void captured(AttachmentTarget target, QByteArrayView png);
    void missed(AttachmentTarget target);
    // The client of the machine the shelf follows.
    [[nodiscard]] const MachineClient& source() const noexcept;
    [[nodiscard]] MachineClient& sourceMut() noexcept;
    [[nodiscard]] static ds::Option<AttachmentPrompt> promptOf(const MachineClient& client);

    Store& store_;
    ds::Option<application::machines::MachineClientKey> source_;
    ds::Option<HeldPaste> held_;
    AttachmentShelf shelf_;
    bool modal_open_ = false;
    ds::Option<Inputs> published_;
    application::window::DisplayMetrics display_{};

  public:
    static constexpr auto qt_properties = telar::qt::properties(
        telar::qt::property("shelf", &AttachmentsController::shelf).constant(),
        telar::qt::property("geometry", &AttachmentsController::geometry).withNotify(&AttachmentsController::geometryChanged),
        telar::qt::property("modalGeometry", &AttachmentsController::modalGeometry).withNotify(&AttachmentsController::geometryChanged)
    );
  };

}
