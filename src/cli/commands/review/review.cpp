module telar.cli.commands.review;

import std;
import telar.tbc;
import telar.sys.posix;
import telar.base.text;

import telar.cli.console.command_limit;
import telar.cli.session.control_session;
import telar.cli.console.output;
import telar.platform.paths;
import telar.wire.review;
import telar.wire.vocabulary;
import telar.base.memory.allocators;
import telar.base.ds;

namespace telar::runtime::cli::review {
  namespace {

    constexpr unsigned reply_timeout_seconds = 30;
    constexpr ds::Array<std::string_view, 4> group_names{"code", "tests", "docs", "folded"};
    constexpr ds::Array<std::string_view, 5> status_names{"added", "modified", "deleted", "renamed", "type_changed"};
    constexpr ds::Array<std::string_view, 8> state_names{"pending", "sent", "draft", "accepted", "dismissed", "outdated", "applied", "resolved"};

    template <typename Enum, std::size_t Size>
    std::string_view nameOf(Enum value, const ds::Array<std::string_view, Size>& names) noexcept {
      const auto index = static_cast<std::size_t>(value);

      return index < Size ? names[index] : names[0];
    }

    // The directory the command runs in: the review is of the worktree it is in.
    tbc::val_a<Text> workingDirectory(tbc::mut_a<Memory> memory) {
      ds::Array<char, PATH_MAX> directory{};
      [[tbc::unsafe("getcwd writes at most directory.size() bytes, a NUL among them, into directory")]] const auto* const resolved = ::getcwd(directory.dataMut(), directory.size());
      if (resolved == nullptr) {
        usage("NoWorkingDirectory");
      }

      return Text{memory, std::string_view{directory.data()}};
    }

    // `FILE:LINE` or `FILE:FROM-TO`, from one.
    void parseLines(tbc::mut_a<Options> options, tbc::val_a<std::string_view> place) {
      const auto colon = place.rfind(':');
      if (colon == std::string_view::npos || colon == 0) {
        usage("InvalidLines");
      }

      options.file = place.substr(0, colon);

      const auto lines = place.substr(colon + 1);
      const auto dash = lines.find('-');
      const auto from = parseExact<std::uint32_t>(lines.substr(0, dash));
      const auto through = dash == std::string_view::npos ? from : parseExact<std::uint32_t>(lines.substr(dash + 1));

      if (!from || !through || *from == 0 || *through < *from) {
        usage("InvalidLines");
      }

      options.from = *from;
      options.to = *through;
    }

    void appendJson(Text& output, const ReviewChangeSet& set) {
      ds::formatTo(output, R"({{"source":{},"label":{},"root":{},"base":{},"readonly":{},"truncated":{},"files":[)", quoteJson(set.source), quoteJson(set.label), quoteJson(set.root), quoteJson(set.base), set.readonly, set.truncated);
      for (std::size_t index = 0; index < set.files.size(); ++index) {
        const auto& file = set.files[index];

        ds::formatTo(output, R"({}{{"path":{},"old_path":{},"status":{},"group":{},"added":{},"removed":{},"binary":{},"folded":{},"too_large":{},"hunks":{},"viewed":{},"blockers":{},"flags":{}}})", index == 0 ? "" : ",", quoteJson(file.path), quoteJson(file.old_path), quoteJson(nameOf(file.status, status_names)), quoteJson(nameOf(file.group, group_names)), file.added, file.removed, file.binary, file.folded, file.too_large, file.hunks, file.viewed, file.blockers, quoteJson(file.flags));
      }

      output.append("],\"hunks\":[");
      for (std::size_t index = 0; index < set.hunks.size(); ++index) {
        const auto& hunk = set.hunks[index];
        const auto path = hunk.file < set.files.size() ? set.files[hunk.file].path : std::string_view{};

        ds::formatTo(output, R"({}{{"path":{},"id":"{:016x}","old_start":{},"old_count":{},"new_start":{},"new_count":{},"viewed":{},"staged":{}}})", index == 0 ? "" : ",", quoteJson(path), hunk.id, hunk.old_start, hunk.old_count, hunk.new_start, hunk.new_count, hunk.viewed, hunk.staged);
      }

      output.append("],\"comments\":[");
      for (std::size_t index = 0; index < set.comments.size(); ++index) {
        const auto& comment = set.comments[index];

        ds::formatTo(output, R"({}{{"id":{},"parent":{},"path":{},"from":{},"to":{},"author":{},"state":{},"sent_to":{},"created_at":{},"source":{}}})", index == 0 ? "" : ",", comment.id, comment.parent, quoteJson(comment.path), comment.from, comment.to, quoteJson(comment.author), quoteJson(nameOf(comment.state, state_names)), quoteJson(comment.sent_to), comment.created_at, quoteJson(comment.source));
      }

      output.append("],\"evidence\":");
      if (const auto& evidence = set.evidence) {
        ds::formatTo(output, R"({{"command":{},"exit_code":{},"finished":{},"changed":{}}})", quoteJson(evidence->command), evidence->exit_code, evidence->finished, evidence->changed);
      } else {
        output.append("null");
      }

      output.append("}\n");
    }

    int respond(Memory& memory, const Options& options) {
      ServerOptions server_options{};

      server_options.socket = options.socket.valueOr("");
      const RuntimePaths<Memory> paths{memory, server_options, process_environment};
      ControlSession session{memory, paths.socket.data()};
      const auto directory = workingDirectory(memory);
      Text output{memory};

      session.receiveTimeout(reply_timeout_seconds);
      if (options.command == Command::show) {
        const auto set = session.template exchange<ReviewChangeSet>(QueryReview{.path = directory.view(), .source = options.source});

        appendJson(output, set);
        writeText(output);
        return 0;
      }

      // The pane the command says it runs in: a label of the comment, which any process can set.
      const auto pane = parseExact<std::uint64_t>(ProcessEnvironment{}.lookup("TELAR_PANE_ID")).valueOr(0);
      const auto commented = session.template exchange<ReviewCommented>(ReviewComment{
          .path = directory.view(),
          .source = options.source,
          .target = options.target,
          .file = options.file,
          .from = options.from,
          .to = options.to,
          .reply_to = options.reply_to,
          .pane_id = pane,
          .text = options.text,
      });

      if (options.json) {
        ds::formatTo(output, "{{\"id\":{}}}\n", commented.id);
      } else {
        ds::formatTo(output, "Commented: {}\n", commented.id);
      }

      writeText(output);
      return 0;
    }

    // The comment a reply is to: a positive id.
    std::uint64_t commentId(std::string_view word) {
      const auto id = parseExact<std::uint64_t>(word).valueOr(0);

      if (id == 0) {
        usage("InvalidComment");
      }

      return id;
    }

    // A comment names its lines, unless it is of a hunk, global or a reply, and has a text that fits.
    void checkComment(const Options& options) {
      if (options.target == ReviewCommentTarget::lines && options.file.empty()) {
        usage("MissingLines");
      }

      if (options.text.empty()) {
        usage("MissingText");
      }

      if (options.text.size() > ReviewWireLimits::comment_bytes) {
        usage("CommentTooLong");
      }
    }

  }

  Options Options::parse(Arguments words) {
    Cursor cursor{words};
    Options options;

    if (!cursor.empty() && std::string_view{cursor.rest()[0]} == "comment") {
      static_cast<void>(cursor.next());
      options.command = Command::comment;
    }

    while (const auto word = cursor.next()) {
      const auto argument = *word;

      if (argument == "--socket") {
        options.socket = cursor.take("MissingSocket");
      } else if (argument == "--json") {
        options.json = true;
      } else if (argument == "--source" && options.command == Command::comment) {
        options.source = cursor.take("MissingSource");
      } else if (argument == "--hunk" && options.command == Command::comment && options.file.empty()) {
        options.target = ReviewCommentTarget::hunk;
        parseLines(options, cursor.take("MissingLines"));
        options.to = options.from;
      } else if (argument == "--global" && options.command == Command::comment) {
        options.target = ReviewCommentTarget::global;
      } else if (argument == "--reply" && options.command == Command::comment) {
        options.target = ReviewCommentTarget::reply;
        options.reply_to = commentId(cursor.take("MissingComment"));
      } else if (argument.starts_with("--")) {
        usage("UnknownOption");
      } else if (options.command == Command::show && options.source.empty()) {
        options.source = argument;
      } else if (options.command == Command::comment && options.target == ReviewCommentTarget::lines && options.file.empty()) {
        parseLines(options, argument);
      } else if (options.command == Command::comment && options.text.empty()) {
        options.text = argument;
      } else {
        usage("UnexpectedArgument");
      }
    }

    if (options.command == Command::comment) {
      checkComment(options);
    }

    return options;
  }

  int run(Memory& memory, const Options& options) {
    try {
      return respond(memory, options);
    } catch (const std::exception& error) {
      return commandFailure("review", error);
    }
  }

}
