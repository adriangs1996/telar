export module telar.runtime.resources.editor:provision;

import std;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.wire.vocabulary;
import telar.wire.nvim;

export namespace telar::runtime::resources::editor {

  // The Neovim release telar provisions: `telar integration install editor` installs it under
  // the data directory, where the runtime looks for this version.
  [[nodiscard]] std::string_view pinnedNeovim() noexcept;

  // What of a host decides the Neovim an editor pane runs and where its configuration is kept.
  struct NvimHost {
    // Where telar keeps its own files: $XDG_DATA_HOME, or ~/.local/share.
    std::string_view data_home;
    // A Neovim the user named, $TELAR_NVIM; empty for none.
    std::string_view configured;
    // A Neovim that came in telar's own package, beside its programs; empty for none.
    std::string_view shipped;
  };

  // The Neovim an editor pane starts on a host, and the configuration it starts it with. The
  // program is the one the user named, else the one telar provisioned, else the one its
  // package brought, else whatever `nvim` the runtime's PATH has, which the editor then asks
  // for its version. The configuration is telar's own, written under the data directory, and
  // the user's layer over it is the one in telar's configuration directory, editor/init.lua:
  // the one of the user's own Neovim is never read.
  class Provision {
  public:
    // The name Neovim runs under: its configuration is $XDG_CONFIG_HOME/telar/editor, and its
    // plugins and its state are kept under telar/editor of its other directories. Never the
    // user's own `nvim`.
    static constexpr std::string_view own_name = "telar/editor";

    // Kept by the editor's worker, which writes the configuration and provisions each Neovim in
    // the order they were asked: one started after a configuration reads it.
    static constexpr std::string_view owner = "editor";
    static constexpr dispatch::Place place = dispatch::Place::disk;

    // `data_home` is where telar keeps its own files; `configuration`, where the editor's
    // configuration is kept, empty for none.
    explicit Provision(ConcurrentMemory& memory, std::string_view data_home = {}, std::string_view configuration = {});

    // Looks at the host as it is now: a Neovim added since the last pane is found by the next.
    void resolve(const NvimHost& host);

    // As resolve, on this runtime's host: $TELAR_NVIM, then the Neovim telar provisioned under
    // the data directory, then the one telar's package brought beside its programs.
    void resolve();

    // Makes the configuration hold `files` and nothing else (mirrorNvimConfiguration). Refused,
    // as an invalid request, without a configuration directory or with a path it may not hold.
    [[nodiscard]] dispatch::DiskResult<> configure(std::span<const NvimConfigurationFile> files);

    // The program to start: a path, or `nvim` to be found along the PATH.
    [[nodiscard]] std::string_view program() const noexcept;

    // telar's own init.lua; empty when it could not be written, and Neovim then starts on none.
    [[nodiscard]] std::string_view ownInit() const noexcept;

  private:
    ConcurrentMemory& memory_;
    ds::String<ConcurrentMemory> data_home_;
    ds::String<ConcurrentMemory> configuration_;
    ds::String<ConcurrentMemory> program_;
    ds::String<ConcurrentMemory> init_;
  };

  // What the editor's worker does with the Neovim it provisions, each failure of the disk in the
  // signature: editor::Provision, or what a test stands in for it.
  template <typename Provisions>
  concept Provisioning = requires(Provisions& provision, std::span<const NvimConfigurationFile> files) {
    { provision.configure(files) } -> std::same_as<dispatch::DiskResult<>>;
    provision.resolve();
    { provision.program() } -> std::same_as<std::string_view>;
    { provision.ownInit() } -> std::same_as<std::string_view>;
  };

  static_assert(Provisioning<Provision>);

  // The environment of a Neovim an editor pane starts with `arguments`, as the runtime builds
  // them or as a session saved them: on telar's own configuration, or on none, both of which
  // only the runtime names with -u, it keeps its files under Provision::own_name, and
  // TELAR_EDITOR_RUNTIME names the parsers and queries this telar brings, share/telar/editor
  // beside its programs, when it has them.
  [[nodiscard]] std::span<const EnvironmentEntry> nvimEnvironment(std::span<const std::string_view> arguments) noexcept;

  // What taking a client's editor configuration changed: the files written because they were new
  // or differed, and the files removed because the client had none of them.
  struct NvimConfigurationChange {
    std::size_t written = 0;
    std::size_t removed = 0;
  };

  // Makes `directory`, the absolute path of the editor's configuration, hold `files` and nothing
  // else, creating it if it has to. A file that differs is replaced whole; a file or a link the
  // client did not send is removed, and so is a directory that is left empty. A name that starts
  // with a dot is neither taken nor removed, so a checkout's .git stays where it is. A path that
  // is not a plain relative one, names a dot entry or comes twice refuses the whole
  // configuration before anything is written, with std::invalid_argument; one that cannot be
  // written throws SystemError, and what was written before it stays.
  NvimConfigurationChange mirrorNvimConfiguration(ConcurrentMemory& memory, std::string_view directory, std::span<const NvimConfigurationFile> files);

}
