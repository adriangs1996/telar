module telar.gui.ui.kit.scene;

import std;
import telar.gui.qt;
import telar.gui.foundation.core;
import telar.base.ds;

namespace telar::gui::qt {
  using Qt::StringLiterals::operator""_s;

  namespace {

    struct ShapeUniforms {
      static constexpr std::size_t matrix_side = 4;
      ds::Array<float, matrix_side * matrix_side> matrix{};
      float opacity = 1;
      float replace_background = 0;
    };

    class ShapeShader final : public QSGMaterialShader {
    public:
      ShapeShader(bool physical_coordinates, bool replace_background)
          : physical_coordinates_(physical_coordinates),
            replace_background_(replace_background) {
        setShaderFileName(VertexStage, u":/telar/shaders/rounded_rectangle.vert.qsb"_s);
        setShaderFileName(FragmentStage, u":/telar/shaders/rounded_rectangle.frag.qsb"_s);
        setFlag(UpdatesGraphicsPipelineState);
      }

      bool updateUniformData(RenderState& state, [[maybe_unused]] QSGMaterial* material, QSGMaterial* last) override {
        auto& buffer = *state.uniformData();
        if (buffer.size() < static_cast<qsizetype>(sizeof(ShapeUniforms))) {
          telar::qt::fatal("Rounded rectangle uniform buffer is too small");
        }

        bool changed = false;

        if (last == nullptr) {
          const float replace = replace_background_ ? 1 : 0;

          writeUniform<__builtin_offsetof(ShapeUniforms, replace_background)>(buffer, std::as_bytes(std::span<const float, 1>{&replace, 1}));
          changed = true;
        }

        if (state.isMatrixDirty() || last == nullptr) {
          auto matrix = physicalPixelMatrix(state);

          if (physical_coordinates_) {
            const auto inverse_density = 1 / state.devicePixelRatio();

            matrix.scale(inverse_density, inverse_density);
          }

          writeUniform<__builtin_offsetof(ShapeUniforms, matrix)>(buffer, std::as_bytes(matrixValues(matrix)));
          changed = true;
        }

        if (state.isOpacityDirty() || last == nullptr) {
          const auto opacity = state.opacity();

          writeUniform<__builtin_offsetof(ShapeUniforms, opacity)>(buffer, std::as_bytes(std::span<const float, 1>{&opacity, 1}));
          changed = true;
        }

        return changed;
      }

      bool updateGraphicsPipelineState([[maybe_unused]] RenderState& state, GraphicsPipelineState* pipeline, [[maybe_unused]] QSGMaterial* material, [[maybe_unused]] QSGMaterial* last) override {
        if (pipeline == nullptr) {
          return false;
        }

        pipeline->blendEnable = true;
        pipeline->srcColor = replace_background_ ? GraphicsPipelineState::One : GraphicsPipelineState::SrcAlpha;
        pipeline->dstColor = replace_background_ ? GraphicsPipelineState::Zero : GraphicsPipelineState::OneMinusSrcAlpha;
        pipeline->separateBlendFactors = true;
        pipeline->srcAlpha = GraphicsPipelineState::One;
        pipeline->dstAlpha = replace_background_ ? GraphicsPipelineState::Zero : GraphicsPipelineState::OneMinusSrcAlpha;

        return true;
      }

    private:
      bool physical_coordinates_;
      bool replace_background_;
    };

    class ShapeMaterial final : public QSGMaterial {
    public:
      explicit ShapeMaterial(bool physical_coordinates = false)
          : physical_coordinates_(physical_coordinates) {
        setFlag(Blending);
        setFlag(RequiresFullMatrix, physical_coordinates);
      }

      [[nodiscard]] QSGMaterialType* type() const override {
        struct [[tbc::shared]] Types {
          ds::Array<QSGMaterialType, 4> entries;
        };

        static Types types;

        return &types.entries.atMut(static_cast<std::size_t>(physical_coordinates_) + (2 * static_cast<std::size_t>(replace_background_)));
      }

      [[nodiscard]] QSGMaterialShader* createShader([[maybe_unused]] QSGRendererInterface::RenderMode render_mode) const override {
        return std::make_unique<ShapeShader>(physical_coordinates_, replace_background_).release();
      }

      int compare([[maybe_unused]] const QSGMaterial* other) const override {
        return 0;
      }

      bool setReplacement(bool replace) noexcept {
        return std::exchange(replace_background_, replace) != replace;
      }

    private:
      bool physical_coordinates_;
      bool replace_background_ = false;
    };

    struct ShapeVertex {
      Point position;
      Point local;
      Point size;
      Point outline;
      Color fill;
      Color border;
      Color backdrop;

      bool operator==(const ShapeVertex&) const = default;
    };

    constexpr std::size_t triangle_vertices = 6;
    constexpr ds::Array<Point, triangle_vertices> corners{{{.x = 0, .y = 0}, {.x = 1, .y = 0}, {.x = 1, .y = 1}, {.x = 0, .y = 0}, {.x = 1, .y = 1}, {.x = 0, .y = 1}}};

    ShapeVertex shapeVertexAt(RoundedRectanglePaint paint, Point local, qreal density) {
      const auto shape = paint.shape;

      return {.position = {.x = static_cast<float>(static_cast<qreal>(paint.origin.x + local.x) / density), .y = static_cast<float>(static_cast<qreal>(paint.origin.y + local.y) / density)}, .local = local, .size = shape.size, .outline = {.x = shape.style.radius, .y = shape.style.border_width}, .fill = shape.style.fill, .border = shape.style.border, .backdrop = shape.style.backdrop};
    }

    ShapeVertex shapeVertex(RoundedRectanglePaint paint, Point corner, qreal density) {
      return shapeVertexAt(paint, {.x = corner.x * paint.shape.size.x, .y = corner.y * paint.shape.size.y}, density);
    }

    ds::Array<Rect, 4> visibleBands(RoundedRectanglePaint paint, Rect covered) {
      const Rect full{.width = paint.shape.size.x, .height = paint.shape.size.y};
      const auto& style = paint.shape.style;

      if (covered.empty() && !style.replace_background && style.fill.a <= 0.0F && style.border_width > 0) {
        // Inside both the corners and the inner edge of the border, the shader is transparent.
        const auto inset = std::max(style.radius, style.border_width);

        covered = full.inset(inset, inset);
      } else {
        covered.x -= paint.origin.x;
        covered.y -= paint.origin.y;
      }

      // Keep a physical pixel around the cut so a fractional pane edge cannot reveal it.
      const auto cut = full.intersect(covered.inset(1, 1));
      if (cut.empty()) {
        const Rect none;

        return {full, none, none, none};
      }

      return {
          Rect{.width = full.width, .height = cut.y},
          Rect{.y = cut.y, .width = cut.x, .height = cut.height},
          Rect{.x = cut.right(), .y = cut.y, .width = full.width - cut.right(), .height = cut.height},
          Rect{.y = cut.bottom(), .width = full.width, .height = full.height - cut.bottom()},
      };
    }

    const QSGGeometry::AttributeSet& shapeAttributes() {
      static const ds::Array attributes{
          QSGGeometry::Attribute::create(0, 2, QSGGeometry::FloatType, true),
          QSGGeometry::Attribute::create(1, 2, QSGGeometry::FloatType),
          QSGGeometry::Attribute::create(2, 2, QSGGeometry::FloatType),
          QSGGeometry::Attribute::create(3, 2, QSGGeometry::FloatType),
          QSGGeometry::Attribute::create(4, 4, QSGGeometry::FloatType),
          QSGGeometry::Attribute::create(5, 4, QSGGeometry::FloatType),
          QSGGeometry::Attribute::create(6, 4, QSGGeometry::FloatType),
      };

      static const QSGGeometry::AttributeSet layout{.count = static_cast<int>(attributes.size()), .stride = sizeof(ShapeVertex), .attributes = attributes.data()};

      return layout;
    }

    class RoundedRectangleNode final : public QSGGeometryNode {
    public:
      RoundedRectangleNode()
          : geometry_(shapeAttributes(), triangle_vertices) {
        geometry_.setDrawingMode(QSGGeometry::DrawTriangles);
        geometry_.setVertexDataPattern(QSGGeometry::DynamicPattern);
        setGeometry(&geometry_);
        setMaterial(&material_);
      }

      void refresh(RoundedRectanglePaint paint, qreal density, Rect covered) {
        const auto shape = paint.shape;
        if (shape_ == shape && std::equal_to<>{}(density_, density) && origin_ == paint.origin && covered_ == covered) {
          return;
        }

        if (material_.setReplacement(shape.style.replace_background)) {
          markDirty(DirtyMaterial);
        }

        shape_ = shape;
        origin_ = paint.origin;
        density_ = density;
        covered_ = covered;
        const auto bands = visibleBands(paint, covered);
        const auto vertex_count = static_cast<int>(std::ranges::count_if(bands, [](Rect band) {
          return !band.empty();
        })) * static_cast<int>(triangle_vertices);

        if (geometry_.vertexCount() != vertex_count) {
          geometry_.allocate(vertex_count);
        }

        const auto vertices = geometryVertices<ShapeVertex>(geometry_, static_cast<std::size_t>(vertex_count));
        std::size_t index = 0;

        for (const auto band : bands) {
          if (band.empty()) {
            continue;
          }

          for (const auto corner : corners) {
            const Point local{.x = band.x + (corner.x * band.width), .y = band.y + (corner.y * band.height)};

            vertices[index++] = shapeVertexAt(paint, local, density);
          }
        }

        geometry_.markVertexDataDirty();
        markDirty(DirtyGeometry);
      }

    private:
      QSGGeometry geometry_;
      ShapeMaterial material_;
      RoundedRectangle shape_;
      Point origin_;
      Rect covered_;
      qreal density_ = 0;
    };

    class RoundedRectangleBatchNode final : public QSGGeometryNode {
    public:
      RoundedRectangleBatchNode()
          : geometry_(shapeAttributes(), 0) {
        geometry_.setDrawingMode(QSGGeometry::DrawTriangles);
        geometry_.setVertexDataPattern(QSGGeometry::DynamicPattern);
        setGeometry(&geometry_);
        setMaterial(&material_);
      }

      void refresh(std::span<const RoundedRectanglePaint> paints) {
        const bool replace = !paints.empty() && paints.front().shape.style.replace_background;
        if (material_.setReplacement(replace)) {
          markDirty(DirtyMaterial);
        }

        const auto vertex_count = static_cast<int>(paints.size() * triangle_vertices);
        const auto resized = geometry_.vertexCount() != vertex_count;
        if (resized) {
          geometry_.allocate(vertex_count);
        }

        bool changed = resized;
        const auto vertices = geometryVertices<ShapeVertex>(geometry_, static_cast<std::size_t>(vertex_count));

        for (std::size_t index = 0; index < paints.size(); ++index) {
          if (paints[index].shape.style.replace_background != replace) {
            throw std::invalid_argument{"Mixed background composition in a rounded rectangle batch"};
          }

          for (std::size_t corner = 0; corner < corners.size(); ++corner) {
            const auto offset = (index * triangle_vertices) + corner;
            const auto vertex = shapeVertex(paints[index], corners[corner], 1);
            if (resized || vertices[offset] != vertex) {
              vertices[offset] = vertex;
              changed = true;
            }
          }
        }

        if (changed) {
          geometry_.markVertexDataDirty();
          markDirty(DirtyGeometry);
        }
      }

    private:
      QSGGeometry geometry_;
      ShapeMaterial material_{true};
    };

    // The result is the first of the root's children left unpainted.
    tbc::val_a<QSGNode*> paintSoftwareBatch(QQuickWindow& window, tbc::mut_a<QSGNode> root, std::span<const RoundedRectanglePaint> paints, qreal density) {
      auto* next = root.firstChild();

      for (const auto& paint : paints) {
        auto* current = next;

        next = current == nullptr ? nullptr : current->nextSibling();
        auto* painted = paintSoftwareRoundedRectangleAt(window, current, paint, density);
        if (painted == current) {
          continue;
        }

        if (next == nullptr) {
          root.appendChildNode(painted);
        } else {
          root.insertChildNodeBefore(painted, next);
        }
      }

      return next;
    }
  }

  QSGNode* paintRoundedRectangleAt(QQuickWindow& window, QSGNode* previous, RoundedRectanglePaint paint, qreal density, Rect covered) {
    if (softwareRendered(window)) {
      return paintSoftwareRoundedRectangleAt(window, previous, paint, density);
    }

    auto owner = std::unique_ptr<QSGNode>{previous};
    auto* node = dynamic_cast<RoundedRectangleNode*>(previous);
    if (node == nullptr) {
      auto replacement = std::make_unique<RoundedRectangleNode>();

      owner.reset();
      replacement->refresh(paint, density, covered);

      return replacement.release();
    }

    node->refresh(paint, density, covered);

    return owner.release();
  }

  void paintRoundedRectangles(QQuickWindow& window, QSGNode& root, std::span<const RoundedRectanglePaint> paints, qreal density) {
    auto* next = root.firstChild();

    if (softwareRendered(window)) {
      next = paintSoftwareBatch(window, root, paints, density);
    } else {
      auto* batch = dynamic_cast<RoundedRectangleBatchNode*>(next);
      if (batch == nullptr) {
        batch = std::make_unique<RoundedRectangleBatchNode>().release();
        root.prependChildNode(batch);
      } else if (next != nullptr) {
        next = next->nextSibling();
      }

      if (batch != nullptr) {
        batch->refresh(paints);
      }
    }

    while (next != nullptr) {
      // Qt's scene graph holds its nodes by address, as a C library does: removing one hands it to `owner`.
      auto* retired = tbc::raw(next);

      next = next->nextSibling();
      root.removeChildNode(retired);
      const std::unique_ptr<QSGNode> owner{retired};
    }
  }

}
