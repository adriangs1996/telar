module telar.runtime.resources.review.act_on_cards;

import std;

namespace telar::runtime::resources::review {

  namespace {

    std::string_view slotName(ReviewSlotKind kind) noexcept {
      return kind == ReviewSlotKind::hunk ? "hunk" : "card";
    }

    std::string_view actionName(ReviewAction action) noexcept {
      switch (action) {
      case ReviewAction::open:
        return "open";
      case ReviewAction::reply:
        return "reply";
      case ReviewAction::edit:
        return "edit";
      case ReviewAction::remove:
        return "delete";
      case ReviewAction::accept:
        return "accept";
      case ReviewAction::dismiss:
        return "dismiss";
      case ReviewAction::apply:
        return "apply";
      case ReviewAction::expand:
        return "expand";
      case ReviewAction::show_all:
        return "show_all";
      case ReviewAction::toggle_viewed:
        return "toggle_viewed";
      case ReviewAction::resolve:
        return "resolve";
      case ReviewAction::reopen:
        return "reopen";
      }

      return "open";
    }

  }

  tbc::val_a<ds::String<ConcurrentMemory>> ActOnCards::action(tbc::mut_a<ConcurrentMemory> memory, const telar::NvimCardAction& request) {
    const auto id = request.comment != 0 ? request.comment : request.id;
    ds::String<ConcurrentMemory> json{memory};

    ds::formatTo(json, R"({{"kind":"action","id":"{}","slot":"{}","action":"{}"}})", id, slotName(request.kind), actionName(request.action));
    return json;
  }

}
