import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart';

import '../ocr/ocr_result.dart';

/// 图片上的一处 OCR 文字选区，文本按阅读顺序拼接，矩形为组件内局部坐标。
class OcrTextSelection {
  const OcrTextSelection({
    required this.text,
    required this.rects,
  });

  /// 选中的文字，跨行时以换行连接。
  final String text;

  /// 每行选区的轴对齐外接矩形，局部坐标，用于定位复制入口；绘制保留字符轮廓。
  final List<Rect> rects;

  bool get isNotEmpty => text.isNotEmpty;

  /// 选区整体外接矩形；无选区时返回 [Rect.zero]。
  Rect get bounds {
    if (rects.isEmpty) {
      return Rect.zero;
    }
    return rects.reduce((a, b) => a.expandToInclude(b));
  }
}

/// 文字行右键回调：命中的行下标与按下位置的全局坐标。
typedef OcrLineSecondaryTapCallback = void Function(int line, Offset globalPosition);

/// 在图片上绘制 OCR 文字层，支持悬浮高亮与按字符拖动选中。
///
/// 文字层与图片共用同一套坐标：组件按 [fit] 自行摆放图片，命中测试与绘制
/// 都经同一换算，图片任意缩放后选区仍与文字对齐。拖拽按字符连续选中，
/// 双击选中整行，单击文字放置光标、单击空白清除选区；复制动作由宿主决定，
/// 选区结果经 [onSelectionChanged] 回传。
class OcrOverlayViewer extends StatefulWidget {
  const OcrOverlayViewer({
    super.key,
    required this.image,
    required this.lines,
    this.imageSize,
    this.hoveredIndex,
    this.onHovered,
    this.onSelected,
    this.onLineSecondaryTap,
    this.selectionEnabled = false,
    this.onSelectionChanged,
    this.onSelectionDragChanged,
    this.selectionColor,
    this.showHoverHighlight = true,
    this.fit = BoxFit.contain,
  });

  final ImageProvider image;

  /// 原图像素尺寸；为空时从 [image] 解析，解析完成前不响应命中测试。
  final ui.Size? imageSize;

  final List<OcrLine> lines;

  /// 由宿主控制的高亮行下标，与内部悬浮态合并显示。
  final int? hoveredIndex;
  final ValueChanged<int?>? onHovered;
  final ValueChanged<int?>? onSelected;

  /// 在文字行上按下右键时回调，携带行下标与全局坐标（供宿主弹菜单）。
  /// 只在按下点命中文字行时接管，空白处右键仍由宿主的页面菜单处理。
  final OcrLineSecondaryTapCallback? onLineSecondaryTap;

  /// 是否允许拖动选字；关闭时仅保留悬浮与点击回调。
  final bool selectionEnabled;

  final ValueChanged<OcrTextSelection?>? onSelectionChanged;

  /// 文字主键/单指按下后为 true，结束、取消或加入第二触点后为 false。
  /// 宿主可在此协调图片平移与翻页；不依赖悬浮，按下但未超过拖动阈值也会配对通知。
  final ValueChanged<bool>? onSelectionDragChanged;

  /// 选区高亮色，默认使用主题主色。
  final Color? selectionColor;

  /// 悬浮行是否高亮（填充与描边）；关闭后悬浮不绘制任何内容，选区高亮不受影响。
  final bool showHoverHighlight;

  final BoxFit fit;

  @override
  State<OcrOverlayViewer> createState() => OcrOverlayViewerState();
}

class OcrOverlayViewerState extends State<OcrOverlayViewer> {
  /// 命中吸附半径（原图像素），落在文字外但紧邻文字时仍吸附到最近字符。
  static const _hitSlop = 8.0;

  int? _localHovered;
  Offset? _doubleTapPosition;

  /// 正在组件内接触的指针；多指序列结束前不重新开始选字。
  final Set<int> _pointers = <int>{};
  bool _selectionDragging = false;
  bool _dragMoved = false;

  /// 使更新内容后的延迟通知不会覆盖后续指针产生的新选区。
  int _selectionRevision = 0;

  /// 拖拽起点；非空表示已按下文字，选区取起点到当前焦点的区间。
  _TextAnchor? _dragAnchor;
  _TextAnchor? _dragFocus;

  /// 已提交的选区起止单元，拖拽结束、双击或单击后由组件自身维护。
  _TextAnchor? _selectionStart;
  _TextAnchor? _selectionEnd;

  /// 最近一次布局的图片摆放结果，选区变化时据此换算局部矩形。
  _ImageViewportLayout _layout = _ImageViewportLayout.empty;

  ui.Size? _resolvedSize;
  ImageStream? _stream;
  ImageStreamListener? _streamListener;

  List<OcrLine> get _lines => widget.lines;

  /// 实际参与绘制的图片尺寸：优先使用宿主给定值，其次使用解析结果。
  ui.Size? get _imageSize => widget.imageSize ?? _resolvedSize;

  @override
  void initState() {
    super.initState();
    _resolveImageSize();
  }

  /// 图片、文字或选字入口改变时立即丢弃旧锚点，宿主通知留到本帧布局完成。
  @override
  void didUpdateWidget(covariant OcrOverlayViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.image != widget.image || oldWidget.imageSize != widget.imageSize) {
      _resolvedSize = null;
      _resolveImageSize();
    }
    if (oldWidget.image != widget.image || oldWidget.lines != widget.lines ||
        oldWidget.imageSize != widget.imageSize || oldWidget.selectionEnabled && !widget.selectionEnabled) {
      _clearSelection(deferNotification: true);
      _localHovered = null;
    }
  }

  @override
  void dispose() {
    _detachStream();
    super.dispose();
  }

  /// 宿主未提供尺寸时从图片流解析固有尺寸，只用于命中测试与绘制换算。
  void _resolveImageSize() {
    _detachStream();
    if (widget.imageSize != null) {
      return;
    }
    final stream = widget.image.resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (info, _) {
        if (!mounted) {
          return;
        }
        setState(() {
          _resolvedSize = ui.Size(info.image.width.toDouble(), info.image.height.toDouble());
        });
      },
      onError: (_, _) {},
    );
    _stream = stream;
    _streamListener = listener;
    stream.addListener(listener);
  }

  /// 释放图片尺寸解析流与监听，避免继续接收旧图片的尺寸。
  void _detachStream() {
    final stream = _stream;
    final listener = _streamListener;
    if (stream != null && listener != null) {
      stream.removeListener(listener);
    }
    _stream = null;
    _streamListener = null;
  }

  /// 每行的选择单元：有字符几何时按字符，否则整行作为一个可跨行拼接的单元。
  List<List<ui.Offset>> _unitsOf(OcrLine line) {
    if (line.chars.isNotEmpty) {
      return <List<ui.Offset>>[for (final char in line.chars) char.polygon];
    }
    return <List<ui.Offset>>[line.polygon];
  }

  /// 读取 [line] 中 [unit] 对应的文本，缺少字符几何时返回整行文本。
  String _unitTextOf(OcrLine line, int unit) {
    if (line.chars.isEmpty) {
      return line.text;
    }
    if (unit < 0 || unit >= line.chars.length) {
      return '';
    }
    return line.chars[unit].text;
  }

  /// 命中策略同时用于光标与条件拖动识别器，空白起点不加入选字竞争。
  @override
  Widget build(BuildContext context) {
    final size = _imageSize;
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = Size(constraints.maxWidth, constraints.maxHeight);
        final layout = _ImageViewportLayout.of(size, viewport, widget.fit);
        _layout = layout;
        return MouseRegion(
          cursor: _localHovered == null ? MouseCursor.defer : SystemMouseCursors.text,
          onHover: (PointerHoverEvent event) => _handleHover(event.localPosition, layout),
          onExit: (_) => _handleHoverExit(),
          child: RawGestureDetector(
            behavior: HitTestBehavior.opaque,
            gestures: <Type, GestureRecognizerFactory>{
              if (widget.selectionEnabled)
                _TextSelectionPanGestureRecognizer: GestureRecognizerFactoryWithHandlers<_TextSelectionPanGestureRecognizer>(
                  () => _TextSelectionPanGestureRecognizer(debugOwner: this),
                  (recognizer) {
                    recognizer.canStart = (point) => _pointers.length == 1 && _startAnchorAt(point, layout) != null;
                    recognizer.dragStartBehavior = DragStartBehavior.down;
                    recognizer.onDown = (details) => _prepareDrag(details.localPosition, layout);
                    recognizer.onStart = (details) => _updateSelection(details.localPosition, layout);
                    recognizer.onUpdate = (details) => _updateSelection(details.localPosition, layout);
                    recognizer.onEnd = (_) => _endSelection();
                    recognizer.onCancel = _cancelSelection;
                  },
                ),
              // 文字层右键独立参赛：命中文字行时接管，空白处不参赛，右键照旧冒泡给宿主。
              if (widget.onLineSecondaryTap != null)
                _LineSecondaryTapGestureRecognizer: GestureRecognizerFactoryWithHandlers<_LineSecondaryTapGestureRecognizer>(
                  () => _LineSecondaryTapGestureRecognizer(debugOwner: this),
                  (recognizer) {
                    recognizer.canStart = (point) => _lineAt(point, layout) != null;
                    recognizer.onSecondaryTapDown = (details) => _handleSecondaryTapDown(details, layout);
                  },
                ),
            },
            child: Listener(
              onPointerDown: _trackPointerDown,
              onPointerUp: _trackPointerEnd,
              onPointerCancel: _trackPointerEnd,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: (details) => _handleTap(details.localPosition, layout),
                onDoubleTapDown: widget.selectionEnabled ? (details) => _doubleTapPosition = details.localPosition : null,
                onDoubleTap: widget.selectionEnabled ? () => _completeDoubleTap(layout) : null,
                onDoubleTapCancel: widget.selectionEnabled ? () => _doubleTapPosition = null : null,
                child: Stack(
                  fit: StackFit.expand,
                  children: <Widget>[
                    Image(image: widget.image, fit: widget.fit),
                    if (size != null)
                      CustomPaint(
                        painter: _OverlayPainter(
                          imageSize: size,
                          fit: widget.fit,
                          lines: _lines,
                          hoveredIndex: widget.hoveredIndex ?? _localHovered,
                          selection: _selectionPolygons(),
                          selectionColor: widget.selectionColor ?? Theme.of(context).colorScheme.primary,
                          showHoverHighlight: widget.showHoverHighlight,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// 点击：选字态下清除选区并把光标落到点击的字符，否则只回传命中的行。
  void _handleTap(Offset local, _ImageViewportLayout layout) {
    final lineIndex = _lineAt(local, layout);
    if (!widget.selectionEnabled) {
      widget.onSelected?.call(lineIndex);
      return;
    }
    final anchor = _anchorAt(local, layout);
    _clearSelection();
    widget.onSelected?.call(anchor?.line ?? lineIndex);
  }

  /// 文字行右键：仅在命中行的按下点回调宿主，行下标按原图坐标换算。
  void _handleSecondaryTapDown(TapDownDetails details, _ImageViewportLayout layout) {
    final line = _lineAt(details.localPosition, layout);
    if (line == null) {
      return;
    }
    widget.onLineSecondaryTap?.call(line, details.globalPosition);
  }

  /// 双击确认后使用第二次按下位置选行；未确认的第二次按下不提交选区。
  void _completeDoubleTap(_ImageViewportLayout layout) {
    final position = _doubleTapPosition;
    _doubleTapPosition = null;
    if (position != null) {
      _selectLine(position, layout);
    }
  }

  /// 双击选中整行，包括单字符行与缺少字符几何的整行单元。
  void _selectLine(Offset local, _ImageViewportLayout layout) {
    final lineIndex = _lineAt(local, layout);
    if (lineIndex == null) {
      return;
    }
    _commitLineSelection(lineIndex);
  }

  /// 提交整行选区并通知宿主；单字行与缺少字符几何的行都只有 0 号单元。
  void _commitLineSelection(int lineIndex) {
    final units = _unitsOf(_lines[lineIndex]);
    _selectionRevision++;
    setState(() {
      _selectionStart = _TextAnchor(lineIndex, 0);
      _selectionEnd = _TextAnchor(lineIndex, units.length - 1);
    });
    _notifySelection();
  }

  /// 悬浮与拖选起点使用相同的文字命中范围，不把邻近空白标记为可选文字。
  void _handleHover(Offset point, _ImageViewportLayout layout) {
    final index = _startAnchorAt(point, layout)?.line;
    if (index != _localHovered) {
      setState(() => _localHovered = index);
      widget.onHovered?.call(index);
    }
  }

  /// 离开文字层时撤销本地悬浮行并通知宿主。
  void _handleHoverExit() {
    if (_localHovered == null) {
      return;
    }
    setState(() => _localHovered = null);
    widget.onHovered?.call(null);
  }

  /// 命中点的原图坐标；图片尺寸未知或缩放为 0 时返回 null。
  Offset? _imagePoint(Offset local, _ImageViewportLayout layout) {
    if (layout.scale <= 0) {
      return null;
    }
    return (local - layout.destination.topLeft) / layout.scale;
  }

  /// 按 [layout] 把局部坐标 [local] 换算到原图，并查找包含它的文字行。
  int? _lineAt(Offset local, _ImageViewportLayout layout) {
    final point = _imagePoint(local, layout);
    if (point == null) {
      return null;
    }
    return _lineIndexAtImagePoint(point);
  }

  /// 查找原图坐标 [point] 所在的有效文字行多边形。
  int? _lineIndexAtImagePoint(Offset point) {
    for (int i = 0; i < _lines.length; i++) {
      final polygon = _lines[i].polygon;
      if (polygon.length < 3) {
        continue;
      }
      if (_polygonPath(polygon).contains(point)) {
        return i;
      }
    }
    return null;
  }

  /// 仅接受文字行轮廓内的起点；拖动过程仍可通过 [_anchorAt] 吸附邻近字符。
  _TextAnchor? _startAnchorAt(Offset local, _ImageViewportLayout layout) {
    if (_lineAt(local, layout) == null) {
      return null;
    }
    return _anchorAt(local, layout);
  }

  /// 命中点对应的选择锚点：优先精确落在字符内，其次吸附最近的字符。
  _TextAnchor? _anchorAt(Offset local, _ImageViewportLayout layout) {
    final point = _imagePoint(local, layout);
    if (point == null) {
      return null;
    }
    final lineIndex = _lineIndexAtImagePoint(point);
    if (lineIndex == null) {
      return _nearestAnchor(point);
    }
    final units = _unitsOf(_lines[lineIndex]);
    for (int i = 0; i < units.length; i++) {
      if (_polygonPath(units[i]).contains(point)) {
        return _TextAnchor(lineIndex, i);
      }
    }
    // 落在行框内但没有命中字符（行内空隙、识别缺字）：取横向最近的字符。
    return _nearestAnchorInLine(lineIndex, point);
  }

  /// 邻近吸附：只接受 [OcrOverlayViewer] 命中半径内的字符，拖出文字区时保持原焦点。
  _TextAnchor? _nearestAnchor(Offset point) {
    _TextAnchor? best;
    double bestDistance = double.infinity;
    for (int lineIndex = 0; lineIndex < _lines.length; lineIndex++) {
      final units = _unitsOf(_lines[lineIndex]);
      for (int unit = 0; unit < units.length; unit++) {
        final bounds = _boundsOf(units[unit]);
        final dx = math.max(bounds.left - point.dx, math.max(0.0, point.dx - bounds.right));
        final dy = math.max(bounds.top - point.dy, math.max(0.0, point.dy - bounds.bottom));
        final distance = math.sqrt(dx * dx + dy * dy);
        if (distance <= _hitSlop && distance < bestDistance) {
          bestDistance = distance;
          best = _TextAnchor(lineIndex, unit);
        }
      }
    }
    return best;
  }

  /// 在 [lineIndex] 行内按横向距离为原图坐标 [point] 选择最近单元。
  _TextAnchor? _nearestAnchorInLine(int lineIndex, Offset point) {
    final units = _unitsOf(_lines[lineIndex]);
    if (units.isEmpty) {
      return null;
    }
    int bestUnit = 0;
    double bestDistance = double.infinity;
    for (int unit = 0; unit < units.length; unit++) {
      final bounds = _boundsOf(units[unit]);
      final distance = (bounds.center.dx - point.dx).abs();
      if (distance < bestDistance) {
        bestDistance = distance;
        bestUnit = unit;
      }
    }
    return _TextAnchor(lineIndex, bestUnit);
  }

  /// 单元多边形的轴对齐外接矩形，原图坐标。
  Rect _boundsOf(List<ui.Offset> polygon) {
    var left = double.infinity;
    var top = double.infinity;
    var right = double.negativeInfinity;
    var bottom = double.negativeInfinity;
    for (final point in polygon) {
      left = math.min(left, point.dx);
      top = math.min(top, point.dy);
      right = math.max(right, point.dx);
      bottom = math.max(bottom, point.dy);
    }
    if (left.isInfinite || top.isInfinite) {
      return Rect.zero;
    }
    return Rect.fromLTRB(left, top, right, bottom);
  }

  /// 记录所有按下的指针；第二触点加入时取消选字，留给宿主处理多指手势。
  void _trackPointerDown(PointerDownEvent event) {
    _pointers.add(event.pointer);
    if (_pointers.length > 1) {
      _cancelSelection();
    }
  }

  /// 指针抬起后释放多指屏障；系统取消不得把进行中的文字选择提交给宿主。
  void _trackPointerEnd(PointerEvent event) {
    _pointers.remove(event.pointer);
    if (event is PointerCancelEvent) {
      _cancelSelection();
    }
  }

  /// 用按下位置锚定首字，并立即通知宿主暂停与文字拖选冲突的单指导航。
  void _prepareDrag(Offset local, _ImageViewportLayout layout) {
    final anchor = _startAnchorAt(local, layout);
    if (anchor == null) {
      return;
    }
    _selectionRevision++;
    setState(() {
      _dragAnchor = anchor;
      _dragFocus = anchor;
      _dragMoved = false;
      _selectionStart = null;
      _selectionEnd = null;
      _selectionDragging = true;
    });
    widget.onSelectionDragChanged?.call(true);
    widget.onSelectionChanged?.call(null);
  }

  /// 更新超过手势阈值的拖选焦点；离开文字时保留最后命中的字符。
  void _updateSelection(Offset local, _ImageViewportLayout layout) {
    if (_dragAnchor == null) {
      return;
    }
    final focus = _anchorAt(local, layout);
    if (_dragMoved && (focus == null || _isSameAnchor(focus, _dragFocus))) {
      return;
    }
    setState(() {
      _dragMoved = true;
      _dragFocus = focus ?? _dragFocus;
    });
  }

  /// 正常拖动结束才提交选区；单击与取消只释放拖选生命周期。
  void _endSelection() {
    final anchor = _dragAnchor;
    final focus = _dragFocus;
    if (anchor == null || focus == null) {
      return;
    }
    final commit = _dragMoved;
    setState(() {
      if (commit) {
        _selectionStart = anchor;
        _selectionEnd = focus;
      }
      _dragAnchor = null;
      _dragFocus = null;
      _dragMoved = false;
    });
    _finishSelectionDrag();
    if (commit) {
      _notifySelection();
    }
  }

  /// 取消尚未提交的拖选，保留双击等路径已经提交的选区。
  void _cancelSelection() {
    if (_dragAnchor == null && !_selectionDragging) {
      return;
    }
    setState(() {
      _dragAnchor = null;
      _dragFocus = null;
      _dragMoved = false;
    });
    _finishSelectionDrag();
  }

  /// 每次有效文字按下只发送一次结束通知。
  void _finishSelectionDrag() {
    if (!_selectionDragging) {
      return;
    }
    _selectionDragging = false;
    widget.onSelectionDragChanged?.call(false);
  }

  /// 比较 [a] 与可空锚点 [b] 是否指向同一行内单元。
  bool _isSameAnchor(_TextAnchor a, _TextAnchor? b) => b != null && a.line == b.line && a.unit == b.unit;

  /// 清除选区并通知宿主；供宿主在翻页、关闭等时机主动收起选区。
  void clearSelection() => _clearSelection();

  /// 丢弃锚点；父组件更新期间的通知延后，并用版本确认其仍对应当前空选区。
  void _clearSelection({bool deferNotification = false}) {
    _doubleTapPosition = null;
    if (_selectionStart == null && _selectionEnd == null && _dragAnchor == null && !_selectionDragging) {
      return;
    }
    final wasDragging = _selectionDragging;
    final revision = ++_selectionRevision;
    _dragAnchor = null;
    _dragFocus = null;
    _dragMoved = false;
    _selectionStart = null;
    _selectionEnd = null;
    _selectionDragging = false;
    if (!deferNotification) {
      setState(() {});
    }
    // 延迟通知仅对应当前这次清空；较新的文字交互会使其版本失效。
    void notifyCleared() {
      if (!mounted || revision != _selectionRevision) {
        return;
      }
      if (wasDragging) {
        widget.onSelectionDragChanged?.call(false);
      }
      widget.onSelectionChanged?.call(null);
    }
    if (deferNotification) {
      WidgetsBinding.instance.addPostFrameCallback((_) => notifyCleared());
    } else {
      notifyCleared();
    }
  }

  /// 当前生效的选区起止单元：拖拽中取拖拽区间，否则取已提交选区。
  ({_TextAnchor start, _TextAnchor end})? _selectionSpan() {
    final anchor = _dragMoved ? _dragAnchor : _selectionStart;
    final focus = _dragMoved ? _dragFocus : _selectionEnd;
    if (anchor == null || focus == null) {
      return null;
    }
    final start = anchor.compareTo(focus) <= 0 ? anchor : focus;
    final end = anchor.compareTo(focus) <= 0 ? focus : anchor;
    return (start: start, end: end);
  }

  /// 按行保留选中单元的原图轮廓，倾斜文字不压成水平高亮带。
  List<List<List<ui.Offset>>> _selectionPolygons() {
    final span = _selectionSpan();
    if (span == null) {
      return const <List<List<ui.Offset>>>[];
    }
    final rows = <List<List<ui.Offset>>>[];
    for (int lineIndex = span.start.line; lineIndex <= span.end.line; lineIndex++) {
      final units = _unitsOf(_lines[lineIndex]);
      final from = lineIndex == span.start.line ? span.start.unit : 0;
      final to = lineIndex == span.end.line ? span.end.unit : units.length - 1;
      rows.add(<List<ui.Offset>>[
        for (int unit = from; unit <= to; unit++)
          if (units[unit].length >= 3) units[unit],
      ]);
    }
    return rows;
  }

  /// 每行轮廓的局部外接矩形仅供宿主定位浮层，不参与实际高亮绘制。
  List<Rect> _selectionRects() {
    final rects = <Rect>[];
    for (final row in _selectionPolygons()) {
      Rect? bounds;
      for (final polygon in row) {
        final unitBounds = _boundsOf(polygon);
        bounds = bounds == null ? unitBounds : bounds.expandToInclude(unitBounds);
      }
      if (bounds != null) {
        rects.add(_layout.toLocal(bounds));
      }
    }
    return rects;
  }

  /// 选区文字，按行拼接，跨行用换行分隔。
  String _selectionText() {
    final span = _selectionSpan();
    if (span == null) {
      return '';
    }
    final lines = <String>[];
    for (int lineIndex = span.start.line; lineIndex <= span.end.line; lineIndex++) {
      final line = _lines[lineIndex];
      final units = _unitsOf(line);
      final from = lineIndex == span.start.line ? span.start.unit : 0;
      final to = lineIndex == span.end.line ? span.end.unit : units.length - 1;
      final buffer = StringBuffer();
      for (int unit = from; unit <= to; unit++) {
        buffer.write(_unitTextOf(line, unit));
      }
      lines.add(buffer.toString());
    }
    return lines.join('\n');
  }

  /// 将同一坐标系中的 [polygon] 顶点连接为闭合命中路径。
  Path _polygonPath(List<ui.Offset> polygon) {
    final path = Path();
    for (int i = 0; i < polygon.length; i++) {
      final point = polygon[i];
      if (i == 0) {
        path.moveTo(point.dx, point.dy);
      } else {
        path.lineTo(point.dx, point.dy);
      }
    }
    path.close();
    return path;
  }

  /// 当前选中文字与最近一次布局下的局部矩形；无有效选区时返回 null。
  /// 宿主可在 viewport 重排后的 post-frame 阶段读取，以定位复制等浮层。
  OcrTextSelection? get currentSelection {
    final rects = _selectionRects();
    final text = rects.isEmpty ? '' : _selectionText();
    return text.isEmpty ? null : OcrTextSelection(text: text, rects: rects);
  }

  /// 把当前选区推送给宿主；仅在选区发生实质变化后调用，避免重复编码文本。
  void _notifySelection() {
    widget.onSelectionChanged?.call(currentSelection);
  }
}

/// 只为文字起点参加 arena 的单指拖动识别器；触控板缩放始终交给外层。
class _TextSelectionPanGestureRecognizer extends PanGestureRecognizer {
  _TextSelectionPanGestureRecognizer({super.debugOwner});

  bool Function(Offset point)? canStart;
  int? _pointer;

  /// 第二触点即取消当前拖动；被拒绝的空白起点不会在经过文字时重新加入。
  @override
  bool isPointerAllowed(PointerEvent event) {
    final pointer = _pointer;
    if (pointer != null) {
      onCancel?.call();
      resolve(GestureDisposition.rejected);
      if (_pointer != null) {
        rejectGesture(pointer);
      }
      return false;
    }
    return event is PointerDownEvent && event.buttons == kPrimaryButton &&
        canStart?.call(event.localPosition) == true && super.isPointerAllowed(event);
  }

  /// 记录参与选择的唯一指针，不合并多指位移。
  @override
  void addAllowedPointer(PointerDownEvent event) {
    _pointer = event.pointer;
    super.addAllowedPointer(event);
  }

  /// 系统取消先撤销未提交选区，避免 Pan 的终止回调误提交文字。
  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerCancelEvent) {
      onCancel?.call();
    }
    super.handleEvent(event);
    if (event is PointerUpEvent || event is PointerCancelEvent) {
      _pointer = null;
    }
  }

  /// arena 失败后释放指针，使下一次独立按下可以重新命中文字。
  @override
  void rejectGesture(int pointer) {
    _pointer = null;
    super.rejectGesture(pointer);
  }

  /// PointerPanZoom 不产生文字选区，也不占用外层缩放识别器。
  @override
  bool isPointerPanZoomAllowed(PointerPanZoomStartEvent event) => false;
}

/// 只在文字行上参赛的右键识别器；空白右键不加入竞技场，宿主的右键入口照旧生效。
class _LineSecondaryTapGestureRecognizer extends TapGestureRecognizer {
  _LineSecondaryTapGestureRecognizer({super.debugOwner});

  /// 按下点是否落在文字行内，由组件按当前布局换算判定。
  bool Function(Offset point)? canStart;

  @override
  bool isPointerAllowed(PointerDownEvent event) {
    if (event.buttons != kSecondaryButton || canStart?.call(event.localPosition) != true) {
      return false;
    }
    return super.isPointerAllowed(event);
  }

  /// 命中文字行即取得竞技场，宿主的右键识别器在按键超时后就收不到 onSecondaryTapDown，
  /// 避免长按右键时行菜单与图片菜单重复弹出。
  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    resolve(GestureDisposition.accepted);
  }
}

/// 选择锚点：行下标 + 行内单元（字符）下标。
class _TextAnchor implements Comparable<_TextAnchor> {
  const _TextAnchor(this.line, this.unit);

  final int line;
  final int unit;

  /// 按行下标与行内单元下标确定相对 [other] 的阅读顺序。
  @override
  int compareTo(_TextAnchor other) {
    if (line != other.line) {
      return line.compareTo(other.line);
    }
    return unit.compareTo(other.unit);
  }
}

/// 图片在组件内的摆放结果：目标矩形与像素缩放比例。
class _ImageViewportLayout {
  const _ImageViewportLayout({required this.destination, required this.scale});

  final Rect destination;

  /// 原图像素到局部逻辑像素的比例。
  final double scale;

  static const empty = _ImageViewportLayout(destination: Rect.zero, scale: 0);

  /// 根据原图尺寸 [imageSize]、可用区域 [viewport] 与 [fit] 计算居中摆放比例。
  static _ImageViewportLayout of(ui.Size? imageSize, Size viewport, BoxFit fit) {
    if (imageSize == null || imageSize.isEmpty || viewport.isEmpty) {
      return empty;
    }
    final fitted = applyBoxFit(fit, imageSize, viewport);
    final destination = Alignment.center.inscribe(fitted.destination, Offset.zero & viewport);
    final scale = imageSize.width <= 0 ? 0.0 : destination.width / imageSize.width;
    return _ImageViewportLayout(destination: destination, scale: scale);
  }

  /// 原图坐标矩形换算为局部坐标。
  Rect toLocal(Rect imageRect) {
    return Rect.fromLTWH(
      destination.left + imageRect.left * scale,
      destination.top + imageRect.top * scale,
      imageRect.width * scale,
      imageRect.height * scale,
    );
  }

  /// 原图坐标点换算为局部坐标。
  Offset pointToLocal(ui.Offset imagePoint) => destination.topLeft + imagePoint * scale;
}

/// 文字层叠色参数：图片背景颜色不可控，只能用低透明度叠色保证文字仍可辨认。
class OcrOverlayStyle {
  OcrOverlayStyle._();

  static const hoverFillAlpha = 0.14;
  static const hoverStrokeAlpha = 0.85;
  static const selectionFillAlpha = 0.35;
  static const selectionStrokeAlpha = 0.95;
}

class _OverlayPainter extends CustomPainter {
  _OverlayPainter({
    required this.imageSize,
    required this.fit,
    required this.lines,
    required this.hoveredIndex,
    required this.selection,
    required this.selectionColor,
    required this.showHoverHighlight,
  });

  final ui.Size imageSize;
  final BoxFit fit;
  final List<OcrLine> lines;
  final int? hoveredIndex;
  final List<List<List<ui.Offset>>> selection;
  final Color selectionColor;

  /// 悬浮行是否高亮；关闭后不绘制悬浮填充与描边。
  final bool showHoverHighlight;

  /// 绘制行悬浮提示与字符轮廓并集；共享边不重复描边，保留斜行上下沿。
  @override
  void paint(Canvas canvas, Size size) {
    if (imageSize.isEmpty || size.isEmpty) {
      return;
    }
    final layout = _ImageViewportLayout.of(imageSize, size, fit);
    if (layout.scale <= 0) {
      return;
    }
    // 先画行级悬浮提示，再画字符选区，选区始终覆盖在悬浮层之上。
    final hovered = hoveredIndex;
    if (showHoverHighlight && hovered != null && hovered >= 0 && hovered < lines.length) {
      final path = _pathOf(lines[hovered].polygon, layout);
      canvas.drawPath(
        path,
        Paint()..color = Colors.white.withValues(alpha: OcrOverlayStyle.hoverFillAlpha),
      );
      canvas.drawPath(
        path,
        Paint()
          ..color = Colors.white.withValues(alpha: OcrOverlayStyle.hoverStrokeAlpha)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2,
      );
    }
    if (selection.isEmpty) {
      return;
    }
    final fill = Paint()..color = selectionColor.withValues(alpha: OcrOverlayStyle.selectionFillAlpha);
    final stroke = Paint()
      ..color = selectionColor.withValues(alpha: OcrOverlayStyle.selectionStrokeAlpha)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0;
    for (final row in selection) {
      Path? outline;
      for (final polygon in row) {
        final path = _pathOf(polygon, layout);
        outline = outline == null ? path : Path.combine(PathOperation.union, outline, path);
      }
      if (outline != null) {
        canvas.drawPath(outline, fill);
        canvas.drawPath(outline, stroke);
      }
    }
  }

  /// 以 [layout] 将原图轮廓 [polygon] 转成局部绘制路径。
  Path _pathOf(List<ui.Offset> polygon, _ImageViewportLayout layout) {
    final path = Path();
    for (int i = 0; i < polygon.length; i++) {
      final point = layout.pointToLocal(polygon[i]);
      if (i == 0) {
        path.moveTo(point.dx, point.dy);
      } else {
        path.lineTo(point.dx, point.dy);
      }
    }
    path.close();
    return path;
  }

  /// 文字、布局源或高亮参数变化时更新绘制内容。
  @override
  bool shouldRepaint(covariant _OverlayPainter oldDelegate) {
    return oldDelegate.lines != lines ||
        oldDelegate.hoveredIndex != hoveredIndex ||
        oldDelegate.showHoverHighlight != showHoverHighlight ||
        oldDelegate.imageSize != imageSize ||
        oldDelegate.selection != selection ||
        oldDelegate.selectionColor != selectionColor;
  }
}
