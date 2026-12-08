export module telar.cli.commands.html;

import std;
import telar.tbc;

import telar.cli.console.command_limit;
import telar.base.memory.allocators;
import telar.base.ds;

export {
  // `telar html`: HTML documents an agent shows in its pane, kept by the runtime with the state
  // every view of them shares.
  namespace telar::runtime::cli::html {

    enum class Command : std::uint8_t {
      put,
      show,
      set,
      get,
      watch,
      list,
      remove,
      open,
    };

    struct Options {
      Command command = Command::put;
      ds::Option<std::string_view> socket;
      bool json = false;
      // The document, 0 for a new one or, for watch, for every one.
      std::uint64_t id = 0;
      std::string_view path;
      std::string_view title;
      // Rows to print, 0 for the ones the window measures.
      std::uint16_t rows = 0;
      bool page = false;
      std::uint64_t client = 0;
      // The key get reads; empty for the whole document.
      std::string_view key;
      // The words after the command, whose values set writes: KEY=VALUE or a JSON object.
      Arguments arguments;

      // The words after the family.
      static tbc::val_a<Options> parse(tbc::val_a<Arguments> words);
    };

    int run(Memory& memory, const Options& options);

  }
}
