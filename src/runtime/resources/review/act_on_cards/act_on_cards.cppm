export module telar.runtime.resources.review.act_on_cards;

import telar.runtime.dispatch;
import telar.wire.review;

export namespace telar::runtime::resources::review {

  // Acts on a review's cards.
  struct ActOnCards {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::NvimCardAction, telar::NvimSlotMeasured>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
