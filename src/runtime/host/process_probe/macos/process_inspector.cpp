module telar.runtime.host.process_probe;

import std;
import telar.sys.posix;
import telar.sys.socket;
import telar.sys.apple;

import telar.platform.listening;
import telar.wire.vocabulary;
import telar.base.ds;

namespace telar::runtime {

  namespace {

    // A NUL-padded field's text: up to its first NUL, or all of it.
    std::string_view fieldText(std::span<const char> field) noexcept {
      const auto end = std::ranges::find(field, '\0');

      return {field.data(), static_cast<std::size_t>(end - field.begin())};
    }

  }

  ProcessArguments ProcessInspector::readArguments(pid_t process, std::span<char> buffer) noexcept {
    std::size_t length = buffer.size();
    ds::Array selector{CTL_KERN, KERN_PROCARGS2, process};
    [[tbc::unsafe("sysctl reads selector's 3 ints and writes at most length, buffer.size(), bytes into buffer")]] const bool read = ::sysctl(selector.dataMut(), static_cast<unsigned>(selector.size()), buffer.data(), &length, nullptr, 0) == 0;
    if (!read || length > buffer.size()) {
      return ProcessArguments{{}};
    }

    return ProcessArguments::fromMacos(buffer.first(length));
  }

  ds::Option<ProcessSnapshot> ProcessInspector::snapshot(pid_t process) const noexcept {
    if (process <= 0) {
      return ds::none;
    }

    proc_bsdinfo information{};
    [[tbc::unsafe("proc_pidinfo writes at most sizeof(information) bytes into information, a local proc_bsdinfo")]] const bool described = ::proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &information, sizeof(information)) == sizeof(information);
    if (!described || information.pbi_uid != uid_) {
      return ds::none;
    }

    return ProcessSnapshot{
        .identity = {.pid = process, .parent = static_cast<pid_t>(information.pbi_ppid), .started_seconds = information.pbi_start_tvsec, .started_microseconds = information.pbi_start_tvusec, .process_group = static_cast<pid_t>(information.pbi_pgid)},
        .terminal_foreground = static_cast<pid_t>(information.e_tpgid),
    };
  }

  ds::Option<ProcessIdentity> ProcessInspector::peer(int socket) const noexcept {
    pid_t process = 0;
    socklen_t length = sizeof(process);
    [[tbc::unsafe("getsockopt writes at most length, sizeof(process), bytes into process, a local pid_t")]] const bool known = ::getsockopt(socket, SOL_LOCAL, LOCAL_PEERPID, &process, &length) == 0;
    if (!known || length != sizeof(process)) {
      return ds::none;
    }

    return identity(process);
  }

  FixedText<process_name_bytes> ProcessInspector::name(pid_t process) const noexcept { // NOLINT(readability-convert-member-functions-to-static): the Linux definition is const too, and both share one declaration
    FixedText<process_name_bytes> result;
    proc_bsdinfo information{};
    [[tbc::unsafe("proc_pidinfo writes at most sizeof(information) bytes into information, a local proc_bsdinfo")]] const bool described = ::proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &information, sizeof(information)) == sizeof(information);
    if (described) {
      const auto candidate = fieldText(information.pbi_comm);

      try {
        DisplayText16<process_name_bytes, false>::validate(candidate);
        result.assign(candidate);
      } catch (...) { // NOLINT(bugprone-empty-catch): a name that is not display text is left out
      }
    }

    return result;
  }

  // A vnode's path always fits the paths an inspector reports.
  static_assert(sizeof(std::declval<proc_vnodepathinfo>().pvi_cdir.vip_path) <= process_path_bytes);

  FixedText<process_path_bytes> ProcessInspector::directory(pid_t process) const noexcept { // NOLINT(readability-convert-member-functions-to-static,bugprone-exception-escape): the Linux definition is const too, and both share one declaration; assign throws only past its capacity, which a vnode's path never reaches
    FixedText<process_path_bytes> result;
    proc_vnodepathinfo information{};
    [[tbc::unsafe("proc_pidinfo writes at most sizeof(information) bytes into information, a local proc_vnodepathinfo")]] const bool described = ::proc_pidinfo(process, PROC_PIDVNODEPATHINFO, 0, &information, sizeof(information)) == sizeof(information);
    if (described) {
      const auto& field = information.pvi_cdir.vip_path;
      const auto path = fieldText(field);
      if (!path.empty() && path.size() < sizeof(field) && path.front() == '/') {
        result.assign(path);
      }
    }

    return result;
  }

  // proc_pidpath's path, terminated, always fits the paths an inspector reports.
  static_assert(PROC_PIDPATHINFO_MAXSIZE <= process_path_bytes);

  FixedText<process_path_bytes> ProcessInspector::executable(pid_t process) noexcept { // NOLINT(bugprone-exception-escape): assign throws only past its capacity, which proc_pidpath's path never reaches
    FixedText<process_path_bytes> result;
    ds::Array<char, PROC_PIDPATHINFO_MAXSIZE> path{};
    [[tbc::unsafe("proc_pidpath writes at most path.size() bytes, PROC_PIDPATHINFO_MAXSIZE, into path, terminated")]] const auto length = ::proc_pidpath(process, path.dataMut(), path.size());
    if (length > 0) {
      result.assign(path.data());
    }

    return result;
  }

  ListeningPorts ProcessInspector::listeningPorts(pid_t group) const noexcept {
    constexpr std::size_t maximum_group_ports = 256;
    ListeningPorts ports;
    ds::Array<std::uint16_t, maximum_group_ports> found{};

    for (const auto port : std::span{found}.first(groupListeningPorts(uid_, group, found.viewMut()))) {
      ports.add(port);
    }

    return ports;
  }

  std::size_t ProcessInspector::groupMembers(pid_t group, std::span<pid_t> members) noexcept {
    return processGroupMembers(group, members);
  }

  FixedText<process_path_bytes> ProcessInspector::terminal(pid_t process) const noexcept { // NOLINT(readability-convert-member-functions-to-static,bugprone-exception-escape): the Linux definition is const too, and both share one declaration; assign throws only past its capacity, which a device's path never reaches
    constexpr std::size_t device_name_bytes = 128;
    constexpr std::string_view device_directory = "/dev/";
    FixedText<process_path_bytes> result;
    proc_bsdinfo information{};
    ds::Array<char, device_name_bytes> name{};
    [[tbc::unsafe("proc_pidinfo writes at most sizeof(information) bytes into information, and devname_r at most name.size() bytes into name")]] const bool named = ::proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &information, sizeof(information)) == sizeof(information) && ::devname_r(static_cast<dev_t>(information.e_tdev), S_IFCHR, name.dataMut(), name.size()) != nullptr;
    if (named) {
      ds::Array<char, device_directory.size() + device_name_bytes> path{};
      const auto device = fieldText(name.view());

      std::ranges::copy(device_directory, path.viewMut().begin());
      std::ranges::copy(device, path.viewMut().subspan(device_directory.size()).begin());
      result.assign(fieldText(path.view()));
    }

    return result;
  }

}
