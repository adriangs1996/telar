export module telar.gui.ui.kit.scene:qt_buffers;

import std;
import telar.gui.qt;

// Spans over the buffers Qt hands out as raw pointers: the one place the two meet.
export namespace telar::gui::qt {

  inline constexpr std::size_t matrix_values = 16;

  [[tbc::hot_path]] inline std::span<const float, matrix_values> matrixValues(const QMatrix4x4& matrix) noexcept {
#pragma clang unsafe_buffer_usage begin
    return std::span<const float, matrix_values>{matrix.constData(), matrix_values};
#pragma clang unsafe_buffer_usage end
  }

  // The first `count` vertices of a geometry whose vertices are `Vertex`. None for a geometry
  // of other vertices or of fewer, rather than bytes past its own.
  template <typename Vertex>
  [[tbc::generic]] std::span<Vertex> geometryVertices(QSGGeometry& geometry, std::size_t count) noexcept {
    static_assert(alignof(Vertex) <= alignof(float), "Qt aligns a geometry's vertices for floats");

    if (std::cmp_not_equal(geometry.sizeOfVertex(), sizeof(Vertex)) || std::cmp_greater(count, geometry.vertexCount())) {
      return {};
    }

    [[tbc::unsafe("the geometry holds count or more vertices of sizeof(Vertex) bytes, checked above, in storage Qt aligns for floats")]] {
#pragma clang unsafe_buffer_usage begin
      return {static_cast<Vertex*>(geometry.vertexData()), count};
#pragma clang unsafe_buffer_usage end
    }
  }

  [[tbc::hot_path]] inline std::span<uchar> imageBytes(QImage& image) {
#pragma clang unsafe_buffer_usage begin
    return {image.bits(), static_cast<std::size_t>(image.sizeInBytes())};
#pragma clang unsafe_buffer_usage end
  }

  // The pixels of an image that stays shared: constBits() never detaches it, as bits() would.
  [[tbc::hot_path]] inline std::span<const uchar> imageBytes(const QImage& image) noexcept {
#pragma clang unsafe_buffer_usage begin
    return {image.constBits(), static_cast<std::size_t>(image.sizeInBytes())};
#pragma clang unsafe_buffer_usage end
  }

  [[tbc::hot_path]] inline std::span<uchar> imageLine(QImage& image, int row) {
#pragma clang unsafe_buffer_usage begin
    return {image.scanLine(row), static_cast<std::size_t>(image.bytesPerLine())};
#pragma clang unsafe_buffer_usage end
  }

  // Copies bytes to a fixed place of a shader's uniform buffer, which the caller checked is large enough.
  template <std::size_t Offset, std::size_t Size>
  [[tbc::generic]] void writeUniform(QByteArray& buffer, std::span<const std::byte, Size> bytes) noexcept {
    std::ranges::copy(bytes, std::as_writable_bytes(std::span<char>{buffer}.subspan<Offset, Size>()).begin());
  }

}
