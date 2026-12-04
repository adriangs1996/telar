export module telar.cli.commands.review;

import std;
import telar.tbc;

import telar.cli.console.command_limit;
import telar.wire.review;
import telar.base.memory.allocators;
import telar.base.ds;

// Interface: review.cppm
export {
  // `telar review --json [SOURCE]` and `telar review comment`: the review of the worktree the
  // command runs in, read and commented through the runtime. `telar review [SOURCE]` alone opens
  // it in a window, as a routed command.
  namespace telar::runtime::cli::review {

    enum class Command : std::uint8_t {
      show,
      comment,
    };

    struct Options {
      Command command = Command::show;
      ds::Option<std::string_view> socket;
      bool json = false;
      std::string_view source;
      ReviewCommentTarget target = ReviewCommentTarget::lines;
      std::string_view file;
      std::uint32_t from = 0;
      std::uint32_t to = 0;
      std::uint64_t reply_to = 0;
      std::string_view text;

      // The words after the family.
      static tbc::val_a<Options> parse(tbc::val_a<Arguments> words);
    };

    int run(Memory& memory, const Options& options);

  }
}
