export module telar.runtime.resources.panes.configure_terminal;

import telar.runtime.dispatch;
import telar.wire.pane_io;

export namespace telar::runtime::resources::panes {

  // Configures a pane's terminal: its colors and the desktop it reports.
  struct ConfigureTerminal {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::ConfigureTerminalColors, dispatch::Control<telar::ReadPaneTheme>, telar::ConfigurePaneDesktop>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
