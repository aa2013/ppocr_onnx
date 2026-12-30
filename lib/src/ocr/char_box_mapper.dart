import 'dart:ui' as ui;

import 'ctc_decoder.dart';
import 'image_preprocessor.dart';
import 'perspective.dart';

/// 把 CTC 响应位置映射为连续选择单元，而非精确字形轮廓。
///
/// 响应中心在识别张量中定位，相邻中心中点负责分配 blank 间隔；
/// 首尾与上下沿由不含识别扩窗的文字四边形限定。
class OcrCharMapper {
  OcrCharMapper._(this._warp, this._geometry);

  final PerspectiveWarp _warp;
  final RecGeometry _geometry;

  static const double _geometryTolerance = 1e-6;

  /// 为候选图坐标系中的识别窗 [quad] 创建映射器，退化几何返回 null。
  static OcrCharMapper? forQuad(List<ui.Offset> quad) {
    final RecGeometry geometry = OcrPreprocessor.recGeometryOf(quad);
    if (geometry.cropWidth <= 1 || geometry.cropHeight <= 1) {
      return null;
    }
    final ordered = orderQuadByYThenX(quad);
    final warp = PerspectiveWarp.forQuad(ordered, geometry.cropWidth, geometry.cropHeight);
    return warp == null ? null : OcrCharMapper._(warp, geometry);
  }

  /// 由 [timesteps] 个输出时间步中的 token 区间构造连续四边形。
  ///
  /// [textQuad] 与识别窗处于同一候选图坐标系，不包含识别上下文 padding。
  /// 无法形成有效切边时整行返回空列表，调用方保留行文本并按整行选择。
  List<List<ui.Offset>> quadsOf(List<DecodedChar> chars, {required int timesteps, required List<ui.Offset> textQuad}) {
    if (chars.isEmpty || timesteps <= 0 || textQuad.length != 4) {
      return const <List<ui.Offset>>[];
    }
    if (textQuad.any((point) => !point.dx.isFinite || !point.dy.isFinite)) {
      return const <List<ui.Offset>>[];
    }
    final text = orderQuadByYThenX(textQuad);
    final textSize = cropSizeOf(text);
    if (PerspectiveWarp.forQuad(text, textSize.width, textSize.height) == null) {
      return const <List<ui.Offset>>[];
    }
    final cropQuad = <ui.Offset>[for (final point in text) _warp.cropAt(point)];
    if (cropQuad.any((point) => !point.dx.isFinite || !point.dy.isFinite)) {
      return const <List<ui.Offset>>[];
    }

    final centers = <double>[];
    int previousEnd = 0;
    for (final char in chars) {
      final start = char.startStep;
      final end = char.endStep;
      if (char.text.isEmpty || start < previousEnd || start < 0 || end <= start || end > timesteps) {
        return const <List<ui.Offset>>[];
      }
      final double column = (start + end) * 0.5 * _geometry.outWidth / timesteps;
      if (column >= _geometry.copyWidth) {
        // 右侧张量补白不承载文字响应，不能夹取成重复或零面积单元。
        return const <List<ui.Offset>>[];
      }
      final boundaryX = OcrPreprocessor.cropXOfColumn(column, _geometry);
      centers.add(boundaryX * (_geometry.cropWidth - 1) / _geometry.cropWidth);
      previousEnd = end;
    }

    final top = <ui.Offset>[text[0]];
    final bottom = <ui.Offset>[text[3]];
    for (int i = 1; i < centers.length; i++) {
      final double x = (centers[i - 1] + centers[i]) * 0.5;
      final topPoint = _edgeAt(cropQuad[0], cropQuad[1], x);
      final bottomPoint = _edgeAt(cropQuad[3], cropQuad[2], x);
      if (topPoint == null || bottomPoint == null || bottomPoint.dy - topPoint.dy <= _geometryTolerance) {
        return const <List<ui.Offset>>[];
      }
      final sourceTop = _warp.sourceAt(topPoint.dx, topPoint.dy);
      final sourceBottom = _warp.sourceAt(bottomPoint.dx, bottomPoint.dy);
      if (!sourceTop.dx.isFinite || !sourceTop.dy.isFinite || !sourceBottom.dx.isFinite || !sourceBottom.dy.isFinite) {
        return const <List<ui.Offset>>[];
      }
      top.add(sourceTop);
      bottom.add(sourceBottom);
    }
    top.add(text[1]);
    bottom.add(text[2]);
    return <List<ui.Offset>>[
      for (int i = 0; i < chars.length; i++) <ui.Offset>[top[i], top[i + 1], bottom[i + 1], bottom[i]],
    ];
  }

  /// 在裁剪平面的边 [left]→[right] 上求列 [x] 的内点，不把越界响应挤到端点。
  static ui.Offset? _edgeAt(ui.Offset left, ui.Offset right, double x) {
    final double width = right.dx - left.dx;
    if (width <= _geometryTolerance) {
      return null;
    }
    final double ratio = (x - left.dx) / width;
    if (ratio <= _geometryTolerance || ratio >= 1 - _geometryTolerance) {
      return null;
    }
    return ui.Offset(x, left.dy + (right.dy - left.dy) * ratio);
  }
}
