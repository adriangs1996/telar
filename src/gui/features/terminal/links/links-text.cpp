module telar.gui.features.terminal.links;

import std;
import telar.tbc;
import telar.base.memory.allocators;
import telar.base.text;
import telar.gui.foundation.core;
import telar.gui.foundation.terminal;
import telar.gui.foundation.text;
import telar.wire.vocabulary;
import telar.base.ds;

namespace telar::gui::features::terminal::links {

  tbc::val_a<std::string_view> TextRange::view(tbc::val_a<std::string_view> text) const {
    return text.substr(start, end - start);
  }

  bool LinkText::validUtf8(std::string_view text) noexcept {
    try {
      validateUtf8(text);

      return true;
    } catch (const EncodingError&) {
      return false;
    }
  }

  ds::Option<std::size_t> LinkGrid::cellIndex(CellPosition point) const noexcept {
    if (columns == 0 || cells.size() != static_cast<std::size_t>(columns) * rows || point.x >= columns || point.y < scroll.offset || point.y - scroll.offset >= rows) {
      return {};
    }

    auto index = (static_cast<std::size_t>(point.y - scroll.offset) * columns) + point.x;
    if (padding(index)) {
      return {};
    }

    if (cells[index].width == CellWidth::continuation) {
      if (point.x == 0 || cells[index - 1].width != CellWidth::wide) {
        return {};
      }

      --index;
    }

    return index;
  }

  ds::Option<std::size_t> LinkGrid::previous(std::size_t index) const noexcept {
    while (index != 0) {
      if (index % columns == 0 && !joins((index / columns) - 1)) {
        return {};
      }

      --index;
      if (!padding(index)) {
        return index;
      }
    }

    return {};
  }

  ds::Option<std::size_t> LinkGrid::next(std::size_t index) const noexcept {
    while (index + 1 < cells.size()) {
      if ((index + 1) % columns == 0 && !joins(index / columns)) {
        return {};
      }

      ++index;
      if (!padding(index)) {
        return index;
      }
    }

    return {};
  }

  CellPosition LinkGrid::position(std::size_t index) const noexcept {
    return {.x = static_cast<std::uint16_t>(index % columns), .y = scroll.offset + static_cast<std::uint32_t>(index / columns)};
  }

  CellPosition LinkGrid::cellEnd(std::size_t index) const noexcept {
    auto result = position(index);

    result.x = static_cast<std::uint16_t>(std::min<unsigned>(columns, result.x + std::max(1U, static_cast<unsigned>(cells[index].width))));

    return result;
  }

  bool LinkGrid::complete(CellPosition first, CellPosition last) const noexcept {
    if (row_flags.empty()) {
      return true;
    }

    if (first.y == scroll.offset && first.x == 0 && flag(0, RowFlag::continuation)) {
      return false;
    }

    const auto last_row = row_flags.size() - 1;
    const auto last_column = columns - static_cast<unsigned>(flag(last_row, RowFlag::wide_padding));

    return last.y - scroll.offset != last_row || last.x != last_column || !flag(last_row, RowFlag::wrap);
  }

  bool LinkGrid::flag(std::size_t row, RowFlag value) const noexcept {
    return row < row_flags.size() && (row_flags[row] & static_cast<Byte>(value)) != 0;
  }

  bool LinkGrid::padding(std::size_t index) const noexcept {
    return flag(index / columns, RowFlag::wide_padding) && index % columns == columns - 1;
  }

  bool LinkGrid::joins(std::size_t row) const noexcept {
    return row + 1 < row_flags.size() && flag(row, RowFlag::wrap) && flag(row + 1, RowFlag::continuation);
  }

  template <Allocator Memory>
  ds::Option<LinkMatch> CellLinks::text(const Screen<Memory>& screen, CellPosition point) {
    return match({.cells = screen.cells(), .columns = screen.columns(), .rows = screen.rows(), .scroll = screen.scroll(), .row_flags = {}}, point);
  }

  template <Allocator Memory>
  ds::Option<LinkMatch> CellLinks::resolve(const Screen<Memory>& screen, CellPosition point) {
    const LinkGrid grid{.cells = screen.cells(), .columns = screen.columns(), .rows = screen.rows(), .scroll = screen.scroll(), .row_flags = screen.rowFlags()};
    const auto index = grid.cellIndex(point);
    if (!index) {
      return {};
    }

    if (const auto* run = screen.linkRunAt(static_cast<std::uint32_t>(*index))) {
      const auto target = LinkTarget::fromUri(screen.linkAt(static_cast<std::uint32_t>(*index)));
      if (!target) {
        return {};
      }

      return LinkMatch{.target = *target, .start = grid.position(run->start), .end = grid.cellEnd(run->start + run->len - 1), .metadata_index = run->link_index};
    }

    if (screen.metadataStatus() != MetadataStatus::complete && (screen.rowFlags(*index / screen.columns()) & static_cast<Byte>(RowFlag::hyperlinks)) != 0) {
      return {};
    }

    return match(grid, point);
  }

  template ds::Option<LinkMatch> CellLinks::text<telar::Memory>(const Screen<telar::Memory>& screen, CellPosition point);
  template ds::Option<LinkMatch> CellLinks::text<telar::ConcurrentMemory>(const Screen<telar::ConcurrentMemory>& screen, CellPosition point);
  template ds::Option<LinkMatch> CellLinks::resolve<telar::Memory>(const Screen<telar::Memory>& screen, CellPosition point);
  template ds::Option<LinkMatch> CellLinks::resolve<telar::ConcurrentMemory>(const Screen<telar::ConcurrentMemory>& screen, CellPosition point);

  template <std::size_t Capacity>
  BoundedText<Capacity> FilePath::decode(std::string_view text, EscapePolicy policy) {
    BoundedText<Capacity> decoded;

    while (!text.empty()) {
      if (!text.starts_with('%')) {
        decoded.append(text.substr(0, 1));
        text.remove_prefix(1);
        continue;
      }

      const auto character = escapedByte(text, policy);
      if (!character) {
        if (policy == EscapePolicy::strict) {
          throw std::invalid_argument{"InvalidFileLink"};
        }

        decoded.append(text.substr(0, 1));
        text.remove_prefix(1);
        continue;
      }

      decoded.append({&*character, 1});
      text.remove_prefix(escape_bytes);
    }

    return decoded;
  }

  ds::Option<UriView> UriView::parse(std::string_view text) {
    const auto colon = text.find(':');
    if (colon == std::string_view::npos || colon == 0) {
      return {};
    }

    UriView result{.scheme = text.substr(0, colon), .path = {}};
    const auto rest = text.substr(colon + 1);
    auto path_start = std::size_t{0};

    if (rest.starts_with("//")) {
      path_start = std::min(rest.find_first_of("/?#", 2), rest.size());
      if (!result.authority(rest.substr(2, path_start - 2), rest.substr(2).starts_with('/'))) {
        return {};
      }
    }

    const auto path_end = std::min(rest.find_first_of("?#", path_start), rest.size());

    result.path = rest.substr(path_start, path_end - path_start);
    auto suffix = rest.substr(path_end);
    if (suffix.starts_with('?')) {
      const auto query_end = std::min(suffix.find('#', 1), suffix.size());

      result.query = suffix.substr(1, query_end - 1);
      suffix.remove_prefix(query_end);
    }

    if (suffix.starts_with('#')) {
      result.fragment = suffix.substr(1);
    }

    return result;
  }

  ds::Option<std::uint16_t> UriView::parsePort(std::string_view text) noexcept {
    const auto negative = text.starts_with('-');
    if (text.starts_with('+') || negative) {
      text.remove_prefix(1);
    }

    const auto value = runtime::unsignedDecimal<std::uint16_t>(text);

    return !value || (negative && *value != 0) ? ds::none : value;
  }

  bool UriView::authority(tbc::val_a<std::string_view> text, bool empty_authority_has_path) {
    if (text.empty()) {
      return empty_authority_has_path;
    }

    std::size_t host_start = 0;

    if (const auto user_info_end = text.find('@'); user_info_end != std::string_view::npos) {
      host_start = user_info_end + 1;
      const auto info = text.substr(0, user_info_end);
      const auto separator = info.find(':');

      user = info.substr(0, separator);
      if (separator != std::string_view::npos && separator + 1 < info.size()) {
        password = info.substr(separator + 1);
      }
    }

    if (host_start >= text.size()) {
      return true;
    }

    if (text[host_start] == ']') {
      return false;
    }

    auto host_end = text.size();

    if (text[host_start] == '[') {
      const auto bracket = text.rfind(']');
      if (bracket == std::string_view::npos) {
        return false;
      }

      host_end = bracket + 1;
    }

    const auto colon = text.rfind(':');
    const auto has_port = colon != std::string_view::npos && colon >= (text[host_start] == '[' ? host_end : host_start);
    if (has_port) {
      port = parsePort(text.substr(colon + 1));
      if (!port) {
        return false;
      }

      host_end = std::min(host_end, colon);
    }

    if (host_start >= host_end) {
      return false;
    }

    host = text.substr(host_start, host_end - host_start);

    return true;
  }

  ds::Option<LinkScheme> UriRecognizer::classify(std::string_view text) {
    if (text.empty() || text.size() > LinkText::maximum_uri_bytes || std::ranges::any_of(text, LinkText::separator) || !LinkText::validUtf8(text)) {
      return {};
    }

    const auto uri = UriView::parse(text);
    if (!uri) {
      return {};
    }

    for (const auto& prefix : prefixes) {
      const auto name = prefix.text.substr(0, prefix.text.find(':'));
      if (!runtime::asciiEqualIgnoreCase(uri->scheme, name)) {
        continue;
      }

      switch (prefix.scheme) {
      case LinkScheme::http:
      case LinkScheme::https:
        return uri->host ? ds::Option{prefix.scheme} : ds::none;
      case LinkScheme::file:
        return uri->path.starts_with('/') ? ds::Option{prefix.scheme} : ds::none;
      case LinkScheme::external:
        if (text.size() <= uri->scheme.size() + 1 || (text.substr(uri->scheme.size() + 1).starts_with("//") && !uri->host)) {
          return {};
        }

        return prefix.scheme;
      case LinkScheme::path:
        return {};
      }
    }

    return {};
  }

  ds::Option<LinkTextMatch> UriRecognizer::extract(std::string_view line, std::size_t byte_offset) {
    if (byte_offset >= line.size()) {
      return {};
    }

    const auto lower = byte_offset - std::min(byte_offset, LinkText::maximum_uri_bytes - 1);
    auto index = byte_offset + 1;

    while (index > lower) {
      --index;
      const auto prefix = prefixAt(line.substr(index));
      if (!prefix || !validStart(line, index)) {
        continue;
      }

      const auto limit = index + std::min(line.size() - index, LinkText::maximum_uri_bytes + 1);
      auto end = index;

      while (end < limit && !LinkText::separator(line[end])) {
        ++end;
      }

      if (end < line.size() && !LinkText::separator(line[end])) {
        continue;
      }

      end = index + trimEnd(line.substr(index, end - index));
      if (byte_offset >= end || classify(line.substr(index, end - index)) != prefix->scheme) {
        continue;
      }

      return LinkTextMatch{.scheme = prefix->scheme, .extent = {.start = index, .end = end}, .destination = {.start = index, .end = end}};
    }

    return {};
  }

  ds::Option<UriRecognizer::Prefix> UriRecognizer::prefixAt(std::string_view text) {
    for (const auto& prefix : prefixes) {
      if (text.size() >= prefix.text.size() && runtime::asciiEqualIgnoreCase(text.substr(0, prefix.text.size()), prefix.text)) {
        return prefix;
      }
    }

    return {};
  }

  bool UriRecognizer::validStart(std::string_view line, std::size_t index) noexcept {
    return index == 0 || (!LinkText::alphanumeric(line[index - 1]) && line[index - 1] != '_');
  }

  std::size_t UriRecognizer::trimEnd(std::string_view text) noexcept {
    constexpr std::string_view openers{"([{"};
    constexpr std::string_view closers{")]}"};
    constexpr std::size_t pair_count = 3;
    ds::Array<std::ptrdiff_t, pair_count> balance{};

    for (const auto byte : text) {
      if (const auto opener = openers.find(byte); opener < balance.size()) {
        --balance.atMut(opener);
      } else if (const auto closer = closers.find(byte); closer != std::string_view::npos) {
        ++balance.atMut(closer);
      }
    }

    auto end = text.size();

    while (end != 0) {
      const auto byte = text[end - 1];
      if (std::string_view{".,;:!?"}.contains(byte)) {
        --end;

        continue;
      }

      const auto pair = closers.find(byte);
      if (pair == std::string_view::npos || balance[pair] <= 0) {
        break;
      }

      --balance.atMut(pair);
      --end;
    }

    return end;
  }

  ds::Option<LinkTarget> LinkTarget::fromUri(std::string_view text) {
    const auto scheme = UriRecognizer::classify(text);

    return scheme ? ds::Option{LinkTarget{*scheme, text}} : ds::none;
  }

  ds::Option<LocalPortLink> LocalPortLink::parse(const LinkTarget& target) {
    constexpr std::uint16_t http_port = 80;
    constexpr std::uint16_t https_port = 443;
    constexpr std::string_view separator = "://";
    const auto text = target.text();
    const auto scheme_end = text.find(separator);

    if ((target.scheme() != LinkScheme::http && target.scheme() != LinkScheme::https) || scheme_end == std::string_view::npos) {
      return ds::none;
    }

    const auto host_begin = scheme_end + separator.size();
    const auto authority_end = std::min(text.find_first_of("/?#", host_begin), text.size());
    const auto authority = text.substr(host_begin, authority_end - host_begin);

    // An address in brackets holds colons of its own; the port's colon comes after it.
    const auto bracket = authority.rfind(']');
    const auto colon = authority.find(':', bracket == std::string_view::npos ? 0 : bracket);
    const auto host = authority.substr(0, colon);
    const bool local = runtime::asciiEqualIgnoreCase(host, "localhost") || host == "127.0.0.1" || host == "[::1]" || host == "0.0.0.0";

    if (!local || authority.contains('@')) {
      return ds::none;
    }

    auto port = target.scheme() == LinkScheme::https ? https_port : http_port;

    if (colon != std::string_view::npos) {
      const auto written = runtime::unsignedDecimal<std::uint16_t>(authority.substr(colon + 1));
      if (!written || *written == 0 || authority.substr(colon + 1).contains('_')) {
        return ds::none;
      }

      port = *written;
    }

    return LocalPortLink{target, port, {.host_begin = host_begin, .end = authority_end}};
  }

  std::uint16_t LocalPortLink::port() const noexcept {
    return port_;
  }

  ds::Option<LinkTarget> LocalPortLink::through(std::uint16_t local) const {
    constexpr std::size_t port_digits = 5;
    const auto text = target_.text();
    const auto authority = text.substr(authority_.host_begin, authority_.end - authority_.host_begin);
    const auto bracket = authority.rfind(']');
    const auto colon = authority.find(':', bracket == std::string_view::npos ? 0 : bracket);
    const auto host = authority.substr(0, colon);
    BoundedText<LinkText::maximum_uri_bytes + port_digits + 1> rewritten;

    try {
      rewritten.append(text.substr(0, authority_.host_begin));
      rewritten.append(host == "0.0.0.0" ? std::string_view{"localhost"} : host);
      rewritten.append(":");
      rewritten.appendDecimal(local);
      rewritten.append(text.substr(authority_.end));
    } catch (const std::length_error&) {
      return ds::none;
    }

    return LinkTarget::fromUri(rewritten.view());
  }

  LocalPortLink::LocalPortLink(LinkTarget target, std::uint16_t port, Authority authority) noexcept
      : target_(std::move(target)),
        port_(port),
        authority_(authority) {}

  ds::Option<LinkTarget> LinkTarget::fromPath(std::string_view text) {
    if (text.empty() || text.size() > LinkText::maximum_uri_bytes || !LinkText::validUtf8(text) || std::ranges::any_of(text, LinkText::control)) {
      return {};
    }

    return LinkTarget{LinkScheme::path, text};
  }

  LinkScheme LinkTarget::scheme() const noexcept {
    return scheme_;
  }

  std::string_view LinkTarget::text() const noexcept {
    return text_.view();
  }

  bool LinkTarget::operator==(const LinkTarget& other) const noexcept {
    return scheme_ == other.scheme_ && text() == other.text();
  }

  LinkTarget::LinkTarget(LinkScheme scheme, std::string_view text)
      : scheme_(scheme) {
    text_.assign(text);
  }

  ds::Option<LinkTextMatch> MarkdownLinks::extract(std::string_view line, std::size_t byte_offset) {
    if (byte_offset >= line.size()) {
      return {};
    }

    const auto lower = byte_offset - std::min(byte_offset, LinkText::maximum_span_bytes);
    auto index = byte_offset + 1;

    while (index > lower) {
      --index;
      if (line[index] != '[') {
        continue;
      }

      if (const auto found = parseAt(line, index)) {
        return byte_offset < found->extent.end ? found : ds::none;
      }
    }

    return {};
  }

  ds::Option<LinkTextMatch> MarkdownLinks::parseAt(std::string_view line, std::size_t start) {
    constexpr std::size_t label_delimiters = 2;
    const auto label_limit = start + std::min(line.size() - start, label_delimiters + LinkText::maximum_label_bytes);
    auto label_end = start + 1;

    while (label_end < label_limit && line[label_end] != ']') {
      if (LinkText::control(line[label_end])) {
        return {};
      }

      ++label_end;
    }

    if (label_end >= label_limit || label_end + 1 >= line.size() || line[label_end] != ']' || line[label_end + 1] != '(') {
      return {};
    }

    const auto destination_start = label_end + label_delimiters;
    const auto limit = destination_start + std::min(line.size() - destination_start, LinkText::maximum_uri_bytes + 1);
    std::size_t depth = 0;
    auto end = destination_start;

    while (end < limit) {
      const auto byte = line[end];
      if (byte == '(') {
        ++depth;
      } else if (byte == ')') {
        if (depth == 0) {
          break;
        }

        --depth;
      } else if (LinkText::separator(byte)) {
        return {};
      }

      ++end;
    }

    if (end >= limit) {
      return {};
    }

    const auto scheme = UriRecognizer::classify(line.substr(destination_start, end - destination_start));
    if (!scheme) {
      return {};
    }

    return LinkTextMatch{.scheme = *scheme, .extent = {.start = start, .end = end + 1}, .destination = {.start = destination_start, .end = end}};
  }

  ds::Option<LinkTextMatch> PathRecognizer::extract(std::string_view line, std::size_t byte_offset) {
    if (byte_offset >= line.size() || !tokenByte(line[byte_offset])) {
      return {};
    }

    auto start = byte_offset;

    while (start > 0 && tokenByte(line[start - 1])) {
      --start;
    }

    auto end = byte_offset + 1;

    while (end < line.size() && tokenByte(line[end])) {
      ++end;
    }

    if (end - start > LinkText::maximum_uri_bytes) {
      return {};
    }

    auto segment = start;

    while (segment < end) {
      const auto separator = std::min(line.substr(0, end).find(':', segment), end);
      const auto suffix_end = positionEnd(line.substr(0, end), separator);
      const auto first = segment + trimLeading(line.substr(segment, separator - segment));
      const auto last = suffix_end == separator ? first + trimTrailing(line.substr(first, separator - first)) : separator;
      const auto match_end = suffix_end == separator ? last : suffix_end;
      if (looksLikePath(line.substr(first, last - first), suffix_end != separator) && byte_offset >= first && byte_offset < match_end) {
        return LinkTextMatch{.scheme = LinkScheme::path, .extent = {.start = first, .end = match_end}, .destination = {.start = first, .end = match_end}};
      }

      segment = std::max(separator, suffix_end) + 1;
    }

    return {};
  }

  PathLocation PathRecognizer::locate(std::string_view text) {
    const auto separator = text.find(':');
    if (separator == std::string_view::npos) {
      return {.path = text};
    }

    PathLocation result{.path = text.substr(0, separator)};
    const auto line_digits = numberLength(text.substr(separator + 1));

    result.line = number(text.substr(separator + 1, line_digits));
    const auto column_start = separator + 1 + line_digits;
    if (line_digits != 0 && column_start < text.size() && text[column_start] == ':') {
      const auto column_digits = numberLength(text.substr(column_start + 1));

      result.column = number(text.substr(column_start + 1, column_digits));
    }

    return result;
  }

  ds::Option<PathLocation> PathRecognizer::fragment(std::string_view text) {
    if (text.starts_with('L') || text.starts_with('l')) {
      text.remove_prefix(1);
    }

    const auto line_digits = numberLength(text);
    if (line_digits == 0) {
      return {};
    }

    PathLocation result{.path = {}, .line = number(text.substr(0, line_digits))};

    text.remove_prefix(line_digits);
    if (text.starts_with(':') || text.starts_with('C') || text.starts_with('c')) {
      const auto column_digits = numberLength(text.substr(1));
      if (column_digits == 0) {
        return {};
      }

      result.column = number(text.substr(1, column_digits));
      text.remove_prefix(1 + column_digits);
    }

    return text.empty() || text.starts_with('-') ? ds::Option{result} : ds::none;
  }

  std::size_t PathRecognizer::numberLength(std::string_view text) noexcept {
    const std::span digits{text};
    const auto end = std::ranges::find_if_not(digits, LinkText::digit);
    const auto length = static_cast<std::size_t>(end - digits.begin());

    return length > maximum_number_digits ? 0 : length;
  }

  std::uint32_t PathRecognizer::number(std::string_view text) noexcept {
    std::uint32_t result = 0;

    static_cast<void>(std::from_chars(text.data(), std::to_address(text.end()), result));

    return result;
  }

  std::size_t PathRecognizer::positionEnd(std::string_view token, std::size_t colon) {
    if (colon >= token.size()) {
      return colon;
    }

    const auto line_digits = numberLength(token.substr(colon + 1));
    if (line_digits == 0) {
      return colon;
    }

    const auto line_end = colon + 1 + line_digits;
    if (line_end >= token.size() || token[line_end] != ':') {
      return line_end;
    }

    const auto column_digits = numberLength(token.substr(line_end + 1));

    return column_digits == 0 ? line_end : line_end + 1 + column_digits;
  }

  bool PathRecognizer::looksLikePath(std::string_view text, bool positioned) {
    if (text.size() < 2 || text.front() == '-' || text.front() == '+' || text.starts_with("//") || !std::ranges::any_of(text, LinkText::alphanumeric)) {
      return false;
    }

    if (text.starts_with('/') || text.starts_with("~/") || text.starts_with("./") || text.starts_with("../")) {
      return true;
    }

    const auto slash = text.rfind('/');
    if (slash == std::string_view::npos && !positioned) {
      return false;
    }

    const auto name = text.substr(slash == std::string_view::npos ? 0 : slash + 1);
    const auto dot = name.rfind('.');

    return dot != std::string_view::npos && dot != 0 && dot + 1 < name.size();
  }

  std::size_t PathRecognizer::trimLeading(std::string_view text) noexcept {
    std::size_t start = 0;

    while (start < text.size() && static_cast<unsigned char>(text[start]) >= LinkText::first_non_ascii) {
      ++start;
    }

    return start;
  }

  std::size_t PathRecognizer::trimTrailing(std::string_view text) noexcept {
    auto end = text.size();

    while (end != 0 && (text[end - 1] == '.' || static_cast<unsigned char>(text[end - 1]) >= LinkText::first_non_ascii)) {
      --end;
    }

    return end;
  }

  bool PathRecognizer::tokenByte(char byte) noexcept {
    return LinkText::alphanumeric(byte) || std::string_view{"/._-~+@%:"}.contains(byte) || static_cast<unsigned char>(byte) >= LinkText::first_non_ascii;
  }

  ds::Option<LinkMatch> CellLinks::match(const LinkGrid& grid, CellPosition point) {
    const auto cursor = grid.cellIndex(point);
    if (!cursor) {
      return {};
    }

    const auto first = windowStart(grid, *cursor);
    if (!first) {
      return {};
    }

    ds::Array<char, window_bytes> storage{};
    const auto window = readWindow(grid, *first, *cursor, storage.viewMut());
    if (!window) {
      return {};
    }

    const auto bytes = std::string_view{storage.data(), window->length};
    auto found = MarkdownLinks::extract(bytes, window->cursor);
    if (!found) {
      found = UriRecognizer::extract(bytes, window->cursor);
    }

    if (!found) {
      found = PathRecognizer::extract(bytes, window->cursor);
    }

    if (!found) {
      return {};
    }

    const auto extent = positions(grid, *first, found->extent);
    if (!extent || !grid.complete(extent->first, extent->second)) {
      return {};
    }

    const auto destination = found->destination.view(bytes);
    const auto target = found->scheme == LinkScheme::path ? LinkTarget::fromPath(destination) : LinkTarget::fromUri(destination);

    return target ? ds::Option{LinkMatch{.target = *target, .start = extent->first, .end = extent->second}} : ds::none;
  }

  ds::Option<std::size_t> CellLinks::windowStart(const LinkGrid& grid, std::size_t index) noexcept {
    std::size_t visited = 0;
    std::size_t bytes = 0;

    while (bytes <= LinkText::maximum_span_bytes) {
      if (visited++ == maximum_walk_cells) {
        return {};
      }

      const auto previous = grid.previous(index);
      if (!previous) {
        break;
      }

      index = *previous;
      bytes += grid.cells[index].utf8().size();
    }

    return index;
  }

  ds::Option<CellLinks::Window> CellLinks::readWindow(const LinkGrid& grid, std::size_t index, std::size_t cursor, std::span<char> storage) noexcept {
    std::size_t visited = 0;
    std::size_t length = 0;
    ds::Option<std::size_t> cursor_offset;

    while (true) {
      if (visited++ == maximum_walk_cells) {
        return {};
      }

      if (index == cursor) {
        cursor_offset = length;
      }

      const auto text = grid.cells[index].utf8();
      if (text.size() > storage.size() - length) {
        break;
      }

      std::ranges::copy(text, storage.subspan(length).begin());
      length += text.size();
      if (cursor_offset && length - *cursor_offset >= LinkText::maximum_span_bytes + CellValue::text_capacity) {
        break;
      }

      const auto next = grid.next(index);
      if (!next) {
        break;
      }

      index = *next;
    }

    return cursor_offset ? ds::Option{Window{.length = length, .cursor = *cursor_offset}} : ds::none;
  }

  ds::Option<std::pair<CellPosition, CellPosition>> CellLinks::positions(const LinkGrid& grid, std::size_t index, TextRange extent) noexcept {
    std::size_t offset = 0;
    ds::Option<CellPosition> first;

    while (true) {
      const auto end = offset + grid.cells[index].utf8().size();
      if (!first && offset <= extent.start && end > extent.start) {
        first = grid.position(index);
      }

      if (end >= extent.end) {
        return first ? ds::Option{std::pair{*first, grid.cellEnd(index)}} : ds::none;
      }

      offset = end;
      const auto next = grid.next(index);
      if (!next) {
        return {};
      }

      index = *next;
    }
  }

  FilePath FilePath::parse(const LinkTarget& target) {
    switch (target.scheme()) {
    case LinkScheme::file:
      return fromUri(target.text());
    case LinkScheme::path:
      return fromProse(target.text());
    case LinkScheme::http:
    case LinkScheme::https:
    case LinkScheme::external:
      break;
    }

    // A scheme that names no file, or one outside the enum.
    throw std::invalid_argument{"NotFileLink"};
  }

  std::string_view FilePath::text() const noexcept {
    return path_.view();
  }

  std::uint32_t FilePath::line() const noexcept {
    return line_;
  }

  std::uint32_t FilePath::column() const noexcept {
    return column_;
  }

  FilePath::FilePath(PathLocation location)
      : line_(location.line),
        column_(location.line == 0 ? 0 : location.column) {
    path_.assign(location.path);
  }

  FilePath FilePath::fromProse(std::string_view text) {
    const auto location = PathRecognizer::locate(text);
    if (location.path.empty() || location.path.starts_with('-')) {
      throw std::invalid_argument{"InvalidFileLink"};
    }

    return FilePath{location};
  }

  ds::Option<char> FilePath::escapedByte(std::string_view text, EscapePolicy policy) noexcept {
    if (text.size() < escape_bytes) {
      return {};
    }

    unsigned byte = 0;
    const auto escape = std::span{text}.first(escape_bytes);
    const auto digits = escape.subspan(policy == EscapePolicy::tolerant && text[1] == '+' ? 2 : 1);
    const auto* const end = std::to_address(escape.end());
    const auto result = std::from_chars(digits.data(), end, byte, hexadecimal_base);
    if (!std::make_error_code(result.ec) && result.ptr == end) {
      return static_cast<char>(byte);
    }

    return policy == EscapePolicy::tolerant && text[1] == '-' && text[2] == '0' ? ds::Option{char{0}} : ds::none;
  }

  void FilePath::validateHost(std::string_view host) {
    if (host.empty() || runtime::asciiEqualIgnoreCase(host, "localhost")) {
      return;
    }

    if (!host.contains('%')) {
      throw std::invalid_argument{"RemoteFileLink"};
    }

    try {
      const auto decoded = decode<maximum_host_bytes>(host, EscapePolicy::tolerant);
      if (runtime::asciiEqualIgnoreCase(decoded.view(), "localhost")) {
        return;
      }
    } catch (const std::length_error&) {
      throw std::length_error{"NoSpaceLeft"};
    }

    throw std::invalid_argument{"RemoteFileLink"};
  }

  FilePath FilePath::fromUri(std::string_view text) {
    const auto parsed = UriView::parse(text);
    if (!parsed || parsed->user || parsed->password || parsed->port || parsed->query) {
      throw std::invalid_argument{"InvalidFileLink"};
    }

    PathLocation location{.path = {}};

    if (parsed->fragment) {
      const auto fragment = PathRecognizer::fragment(*parsed->fragment);
      if (!fragment) {
        throw std::invalid_argument{"InvalidFileLink"};
      }

      location = *fragment;
    }

    if (parsed->host) {
      validateHost(*parsed->host);
    }

    const auto decoded = decode<LinkText::maximum_uri_bytes>(parsed->path);
    if (!decoded.view().starts_with('/') || decoded.view().contains('\0')) {
      throw std::invalid_argument{"InvalidFileLink"};
    }

    location.path = decoded.view();

    return FilePath{location};
  }

}
