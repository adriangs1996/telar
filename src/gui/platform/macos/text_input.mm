#include "platform/text_input.hpp"
#include "cf_reference.hpp"
#include <AppKit/AppKit.h>
#include <Carbon/Carbon.h>
#include <QWindow>
#include <bit>
#include <string_view>

namespace telar::gui::platform {

  bool isCompositionCancellation(std::string_view event_type, const void* message, const QWindow& window) noexcept {
    if (event_type != "mac_generic_NSEvent" || message == nullptr || window.handle() == nullptr) {
      return false;
    }

    [[tbc::unsafe("isCompositionCancellation's precondition: message, checked non-null, is the NSEvent of a mac_generic_NSEvent")]] const auto* const event = (__bridge NSEvent*)message;
    constexpr auto shortcut_modifiers = NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption;
    if (event.type != NSEventTypeKeyDown || event.keyCode != kVK_Escape || (event.modifierFlags & shortcut_modifiers) != 0) {
      return false;
    }

    // Qt's cocoa platform alone delivers events of this type.
    [[tbc::unsafe("on Qt's cocoa platform a window with a handle, checked above, has the address of its NSView as winId")]] const auto* handle = std::bit_cast<const void*>(window.winId());
    const auto* const view = (__bridge NSView*)handle;

    return event.window == view.window;
  }

  bool layoutTakesOptionForAlt() noexcept {
    [[tbc::unsafe("TISCopyCurrentKeyboardLayoutInputSource takes nothing and follows the Copy rule: source owns the reference it returns, or null")]] const NativeReference<TISInputSourceRef> source{TISCopyCurrentKeyboardLayoutInputSource()};
    if (!source) {
      return false;
    }

    // TextInputSources.h: the identifier is a CFString, or null, that follows the Get rule.
    [[tbc::unsafe("TISGetInputSourceProperty reads source, checked non-null, and the value of kTISPropertyInputSourceID is a CFString or null, which source keeps alive")]] const auto* const identifier = static_cast<CFStringRef>(TISGetInputSourceProperty(source.get(), kTISPropertyInputSourceID));
    if (identifier == nullptr) {
      return false;
    }

    // ABC is U.S. under the name macOS gives it outside the U.S., with the same Option layer.
    [[tbc::unsafe("CFEqual compares identifier, checked non-null and kept by source, with constant CFStrings that CFSTR makes of literals for the program's lifetime")]] const bool takes = CFEqual(identifier, CFSTR("com.apple.keylayout.US")) != 0U || CFEqual(identifier, CFSTR("com.apple.keylayout.ABC")) != 0U || CFEqual(identifier, CFSTR("com.apple.keylayout.USInternational")) != 0U;

    return takes;
  }

}
