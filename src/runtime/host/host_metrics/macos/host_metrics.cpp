module;
#include "telar_platform/trace_macro.hpp"

module telar.runtime.host.host_metrics;

import std;
import telar.sys.apple;
import telar.sys.posix;
import telar.sys.socket;

import telar.platform.primitives;
import telar.runtime.host.frameworks;
import telar.base.memory.containers;
import telar.base.text.utf8;
import telar.base.ds;

namespace telar::runtime {
  namespace {

    // Whether `bits` carries `flag`, as the kernel's flag words carry them; tested unsigned.
    template <std::integral Bits>
    constexpr bool hasFlag(Bits bits, int flag) noexcept {
      return (static_cast<unsigned>(bits) & static_cast<unsigned>(flag)) != 0;
    }

    // The statistics host_statistics64 fills, which it takes as an array of words.
    template <typename Info>
    [[tbc::unsafe("the cast reads nothing: host_statistics64 writes through it, at most the words of info's flavor its caller's count gives")]] host_info64_t hostInfo(Info& info) noexcept {
      return reinterpret_cast<host_info64_t>(&info); // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): host_statistics64 takes every kind of statistics as an array of words
    }

    [[tbc::unchecked("dictionary is a live CFDictionary and key a live CFString")]] ds::Option<std::int32_t> integerValue(CFDictionaryRef dictionary, CFStringRef key) noexcept {
      [[tbc::unsafe("integerValue's precondition: dictionary and key are live; by the Get rule the value stays dictionary's, which outlives this call")]] const auto* const value = CFDictionaryGetValue(dictionary, key);
      [[tbc::unsafe("value is null or a live CF object, so CFGetTypeID reads a valid header")]] const bool number = value != nullptr && CFGetTypeID(value) == CFNumberGetTypeID();
      if (!number) {
        return ds::none;
      }

      std::int32_t integer = 0;
      [[tbc::unsafe("value is a CFNumber, checked above, and CFNumberGetValue writes an SInt32, sizeof(integer) bytes, into integer")]] const bool converted = CFNumberGetValue(static_cast<CFNumberRef>(value), kCFNumberSInt32Type, &integer) != 0U;
      if (!converted) {
        return ds::none;
      }

      return integer;
    }

    ds::Option<std::uint8_t> batteryPercent() noexcept {
      [[tbc::unsafe("IOPSCopyPowerSourcesInfo follows the Copy rule: information owns the blob, and its deleter CFRelease runs once, only on a non-null one")]] const std::unique_ptr<const void, decltype(&CFRelease)> information{IOPSCopyPowerSourcesInfo(), &CFRelease};
      if (!information) {
        return ds::none;
      }

      [[tbc::unsafe("IOPSCopyPowerSourcesList reads the live blob information owns and follows the Copy rule: sources owns the array, released once by CFRelease")]] const std::unique_ptr<const void, decltype(&CFRelease)> sources{IOPSCopyPowerSourcesList(information.get()), &CFRelease};
      if (!sources) {
        return ds::none;
      }

      [[tbc::unsafe("IOPSCopyPowerSourcesList returns a CFArray, which sources owns while array is used")]] const auto* const array = static_cast<CFArrayRef>(sources.get());
      [[tbc::unsafe("array is the live CFArray sources owns")]] const auto count = CFArrayGetCount(array);

      for (CFIndex index = 0; index < count; ++index) {
        [[tbc::unsafe("index is below the array's count, and by the Get rule the description belongs to information, alive until the function returns")]] const auto* const description = IOPSGetPowerSourceDescription(information.get(), CFArrayGetValueAtIndex(array, index));
        if (description == nullptr) {
          continue;
        }

        [[tbc::unsafe("description is a live CFDictionary of information, and the keys are constant CFStrings")]] const auto current = integerValue(description, power_source_keys::current_capacity);
        [[tbc::unsafe("description is a live CFDictionary of information, and the keys are constant CFStrings")]] const auto maximum = integerValue(description, power_source_keys::max_capacity);
        if (!current || !maximum) {
          continue;
        }

        const auto level = static_cast<std::int64_t>(*current);
        const auto capacity = static_cast<std::int64_t>(*maximum);
        if (level < 0 || capacity <= 0) {
          continue;
        }

        constexpr std::int64_t full_percent = 100;

        return static_cast<std::uint8_t>(std::min<std::int64_t>(full_percent, level * full_percent / capacity));
      }

      return ds::none;
    }

    // Activity Monitor's memory used: the anonymous pages but those an app marked purgeable, wired
    // pages and the compressor's. File-backed pages, active or not, are the cache.
    std::uint64_t usedPages(const vm_statistics64_data_t& memory) noexcept {
      const auto internal = static_cast<std::uint64_t>(memory.internal_page_count);
      const auto purgeable = static_cast<std::uint64_t>(memory.purgeable_count);

      return (internal > purgeable ? internal - purgeable : 0) + memory.wire_count + memory.compressor_page_count;
    }

    std::uint64_t cachedPages(const vm_statistics64_data_t& memory) noexcept {
      return static_cast<std::uint64_t>(memory.external_page_count) + memory.purgeable_count;
    }

    template <typename Integer>
    [[tbc::unchecked("name is a NUL-terminated string")]] Integer systemCounter(const char* name) noexcept {
      Integer value = 0;
      auto size = sizeof(value);
      [[tbc::unsafe("systemCounter's precondition: name is terminated; sysctlbyname writes at most size, sizeof(value), bytes into value")]] const bool read = ::sysctlbyname(name, &value, &size, nullptr, 0) == 0;
      if (!read || size != sizeof(value)) {
        return 0;
      }

      return value;
    }

  }

  ds::Option<HostCounters> NativeHostMetrics::read() noexcept {
    TELAR_TRACE("metrics.readHost");
    [[tbc::unsafe("mach_host_self takes no argument, and the send right it returns is deallocated below")]] const auto host = ::mach_host_self();
    host_cpu_load_info_data_t cpu{};
    mach_msg_type_number_t cpu_words = HOST_CPU_LOAD_INFO_COUNT;
    [[tbc::unsafe("host_statistics64 writes at most cpu_words words, HOST_CPU_LOAD_INFO_COUNT, the size of cpu")]] const auto cpu_result = ::host_statistics64(host, HOST_CPU_LOAD_INFO, hostInfo(cpu), &cpu_words);
    vm_statistics64_data_t memory{};
    mach_msg_type_number_t memory_words = HOST_VM_INFO64_COUNT;
    [[tbc::unsafe("host_statistics64 writes at most memory_words words, HOST_VM_INFO64_COUNT, the size of memory")]] const auto memory_result = ::host_statistics64(host, HOST_VM_INFO64, hostInfo(memory), &memory_words);

    [[tbc::unsafe("host is the send right mach_host_self returned above, deallocated once")]] {
      ::mach_port_deallocate(::mach_task_self(), host);
    }

    if (cpu_result != KERN_SUCCESS || memory_result != KERN_SUCCESS) {
      return ds::none;
    }

    const auto busy = static_cast<std::uint64_t>(cpu.cpu_ticks[CPU_STATE_USER]) + cpu.cpu_ticks[CPU_STATE_SYSTEM] + cpu.cpu_ticks[CPU_STATE_NICE];
    const auto used_pages = usedPages(memory);
    [[tbc::unsafe("the name is a string literal")]] const auto cpu_count = std::clamp(systemCounter<int>("hw.logicalcpu"), 0, static_cast<int>(std::numeric_limits<std::uint16_t>::max()));
    [[tbc::unsafe("getpagesize takes no argument and reads no memory")]] const auto page = static_cast<std::uint64_t>(::getpagesize());
    [[tbc::unsafe("the name is a string literal")]] const auto memory_total = systemCounter<std::uint64_t>("hw.memsize");

    return HostCounters{
        .busy_ticks = busy,
        .total_ticks = busy + cpu.cpu_ticks[CPU_STATE_IDLE],
        .memory_used_bytes = used_pages * page,
        .memory_total_bytes = memory_total,
        .cpu_count = static_cast<std::uint16_t>(cpu_count),
        .battery_percent = batteryPercent(),
    };
  }

  namespace {

    // A NUL-padded field's text: up to its first NUL, or all of it.
    std::string_view fieldText(std::span<const char> field) noexcept {
      const auto end = std::ranges::find(field, '\0');

      return {field.data(), static_cast<std::size_t>(end - field.begin())};
    }

    template <std::size_t Capacity>
    void assignPrefix(FixedText<Capacity>& output, std::span<const char> field) noexcept { // NOLINT(bugprone-exception-escape): assign throws only past its capacity, which utf8Prefix rules out
      output.assign(utf8Prefix(fieldText(field), Capacity));
    }

    // The per-processor load records host_processor_info hands over as an array of words.
    [[tbc::unchecked("information is the array host_processor_info returned for PROCESSOR_CPU_LOAD_INFO, of count records")]] [[tbc::unsafe("processorLoads' precondition: information holds count processor_cpu_load_info records, which is how host_processor_info lays out its words")]] std::span<const processor_cpu_load_info_data_t> processorLoads(const std::remove_pointer_t<processor_info_array_t>* information, natural_t count) noexcept {
      const auto* const loads = reinterpret_cast<const processor_cpu_load_info_data_t*>(information); // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): host_processor_info returns its records as an array of words

#pragma clang unsafe_buffer_usage begin
      return {loads, count};
#pragma clang unsafe_buffer_usage end
    }

    bool readCores(HostDetail& detail) noexcept {
      natural_t count = 0;
      processor_info_array_t information = nullptr;
      mach_msg_type_number_t words = 0;
      [[tbc::unsafe("mach_host_self takes no argument, and the send right it returns is deallocated below")]] const auto host = ::mach_host_self();
      [[tbc::unsafe("host_processor_info writes count, words and information, an array it allocates in this task")]] const auto result = ::host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &count, &information, &words);

      [[tbc::unsafe("host is the send right mach_host_self returned above, deallocated once")]] {
        ::mach_port_deallocate(::mach_task_self(), host);
      }

      if (result != KERN_SUCCESS) {
        return false;
      }

      [[tbc::unsafe("host_processor_info succeeded: information holds count PROCESSOR_CPU_LOAD_INFO records until vm_deallocate below")]] const auto loads = processorLoads(information, count);

      detail.core_count = static_cast<std::uint16_t>(std::min<std::size_t>(count, HostDetail::maximum_cores));
      for (std::size_t core = 0; core < detail.core_count; ++core) {
        const auto& ticks = loads[core].cpu_ticks;
        const auto busy = static_cast<std::uint64_t>(ticks[CPU_STATE_USER]) + ticks[CPU_STATE_SYSTEM] + ticks[CPU_STATE_NICE];

        detail.cores.atMut(core) = {.busy = busy, .total = busy + ticks[CPU_STATE_IDLE]};
      }

      // loads is not read past here.
      [[tbc::unsafe("information is the region host_processor_info allocated, of words integers, freed once")]] {
        ::vm_deallocate(::mach_task_self(), reinterpret_cast<vm_address_t>(information), static_cast<vm_size_t>(words) * sizeof(*information)); // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): vm_deallocate takes the address as an integer
      }

      return true;
    }

    bool readMemory(HostDetail& detail) noexcept {
      [[tbc::unsafe("mach_host_self takes no argument, and the send right it returns is deallocated below")]] const auto host = ::mach_host_self();
      vm_statistics64_data_t memory{};
      mach_msg_type_number_t memory_words = HOST_VM_INFO64_COUNT;
      [[tbc::unsafe("host_statistics64 writes at most memory_words words, HOST_VM_INFO64_COUNT, the size of memory")]] const auto result = ::host_statistics64(host, HOST_VM_INFO64, hostInfo(memory), &memory_words);

      [[tbc::unsafe("host is the send right mach_host_self returned above, deallocated once")]] {
        ::mach_port_deallocate(::mach_task_self(), host);
      }

      if (result != KERN_SUCCESS) {
        return false;
      }

      [[tbc::unsafe("getpagesize takes no argument and reads no memory")]] const auto page = static_cast<std::uint64_t>(::getpagesize());
      [[tbc::unsafe("the name is a string literal")]] const auto total = systemCounter<std::uint64_t>("hw.memsize");
      const auto used = std::min(total, usedPages(memory) * page);
      xsw_usage swap{};
      auto swap_size = sizeof(swap);

      detail.memory_total_bytes = total;
      detail.memory_used_bytes = used;
      detail.memory_available_bytes = total - used;
      // File-backed and purgeable pages: what the kernel drops first when memory runs short.
      detail.memory_cached_bytes = cachedPages(memory) * page;
      [[tbc::unsafe("the name is a string literal, and sysctlbyname writes at most swap_size, sizeof(swap), bytes into swap")]] const bool swapped = ::sysctlbyname("vm.swapusage", &swap, &swap_size, nullptr, 0) == 0;
      if (swapped && swap_size == sizeof(swap)) {
        detail.swap_total_bytes = swap.xsu_total;
        detail.swap_used_bytes = swap.xsu_used;
      }

      return true;
    }

    // The mount table, in a buffer getmntinfo_r_np allocates for this caller alone, unlike
    // getmntinfo's, which the next call on any thread may free.
    class MountTable {
    public:
      MountTable() noexcept {
        [[tbc::unsafe("getmntinfo_r_np writes table_, a buffer of count_ statfs records malloc gave this caller, and leaves it null on failure")]] {
          count_ = ::getmntinfo_r_np(&table_, MNT_NOWAIT);
        }
      }

      ~MountTable() {
        [[tbc::unsafe("table_ is null or the buffer getmntinfo_r_np allocated, freed once, here")]] {
          std::free(table_); // NOLINT(cppcoreguidelines-no-malloc,cppcoreguidelines-owning-memory): getmntinfo_r_np allocates table_ with malloc
        }
      }

      MountTable(const MountTable&) = delete;
      MountTable& operator=(const MountTable&) = delete;
      MountTable(MountTable&&) = delete;
      MountTable& operator=(MountTable&&) = delete;

      [[nodiscard]] std::span<const sys::FileSystemStatus> view() const noexcept {
        if (table_ == nullptr || count_ <= 0) {
          return {};
        }

        [[tbc::unsafe("table_ holds count_ records, which this object owns until it is destroyed")]] {
#pragma clang unsafe_buffer_usage begin
          return {table_, static_cast<std::size_t>(count_)};
#pragma clang unsafe_buffer_usage end
        }
      }

    private:
      sys::FileSystemStatus* table_ = nullptr;
      int count_ = 0;
    };

    void readMounts(HostDetail& detail) noexcept {
      const MountTable mounts;
      const auto table = mounts.view();

      detail.mount_count = 0;
      for (std::size_t index = 0; index < table.size() && detail.mount_count < HostDetail::maximum_mounts; ++index) {
        const auto& mount = table[index];
        const auto type = fieldText(mount.f_fstypename);
        if (!hasFlag(mount.f_flags, MNT_LOCAL) || hasFlag(mount.f_flags, MNT_DONTBROWSE) || type == "devfs" || mount.f_blocks == 0) {
          continue;
        }

        auto& usage = detail.mounts.atMut(detail.mount_count++);
        const auto block = static_cast<std::uint64_t>(mount.f_bsize);

        assignPrefix(usage.path, mount.f_mntonname);
        assignPrefix(usage.device, mount.f_mntfromname);
        assignPrefix(usage.type, mount.f_fstypename);
        usage.total_bytes = mount.f_blocks * block;
        usage.used_bytes = (mount.f_blocks - std::min(mount.f_bfree, mount.f_blocks)) * block;
        usage.available_bytes = mount.f_bavail * block;
      }
    }

    [[tbc::unchecked("dictionary is a live CFDictionary and key a live CFString")]] std::uint64_t numberValue(CFDictionaryRef dictionary, CFStringRef key) noexcept {
      [[tbc::unsafe("numberValue's precondition: dictionary and key are live; by the Get rule the value stays dictionary's, which outlives this call")]] const auto* const value = CFDictionaryGetValue(dictionary, key);
      std::int64_t number = 0;
      [[tbc::unsafe("value is null or a live CF object, checked a CFNumber before the cast, and CFNumberGetValue writes an SInt64, sizeof(number) bytes, into number")]] const bool read = value != nullptr && CFGetTypeID(value) == CFNumberGetTypeID() && CFNumberGetValue(static_cast<CFNumberRef>(value), kCFNumberSInt64Type, &number) != 0U;
      if (!read) {
        return 0;
      }

      return static_cast<std::uint64_t>(std::max<std::int64_t>(number, 0));
    }

    // Adds to detail the bytes the block storage driver read and wrote since boot.
    [[tbc::unchecked("driver is a live registry entry")]] void addDriverBytes(HostDetail& detail, io_object_t driver) noexcept {
      CFMutableDictionaryRef properties = nullptr;

      [[tbc::unsafe("addDriverBytes's precondition: driver is live; properties follows the Create rule and CFRelease drops it once; statistics follows the Get rule, is read before that release, and is cast once checked a CFDictionary")]] {
        if (IORegistryEntryCreateCFProperties(driver, &properties, kCFAllocatorDefault, 0) != KERN_SUCCESS || properties == nullptr) {
          return;
        }

        const auto* const statistics = CFDictionaryGetValue(properties, block_storage_keys::statistics);
        if (statistics != nullptr && CFGetTypeID(statistics) == CFDictionaryGetTypeID()) {
          detail.disk_read_bytes += numberValue(static_cast<CFDictionaryRef>(statistics), block_storage_keys::bytes_read);
          detail.disk_written_bytes += numberValue(static_cast<CFDictionaryRef>(statistics), block_storage_keys::bytes_written);
        }

        CFRelease(properties);
      }
    }

    // Every block storage driver's bytes read and written since boot.
    void readDisks(HostDetail& detail) noexcept {
      io_iterator_t drivers = 0;

      detail.disk_read_bytes = 0;
      detail.disk_written_bytes = 0;
      // The matching dictionary is consumed by the call, even when it fails.
      [[tbc::unsafe("IOServiceMatching reads a string literal, and IOServiceGetMatchingServices consumes the dictionary it creates and writes drivers")]] const bool matched = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(block_storage_keys::driver_class), &drivers) == KERN_SUCCESS;
      if (!matched) {
        return;
      }

      [[tbc::unsafe("drivers and each driver IOIteratorNext returns hold a reference IOObjectRelease drops once, after addDriverBytes read the driver")]] {
        while (const auto driver = IOIteratorNext(drivers)) {
          addDriverBytes(detail, driver);
          IOObjectRelease(driver);
        }

        IOObjectRelease(drivers);
      }
    }

    // The 64-bit byte counters of every interface that is up, from the routing table's interface
    // list; getifaddrs reports 32-bit ones, which wrap at 4 GiB.
    void readInterfaces(HostDetail& detail, std::span<char> buffer) noexcept {
      ds::Array selector{CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0};
      auto length = buffer.size();

      detail.interface_count = 0;
      [[tbc::unsafe("sysctl reads selector's 6 ints and writes at most length, buffer.size(), bytes into buffer")]] const bool listed = ::sysctl(selector.dataMut(), static_cast<unsigned>(selector.size()), buffer.data(), &length, nullptr, 0) == 0;
      if (!listed) {
        return;
      }

      std::size_t offset = 0;

      while (offset + sizeof(if_msghdr2) <= length && detail.interface_count < HostDetail::maximum_interfaces) {
        if_msghdr2 message{};

        std::ranges::copy(std::as_bytes(buffer.subspan(offset, sizeof(message))), std::as_writable_bytes(std::span{&message, 1}).begin());
        if (message.ifm_msglen == 0) {
          return;
        }

        offset += message.ifm_msglen;
        const auto active = hasFlag(message.ifm_flags, IFF_UP) && !hasFlag(message.ifm_flags, IFF_LOOPBACK);
        if (message.ifm_type != RTM_IFINFO2 || !active || (message.ifm_data.ifi_ibytes == 0 && message.ifm_data.ifi_obytes == 0)) {
          continue;
        }

        ds::Array<char, IF_NAMESIZE> name{};
        [[tbc::unsafe("if_indextoname writes at most IF_NAMESIZE bytes, name's size, into name")]] const bool named = ::if_indextoname(message.ifm_index, name.dataMut()) != nullptr;
        if (!named) {
          continue;
        }

        auto& counters = detail.interfaces.atMut(detail.interface_count++);

        assignPrefix(counters.name, name.view());
        counters.received_bytes = message.ifm_data.ifi_ibytes;
        counters.sent_bytes = message.ifm_data.ifi_obytes;
      }
    }

  }

  bool NativeHostDetail::read(HostDetail& detail) noexcept {
    TELAR_TRACE("metrics.readHostDetail");
    if (!readCores(detail) || !readMemory(detail)) {
      return false;
    }

    readMounts(detail);
    readDisks(detail);
    readInterfaces(detail, buffer_.viewMut());
    return true;
  }

}
