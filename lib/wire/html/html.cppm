export module telar.wire.html;

// The HTML documents a program shows in a pane: their pages, their state, which every view of a
// document shares, and the tag a program prints on each row a document covers. Since cqp00022.

import std;
import telar.wire.vocabulary;
import telar.base.ds;

export namespace telar {
  using telar::MessageSchema;
}

export {
  namespace telar {

    struct HtmlWireLimits {
      static constexpr std::size_t html_bytes = std::size_t{1024} * 1024;
      static constexpr std::size_t title_bytes = 256;
      static constexpr std::size_t key_bytes = 256;
      static constexpr std::size_t value_bytes = std::size_t{64} * 1024;
      // What the state of one document may hold, keys and values together: with its page, a
      // document stays well inside one frame.
      static constexpr std::size_t state_bytes = std::size_t{1024} * 1024;
      static constexpr std::size_t entries = 1024;
      static constexpr std::size_t listed = 512;
      // The rows a block may cover.
      static constexpr std::uint16_t rows = 200;
    };

    // Who wrote a value: the program, through `telar html`, or the person, through a page.
    enum class HtmlOrigin : Byte {
      agent,
      user,
    };

    // What a write changed: the page, the state, or the whole document, removed.
    enum class HtmlChange : Byte {
      page,
      state,
      removed,
    };

    // One key of a document's state and its value, a JSON text. An empty value removes the key.
    struct HtmlEntry {
      std::string_view key;
      std::string_view value;
      HtmlOrigin origin{};
    };

    template <>
    struct BodySchema<HtmlEntry>
        : Serializer<
              Field<&HtmlEntry::key, DisplayText16<HtmlWireLimits::key_bytes, false>, "key">,
              Field<&HtmlEntry::value, SizedText<u32, HtmlWireLimits::value_bytes, true, TextRule::utf8_no_nul>, "value">,
              Field<&HtmlEntry::origin, EnumByte<HtmlOrigin, std::to_underlying(HtmlOrigin::user)>, "origin">> {};

    // Keeps a page as document `id`, a new one when `id` is 0, which every view of it loads again.
    // `pane_id` is the pane it was put from, 0 outside one. Answered with HtmlStored.
    struct PutHtml {
      std::uint64_t request_id{};
      std::uint64_t id{};
      std::uint64_t pane_id{};
      std::string_view title;
      std::string_view html;

      void validate() const;
    };

    template <>
    struct MessageSchema<PutHtml>
        : Schema<
              Direction::client,
              ClientTag::put_html,
              Field<&PutHtml::request_id, NonzeroU64, "request_id">,
              Field<&PutHtml::id, u64, "id">,
              Field<&PutHtml::pane_id, u64, "pane_id">,
              Field<&PutHtml::title, DisplayText16<HtmlWireLimits::title_bytes>, "title">,
              Field<&PutHtml::html, SizedText<u32, HtmlWireLimits::html_bytes, false, TextRule::utf8_no_nul>, "html">> {};

    // Writes keys of document `id`'s state, each with `origin`; the last write of a key wins.
    // Answered with HtmlStored, or RequestFailed when the state would pass its bytes.
    struct WriteHtmlState {
      std::uint64_t request_id{};
      std::uint64_t id{};
      std::span<const HtmlEntry> entries;
    };

    template <>
    struct MessageSchema<WriteHtmlState>
        : Schema<
              Direction::client,
              ClientTag::write_html_state,
              Field<&WriteHtmlState::request_id, NonzeroU64, "request_id">,
              Field<&WriteHtmlState::id, NonzeroU64, "id">,
              Field<&WriteHtmlState::entries, CountedSpan<u16, ValueCodec<HtmlEntry>, HtmlWireLimits::entries>, "entries">> {};

    // Forgets document `id`, its page and its state. Answered with HtmlStored.
    struct RemoveHtml {
      std::uint64_t request_id{};
      std::uint64_t id{};
    };

    template <>
    struct MessageSchema<RemoveHtml>
        : Schema<Direction::client, ClientTag::remove_html, Field<&RemoveHtml::request_id, NonzeroU64, "request_id">, Field<&RemoveHtml::id, NonzeroU64, "id">> {};

    // Document `id`, its page and its state. Answered with HtmlDocument.
    struct ReadHtml {
      std::uint64_t request_id{};
      std::uint64_t id{};
    };

    template <>
    struct MessageSchema<ReadHtml>
        : Schema<Direction::client, ClientTag::read_html, Field<&ReadHtml::request_id, NonzeroU64, "request_id">, Field<&ReadHtml::id, NonzeroU64, "id">> {};

    // The documents the runtime keeps, newest first. Answered with HtmlList.
    struct ListHtml {
      std::uint64_t request_id{};
    };

    template <>
    struct MessageSchema<ListHtml>
        : Schema<Direction::client, ClientTag::list_html, Field<&ListHtml::request_id, NonzeroU64, "request_id">> {};

    // Asks the runtime to send this client an HtmlChanged after each change of document `id`, of
    // every document when it is 0, or to stop. Answered with RequestCompleted.
    struct WatchHtml {
      std::uint64_t request_id{};
      std::uint64_t id{};
      bool watch{};
    };

    template <>
    struct MessageSchema<WatchHtml>
        : Schema<Direction::client, ClientTag::watch_html, Field<&WatchHtml::request_id, NonzeroU64, "request_id">, Field<&WatchHtml::id, u64, "id">, Field<&WatchHtml::watch, BoolByte, "watch">> {};

    // Opens a pane in tab `location` that shows document `id`. Answered as CreatePane is.
    struct CreateHtmlPane {
      std::uint64_t request_id{};
      TabLocation location{};
      TerminalSize size{};
      std::uint64_t id{};

      void validate() const;
    };

    template <>
    struct MessageSchema<CreateHtmlPane>
        : Schema<
              Direction::client,
              ClientTag::create_html_pane,
              Field<&CreateHtmlPane::request_id, NonzeroU64, "request_id">,
              Field<&CreateHtmlPane::location, ValueCodec<TabLocation>, "location">,
              Field<&CreateHtmlPane::size, ValueCodec<TerminalSize>, "size">,
              Field<&CreateHtmlPane::id, NonzeroU64, "id">> {};

    // Pane `pane_id` shows document `id`: sent after the PaneKindNotice of an html pane.
    struct HtmlPane {
      std::uint64_t pane_id{};
      std::uint64_t id{};
    };

    template <>
    struct MessageSchema<HtmlPane>
        : Schema<Direction::server, ServerTag::html_pane, Field<&HtmlPane::pane_id, NonzeroU64, "pane_id">, Field<&HtmlPane::id, NonzeroU64, "id">> {};

    // A change of document `id`: its page, now at `version`, the keys of its state written, or
    // the document removed. `revision` grows with each change of the document.
    struct HtmlChangeBody {
      std::uint64_t id{};
      HtmlChange change{};
      std::uint64_t version{};
      std::uint64_t revision{};
      std::span<const HtmlEntry> entries;
    };

    template <>
    struct BodySchema<HtmlChangeBody>
        : Serializer<
              Field<&HtmlChangeBody::id, NonzeroU64, "id">,
              Field<&HtmlChangeBody::change, EnumByte<HtmlChange, std::to_underlying(HtmlChange::removed)>, "change">,
              Field<&HtmlChangeBody::version, u64, "version">,
              Field<&HtmlChangeBody::revision, u64, "revision">,
              Field<&HtmlChangeBody::entries, CountedSpan<u16, ValueCodec<HtmlEntry>, HtmlWireLimits::entries>, "entries">> {};

    // What a PutHtml, WriteHtmlState or RemoveHtml changed.
    struct HtmlStored {
      std::uint64_t request_id{};
      HtmlChangeBody stored;
    };

    template <>
    struct MessageSchema<HtmlStored>
        : Schema<Direction::server, ServerTag::html_stored, Field<&HtmlStored::request_id, NonzeroU64, "request_id">, Field<&HtmlStored::stored, ValueCodec<HtmlChangeBody>, "stored">> {};

    // Sent unasked to each client that watches the document, after any client changed it.
    struct HtmlChanged : HtmlChangeBody {};

    template <>
    struct MessageSchema<HtmlChanged> : MessageLayout<Direction::server, ServerTag::html_changed, BodySchema<HtmlChangeBody>> {};

    struct HtmlDocument {
      std::uint64_t request_id{};
      std::uint64_t id{};
      std::uint64_t version{};
      std::uint64_t revision{};
      // The pane it was put from, 0 outside one.
      std::uint64_t pane_id{};
      std::string_view title;
      std::string_view html;
      std::span<const HtmlEntry> entries;
    };

    template <>
    struct MessageSchema<HtmlDocument>
        : Schema<
              Direction::server,
              ServerTag::html_document,
              Field<&HtmlDocument::request_id, NonzeroU64, "request_id">,
              Field<&HtmlDocument::id, NonzeroU64, "id">,
              Field<&HtmlDocument::version, u64, "version">,
              Field<&HtmlDocument::revision, u64, "revision">,
              Field<&HtmlDocument::pane_id, u64, "pane_id">,
              Field<&HtmlDocument::title, DisplayText16<HtmlWireLimits::title_bytes>, "title">,
              Field<&HtmlDocument::html, SizedText<u32, HtmlWireLimits::html_bytes, false, TextRule::utf8_no_nul>, "html">,
              Field<&HtmlDocument::entries, CountedSpan<u16, ValueCodec<HtmlEntry>, HtmlWireLimits::entries>, "entries">> {};

    struct HtmlSummary {
      std::uint64_t id{};
      std::uint64_t version{};
      std::uint64_t pane_id{};
      // Milliseconds since the epoch.
      std::int64_t updated_ms{};
      // The page and the state together.
      std::uint32_t bytes{};
      std::string_view title;
    };

    template <>
    struct BodySchema<HtmlSummary>
        : Serializer<
              Field<&HtmlSummary::id, NonzeroU64, "id">,
              Field<&HtmlSummary::version, u64, "version">,
              Field<&HtmlSummary::pane_id, u64, "pane_id">,
              Field<&HtmlSummary::updated_ms, i64, "updated_ms">,
              Field<&HtmlSummary::bytes, u32, "bytes">,
              Field<&HtmlSummary::title, DisplayText16<HtmlWireLimits::title_bytes>, "title">> {};

    struct HtmlList {
      std::uint64_t request_id{};
      // The runtime keeps more documents than the list names.
      bool truncated{};
      std::span<const HtmlSummary> documents;
    };

    template <>
    struct MessageSchema<HtmlList>
        : Schema<
              Direction::server,
              ServerTag::html_list,
              Field<&HtmlList::request_id, NonzeroU64, "request_id">,
              Field<&HtmlList::truncated, BoolByte, "truncated">,
              Field<&HtmlList::documents, CountedSpan<u16, ValueCodec<HtmlSummary>, HtmlWireLimits::listed>, "documents">> {};

    // The tag a program prints on row `row` of the `rows` a document covers: `⟦t:<id> row/rows⟧`,
    // the id in 12 characters of Crockford's base32, lowercase. Short, so a row never wraps it.
    namespace html_tag {

      inline constexpr std::string_view open = "\xE2\x9F\xA6t:";
      inline constexpr std::string_view close = "\xE2\x9F\xA7";
      inline constexpr std::size_t id_characters = 12;
      // The ids the runtime gives: 60 random bits, 12 characters of 5.
      inline constexpr std::uint64_t id_limit = std::uint64_t{1} << 60U;
      inline constexpr std::string_view alphabet = "0123456789abcdefghjkmnpqrstvwxyz";
      inline constexpr unsigned bits_per_character = 5U;

      // The first byte of every tag, which a scan looks for before anything else.
      inline constexpr char lead = '\xE2';

      struct Tag {
        std::uint64_t id{};
        std::uint16_t row{};
        std::uint16_t rows{};
        // Bytes into the text scanned where the tag starts, and its length.
        std::size_t offset{};
        std::size_t size{};
      };

      // The id in 12 characters; `id` below id_limit.
      [[nodiscard]] constexpr ds::Array<char, id_characters> formatId(std::uint64_t id) noexcept {
        ds::Array<char, id_characters> text{};

        for (std::size_t index = 0; index < id_characters; ++index) {
          text.atMut(id_characters - 1 - index) = alphabet[(id >> (bits_per_character * index)) & (alphabet.size() - 1)];
        }

        return text;
      }

      // An id of 12 characters of the alphabet; none for anything else, uppercase included.
      [[nodiscard]] constexpr ds::Option<std::uint64_t> parseId(std::string_view text) noexcept {
        if (text.size() != id_characters) {
          return ds::none;
        }

        std::uint64_t id = 0;

        for (const auto character : text) {
          const auto digit = alphabet.find(character);
          if (digit == std::string_view::npos) {
            return ds::none;
          }

          id = (id << bits_per_character) | digit;
        }

        return id == 0 ? ds::Option<std::uint64_t>{} : ds::Option<std::uint64_t>{id};
      }

      // The first tag in `text` from `from` on. A tag that does not parse is passed over.
      [[nodiscard]] ds::Option<Tag> find(std::string_view text, std::size_t from = 0) noexcept;

      // Writes `⟦t:<id> row/rows⟧` to `output`, which holds at least `max_bytes`: the brackets,
      // `t:`, the id, a space, and two numbers below 1000 around the slash.
      inline constexpr std::size_t max_bytes = open.size() + id_characters + 1 + 3 + 1 + 3 + close.size();
      [[nodiscard]] std::size_t format(std::span<char> output, std::uint64_t id, std::uint16_t row, std::uint16_t rows) noexcept;

      // Rewrites `text`, a terminal's text made plain, into `out`: the rows a document's tags
      // cover become one line, `[HTML: <title> · t:<id>]`, so a search or a copy reads the block
      // by its title. `title` names a document's title, empty when it is not known.
      template <typename Out, typename Title>
      [[tbc::generic]] void collapse(std::string_view text, Out& out, const Title& title) {
        out.clear();
        std::size_t from = 0;
        std::uint64_t last = 0;

        while (const auto tag = find(text, from)) {
          const auto gap = text.substr(from, tag->offset - from);
          // A row after the one before it, with only line breaks between, joins that row's line.
          const bool joins = tag->id == last && tag->row != 1 && gap.find_first_not_of(" \r\n") == std::string_view::npos;

          if (!joins) {
            out.append(gap);
            const auto id = formatId(tag->id);
            const std::string_view name = title(tag->id);

            out.append("[HTML: ");
            out.append(name.empty() ? std::string_view{"untitled"} : name);
            out.append(" \xC2\xB7 t:");
            out.append(std::string_view{id.data(), id.size()});
            out.push(']');
          }

          last = tag->id;
          from = tag->offset + tag->size;
        }

        out.append(text.substr(from));
      }

    }

  } // namespace telar
}
