module telar.gui.ui.app.overlays.monitor;

import telar.gui.qt;
import telar.gui.ui.kit.models;
import telar.gui.application;
import telar.base.memory.containers;
import telar.base.text.utf8;
import telar.config.core;
import telar.wire.vocabulary;

namespace telar::gui::qt {
  using Qt::StringLiterals::operator""_ba;

  using Qt::StringLiterals::operator""_s;

  namespace {

    namespace monitor = application::monitor;

    using monitor::Column;
    using monitor::MonitorLayout;
    using monitor::MonitorScope;
    using monitor::MonitorSort;
    using monitor::ProcessInstance;
    using monitor::ProcessOwner;
    using monitor::ProcessSignal;
    using monitor::Tone;

    constexpr ds::Array<const char*, 5> sort_names{"cpu", "memory", "threads", "pid", "name"};
    constexpr ds::Array<const char*, 3> scope_names{"all", "telar", "agents"};
    constexpr ds::Array<const char*, 3> layout_names{"flat", "tree", "owner"};
    constexpr ds::Array<const char*, 6> state_names{"unknown", "running", "sleeping", "idle", "stopped", "zombie"};
    // The actions that ask first, in the order of MonitorController::Confirmable.
    constexpr ds::Array<const char*, 3> confirmable_names{"TERM", "KILL", "debug"};
    // The sorts `s` steps through, in the order a person meets them.
    constexpr ds::Array<MonitorSort, 5> sort_cycle{MonitorSort::cpu, MonitorSort::memory, MonitorSort::threads, MonitorSort::pid, MonitorSort::name};
    constexpr std::size_t microsecond_digits = 6;
    constexpr int decimal = 10;
    constexpr int least_nice = -20;
    constexpr int most_nice = 20;
    // The children and ancestors a detail names before it says how many more.
    constexpr std::size_t shown_children = 3;
    constexpr std::size_t shown_lineage = 3;

    struct ColumnTitle {
      Column column;
      const char* title;
      // What a click on the title sorts by; none for the columns that sort nothing.
      const char* sort;
    };

    constexpr ds::Array<ColumnTitle, monitor::column_count> titles{
        ColumnTitle{.column = Column::pid, .title = "pid", .sort = "pid"},
        ColumnTitle{.column = Column::program, .title = "program", .sort = "name"},
        ColumnTitle{.column = Column::command, .title = "command", .sort = nullptr},
        ColumnTitle{.column = Column::threads, .title = "threads", .sort = "threads"},
        ColumnTitle{.column = Column::user, .title = "user", .sort = nullptr},
        ColumnTitle{.column = Column::memory, .title = "mem", .sort = "memory"},
        ColumnTitle{.column = Column::cpu, .title = "cpu%", .sort = "cpu"},
        ColumnTitle{.column = Column::owner, .title = "telar", .sort = nullptr},
    };

    // What a row's owner column reads as: no one's, an agent's by inheritance, or owned.
    QString ownership(ProcessOwner owner) {
      if (owner == ProcessOwner::none) {
        return u"none"_s;
      }

      return owner == ProcessOwner::agent_child ? u"inherited"_s : u"owned"_s;
    }

    QString started(const ProcessInstance& instance) {
      return u"%1.%2"_s.arg(instance.started_seconds).arg(instance.started_microseconds, static_cast<int>(microsecond_digits), decimal, QLatin1Char('0'));
    }

    template <std::size_t Capacity>
    QString text(const runtime::FixedText<Capacity>& value) {
      return toQString(value.view());
    }

    template <std::size_t Size>
    ds::Option<std::size_t> indexOf(const ds::Array<const char*, Size>& names, const QString& name) {
      for (std::size_t index = 0; index < Size; ++index) {
        if (name == QLatin1StringView{names[index]}) {
          return index;
        }
      }

      return ds::none;
    }

    QString tone(Tone value) {
      switch (value) {
      case Tone::hot:
        return u"hot"_s;
      case Tone::warm:
        return u"warm"_s;
      case Tone::normal:
        break;
      }

      return u"normal"_s;
    }

    // The program a row names: the agent it runs when telar knows it, else the process's own name.
    std::string_view program(const monitor::ProcessRow& row) {
      if (row.agent != AgentProvider::unknown) {
        const auto name = runtime::describeProvider(row.agent).name;
        if (!name.empty()) {
          return name;
        }
      }

      return row.name.view();
    }

    std::string_view utf8(const QByteArray& bytes) {
      return {bytes.constData(), static_cast<std::size_t>(bytes.size())};
    }

    double fraction(std::uint64_t part, std::uint64_t whole) {
      return whole == 0 ? 0.0 : std::clamp(static_cast<double>(part) / static_cast<double>(whole), 0.0, 1.0);
    }

    // A measure of a panel. Its tone says how much is taken, or left, or nothing, for a rate.
    QVariantMap meter(const QString& label, double share, const QString& value, Tone shown) {
      return {
          {u"label"_s, label},
          {u"fraction"_s, share},
          {u"value"_s, value},
          {u"tone"_s, tone(shown)},
      };
    }

    // "used / total" with the unit once, after both.
    QString portion(std::uint64_t used, std::uint64_t total) {
      const auto whole = monitor::bytes(total);
      const auto unit = whole.view().substr(whole.view().size() - 1);
      const auto part_text = monitor::bytes(used);
      auto part = part_text.view();

      if (part.ends_with(unit)) {
        part.remove_suffix(1);
      }

      return u"%1 / %2"_s.arg(toQString(part), text(whole));
    }

    QString rate(std::uint64_t bytes_per_second) {
      return text(monitor::bytes(bytes_per_second)) + u"/s"_s;
    }

    QString relative(const monitor::Relative& relative) {
      return u"%1 (%2)"_s.arg(text(relative.name)).arg(relative.pid);
    }

  }

  MonitorController::MonitorController(Store& store, QObject* parent)
      : QObject(parent),
        store_(store),
        rows_(this),
        home_(QDir::homePath()) {
    timer_.setInterval(refresh_milliseconds);
    connect(&timer_, &QTimer::timeout, this, &MonitorController::refresh);
  }

  bool MonitorController::showing() const {
    return store_.dialog().kind == Store::Dialog::monitor;
  }

  bool MonitorController::local() const {
    return store_.machines().active() == application::machines::Machines::local_slot;
  }

  bool MonitorController::available() const {
    return monitor::available(store_.session());
  }

  QAbstractItemModel* MonitorController::rows() noexcept {
    return &rows_;
  }

  void MonitorController::opened() {
    revision_ = 0;
    pending_row_ = ds::none;
    confirmation_ = ds::none;
    refresh();
    timer_.start();
    publish();
    changed();
  }

  void MonitorController::machineChanged() {
    if (showing()) {
      opened();
    }
  }

  void MonitorController::refresh() {
    if (!showing()) {
      timer_.stop();
      return;
    }

    monitor::refresh(store_.sessionMut());
  }

  void MonitorController::restart() {
    refresh();
    timer_.start();
    publish();
    changed();
  }

  QString MonitorController::cell(Column column, std::string_view value, std::string_view mark) const {
    const auto& span = columns_[static_cast<std::size_t>(column)];

    return text(monitor::fit(value, span.cells, span.right, mark));
  }

  void MonitorController::synchronize() {
    const auto& state = monitor::state(store_.session());
    if (state.revision == revision_) {
      return;
    }

    revision_ = state.revision;
    if (pending_row_ && selectAt(*pending_row_)) {
      pending_row_ = ds::none;
    }

    publish();
    changed();

    // The answer was to an older view: the view changed while it was asked, the rows shown moved
    // past it, or another process is selected.
    const auto& view = state.view;
    const auto stale_detail = view.selected.pid != 0 && monitor::selectedDetail(state) == nullptr;

    if (state.owed || stale_detail || !monitor::covers(state)) {
      refresh();
    }
  }

  void MonitorController::publish() {
    const auto& state = monitor::state(store_.session());

    // A confirmation names one process on one machine: another selection cancels it.
    if (confirmation_ && !current(*confirmation_)) {
      confirmation_ = ds::none;
    }

    const auto& view = state.view;
    const auto groups = state.groups.view();
    const auto count = monitor::rowCount(state.matched, groups, view.layout);
    const auto end = std::min<std::size_t>(std::size_t{view.first} + view.visible, count);
    QList<QVariantMap> records;

    records.reserve(static_cast<qsizetype>(end - std::min<std::size_t>(view.first, end)));
    for (auto row = std::size_t{view.first}; row < end; ++row) {
      const auto slot = monitor::slotAt(row, groups, view.layout);

      if (slot.group) {
        records.push_back(groupRecord(groups[slot.index]));
      } else if (slot.index >= state.offset && slot.index - state.offset < state.processes.size()) {
        records.push_back(processRecord(state.processes[slot.index - state.offset]));
      } else {
        records.push_back({{u"kind"_s, u"pending"_s}, {u"key"_s, u"pending:%1"_s.arg(row)}});
      }
    }

    rows_.replaceRows(std::move(records));
  }

  QVariantMap MonitorController::processRecord(const monitor::ProcessRow& row) const {
    const auto& session = store_.session();
    const auto& state = monitor::state(session);
    const auto& view = state.view;

    const auto owner = row.owner;
    const auto prefix = view.layout == MonitorLayout::tree ? monitor::treePrefix({.depth = row.depth, .guides = row.guides, .children = row.children, .folded = row.folded}) : monitor::CellText{};
    const auto name = (toQString(prefix.view()) + toQString(program(row))).toUtf8();
    const auto home = local() ? home_.toUtf8() : QByteArray{};
    const auto command = monitor::abbreviateHome(row.command.view(), utf8(home));
    const auto owner_text = monitor::ownerText(owner, monitor::ownerName(session, row.pane_id, owner).view());
    // A folded branch reads as the sum of its processes.
    const auto cpu = row.folded > 0 ? row.branch_cpu_permille : row.cpu_permille;
    const auto pid = QString::number(row.instance.pid).toUtf8();
    const auto threads = QString::number(row.threads).toUtf8();
    const QStringList cells{
        cell(Column::pid, utf8(pid)),
        cell(Column::program, utf8(name)),
        cell(Column::command, command.view()),
        cell(Column::threads, row.measured ? utf8(threads) : "-"),
        cell(Column::user, row.user.view()),
        cell(Column::memory, row.measured ? monitor::bytes(row.resident_bytes).view() : "-"),
        cell(Column::cpu, row.measured ? monitor::percent(cpu).view() : "-"),
        cell(Column::owner, owner_text.view()),
    };

    return {
        {u"kind"_s, u"process"_s},
        {u"key"_s, u"%1:%2"_s.arg(row.instance.pid).arg(started(row.instance))},
        {u"pid"_s, row.instance.pid},
        {u"started"_s, started(row.instance)},
        {u"selected"_s, row.instance.pid == view.selected.pid},
        {u"foldable"_s, row.children > 0},
        {u"folded"_s, row.folded > 0},
        {u"cells"_s, cells},
        {u"cpuTone"_s, row.measured ? tone(monitor::cpuTone(cpu)) : u"normal"_s},
        {u"owner"_s, ownership(owner)},
        // The runtime's own user reads quieter than another's.
        {u"ownUser"_s, row.user_id == state.user_id},
    };
  }

  QVariantMap MonitorController::unattributed() const {
    const auto& state = monitor::state(store_.session());
    const auto& view = state.view;
    // It stands above a listing of the whole machine, which a filter or a scope narrows.
    if (state.revision == 0 || view.scope != MonitorScope::all || !view.filter.view().empty() || (state.unattributed_cpu_permille == 0 && state.unmeasured_count == 0)) {
      return {};
    }

    // Without other users' processes it can not read, what the runtime misses is the kernel's time
    // and that of processes that ended between two readings.
    const auto hidden = state.unmeasured_count > 0;
    const auto note = hidden ? QByteArray::number(state.unmeasured_count) + " processes of other users this user may not read" : "time no process listed spent"_ba;
    const QStringList cells{
        cell(Column::pid, {}),
        cell(Column::program, hidden ? "other users & kernel" : "kernel & ended"),
        cell(Column::command, utf8(note)),
        cell(Column::threads, "-"),
        cell(Column::user, "-"),
        cell(Column::memory, "-"),
        cell(Column::cpu, monitor::percent(state.unattributed_cpu_permille).view()),
        cell(Column::owner, "·"),
    };

    return {{u"cells"_s, cells}};
  }

  QVariantMap MonitorController::groupRecord(const monitor::GroupRow& group) const {
    const auto& session = store_.session();
    const auto& cpu = columns_[static_cast<std::size_t>(Column::cpu)];
    const auto& memory = columns_[static_cast<std::size_t>(Column::memory)];
    const auto title = group.owner == ProcessOwner::none ? u"no owner in telar"_s : text(monitor::ownerText(group.owner, monitor::ownerName(session, group.pane_id, group.owner).view()));

    return {
        {u"kind"_s, u"group"_s},
        {u"key"_s, u"group:%1:%2"_s.arg(static_cast<int>(group.owner)).arg(group.pane_id)},
        {u"title"_s, title},
        {u"count"_s, u"%1 %2"_s.arg(group.processes).arg(group.processes == 1 ? u"process"_s : u"processes"_s)},
        {u"cpu"_s, text(monitor::fit(monitor::percent(group.cpu_permille).view(), cpu.cells, true))},
        {u"memory"_s, text(monitor::fit(monitor::bytes(group.resident_bytes).view(), memory.cells, true))},
    };
  }

  QVariantMap MonitorController::header() const {
    const auto& state = monitor::state(store_.session());
    const auto& machines = store_.machines();
    // The chips name the machine shown when there is more than one.
    const auto chips = std::ranges::count_if(machines.rows(), [](const auto& row) {
      return row.used;
    }) > 1;

    auto note = chips ? QString{} : text(machines.row(machines.active()).label);
    const auto add = [&](const QString& part) {
      note += note.isEmpty() ? part : u" · "_s + part;
    };

    // The threads of the processes the runtime may not read are not counted.
    const auto threads = state.unmeasured_count > 0 ? u"threads readable"_s : u"threads"_s;

    if (state.revision != 0) {
      add(u"%1 processes · %2 %3"_s.arg(state.process_count).arg(state.thread_count).arg(threads));
    } else if (available()) {
      add(u"reading the processes…"_s);
    } else {
      add(u"this machine's runtime has no monitor; update telar there"_s);
    }

    return {{u"note"_s, note}, {u"ready"_s, state.revision != 0}};
  }

  QVariantList MonitorController::machines() const {
    const auto& machines = store_.machines();
    const auto rows = machines.rows();
    QVariantList result;

    for (std::size_t slot = 0; slot < rows.size(); ++slot) {
      const auto& row = rows[slot];
      if (!row.used) {
        continue;
      }

      QString status;

      if (!row.live) {
        status = u"offline"_s;
      } else if (row.cpu_percent) {
        status = text(monitor::wholePercent(std::uint32_t{*row.cpu_percent} * decimal));
      }

      result.push_back(QVariantMap{
          {u"slot"_s, static_cast<int>(slot)},
          {u"label"_s, text(row.label)},
          {u"status"_s, status},
          {u"live"_s, row.live},
          {u"active"_s, slot == machines.active()},
      });
    }

    return result;
  }

  QVariantMap MonitorController::panels() const {
    const auto& state = monitor::state(store_.session());
    QVariantList history;
    QVariantList cores;
    QVariantList disks;
    QVariantList network;

    for (const auto share : state.cpuHistory()) {
      history.push_back(static_cast<double>(share) / decimal);
    }

    // What is taken of a core, a disk or the memory reads warm and hot as it fills.
    const auto taken = [](double share) {
      return monitor::meterTone(share);
    };

    for (std::size_t core = 0; core < state.cores.size(); ++core) {
      const auto share = static_cast<double>(state.cores[core]) / monitor::MonitorLimits::whole_permille;

      cores.push_back(meter(QString::number(core), share, text(monitor::wholePercent(state.cores[core])), taken(share)));
    }

    for (const auto& disk : state.disks) {
      const auto share = fraction(disk.used_bytes, disk.total_bytes);

      disks.push_back(meter(text(monitor::mountLabel(disk.path.view())), share, portion(disk.used_bytes, disk.total_bytes), taken(share)));
    }

    // A rate fills against the highest of the last readings, never less than a floor, and has no
    // tone: much traffic is no shortage.
    const auto disk_scale = state.disk_peaks.scale(monitor::disk_rate_floor);
    const auto network_scale = state.network_peaks.scale(monitor::network_rate_floor);

    disks.push_back(meter(u"read ↓"_s, fraction(state.disk_read_per_second, disk_scale), rate(state.disk_read_per_second), Tone::normal));
    disks.push_back(meter(u"write ↑"_s, fraction(state.disk_written_per_second, disk_scale), rate(state.disk_written_per_second), Tone::normal));

    ds::Array<std::uint8_t, monitor::shown_interfaces> shown{};

    for (const auto index : shown.view().first(monitor::shownInterfaces(state.interfaces.view(), shown.viewMut()))) {
      const auto& interface = state.interfaces[index];
      const auto total = interface.received_per_second + interface.sent_per_second;

      network.push_back(meter(text(interface.name), fraction(total, network_scale), u"↓%1 ↑%2"_s.arg(rate(interface.received_per_second), rate(interface.sent_per_second)), Tone::normal));
    }

    const auto used = fraction(state.memory_used_bytes, state.memory_total_bytes);
    const auto available = fraction(state.memory_available_bytes, state.memory_total_bytes);
    const auto swap = fraction(state.swap_used_bytes, state.swap_total_bytes);
    // What is available warns as it empties; the cache is memory the system takes back.
    const QVariantList memory{
        meter(u"used"_s, used, portion(state.memory_used_bytes, state.memory_total_bytes), taken(used)),
        meter(u"available"_s, available, text(monitor::bytes(state.memory_available_bytes)), monitor::headroomTone(available)),
        meter(u"cached"_s, fraction(state.memory_cached_bytes, state.memory_total_bytes), text(monitor::bytes(state.memory_cached_bytes)), Tone::normal),
        meter(u"swap"_s, swap, portion(state.swap_used_bytes, state.swap_total_bytes), taken(swap)),
    };

    return {
        {u"cpu"_s, text(monitor::wholePercent(state.cpu_permille))},
        {u"history"_s, history},
        {u"cores"_s, cores},
        {u"memoryTotal"_s, text(monitor::bytes(state.memory_total_bytes))},
        {u"memory"_s, memory},
        {u"disks"_s, disks},
        {u"network"_s, network},
    };
  }

  QVariantMap MonitorController::view() const {
    const auto& state = monitor::state(store_.session());
    const auto& view = state.view;

    return {
        {u"sort"_s, QString::fromLatin1(sort_names[static_cast<std::size_t>(view.sort)])},
        {u"reverse"_s, view.reverse},
        {u"scope"_s, QString::fromLatin1(scope_names[static_cast<std::size_t>(view.scope)])},
        {u"layout"_s, QString::fromLatin1(layout_names[static_cast<std::size_t>(view.layout)])},
        {u"filter"_s, text(view.filter)},
        {u"selected"_s, view.selected.pid},
        {u"all"_s, state.process_count},
        {u"telar"_s, state.telar_count},
        {u"agents"_s, state.agent_count},
        // The agents, and the processes they run with them when there are more.
        {u"agentsNote"_s, state.agent_count == state.agents ? QString::number(state.agents) : u"%1 · %2 procs"_s.arg(state.agents).arg(state.agent_count)},
    };
  }

  QVariantList MonitorController::columns() const {
    const auto& view = monitor::state(store_.session()).view;
    QVariantList result;

    for (std::size_t index = 0; index < monitor::column_count; ++index) {
      const auto& span = columns_[index];
      const auto& title = titles[index];
      const auto sorted = title.sort != nullptr && QLatin1StringView{title.sort} == QLatin1StringView{sort_names[static_cast<std::size_t>(view.sort)]};
      const auto label = sorted ? u"%1 %2"_s.arg(QLatin1StringView{title.title}, view.reverse ? u"▲"_s : u"▼"_s) : QString::fromLatin1(title.title);
      const auto bytes = label.toUtf8();

      result.push_back(QVariantMap{
          {u"x"_s, span.start * cell_width_},
          {u"width"_s, span.cells * cell_width_},
          {u"title"_s, text(monitor::fit(utf8(bytes), span.cells, span.right))},
          {u"sort"_s, title.sort == nullptr ? QString{} : QString::fromLatin1(title.sort)},
          {u"sorted"_s, sorted},
          {u"owner"_s, title.column == Column::owner},
      });
    }

    return result;
  }

  QVariantMap MonitorController::detail() const {
    const auto& session = store_.session();
    const auto* const held = monitor::selectedDetail(monitor::state(session));
    if (held == nullptr) {
      return {};
    }

    const auto& detail = *held;
    const auto& process = detail.process;
    const auto kept = detail.keptChildren();
    QStringList ports;
    QStringList lineage;
    QStringList children;

    for (std::size_t index = 0; index < detail.port_count; ++index) {
      ports.push_back(QString::number(detail.ports[index]));
    }

    // The parent first: the nearest ancestors say the most, so a narrow detail cuts the root's end.
    for (const auto& ancestor : std::views::reverse(detail.keptLineage())) {
      if (std::cmp_equal(lineage.size(), shown_lineage)) {
        lineage.push_back(u"…"_s);
        break;
      }

      lineage.push_back(relative(ancestor));
    }

    for (const auto& child : kept.first(std::min(kept.size(), shown_children))) {
      children.push_back(relative(child));
    }

    if (detail.child_count > shown_children) {
      children.push_back(u"+%1 more"_s.arg(detail.child_count - shown_children));
    }

    const auto home = local() ? home_.toUtf8() : QByteArray{};
    const auto owner = monitor::ownerText(process.owner, monitor::ownerName(session, process.pane_id, process.owner).view());

    return {
        {u"pid"_s, process.instance.pid},
        {u"program"_s, toQString(program(process))},
        {u"state"_s, QString::fromLatin1(state_names[static_cast<std::size_t>(process.state)])},
        {u"stopped"_s, process.state == monitor::ProcessState::stopped},
        {u"nice"_s, process.nice},
        {u"user"_s, text(process.user)},
        {u"arguments"_s, text(monitor::abbreviateHome(detail.arguments.view(), utf8(home)))},
        {u"directory"_s, text(monitor::abbreviateHome(detail.directory.view(), utf8(home)))},
        {u"ports"_s, ports.isEmpty() ? u"none"_s : ports.join(u", "_s)},
        {u"usage"_s, process.measured ? u"%1 threads · %2"_s.arg(process.threads).arg(text(monitor::bytes(process.resident_bytes))) : u"not readable by this user"_s},
        {u"owner"_s, process.owner == ProcessOwner::none ? u"none: telar did not start it"_s : text(owner)},
        {u"pane"_s, process.pane_id != 0},
        {u"lineage"_s, lineage.isEmpty() ? u"none"_s : lineage.join(u" ← "_s)},
        {u"children"_s, children.isEmpty() ? u"none"_s : children.join(u", "_s)},
    };
  }

  QVariantMap MonitorController::footer() const {
    const auto& state = monitor::state(store_.session());
    const auto& view = state.view;
    const auto count = monitor::rowCount(state.matched, state.groups.view(), view.layout);
    const auto last = std::min<std::size_t>(std::size_t{view.first} + view.visible, count);
    const auto noun = view.layout == MonitorLayout::owner ? u"rows"_s : u"processes"_s;

    return {
        {u"count"_s, count == 0 ? u"no %1"_s.arg(noun) : u"%1–%2 of %3 %4"_s.arg(view.first + 1).arg(last).arg(count).arg(noun)},
        {u"position"_s, count == 0 ? 0.0 : static_cast<double>(view.first) / static_cast<double>(count)},
        {u"size"_s, count == 0 ? 1.0 : std::min(1.0, static_cast<double>(view.visible) / static_cast<double>(count))},
    };
  }

  QString MonitorController::error() const {
    return text(monitor::state(store_.session()).error);
  }

  bool MonitorController::selected() const {
    return monitor::state(store_.session()).view.selected.pid != 0;
  }

  void MonitorController::setTable(QSizeF area, QSizeF cell) {
    // A cell's width the table already uses, within what rounding moves it.
    constexpr qreal same_width = 1e-3;

    if (cell.width() <= 0 || cell.height() <= 0) {
      return;
    }

    auto& view = monitor::view(store_.sessionMut());
    const auto cells = static_cast<std::uint16_t>(std::clamp(area.width() / cell.width(), 0.0, static_cast<qreal>(std::numeric_limits<std::uint16_t>::max())));
    const auto visible = static_cast<std::uint16_t>(std::clamp(area.height() / cell.height(), 0.0, static_cast<qreal>(monitor::MonitorLimits::maximum_processes)));
    if (cells == cells_ && std::abs(cell.width() - cell_width_) < same_width && visible == view.visible) {
      return;
    }

    cells_ = cells;
    cell_width_ = cell.width();
    columns_ = monitor::columns(cells, view.layout);
    view.visible = visible;
    if (showing()) {
      restart();
    }
  }

  void MonitorController::reveal(std::size_t row) {
    auto& view = monitor::view(store_.sessionMut());

    if (row < view.first) {
      view.first = static_cast<std::uint32_t>(row);
    } else if (view.visible > 0 && row >= std::size_t{view.first} + view.visible) {
      view.first = static_cast<std::uint32_t>(row - view.visible + 1);
    }
  }

  void MonitorController::scroll(int delta) {
    const auto& state = monitor::state(store_.session());
    const auto count = monitor::rowCount(state.matched, state.groups.view(), state.view.layout);
    const auto last_first = count > state.view.visible ? count - state.view.visible : 0;
    const auto first = std::clamp<std::int64_t>(std::int64_t{state.view.first} + delta, 0, static_cast<std::int64_t>(last_first));
    if (std::cmp_equal(first, state.view.first)) {
      return;
    }

    monitor::view(store_.sessionMut()).first = static_cast<std::uint32_t>(first);
    publish();
    changed();
    if (!monitor::covers(monitor::state(store_.session()))) {
      refresh();
    }
  }

  ds::Option<std::size_t> MonitorController::selectedRow() const {
    const auto& state = monitor::state(store_.session());
    const auto pid = state.view.selected.pid;
    if (pid == 0) {
      return ds::none;
    }

    for (std::size_t index = 0; index < state.processes.size(); ++index) {
      if (state.processes[index].instance.pid == pid) {
        return monitor::rowOf(state.offset + index, state.groups.view(), state.view.layout);
      }
    }

    return ds::none;
  }

  bool MonitorController::selectAt(std::size_t row) {
    const auto& state = monitor::state(store_.session());
    const auto slot = monitor::slotAt(row, state.groups.view(), state.view.layout);
    if (slot.group || slot.index < state.offset || slot.index - state.offset >= state.processes.size()) {
      return false;
    }

    // A copy: the view below lives in the same session.
    const auto instance = state.processes[slot.index - state.offset].instance;

    monitor::view(store_.sessionMut()).selected = instance;
    return true;
  }

  void MonitorController::move(int delta) {
    const auto& state = monitor::state(store_.session());
    const auto& view = state.view;
    const auto count = monitor::rowCount(state.matched, state.groups.view(), view.layout);
    if (count == 0 || delta == 0) {
      return;
    }

    // From the selected row, or from just outside the rows shown on the side the move comes from.
    const auto outside = delta > 0 ? std::int64_t{view.first} - 1 : std::int64_t{view.first} + view.visible;
    const auto from = selectedRow() ? static_cast<std::int64_t>(*selectedRow()) : outside;
    auto row = static_cast<std::size_t>(std::clamp<std::int64_t>(from + delta, 0, static_cast<std::int64_t>(count - 1)));

    // A group's title is passed over in the move's direction.
    while (monitor::slotAt(row, state.groups.view(), view.layout).group) {
      if (delta > 0 ? row + 1 >= count : row == 0) {
        break;
      }

      row = delta > 0 ? row + 1 : row - 1;
    }

    reveal(row);
    pending_row_ = ds::none;
    if (!selectAt(row)) {
      pending_row_ = row;
    }

    restart();
  }

  void MonitorController::selectRow(int index) {
    const auto first = monitor::state(store_.session()).view.first;

    if (index < 0) {
      return;
    }

    if (selectAt(std::size_t{first} + static_cast<std::size_t>(index))) {
      pending_row_ = ds::none;
      restart();
    }
  }

  void MonitorController::clearSelection() {
    monitor::view(store_.sessionMut()).selected = {};
    pending_row_ = ds::none;
    restart();
  }

  void MonitorController::setSort(const QString& sort) {
    if (const auto index = indexOf(sort_names, sort)) {
      auto& view = monitor::relist(monitor::view(store_.sessionMut()));
      const auto chosen = static_cast<MonitorSort>(*index);

      view.reverse = view.sort == chosen && !view.reverse;
      view.sort = chosen;
      view.first = 0;
      restart();
    }
  }

  void MonitorController::cycleSort() {
    auto& view = monitor::relist(monitor::view(store_.sessionMut()));
    const auto cycle = sort_cycle.view();
    const auto found = std::ranges::find(cycle, view.sort);
    const auto next = (static_cast<std::size_t>(found - cycle.begin()) + 1) % cycle.size();

    view.sort = sort_cycle[next];
    view.reverse = false;
    view.first = 0;
    restart();
  }

  void MonitorController::toggleReverse() {
    auto& view = monitor::relist(monitor::view(store_.sessionMut()));

    view.reverse = !view.reverse;
    view.first = 0;
    restart();
  }

  void MonitorController::setScope(const QString& scope) {
    if (const auto index = indexOf(scope_names, scope)) {
      auto& view = monitor::relist(monitor::view(store_.sessionMut()));

      view.scope = static_cast<MonitorScope>(*index);
      view.first = 0;
      restart();
    }
  }

  void MonitorController::setLayout(const QString& layout) {
    auto& view = monitor::view(store_.sessionMut());
    const auto index = indexOf(layout_names, layout);
    if (!index || static_cast<MonitorLayout>(*index) == view.layout) {
      return;
    }

    monitor::relist(view).layout = static_cast<MonitorLayout>(*index);
    view.first = 0;
    columns_ = monitor::columns(cells_, view.layout);
    restart();
  }

  void MonitorController::toggleTree() {
    const auto tree = monitor::state(store_.session()).view.layout == MonitorLayout::tree;

    setLayout(QString::fromLatin1(layout_names[static_cast<std::size_t>(tree ? MonitorLayout::flat : MonitorLayout::tree)]));
  }

  void MonitorController::setFilter(const QString& filter) {
    auto& view = monitor::view(store_.sessionMut());
    const auto bytes = filter.toUtf8();
    const auto kept = runtime::utf8Prefix(utf8(bytes), monitor::MonitorLimits::filter_bytes);
    if (kept == view.filter.view()) {
      return;
    }

    monitor::relist(view).filter.assign(kept);
    view.first = 0;
    restart();
  }

  void MonitorController::toggleFold(int pid) {
    if (pid <= 0) {
      return;
    }

    monitor::toggle(monitor::view(store_.sessionMut()), pid);
    restart();
  }

  void MonitorController::foldSelected(bool folded) {
    const auto& state = monitor::state(store_.session());
    if (state.view.layout != MonitorLayout::tree) {
      return;
    }

    for (const auto& row : state.processes) {
      if (row.instance.pid == state.view.selected.pid && row.children > 0 && (row.folded > 0) != folded) {
        toggleFold(row.instance.pid);
        return;
      }
    }
  }

  void MonitorController::signal(const QString& name) {
    static constexpr ds::Array<const char*, 2> names{"STOP", "CONT"};
    static constexpr ds::Array<ProcessSignal, 2> kinds{ProcessSignal::stop, ProcessSignal::resume};
    // A copy: the call below changes the session the view lives in.
    const auto chosen = monitor::state(store_.session()).view.selected;
    const auto index = indexOf(names, name);
    if (!index || chosen.pid == 0) {
      return;
    }

    send(chosen, kinds[*index]);
  }

  void MonitorController::send(const ProcessInstance& process, ProcessSignal signal) {
    if (!monitor::signal(store_.sessionMut(), process, signal)) {
      failed(u"The monitor is busy with another request; try again"_s);
    }
  }

  void MonitorController::ask(const QString& action) {
    const auto& machines = store_.machines();
    const auto selected = monitor::state(store_.session()).view.selected;
    const auto index = indexOf(confirmable_names, action);
    if (!index || selected.pid == 0) {
      return;
    }

    confirmation_.emplace(Confirmation{
        .action = static_cast<Confirmable>(*index),
        .process = selected,
        .machine = machines.token(machines.active()),
        .target = target(selected),
    });

    changed();
  }

  void MonitorController::confirm() {
    if (!confirmation_) {
      return;
    }

    const auto asked = *confirmation_;

    confirmation_ = ds::none;
    changed();
    if (!showing() || !current(asked)) {
      return;
    }

    switch (asked.action) {
    case Confirmable::terminate:
      send(asked.process, ProcessSignal::terminate);
      break;
    case Confirmable::kill:
      send(asked.process, ProcessSignal::kill);
      break;
    case Confirmable::debug:
      launch(asked.process, u"debug"_s);
      break;
    }
  }

  void MonitorController::cancel() {
    if (confirmation_) {
      confirmation_ = ds::none;
      changed();
    }
  }

  bool MonitorController::current(const Confirmation& confirmation) const {
    const auto& machines = store_.machines();

    return monitor::state(store_.session()).view.selected == confirmation.process && machines.token(machines.active()) == confirmation.machine;
  }

  QString MonitorController::target(const ProcessInstance& process) const {
    const auto& state = monitor::state(store_.session());
    const auto named = [&](const monitor::ProcessRow& row) {
      return u"%1 (%2)"_s.arg(toQString(program(row))).arg(process.pid);
    };

    for (const auto& row : state.processes) {
      if (row.instance == process) {
        return named(row);
      }
    }

    if (state.detail && state.detail->process.instance == process) {
      return named(state.detail->process);
    }

    return u"pid %1"_s.arg(process.pid);
  }

  QVariantMap MonitorController::confirmation() const {
    if (!confirmation_) {
      return {};
    }

    return {
        {u"action"_s, QString::fromLatin1(confirmable_names[static_cast<std::size_t>(confirmation_->action)])},
        {u"target"_s, confirmation_->target},
    };
  }

  void MonitorController::lowerPriority() {
    constexpr int step = 5;
    const auto* const held = monitor::selectedDetail(monitor::state(store_.session()));

    // Until the selected process's detail arrives its nice value is not known.
    if (held == nullptr) {
      failed(u"The process's priority is still being read; try again"_s);
      return;
    }

    renice(held->process.nice + step);
  }

  void MonitorController::renice(int nice) {
    const auto chosen = monitor::state(store_.session()).view.selected;
    if (chosen.pid == 0) {
      return;
    }

    if (!monitor::prioritize(store_.sessionMut(), chosen, std::clamp(nice, least_nice, most_nice))) {
      failed(u"The monitor is busy with another request; try again"_s);
    }
  }

  void MonitorController::copyCommand() {
    auto* const clipboard = QGuiApplication::clipboard();
    if (clipboard == nullptr) {
      return;
    }

    if (const auto* const held = monitor::selectedDetail(monitor::state(store_.session()))) {
      clipboard->setText(text(held->arguments));
    }
  }

  void MonitorController::focusPane() {
    const auto* const held = monitor::selectedDetail(monitor::state(store_.session()));
    if (held == nullptr || held->process.pane_id == 0) {
      failed(u"This process runs in no telar pane"_s);
      return;
    }

    const auto pane = held->process.pane_id;

    closeRequested();
    application::workbench::focusPane(store_.sessionMut(), pane);
  }

  void MonitorController::review(const QString& tool) {
    static constexpr ds::Array<const char*, 3> tools{"stack", "files", "logs"};
    const auto selected = monitor::state(store_.session()).view.selected;
    if (!indexOf(tools, tool) || selected.pid == 0) {
      return;
    }

    launch(selected, tool);
  }

  void MonitorController::launch(const ProcessInstance& process, const QString& tool) {
    const auto* focused = store_.session().focusedPane();
    if (focused == nullptr) {
      return;
    }

    // The new pane runs on the process's machine: its `telar` checks the instance again, runs the
    // tool, then leaves a shell.
    const auto script = u"\"${TELAR_BIN_PATH:-telar}\" process review %1 --started %2 --tool %3; exec \"${SHELL:-/bin/sh}\" -l"_s.arg(process.pid).arg(started(process), tool).toUtf8();
    const ds::Array<std::string_view, 3> arguments{"/bin/sh", "-c", utf8(script)};
    const auto pane = focused->id;

    closeRequested();
    try {
      application::workbench::launchSplit(store_.sessionMut(), pane, arguments);
    } catch (const std::exception& error) {
      failed(QString::fromUtf8(error.what()));
    }
  }

  void MonitorController::selectMachine(int slot) {
    const auto& machines = store_.machines();
    const auto rows = machines.rows();
    if (slot < 0 || static_cast<std::size_t>(slot) >= rows.size() || !rows[static_cast<std::size_t>(slot)].used) {
      return;
    }

    const auto chosen = static_cast<application::machines::Machines::Slot>(slot);
    if (chosen != machines.active()) {
      machineRequested(machines.token(chosen));
    }
  }

  bool MonitorController::perform(window_actions::Action action) {
    using window_actions::Action;

    if (!selected()) {
      return false;
    }

    switch (action) {
    // As with the monitor's own keys, TERM and KILL wait there for a yes.
    case Action::process_terminate:
      ask(u"TERM"_s);
      return true;
    case Action::process_kill:
      ask(u"KILL"_s);
      return true;
    case Action::process_stop:
      signal(u"STOP"_s);
      return true;
    case Action::process_continue:
      signal(u"CONT"_s);
      return true;
    case Action::process_lower_priority:
      lowerPriority();
      return true;
    case Action::process_copy_command:
      copyCommand();
      return true;
    case Action::process_focus_pane:
      focusPane();
      return true;
    case Action::process_review_stack:
      review(u"stack"_s);
      return true;
    case Action::process_review_files:
      review(u"files"_s);
      return true;
    case Action::process_review_logs:
      review(u"logs"_s);
      return true;
    case Action::none:
    case Action::new_tab:
    case Action::new_editor:
    case Action::new_editor_tab:
    case Action::editor_files:
    case Action::editor_grep:
    case Action::editor_buffers:
    case Action::select_tab:
    case Action::select_tab_index:
    case Action::next_tab:
    case Action::previous_tab:
    case Action::move_tab_next:
    case Action::move_tab_previous:
    case Action::focus_left:
    case Action::focus_right:
    case Action::focus_up:
    case Action::focus_down:
    case Action::resize_left:
    case Action::resize_right:
    case Action::resize_up:
    case Action::resize_down:
    case Action::detach:
    case Action::close_tab:
    case Action::select_workspace:
    case Action::focus_pane:
    case Action::select_agent:
    case Action::split_horizontal:
    case Action::split_vertical:
    case Action::close_pane:
    case Action::fullscreen:
    case Action::toggle_sidebar:
    case Action::toggle_workspace_list:
    case Action::history:
    case Action::palette:
    case Action::goto_picker:
    case Action::leave_worktree:
    case Action::forget_gone_worktrees:
    case Action::new_workspace:
    case Action::rename_tab:
    case Action::rename_workspace:
    case Action::cancel:
    case Action::copy_mode:
    case Action::path_picker:
    case Action::suggest_command:
    case Action::machine_picker:
    case Action::next_machine:
    case Action::previous_machine:
    case Action::add_machine:
    case Action::explorer:
    case Action::monitor:
    case Action::process_picker:
    case Action::theme_picker:
    case Action::review_changes:
      return false;
    }

    // An action outside the enum performs nothing.
    return false;
  }

  void MonitorController::close() {
    timer_.stop();
    closeRequested();
  }

}
