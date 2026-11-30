module;
#include "telar_wire/codecs/telar_annotations.hpp"

export module telar.wire.vocabulary:serializer;

export import :wire;

import std;
import telar.tbc;
#ifdef TELAR_DEBUG
import telar.base.memory.allocators;
#endif

export {
  namespace telar {

    template <auto Member, typename Message>
    [[tbc::generic]] decltype(auto) memberValue(Message& message) {
      if constexpr (std::is_member_object_pointer_v<decltype(Member)>) {
        return (message.*Member);
      } else {
        return Member(message);
      }
    }

    template <auto Member, typename WireCodec, FixedString Name = "<unnamed>">
    struct [[tbc::generic]] Field : CodecWidth<WireCodec> {
      static constexpr std::size_t min_width = minimumWidth<WireCodec>();

      template <typename Message>
      static std::size_t encodedSize(const Message& message) {
        return wireSize<WireCodec>(memberValue<Member>(message));
      }

      template <typename Message>
      static void encode(const Message& message, std::span<Byte>& output) TELAR_THROWS(EncodingError) {
        WireCodec::encode(memberValue<Member>(message), output);
      }

      template <typename Message>
      static void decode(std::span<const Byte>& input, Message& message) TELAR_THROWS(EncodingError) {
        memberValue<Member>(message) = WireCodec::decode(input);
      }

      template <typename Message, typename Storage>
      static void decode(DecodeInput input, tbc::mut_a<Message> message, Storage& storage) {
        memberValue<Member>(message) = decodeValue<WireCodec>(input, storage);
      }

      template <typename Message, typename Visitor>
      static void visit(const Message& message, std::span<const Byte>& input, Visitor visitor) {
        const auto size = encodedSize(message);

        visitor(Name.value.data(), input.first(size), memberValue<Member>(message));
        input = input.subspan(size);
      }

#ifdef TELAR_DEBUG
      static void prettyPrint(std::span<const Byte>& input, std::FILE* output) {
        constexpr auto width = WireCodec::width;
        const auto bytes = input.first(width);
        const auto value = debug::valueText(WireCodec::decode(input));

        debug::printBytes(bytes, Name.value.data(), value.data(), output, !input.empty());
      }

      static void prettyPrintLabel(std::span<const Byte>& input, std::FILE* output) {
        constexpr auto width = WireCodec::width;
        const auto value = debug::valueText(WireCodec::decode(input));

        debug::printLabel(width, Name.value.data(), value.data(), output, !input.empty());
      }

      static void prettyPrintValue(std::span<const Byte>& input, std::FILE* output) {
        constexpr auto width = WireCodec::width;
        const auto value = debug::valueText(WireCodec::decode(input));

        debug::printValue(width, Name.value.data(), value.data(), output, !input.empty());
      }
#endif
    };

    template <auto Member, auto ContextMember, typename WireCodec, FixedString Name>
    struct [[tbc::generic]] ContextField {
      static constexpr std::size_t min_width = WireCodec::min_width;

      template <typename Message>
      static std::size_t encodedSize(const Message& message) {
        return WireCodec::encodedSize(memberValue<Member>(message), memberValue<ContextMember>(message));
      }

      template <typename Message>
      static void encode(const Message& message, std::span<Byte>& output) {
        WireCodec::encode(memberValue<Member>(message), output, memberValue<ContextMember>(message));
      }

      template <typename Message>
      static void decode(DecodeInput input, tbc::mut_a<Message> message, DecodeStorage& storage) {
        memberValue<Member>(message) =
            WireCodec::decode(input, storage, memberValue<ContextMember>(message));
      }

      template <typename Message, typename Visitor>
      static void visit(const Message& message, std::span<const Byte>& input, Visitor visitor) {
        const auto size = encodedSize(message);

        visitor(Name.value.data(), input.first(size), memberValue<Member>(message));
        input = input.subspan(size);
      }
    };

    // Some messages put the count before other headers and the items afterwards.
    // This pair keeps that order without storing a redundant count in the DTO.
    template <auto Member, typename CountCodec, typename ElementCodec, std::size_t Maximum, FixedString Name, std::size_t Minimum = 0>
    struct [[tbc::generic]] SpanCountField {
      static constexpr std::size_t width = CountCodec::width;
      static constexpr std::size_t min_width = width;

      static void validate(std::size_t count) {
        if (count < Minimum || count > Maximum ||
            count > std::numeric_limits<typename CountCodec::value_type>::max()) {
          throw EncodingError{"Invalid separated list count"};
        }
      }

      template <typename Message>
      static std::size_t encodedSize(const Message& message) {
        validate(memberValue<Member>(message).size());
        return width;
      }

      template <typename Message>
      static void encode(const Message& message, std::span<Byte>& output) {
        (void)encodedSize(message);
        CountCodec::encode(
            static_cast<CountCodec::value_type>(memberValue<Member>(message).size()),
            output
        );
      }

      template <typename Message>
      static void decode(DecodeInput input, tbc::mut_a<Message> message, DecodeStorage& storage) {
        const auto count = CountCodec::decode(input);

        validate(count);
        if (count > input.size() / minimumWidth<ElementCodec>()) {
          throw EncodingError{"Truncated separated list"};
        }

        memberValue<Member>(message) = storage.allocate<typename ElementCodec::value_type>(count);
      }

      template <typename Message, typename Visitor>
      static void visit(const Message& message, std::span<const Byte>& input, Visitor visitor) {
        visitor(Name.value.data(), input.first(width), memberValue<Member>(message).size());
        input = input.subspan(width);
      }
    };

    template <auto Member, typename ElementCodec, FixedString Name>
    struct [[tbc::generic]] SpanItemsField {
      static constexpr std::size_t min_width = 0;

      template <typename Message>
      static std::size_t encodedSize(const Message& message) {
        std::size_t size = 0;

        for (const auto& value : memberValue<Member>(message)) {
          size = checkedWireSize(size, wireSize<ElementCodec>(value));
        }

        return size;
      }

      template <typename Message>
      static void encode(const Message& message, std::span<Byte>& output) {
        for (const auto& value : memberValue<Member>(message)) {
          ElementCodec::encode(value, output);
        }
      }

      template <typename Message>
      static void decode(DecodeInput input, tbc::mut_a<Message> message, DecodeStorage& storage) {
        auto values = memberValue<Member>(message);
        if (values.size() > input.size() / minimumWidth<ElementCodec>()) {
          throw EncodingError{"Truncated separated list items"};
        }

        // SpanCountField created these mutable objects in the caller's storage.
        auto* output = tbc::raw(const_cast<ElementCodec::value_type*>(values.data()));

        for (std::size_t i = 0; i < values.size(); ++i) {
          [[tbc::unsafe("SpanCountField allocated values.size() mutable objects at output, in the caller's storage, and i is below that count")]] auto& item = output[i];

          item = decodeValue<ElementCodec>(input, storage);
        }
      }

      template <typename Message, typename Visitor>
      static void visit(const Message& message, std::span<const Byte>& input, Visitor visitor) {
        const auto size = encodedSize(message);

        visitor(Name.value.data(), input.first(size), memberValue<Member>(message));
        input = input.subspan(size);
      }
    };

    template <typename Message>
    struct MessageSchema;
    template <typename Value>
    struct BodySchema;

    template <typename... Fields>
    struct SerializerSize {};

    template <typename... Fields>
      requires((requires { Fields::width; }) && ...)
    struct SerializerSize<Fields...> {
      static constexpr std::size_t payload_size = (std::size_t{0} + ... + Fields::width);
      static constexpr std::size_t width = payload_size;
    };

    template <typename... Fields>
    struct [[tbc::generic]] Serializer : SerializerSize<Fields...> {
      static constexpr std::size_t min_width = (std::size_t{0} + ... + Fields::min_width);
      static constexpr bool fixed_size = requires { SerializerSize<Fields...>::payload_size; };

      template <typename Message>
      static std::size_t encodedSize(const Message& message) {
        std::size_t size = 0;

        ((size = checkedWireSize(size, Fields::encodedSize(message))), ...);

        return size;
      }

      template <typename Message>
      static void encodeBody(const Message& message, TELAR_CHANGES std::span<Byte>& output) TELAR_THROWS(EncodingError) {
        (Fields::encode(message, output), ...);
      }

      template <typename Message>
      static void decodeBody(std::span<const Byte>& input, TELAR_CHANGES Message& message) TELAR_THROWS(EncodingError) {
        (Fields::decode(input, message), ...);
      }

      template <typename Message, typename Storage>
      static void decodeBody(std::span<const Byte>& input, Message& message, Storage& storage) {
        (Fields::decode(input, message, storage), ...);
      }

      template <typename Message, typename Visitor>
      static void visitFields(const Message& message, std::span<const Byte>& input, Visitor visitor) {
        (Fields::visit(message, input, visitor), ...);
      }

#ifdef TELAR_DEBUG
      static void prettyPrintFields(std::span<const Byte> input, std::FILE* output) {
        (Fields::prettyPrint(input, output), ...);
      }

      static void prettyPrintLabels(std::span<const Byte> input, std::FILE* output) {
        (Fields::prettyPrintLabel(input, output), ...);
      }

      static void prettyPrintValues(std::span<const Byte> input, std::FILE* output) {
        (Fields::prettyPrintValue(input, output), ...);
      }
#endif
    };

    template <typename Body, bool Fixed = Body::fixed_size>
    struct MessageSize : Body {};

    template <typename Body>
    struct MessageSize<Body, true> : Body {
      static constexpr std::size_t payload_size = u8::width + Body::payload_size;
    };

    template <Direction Side, auto Tag, typename Body>
    struct MessageLayout : MessageSize<Body> {
      static constexpr Direction direction = Side;
      static constexpr auto tag = Tag;

#ifdef TELAR_DEBUG
      template <typename Message, Allocator Memory>
      static void prettyPrint(Memory& memory, const Message& message, std::FILE* output);
#endif
    };

    template <Direction Side, auto Tag, typename... Fields>
    struct Schema : MessageLayout<Side, Tag, Serializer<Fields...>> {};

  } // namespace telar
}
