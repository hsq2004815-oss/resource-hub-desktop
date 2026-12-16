/// Grid layout for the resource collection.
///
/// Same data and actions as [ResourceTable], just a different presentation:
/// the workspace offers a list/grid switch and both views must behave
/// identically (click selects, double-click opens, right-click shows the same
/// context menu, dragging a handle reorders).
///
/// Flutter has no `ReorderableGridView`, so the grid implements its own drag:
/// the hover grip starts a [Draggable], the state below tracks the insertion
/// slot from the pointer position over the cards, and a 2px primary line marks
/// the slot. The result is reported through [ResourceMoveCallback] exactly like
/// the table's `ReorderableListView`.
library;

import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../data/backend_models.dart';
import '../design/app_theme.dart';
import '../design/app_tokens.dart';
import '../l10n/app_strings_ext.dart';
import '../l10n/strings_scope.dart';
import '../models/resource_item.dart';
import '../util/formatters.dart';
import 'app_card.dart';
import 'reorder_grip.dart';
import 'resource_table.dart';
import 'site_icon.dart';

/// Presentation chosen by the workspace view toggle.
enum ResourceLayout { list, grid }

class ResourceGrid extends StatefulWidget {
  const ResourceGrid({
    super.key,
    required this.items,
    required this.mode,
    required this.selectedId,
    required this.onSelected,
    required this.actions,
    required this.reorderEnabled,
    required this.onMoveItem,
    this.onPreview,
    this.emptyState,
    this.loadChildren,
  });

  final List<ResourceItem> items;
  final ViewMode mode;
  final String? selectedId;
  final ValueChanged<ResourceItem> onSelected;
  final ResourceTableActions actions;

  /// False while a search is active (or a reorder is already being saved).
  final bool reorderEnabled;
  final ResourceMoveCallback onMoveItem;

  /// A completed click (not a drag): opens the details panel.
  final ValueChanged<ResourceItem>? onPreview;
  final Widget? emptyState;

  /// Phase 36: lists a folder's first entries for the card preview. Null (or
  /// a failed / missing path) simply leaves the preview row out.
  final Future<FsListing> Function(String path)? loadChildren;

  @override
  State<ResourceGrid> createState() => _ResourceGridState();
}

class _ResourceGridState extends State<ResourceGrid> {
  final ScrollController _scroll = ScrollController();
  final Map<String, GlobalKey> _cardKeys = <String, GlobalKey>{};
  final GlobalKey _gridKey = GlobalKey(debugLabel: 'resource-grid');

  /// Local copy in on-screen order. Reordering mutates this on every drag
  /// update so the cards below animate to their new slots while the pointer
  /// still moves (the list view gets the same feel from ReorderableListView).
  List<ResourceItem> _displayItems = <ResourceItem>[];

  /// Phase 36: folder previews, keyed by path. Loaded once per path and kept
  /// for the lifetime of this view so scrolling / rebuilding stays cheap.
  final Map<String, FsListing> _previews = <String, FsListing>{};
  final Set<String> _previewPending = <String>{};
  final Set<String> _previewFailed = <String>{};

  String? _draggingId;
  Offset? _lastPointer;
  Timer? _autoScroll;
  double _autoScrollStep = 0;
  RenderBox? _viewportBox;
  int _columns = 1;
  double _cardWidth = 0;

  static const double _edgeZone = 44;
  static const double _maxCardExtent = 360;
  static const double _rowHeight = 132;
  static const double _cardSpacing = AppSpacing.sm;
  static const Duration _shiftDuration = Duration(milliseconds: 180);

  @override
  void initState() {
    super.initState();
    _displayItems = List<ResourceItem>.of(widget.items);
  }

  @override
  void didUpdateWidget(ResourceGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_draggingId == null) {
      _displayItems = List<ResourceItem>.of(widget.items);
    }
  }

  @override
  void dispose() {
    _autoScroll?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  GlobalKey _keyFor(ResourceItem item) =>
      _cardKeys.putIfAbsent(item.id, GlobalKey.new);

  // -- drag lifecycle ------------------------------------------------------
  void _handleDragStarted(ResourceItem item) {
    setState(() {
      _draggingId = item.id;
      _lastPointer = null;
    });
  }

  void _handleDragUpdate(Offset globalPosition) {
    _lastPointer = globalPosition;
    _updateDropPosition(globalPosition);
    _updateAutoScroll(globalPosition);
  }

  void _handleDragEnd() {
    _stopAutoScroll();
    final String? draggedId = _draggingId;
    final int finalIndex = draggedId == null
        ? -1
        : _displayItems.indexWhere((ResourceItem item) => item.id == draggedId);
    final int originalIndex = draggedId == null
        ? -1
        : widget.items.indexWhere((ResourceItem item) => item.id == draggedId);
    setState(() {
      _draggingId = null;
      _lastPointer = null;
    });
    if (finalIndex < 0 || originalIndex < 0 || finalIndex == originalIndex) {
      // Keep the local copy in sync even when nothing moved.
      _displayItems = List<ResourceItem>.of(widget.items);
      return;
    }
    // `onMoveItem` wants the index *after* the dragged item was removed, which
    // is exactly its final position in the locally reordered list.
    widget.onMoveItem(_displayItems[finalIndex], finalIndex);
  }

  /// Moves the dragged card in the local list to the slot under the pointer.
  ///
  /// The grid geometry is computed from the pointer position instead of hit
  /// testing every card: that stays correct while cards animate and while the
  /// list scrolls under the pointer.
  void _updateDropPosition(Offset global) {
    final String? draggedId = _draggingId;
    final RenderBox? grid = _gridKey.currentContext?.findRenderObject() as RenderBox?;
    if (draggedId == null || grid == null || !grid.hasSize) {
      return;
    }
    final int from = _displayItems.indexWhere((ResourceItem item) => item.id == draggedId);
    final int count = _displayItems.length;
    if (from < 0 || count == 0) {
      return;
    }
    final Offset local = grid.globalToLocal(global);
    final double cellWidth = _cardWidth + _cardSpacing;
    final double cellHeight = _rowHeight + _cardSpacing;
    final int rows = math.max(1, (count / _columns).ceil());
    final int col = (local.dx / cellWidth).floor().clamp(0, _columns - 1);
    final int row = (local.dy / cellHeight).floor().clamp(0, rows - 1);
    int slot = row * _columns + col;
    if (local.dx - col * cellWidth > _cardWidth / 2) {
      slot += 1;
    }
    slot = slot.clamp(0, count);
    int to = slot > from ? slot - 1 : slot;
    to = to.clamp(0, count - 1);
    if (to == from) {
      return;
    }
    setState(() {
      final ResourceItem moved = _displayItems.removeAt(from);
      _displayItems.insert(to, moved);
    });
  }

  void _updateAutoScroll(Offset global) {
    final RenderBox? viewport = _viewportBox;
    if (viewport == null) {
      return;
    }
    final Rect rect = viewport.localToGlobal(Offset.zero) & viewport.size;
    final double dy = global.dy - rect.top;
    double delta = 0;
    if (dy < _edgeZone) {
      delta = -18 * (1 - dy / _edgeZone);
    } else if (dy > rect.height - _edgeZone) {
      delta = 18 * (1 - (rect.height - dy) / _edgeZone);
    }
    if (delta.abs() < 0.5) {
      _stopAutoScroll();
      return;
    }
    _autoScrollStep = delta;
    _autoScroll ??= Timer.periodic(
      const Duration(milliseconds: 16),
      (_) => _autoScrollTick(),
    );
  }

  void _autoScrollTick() {
    if (!_scroll.hasClients) {
      _stopAutoScroll();
      return;
    }
    final ScrollPosition position = _scroll.position;
    final double next = (position.pixels + _autoScrollStep).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (next == position.pixels) {
      _stopAutoScroll();
      return;
    }
    position.jumpTo(next);
    final Offset? pointer = _lastPointer;
    if (pointer != null) {
      _updateDropPosition(pointer);
    }
  }

  void _stopAutoScroll() {
    _autoScroll?.cancel();
    _autoScroll = null;
    _autoScrollStep = 0;
  }

  /// Fetches a folder's first entries once; a failed read (missing path, no
  /// permission) is remembered so a rebuilt card does not retry forever.
  void _ensurePreview(ResourceItem item) {
    final Future<FsListing> Function(String path)? load = widget.loadChildren;
    if (load == null || item.kind != ResourceKind.folder) {
      return;
    }
    final String path = item.path;
    if (_previews.containsKey(path) ||
        _previewFailed.contains(path) ||
        !_previewPending.add(path)) {
      return;
    }
    unawaited(
      load(path).then((FsListing listing) {
        _previewPending.remove(path);
        if (!mounted) {
          return;
        }
        setState(() => _previews[path] = listing);
      }).catchError((Object _) {
        _previewPending.remove(path);
        _previewFailed.add(path);
      }),
    );
  }

  // -- build ---------------------------------------------------------------
  Widget _buildCard(ResourceItem item) {
    _ensurePreview(item);
    final bool dragged = item.id == _draggingId;
    final Widget card = _ResourceCard(
      key: _keyFor(item),
      item: item,
      mode: widget.mode,
      selected: item.id == widget.selectedId,
      actions: widget.actions,
      reorderEnabled: widget.reorderEnabled,
      onSelected: () => widget.onSelected(item),
      onPreview: widget.onPreview,
      preview: _previews[item.path],
      onDragStarted: () => _handleDragStarted(item),
      onDragUpdate: _handleDragUpdate,
      onDragEnd: _handleDragEnd,
    );
    if (!dragged) {
      return card;
    }
    // The drag session belongs to the Draggable inside this card, so the card
    // must stay mounted: keep it invisible above the drop-slot placeholder
    // instead of removing it from the tree.
    return IgnorePointer(
      child: Stack(
        children: <Widget>[
          const Positioned.fill(
            child: _DragPlaceholder(
              key: ValueKey<String>('grid-drop-placeholder'),
            ),
          ),
          Positioned.fill(child: Opacity(opacity: 0, child: card)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.items.isEmpty) {
      return widget.emptyState ?? const SizedBox.shrink();
    }
    return Scrollbar(
      controller: _scroll,
      child: LayoutBuilder(
        builder: (BuildContext viewportContext, BoxConstraints constraints) {
          _viewportBox = viewportContext.findRenderObject() as RenderBox?;
          final double width = constraints.maxWidth;
          _columns = math.max(
            1,
            (width / (_maxCardExtent + _cardSpacing)).ceil(),
          );
          _cardWidth = (width + _cardSpacing) / _columns - _cardSpacing;
          final int rows = math.max(1, (_displayItems.length / _columns).ceil());
          final double height =
              rows * _rowHeight + (rows - 1) * _cardSpacing;
          return SingleChildScrollView(
            controller: _scroll,
            primary: false,
            child: SizedBox(
              key: _gridKey,
              width: width,
              height: height,
              child: Stack(
                clipBehavior: Clip.none,
                children: <Widget>[
                  for (int index = 0; index < _displayItems.length; index++)
                    AnimatedPositioned(
                      key: ValueKey<String>(
                        'grid-card-${_displayItems[index].id}',
                      ),
                      duration: _draggingId == null
                          ? Duration.zero
                          : _shiftDuration,
                      curve: Curves.easeOutCubic,
                      left:
                          (index % _columns) * (_cardWidth + _cardSpacing),
                      top:
                          (index ~/ _columns) * (_rowHeight + _cardSpacing),
                      width: _cardWidth,
                      height: _rowHeight,
                      child: _buildCard(_displayItems[index]),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _ResourceCard extends StatefulWidget {
  const _ResourceCard({
    super.key,
    required this.item,
    required this.mode,
    required this.selected,
    required this.actions,
    required this.reorderEnabled,
    required this.onSelected,
    this.onPreview,
    this.preview,
    required this.onDragStarted,
    required this.onDragUpdate,
    required this.onDragEnd,
  });

  final ResourceItem item;
  final ViewMode mode;
  final bool selected;
  final ResourceTableActions actions;
  final bool reorderEnabled;
  final VoidCallback onSelected;
  final ValueChanged<ResourceItem>? onPreview;

  /// Phase 36: the folder's first entries, once loaded.
  final FsListing? preview;
  final VoidCallback onDragStarted;
  final ValueChanged<Offset> onDragUpdate;
  final VoidCallback onDragEnd;

  @override
  State<_ResourceCard> createState() => _ResourceCardState();
}

class _ResourceCardState extends State<_ResourceCard> {
  bool _hovered = false;

  Future<void> _showContextMenu(
    BuildContext context,
    Offset globalPosition,
  ) {
    return showResourceContextMenu(
      context,
      item: widget.item,
      mode: widget.mode,
      actions: widget.actions,
      globalPosition: globalPosition,
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext layoutContext, BoxConstraints constraints) {
        return _buildCard(
          context,
          grip: _buildGrip(layoutContext, constraints),
        );
      },
    );
  }

  /// Drag source. The handle is the only grab area; the feedback is a full-size
  /// ghost of the card, anchored so it keeps the pointer's original offset.
  Widget _buildGrip(BuildContext layoutContext, BoxConstraints constraints) {
    final Widget grip = MouseRegion(
      cursor: SystemMouseCursors.grab,
      child: ReorderGrip(
        visible: _hovered,
        enabled: widget.reorderEnabled,
      ),
    );
    if (!widget.reorderEnabled) {
      return grip;
    }
    return Draggable<Object>(
      data: widget.item.id,
      dragAnchorStrategy: (
        Draggable<Object> draggable,
        BuildContext context,
        Offset position,
      ) {
        final RenderBox? box =
            layoutContext.findRenderObject() as RenderBox?;
        return box == null ? Offset.zero : box.globalToLocal(position);
      },
      feedback: MouseRegion(
        cursor: SystemMouseCursors.grabbing,
        child: SizedBox(
          width: constraints.maxWidth,
          height: constraints.maxHeight,
          child: _CardGhost(item: widget.item),
        ),
      ),
      onDragStarted: widget.onDragStarted,
      onDragUpdate: (DragUpdateDetails details) =>
          widget.onDragUpdate(details.globalPosition),
      onDragEnd: (DraggableDetails details) => widget.onDragEnd(),
      onDraggableCanceled: (Velocity velocity, Offset offset) {},
      child: grip,
    );
  }

  /// Phase 36: hover-only details — the hand-written note and how often / how
  /// recently this path was opened.
  String _hoverInfo(ResourceItem item, AppStrings t) {
    final List<String> lines = <String>[];
    final String note = item.note.trim();
    if (note.isNotEmpty) {
      lines.add(note);
    }
    if (item.openCount > 0) {
      final String opened = t.tx('card_opened_times', <Object?>[item.openCount]);
      final String when = _formatOpenedAt(item.lastOpenedAt, t);
      lines.add(when.isEmpty ? opened : '$opened · $when');
    }
    return lines.join('\n');
  }

  bool get _hasQuickActions =>
      widget.actions.onOpen != null ||
      widget.actions.onReveal != null ||
      widget.actions.onEdit != null;

  /// Phase 36: the bottom-right corner swaps the date for quick actions while
  /// the pointer is over the card.
  Widget _buildQuickActions(AppStrings t) {
    final ResourceTableActions actions = widget.actions;
    final ResourceItem item = widget.item;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (actions.onOpen != null)
          _CardActionButton(
            key: ValueKey<String>('card-open-${item.id}'),
            icon: Icons.open_in_new,
            tooltip: t.t('open'),
            onTap: () => actions.onOpen!(item),
          ),
        if (actions.onReveal != null)
          _CardActionButton(
            key: ValueKey<String>('card-reveal-${item.id}'),
            icon: Icons.folder_open_outlined,
            tooltip: t.t('open_location'),
            onTap: () => actions.onReveal!(item),
          ),
        if (actions.onEdit != null)
          _CardActionButton(
            key: ValueKey<String>('card-edit-${item.id}'),
            icon: Icons.edit_outlined,
            tooltip: t.t('edit'),
            onTap: () => actions.onEdit!(item),
          ),
      ],
    );
  }

  /// Phase 36: what a folder holds — the first three names as small tags plus
  /// the total. Files have no children, so they keep the row empty.
  Widget _buildPreviewRow(BuildContext context, AppStrings t, bool selected) {
    final ResourceItem item = widget.item;
    final FsListing? listing = widget.preview;
    if (item.kind != ResourceKind.folder || listing == null) {
      return const SizedBox.shrink();
    }
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Color muted = selected
        ? scheme.onPrimaryContainer.withValues(alpha: 0.72)
        : scheme.onSurfaceVariant;
    if (listing.total == 0) {
      return Text(
        t.tx('card_empty_folder'),
        maxLines: 1,
        style: TextStyle(fontSize: 11, color: muted),
      );
    }
    final List<FsEntry> shown = listing.entries.take(3).toList(growable: false);
    final Color chipBackground = selected
        ? scheme.onPrimaryContainer.withValues(alpha: 0.10)
        : scheme.surfaceContainerHigh;
    final Color chipForeground = selected
        ? scheme.onPrimaryContainer.withValues(alpha: 0.88)
        : scheme.onSurfaceVariant;
    final String total = listing.total > shown.length
        ? '…${t.tx('card_total_items', <Object?>[listing.total])}'
        : t.tx('card_total_items', <Object?>[listing.total]);
    return Row(
      children: <Widget>[
        for (int i = 0; i < shown.length; i++) ...<Widget>[
          if (i > 0) const SizedBox(width: 4),
          Flexible(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: chipBackground,
                borderRadius: BorderRadius.circular(AppRadius.xs),
              ),
              child: Text(
                shown[i].name,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10.5, color: chipForeground),
              ),
            ),
          ),
        ],
        const SizedBox(width: 6),
        Text(
          total,
          maxLines: 1,
          style: TextStyle(fontSize: 11, color: muted),
        ),
      ],
    );
  }

  Widget _buildCard(BuildContext context, {required Widget grip}) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final AppSemanticColors semantic = context.semantic;
    final AppStrings t = context.l10n;
    final ResourceItem item = widget.item;
    final bool selected = widget.selected;
    final bool missing = item.pathState.isMissing;

    final Color background = selected
        ? scheme.primaryContainer
        : missing
        ? semantic.missingRowTint
        : _hovered
        ? scheme.surfaceContainerHigh
        : scheme.surfaceContainerLowest;
    final Color foreground =
        selected ? scheme.onPrimaryContainer : scheme.onSurface;
    final Color muted = selected
        ? scheme.onPrimaryContainer.withValues(alpha: 0.72)
        : scheme.onSurfaceVariant;
    final (IconData kindIcon, String kindLabel) = switch (item.kind) {
      ResourceKind.link => (Icons.link, t.t('col_url')),
      ResourceKind.folder => (Icons.folder_outlined, t.t('kind_folder')),
      ResourceKind.file => (Icons.description_outlined, t.t('kind_file')),
    };

    // Phase 36: the resources view gets richer cards; links keep the plain one.
    final bool enrich = !widget.mode.isLinks;
    final Color? accent = enrich
        ? _categoryAccent(
            item.category,
            item.isUncategorized,
            Theme.of(context).brightness,
          )
        : null;
    final String hoverInfo = enrich ? _hoverInfo(item, t) : '';

    final Widget material = Material(
          color: background,
          shape: RoundedRectangleBorder(
            borderRadius: AppRadius.mdAll,
            side: BorderSide(
              color: selected ? scheme.primary : scheme.outlineVariant,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: widget.onPreview != null
                ? () => widget.onPreview!(item)
                : widget.onSelected,
            onDoubleTap: () => widget.actions.onOpen?.call(item),
            onSecondaryTapDown: (TapDownDetails details) =>
                _showContextMenu(context, details.globalPosition),
            child: Stack(
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          grip,
                      const SizedBox(width: AppSpacing.xs),
                      Container(
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(
                          color: selected
                              ? scheme.onPrimaryContainer.withValues(alpha: 0.1)
                              : accent != null
                              ? accent.withValues(alpha: 0.14)
                              : scheme.surfaceContainerHigh,
                          borderRadius: BorderRadius.circular(AppRadius.xs),
                        ),
                        child: SiteIcon(
                          item: item,
                          fallback: kindIcon,
                          size: 18,
                          color: selected ? muted : (accent ?? muted),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: Text(
                          item.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: foreground,
                          ),
                        ),
                      ),
                      if (widget.actions.onToggleFavorite != null)
                        Tooltip(
                          message: item.favorite
                              ? t.t('unfavorite')
                              : t.t('favorite'),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(AppRadius.xs),
                            onTap: () =>
                                widget.actions.onToggleFavorite?.call(item),
                            child: Padding(
                              padding: const EdgeInsets.all(2),
                              child: Icon(
                                item.favorite
                                    ? Icons.star
                                    : Icons.star_border,
                                size: 16,
                                color: item.favorite
                                    ? semantic.favorite
                                    : muted,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Text(
                    item.path,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: missing ? semantic.danger : muted,
                    ),
                  ),
                  if (enrich) ...<Widget>[
                    const SizedBox(height: 6),
                    SizedBox(
                      height: 18,
                      child: _buildPreviewRow(context, t, selected),
                    ),
                  ],
                  const Spacer(),
                  Row(
                    children: <Widget>[
                      // The left group gives way on narrow cards (a 255px inner
                      // width at the minimum window size): the label and the
                      // category pill ellipsize instead of overflowing.
                      Expanded(
                        child: Row(
                          children: <Widget>[
                            Icon(kindIcon, size: 12, color: muted),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                kindLabel,
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11, color: muted),
                              ),
                            ),
                            if (!item.isUncategorized) ...<Widget>[
                              const SizedBox(width: AppSpacing.sm),
                              Flexible(
                                child: StatusPill(
                                  label: item.category,
                                  foreground: selected
                                      ? scheme.onPrimaryContainer
                                      : scheme.onSurfaceVariant,
                                  background: selected
                                      ? scheme.onPrimaryContainer
                                          .withValues(alpha: 0.12)
                                      : scheme.surfaceContainerHigh,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: AppSpacing.xs),
                      if (enrich && _hovered && _hasQuickActions)
                        _buildQuickActions(t)
                      else
                        Text(
                          formatAddedAt(item.createdAt),
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 11,
                            color: muted,
                            fontFeatures: const <FontFeature>[
                              FontFeature.tabularFigures(),
                            ],
                          ),
                        ),
                    ],
                  ),
                    ],
                  ),
                ),
                if (accent != null)
                  Positioned(
                    left: 0,
                    right: 0,
                    top: 0,
                    height: 3,
                    child: IgnorePointer(
                      child: ColoredBox(color: accent),
                    ),
                  ),
              ],
            ),
          ),
      );

    Widget card = material;
    if (hoverInfo.isNotEmpty) {
      card = Tooltip(
        message: hoverInfo,
        waitDuration: const Duration(milliseconds: 400),
        child: card,
      );
    }
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Listener(
        onPointerDown: (PointerDownEvent event) {
          if (event.buttons == kPrimaryButton) {
            widget.onSelected();
          }
        },
        child: card,
      ),
    );
  }
}

/// Phase 36: a stable accent colour per category so cards can be told apart at
/// a glance. Same category → same hue; uncategorised gets none. FNV-1a over
/// the UTF-8 bytes spreads the hues over the full circle (a small fixed
/// palette made unrelated categories collide, e.g. 学习 and 工具).
Color? _categoryAccent(
  String category,
  bool uncategorized,
  Brightness brightness,
) {
  if (uncategorized || category.isEmpty) {
    return null;
  }
  int hash = 0x811c9dc5;
  for (final int byte in utf8.encode(category)) {
    hash ^= byte;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  final double hue = (hash % 360).toDouble();
  final double saturation = brightness == Brightness.dark ? 0.56 : 0.6;
  final double lightness = brightness == Brightness.dark ? 0.68 : 0.44;
  return HSLColor.fromAHSL(1, hue, saturation, lightness).toColor();
}

/// Phase 36: how long ago something was opened, in the UI language.
String _formatOpenedAt(DateTime? value, AppStrings t) {
  if (value == null) {
    return '';
  }
  final Duration diff = DateTime.now().difference(value.toLocal());
  if (diff.isNegative || diff.inMinutes < 1) {
    return t.tx('time_just_now');
  }
  if (diff.inHours < 1) {
    return t.tx('time_minutes_ago', <Object?>[diff.inMinutes]);
  }
  if (diff.inDays < 1) {
    return t.tx('time_hours_ago', <Object?>[diff.inHours]);
  }
  if (diff.inDays < 30) {
    return t.tx('time_days_ago', <Object?>[diff.inDays]);
  }
  if (diff.inDays < 365) {
    return t.tx('time_months_ago', <Object?>[diff.inDays ~/ 30]);
  }
  return t.tx('time_years_ago', <Object?>[diff.inDays ~/ 365]);
}

/// Phase 36: one of the small icon buttons that appear on a hovered card.
class _CardActionButton extends StatelessWidget {
  const _CardActionButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.xs),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          child: Icon(icon, size: 14, color: scheme.onSurfaceVariant),
        ),
      ),
    );
  }
}

/// Full-size card preview that follows the pointer while dragging.
class _CardGhost extends StatelessWidget {
  const _CardGhost({required this.item});

  final ResourceItem item;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final AppStrings t = context.l10n;
    final (IconData kindIcon, String kindLabel) = switch (item.kind) {
      ResourceKind.link => (Icons.link, t.t('col_url')),
      ResourceKind.folder => (Icons.folder_outlined, t.t('kind_folder')),
      ResourceKind.file => (Icons.description_outlined, t.t('kind_file')),
    };
    return Material(
      elevation: 10,
      color: scheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: AppRadius.mdAll,
        side: BorderSide(color: scheme.primary.withValues(alpha: 0.6)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(kindIcon, size: 16, color: scheme.onSurfaceVariant),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    item.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              item.path,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const Spacer(),
            Text(
              kindLabel,
              style: TextStyle(
                fontSize: 11,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Soft placeholder left in the grid slot while the card is being dragged.
class _DragPlaceholder extends StatelessWidget {
  const _DragPlaceholder({super.key});

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: 0.05),
        borderRadius: AppRadius.mdAll,
        border: Border.all(
          color: scheme.primary.withValues(alpha: 0.35),
          width: 1.5,
        ),
      ),
      child: Center(
        child: Icon(
          Icons.drag_indicator,
          size: 18,
          color: scheme.primary.withValues(alpha: 0.45),
        ),
      ),
    );
  }
}
