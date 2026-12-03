module;
#ifdef __aarch64__
#include <arm_neon.h>
#endif

module telar.gui.ui.kit.cell_scene;

import std;
import telar.gui.qt;
import telar.gui.qt.private_gui;
import telar.tbc;
import telar.gui.ui.kit.scene;
import telar.gui.application;
import telar.base.ds;
import telar.wire.vocabulary;

// graphics_scene.hpp declares telar::String textually; it comes before the header that imports
// telar.gui.application, or clang does not merge the std::basic_string_view the two declare.

#ifdef __aarch64__
#endif

namespace telar::gui::qt {

  namespace {

#ifdef __aarch64__
    constexpr std::size_t vector_bytes = 16;
    constexpr std::uint32_t alpha_mask = 0xff000000U;

    // Alpha stays unchanged; the other lanes use Qt's exact integer rounding.
    uint8x16_t premultiplied(uint8x16_t pixels) noexcept {
      constexpr ds::Array<std::uint8_t, vector_bytes> alpha_indices{3, 3, 3, 16, 7, 7, 7, 16, 11, 11, 11, 16, 15, 15, 15, 16};
      constexpr int channel_bits = 8;
      [[tbc::unsafe("vld1q_u8 reads 16 bytes at alpha_indices, an array of vector_bytes, 16")]] const auto indices = vld1q_u8(alpha_indices.data());
      const auto alphas = vorrq_u8(vqtbl1q_u8(pixels, indices), vreinterpretq_u8_u32(vdupq_n_u32(alpha_mask)));
      auto low = vmull_u8(vget_low_u8(pixels), vget_low_u8(alphas));
      auto high = vmull_high_u8(pixels, alphas);

      [[tbc::unsafe("the shift intrinsics compute on vector values with a constant shift in their range and touch no memory")]] {
        low = vsraq_n_u16(low, low, channel_bits);
        high = vsraq_n_u16(high, high, channel_bits);

        return vcombine_u8(vrshrn_n_u16(low, channel_bits), vrshrn_n_u16(high, channel_bits));
      }
    }

    void convertRow(std::span<const std::uint8_t> input, std::span<std::uint8_t> output, int width) noexcept {
      constexpr std::size_t block_pixels = 32;
      constexpr std::size_t block_bytes = block_pixels * sizeof(QRgb);
      constexpr std::size_t vector_pixels = vector_bytes / sizeof(QRgb);
      constexpr std::uint8_t channel_maximum = 255;
      int column = 0;

      for (; column + static_cast<int>(block_pixels) <= width; column += block_pixels) {
        const auto block_input = input.subspan(static_cast<std::size_t>(column) * sizeof(QRgb), block_bytes);
        auto block_output = output.subspan(static_cast<std::size_t>(column) * sizeof(QRgb), block_bytes);
        ds::Array<uint8x16_t, block_pixels / vector_pixels> vectors{};
        auto all = vdupq_n_u8(channel_maximum);

        for (std::size_t index = 0; index < vectors.size(); ++index) {
          [[tbc::unsafe("vld1q_u8 reads 16 bytes at a subspan of vector_bytes, 16, which hardened subspan bounds")]] {
            vectors.atMut(index) = vld1q_u8(block_input.subspan(index * vector_bytes, vector_bytes).data());
          }

          all = vandq_u8(all, vectors[index]);
        }

        if (vminvq_u32(vreinterpretq_u32_u8(all)) < alpha_mask) {
          for (auto& pixels : vectors.viewMut()) {
            pixels = premultiplied(pixels);
          }
        }

        for (std::size_t index = 0; index < vectors.size(); ++index) {
          [[tbc::unsafe("vst1q_u8 writes 16 bytes at a subspan of vector_bytes, 16, which hardened subspan bounds")]] {
            vst1q_u8(block_output.subspan(index * vector_bytes, vector_bytes).data(), vectors[index]);
          }
        }
      }

      for (; column < width; ++column) {
        const auto offset = static_cast<std::size_t>(column) * sizeof(QRgb);
        const auto pixel = qPremultiply(qFromUnaligned<QRgb>(input.subspan(offset, sizeof(QRgb)).data()));

        qToUnaligned(pixel, output.subspan(offset, sizeof(QRgb)).data());
      }
    }

    // Rows [begin, end) of one conversion: `input` views them in the source and `output` in the
    // destination, each bounded to those rows, so blocks of disjoint ranges share no byte.
    //
    // Send, as Rust's &[u8] and &mut [u8] are; std::span is not modeled (D9), so it is declared.
    // A block's spans view the pixels of two QImages, not the images: a worker reads its source
    // rows, which no thread writes while the conversion runs, and writes its output rows, which no
    // other block reaches, since convertedPixels makes one block per disjoint range of rows and
    // moves it into the task that converts it. That thread waits for every task before the scope
    // that holds both images ends.
    struct [[tbc::send]] RowBlock {
      std::span<const std::uint8_t> input;
      std::span<std::uint8_t> output;
      std::size_t input_stride = 0;
      std::size_t output_stride = 0;
      std::size_t rows = 0;
      int width = 0;

      // Rows [begin, end) of whole, which holds them all: each image holds height rows of its stride.
      static tbc::val_a<RowBlock> of(tbc::ref_a<const RowBlock> whole, int begin, int end) noexcept {
        const auto first = static_cast<std::size_t>(begin);
        const auto count = static_cast<std::size_t>(end - begin);

        return {
            .input = whole.input.subspan(first * whole.input_stride, count * whole.input_stride),
            .output = whole.output.subspan(first * whole.output_stride, count * whole.output_stride),
            .input_stride = whole.input_stride,
            .output_stride = whole.output_stride,
            .rows = count,
            .width = whole.width,
        };
      }

      void convert() noexcept {
        for (std::size_t row = 0; row < rows; ++row) {
          convertRow(input.subspan(row * input_stride), output.subspan(row * output_stride), width);
        }
      }
    };

    QThreadPool& conversionWorkers() {
      struct [[tbc::shared]] Workers {
        QThreadPool pool;

        Workers() {
          constexpr int maximum_workers = 2;

          pool.setMaxThreadCount(std::clamp(QThread::idealThreadCount() - 1, 1, maximum_workers));
          pool.setServiceLevel(QThread::QualityOfService::High);
        }
      };

// The pool joins its workers when the thread that made it exits, so it keeps its destructor.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wexit-time-destructors"
      thread_local Workers workers;
#pragma clang diagnostic pop

      return workers.pool;
    }
#endif

    // Copy and premultiply together. Queued uploads retain immutable destinations;
    // workers finish before returning and write disjoint rows without QImage mutation.
    QImage convertedPixels(const QImage& source, QImage& retained) {
#ifndef __aarch64__
      retained = {};
      return source.convertToFormat(QImage::Format_RGBA8888_Premultiplied);
#else
      if (std::endian::native != std::endian::little || source.format() != QImage::Format_RGBA8888) {
        retained = {};
        return source.convertToFormat(QImage::Format_RGBA8888_Premultiplied);
      }

      if (retained.size() != source.size() || !retained.isDetached()) {
        retained = QImage{source.size(), QImage::Format_RGBA8888_Premultiplied};
      }

      if (retained.isNull()) {
        return {};
      }

      const auto height = source.height();
      const RowBlock whole{
          .input = imageBytes(source),
          .output = imageBytes(retained),
          .input_stride = static_cast<std::size_t>(source.bytesPerLine()),
          .output_stride = static_cast<std::size_t>(retained.bytesPerLine()),
          .rows = static_cast<std::size_t>(height),
          .width = source.width(),
      };

      const auto block_of = [&whole](int begin, int end) {
        return RowBlock::of(whole, begin, end);
      };

      constexpr qsizetype parallel_bytes = qsizetype{1024} * 1024;
      if (source.sizeInBytes() >= parallel_bytes && height > 1) {
        auto& workers = conversionWorkers();
        constexpr int parallel_parts = 3;
        if (workers.maxThreadCount() > 1 && height >= parallel_parts) {
          const auto first = height / parallel_parts;
          const auto second = first + first;
          [[tbc::unsafe("a scope guard, made right after the task starts, waits for it before this scope ends, so the rows of source and retained its block views outlive it")]] auto first_future = QtConcurrent::run(&workers, [block = block_of(first, second)] mutable noexcept {
            block.convert();
          });

          const auto finish_first = qScopeGuard([&] {
            first_future.waitForFinished();
          });

          [[tbc::unsafe("a scope guard, made right after the task starts, waits for it before this scope ends, so the rows of source and retained its block views outlive it")]] auto second_future = QtConcurrent::run(&workers, [block = block_of(second, height)] mutable noexcept {
            block.convert();
          });

          const auto finish_second = qScopeGuard([&] {
            second_future.waitForFinished();
          });

          block_of(0, first).convert();
        } else {
          const auto middle = height / 2;
          [[tbc::unsafe("a scope guard, made right after the task starts, waits for it before this scope ends, so the rows of source and retained its block views outlive it")]] auto future = QtConcurrent::run(&workers, [block = block_of(middle, height)] mutable noexcept {
            block.convert();
          });

          const auto finish = qScopeGuard([&] {
            future.waitForFinished();
          });

          block_of(0, middle).convert();
        }
      } else {
        block_of(0, height).convert();
      }

      return retained;
#endif
    }

  }

  class UploadTexture final : public QSGTexture {
  public:
    UploadTexture(std::unique_ptr<QSGTexture> texture, QImage pixels, QImage retained)
        : texture_(std::move(texture)),
          pixels_(std::move(pixels)),
          retained_(std::move(retained)) {}

    [[nodiscard]] qint64 comparisonKey() const override {
      return texture_->comparisonKey();
    }

    [[nodiscard]] QRhiTexture* rhiTexture() const override {
      return texture_->rhiTexture();
    }

    [[nodiscard]] QSize textureSize() const override {
      return texture_->textureSize();
    }

    [[nodiscard]] bool hasAlphaChannel() const override {
      return true;
    }

    [[nodiscard]] bool hasMipmaps() const override {
      return false;
    }

    void commitTextureOperations(QRhi* rhi, QRhiResourceUpdateBatch* updates) override;

    [[nodiscard]] bool replace(const QImage& source) {
      pixels_ = {};
      pixels_ = convertedPixels(source, retained_);
      return !pixels_.isNull();
    }

  private:
    std::unique_ptr<QSGTexture> texture_;
    QImage pixels_;
    QImage retained_;
  };

  class ImageDrawNode final : public QSGOpacityNode {
  public:
    ImageDrawNode(QQuickWindow& window, ImageResource& resource, GraphicsScene& scene, application::terminal::graphics::ImageTextureHandle handle, const application::terminal::graphics::ImageGeometry& geometry)
        : resource_(&resource),
          scene_(scene),
          handle_(handle),
          next_(tbc::raw(resource.first_node_)) {
      setOpacity(0);
      auto node = createSceneImage(window);

      node->setTexture(resource.texture_.get());
      node->setOwnsTexture(false);
      node->setFiltering(QSGTexture::Linear);
      const auto& source = geometry.source;
      const auto& destination = geometry.destination;

      node->setSourceRect({static_cast<qreal>(source.x), static_cast<qreal>(source.y), static_cast<qreal>(source.width), static_cast<qreal>(source.height)});
      node->setRect({static_cast<qreal>(destination.x), static_cast<qreal>(destination.y), static_cast<qreal>(destination.width), static_cast<qreal>(destination.height)});
      adoptSceneNode(*this, std::move(node));

      // The resource's draw nodes form an intrusive list of raw links that each node leaves when
      // it is destroyed, or that the resource clears when it goes first.
      if (next_ != nullptr) {
        next_->previous_ = tbc::raw(this);
      }

      resource.first_node_ = tbc::raw(this);
    }

    ~ImageDrawNode() override;

    ImageDrawNode(const ImageDrawNode&) = delete;
    ImageDrawNode& operator=(const ImageDrawNode&) = delete;
    ImageDrawNode(ImageDrawNode&&) = delete;
    ImageDrawNode& operator=(ImageDrawNode&&) = delete;

    void invalidate() noexcept {
      scene_.invalidate();
    }

    [[nodiscard]] application::terminal::graphics::ImageTextureHandle admit(application::terminal::graphics::ImageDrawBudget& budget) noexcept {
      const auto admitted = budget.take();

      setOpacity(admitted ? 1 : 0);

      return admitted ? handle_ : 0;
    }

  private:
    friend class ImageResource;
    ImageResource* resource_;
    GraphicsScene& scene_;
    application::terminal::graphics::ImageTextureHandle handle_;
    ImageDrawNode* previous_ = nullptr;
    ImageDrawNode* next_;
  };

  // Out of line, so that this unit alone emits the class's vtable.
  void UploadTexture::commitTextureOperations([[maybe_unused]] QRhi* rhi, QRhiResourceUpdateBatch* updates) {
    if (updates != nullptr && !pixels_.isNull()) {
      updates->uploadTexture(rhiTexture(), pixels_);
      pixels_ = {};
    }
  }

  // Out of line, so that this unit alone emits the class's vtable.
  ImageDrawNode::~ImageDrawNode() {
    if (resource_ == nullptr) {
      return;
    }

    if (previous_ != nullptr) {
      previous_->next_ = tbc::raw(next_);
    } else {
      resource_->first_node_ = tbc::raw(next_);
    }

    if (next_ != nullptr) {
      next_->previous_ = tbc::raw(previous_);
    }
  }

  ImageResource::~ImageResource() {
    clear();
  }

  bool ImageResource::upload(QQuickWindow& window, const QImage& pixels) {
    detachNodes();
    if (window.rhi() == nullptr) {
      clear();
      texture_.reset(window.createTextureFromImage(pixels.copy()));
      usage_.allocations += texture_ != nullptr ? 1 : 0;
      return texture_ != nullptr;
    }

    if (upload_texture_ != nullptr && upload_texture_->textureSize() == pixels.size()) {
      if (!upload_texture_->replace(pixels)) {
        clear();
        return false;
      }

      ++usage_.rewrites;
      return true;
    }

    QImage retained;
    auto owned_pixels = convertedPixels(pixels, retained);
    if (owned_pixels.isNull()) {
      clear();
      return false;
    }

    clear();
    auto* const rhi = window.rhi();
    if (rhi == nullptr) {
      return false;
    }

    std::unique_ptr<QRhiTexture> native{rhi->newTexture(QRhiTexture::RGBA8, pixels.size())};
    if (!native || !native->create()) {
      return false;
    }

    std::unique_ptr<QSGTexture> wrapped{window.createTextureFromRhiTexture(native.get(), QQuickWindow::TextureHasAlphaChannel)};
    if (!wrapped) {
      return false;
    }

    std::ignore = native.release();
    auto uploaded = std::make_unique<UploadTexture>(std::move(wrapped), std::move(owned_pixels), std::move(retained));

    texture_ = std::move(uploaded);
    upload_texture_ = tbc::raw(dynamic_cast<UploadTexture*>(texture_.get()));
    ++usage_.allocations;
    return true;
  }

  void ImageResource::append(QQuickWindow& window, QSGNode& parent, GraphicsScene& scene, application::terminal::graphics::ImageTextureHandle handle, const application::terminal::graphics::ImageGeometry& geometry) {
    adoptSceneNode(parent, std::make_unique<ImageDrawNode>(window, *this, scene, handle, geometry));
  }

  application::terminal::graphics::ImageTextureHandle ImageResource::admit(QSGNode& node, application::terminal::graphics::ImageDrawBudget& budget) noexcept {
    auto* draw = dynamic_cast<ImageDrawNode*>(&node);

    return draw != nullptr ? draw->admit(budget) : 0;
  }

  void ImageResource::detachNodes() noexcept {
    while (first_node_ != nullptr) {
      std::unique_ptr<ImageDrawNode> node{std::exchange(first_node_, first_node_->next_)};

      if (first_node_ != nullptr) {
        first_node_->previous_ = nullptr;
      }

      node->resource_ = nullptr;
      node->invalidate();
      if (auto* const parent_node = node->parent(); parent_node != nullptr) {
        parent_node->removeChildNode(node.get());
      }
    }
  }

  void ImageResource::clear() noexcept {
    detachNodes();
    usage_.releases += texture_ != nullptr ? 1 : 0;
    upload_texture_ = nullptr;
    texture_.reset();
  }

  bool ImageResource::empty() const noexcept {
    return texture_ == nullptr;
  }

  ImageResourceUsage ImageResource::usage() const noexcept {
    return usage_;
  }

}
