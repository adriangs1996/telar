export module telar.gui.ui.kit.cell_scene:terminal_scene;

import std;
import telar.gui.qt;
import telar.tbc;
import :graphics_scene;
import telar.gui.ui.kit.fonts;
import telar.gui.ui.kit.scene;
import telar.gui.foundation.core;
import telar.gui.application;
import telar.gui.foundation.terminal;
import telar.base.ds;
import telar.wire.vocabulary;

export namespace telar::gui::qt {

  // A search match drawn: on drawn row `row`, `length` cells from `column`; `current` is the one
  // the copy-mode cursor is on.
  struct MatchMark {
    std::size_t row = 0;
    std::uint16_t column = 0;
    std::uint16_t length = 0;
    bool current = false;

    bool operator==(const MatchMark&) const = default;
  };

  struct TerminalPresentation {
    const Screen<Memory>& screen;
    const application::terminal::graphics::GraphicsStore<Memory>& graphics;
    const Configuration& configuration;
    const TerminalFont& font;
    const QString& preedit;
    std::shared_ptr<const FontCollection> fonts;
    FontGrid grid;
    CellSelection selection;
    // Whether `selection` counts the drawn rows rather than the screen's: a view that draws its
    // own rows selects the rows it shows, wherever they come from.
    bool selection_drawn = false;
    QRectF bounds;
    qreal scale = 1;
    std::uint64_t appearance = 0;
    ds::Option<float> box_stroke = ds::none;
    bool pane_focused = false;
    bool keyboard = false;
    bool cursor_on = true;
    ds::Option<Cursor> cursor_override = ds::none;
    const application::terminal::links::LinkMatch* hovered_link = nullptr;
    QQuickItem* owner = nullptr;
    bool background_provided = false;
    // Rows painted empty, one flag per row: the shell's own prompt while telar's editor stands
    // in for it, and the prompts of the commands it ran, which their separators stand in for.
    std::span<const std::uint8_t> hidden_rows;
    // A drawn row painted only up to a column: the row the shell's own prompt ends on while
    // telar's editor follows it there, past which the editor and the shell's right prompt sit.
    ds::Option<CellPosition> cut = ds::none;
    // How far each row has come into view, 0 to 1, while a command's first lines of output
    // enter one after another; empty when every row is in place.
    std::span<const float> revealed_rows;
    // The rows drawn, top first, when they are not the screen's: a view scrolled by pixels draws
    // a row past the screen's last, and a folded view rows from wherever its folds leave them.
    // Empty: the screen's rows, one for one. The hidden and revealed rows count these rows.
    std::span<const TerminalRow> rows;
    // How far the rows are drawn above their places, in logical pixels: the part of the top row
    // the view scrolled past.
    qreal shift = 0;
    // Where images go: the view's top shown row, the active screen's first row, the folds, and a
    // revision that changes with any of them or with the rows drawn. Without folds and with the
    // screen's own top, as the screen shows its rows.
    std::uint64_t top_row = 0;
    std::uint64_t live_top = 0;
    const application::FoldMap<>* folds = nullptr;
    std::uint64_t view_revision = 0;
    // While a fold opens or closes, how far below its place each drawn row is; empty otherwise.
    std::span<const float> row_offsets;
    // The scrollback search's matches on the drawn rows.
    std::span<const MatchMark> matches;
    // The drawn rows as a screen of their own, which a hovered link's cells are counted on while
    // the view draws its own rows.
    const Screen<Memory>* link_screen = nullptr;

    [[tbc::hot_path]] [[nodiscard]] inline std::size_t rowCount() const noexcept {
      return rows.empty() ? screen.rows() : rows.size();
    }

    [[tbc::hot_path]] [[nodiscard]] inline std::span<const CellValue> row(std::size_t index) const noexcept {
      if (rows.empty()) {
        return screen.row(index);
      }

      return index < rows.size() ? rows[index].cells : std::span<const CellValue>{};
    }

    [[tbc::hot_path]] [[nodiscard]] inline std::uint64_t rowRevision(std::size_t index) const noexcept {
      if (rows.empty()) {
        return screen.rowRevision(index);
      }

      return index < rows.size() ? rows[index].revision : 0;
    }

    [[tbc::hot_path]] [[nodiscard]] inline std::uint64_t rowSource(std::size_t index) const noexcept {
      if (rows.empty()) {
        return index;
      }

      return index < rows.size() ? rows[index].source : 0;
    }

    // The screen row drawn at `index`, if it is one of the screen's.
    [[tbc::hot_path]] [[nodiscard]] inline ds::Option<std::size_t> screenRow(std::size_t index) const noexcept {
      if (rows.empty()) {
        return index;
      }

      if (index >= rows.size() || rows[index].screen_row < 0) {
        return ds::none;
      }

      return static_cast<std::size_t>(rows[index].screen_row);
    }

    // Where the screen's row `screen_row` is drawn, if it is.
    [[tbc::hot_path]] [[nodiscard]] inline ds::Option<std::size_t> drawnRow(std::size_t screen_row) const noexcept {
      if (rows.empty()) {
        return screen_row;
      }

      for (std::size_t index = 0; index < rows.size(); ++index) {
        if (std::cmp_equal(rows[index].screen_row, screen_row)) {
          return index;
        }
      }

      return ds::none;
    }

    // The row `selection` counts drawn row `index` as, if it counts it.
    [[tbc::hot_path]] [[nodiscard]] inline ds::Option<std::size_t> selectionRow(std::size_t index) const noexcept {
      if (!selection_drawn) {
        return screenRow(index);
      }

      return index < rowCount() ? ds::Option<std::size_t>{index} : ds::none;
    }

    // Whether the cell at `cell.x` of drawn row `cell.y` is selected.
    [[tbc::hot_path]] [[nodiscard]] inline bool selected(CellPosition cell) const noexcept {
      const auto row = selectionRow(cell.y);

      return row && selection.contains((*row * screen.columns()) + cell.x);
    }

    [[tbc::hot_path]] [[nodiscard]] inline bool hidden(std::size_t row) const noexcept {
      return row < hidden_rows.size() && hidden_rows[row] != 0;
    }

    // The columns of drawn row `row` painted, at most `columns`.
    [[tbc::hot_path]] [[nodiscard]] inline std::size_t paintedColumns(std::size_t row, std::size_t columns) const noexcept {
      return cut && cut->y == row ? std::min<std::size_t>(cut->x, columns) : columns;
    }

    [[tbc::hot_path]] [[nodiscard]] inline float revealed(std::size_t row) const noexcept {
      return row < revealed_rows.size() ? revealed_rows[row] : 1.0F;
    }

    // How far below its place drawn row `row` is while a fold opens or closes, in logical pixels.
    [[tbc::hot_path]] [[nodiscard]] inline float offset(std::size_t row) const noexcept {
      return row < row_offsets.size() ? row_offsets[row] : 0.0F;
    }
  };

  class TerminalScene final : public QSGTransformNode {
  public:
    explicit TerminalScene(QQuickWindow& window);
    ~TerminalScene() override;
    TerminalScene(const TerminalScene&) = delete;
    TerminalScene& operator=(const TerminalScene&) = delete;
    TerminalScene(TerminalScene&&) = delete;
    TerminalScene& operator=(TerminalScene&&) = delete;

    void synchronize(QQuickWindow& window, const TerminalPresentation& frame);
    // The result reuses the previous node or is a new one the caller adopts.
    static tbc::val_a<QSGNode*> synchronizeNode(tbc::val_a<QSGNode*> previous, QQuickWindow& window, const TerminalPresentation& frame);

  private:
    struct Row {
      std::reference_wrapper<QSGTransformNode> text;
      std::reference_wrapper<QSGTransformNode> background;
      std::reference_wrapper<QSGOpacityNode> text_opacity;
      std::reference_wrapper<QSGOpacityNode> background_opacity;
      float revealed = 1.0F;
      float offset = 0;
      QSGNode* text_content = nullptr;
      std::uint64_t revision = 0;
      std::uint64_t appearance = 0;
      CellSelection selection{};
      ds::Option<std::size_t> cursor = ds::none;
      std::uint64_t source = 0;
      std::size_t painted = 0;
      bool hidden = false;
    };

    void synchronizeGrid(CellRectangle visible);
    void paintRow(const TerminalPresentation& frame, std::size_t row_index);
    void paintCursor(const TerminalPresentation& frame);
    void paintPreedit(const TerminalPresentation& frame);
    void paintHoveredLink(const TerminalPresentation& frame);
    void paintMatches(const TerminalPresentation& frame);

    QQuickWindow& window_;
    // The layers are this node's children, and the images draw into them.
    tbc::mut_self<QSGSimpleRectNode> background_;
    tbc::mut_self<QSGTransformNode> below_background_;
    tbc::mut_self<QSGTransformNode> cell_backgrounds_;
    // Search matches, lit over the cells' backgrounds and under their text.
    tbc::mut_self<QSGTransformNode> matches_;
    tbc::mut_self<QSGTransformNode> below_text_;
    tbc::mut_self<QSGTransformNode> rows_;
    tbc::mut_self<QSGTransformNode> above_text_;
    tbc::mut_self<QSGTransformNode> overlay_;
    tbc::val_self<GraphicsScene> images_;
    CellGlyphs glyphs_;
    TextScene text_;
    TextScene overlay_text_;
    QList<Row> row_nodes_;
    QRectF bounds_;
    std::uint16_t columns_ = 0;
    std::uint64_t appearance_ = 0;
    qreal scale_ = 0;
    // The layers' offset as last set: the rows' shift.
    qreal shift_ = 0;
    // What the node keeps between frames lives in memory of its own.
    SystemAllocator memory_;
    MemoryAdapter<SystemAllocator> adapter_{memory_};
    // The cells of each row drawn, for the images their placeholders show.
    // The matches as last lit, with the row offsets they were lit at.
    ds::Vec<MatchMark, Memory> lit_matches_{adapter_};
    ds::Vec<float, Memory> lit_offsets_{adapter_};
    QRectF lit_bounds_;
  };
}
