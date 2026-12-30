import 'dart:math' as math;
import 'dart:ui' as ui;

import 'ctc_decoder.dart';
import 'ocr_geometry.dart';
import 'perspective.dart';

/// 一个分支检出的候选文本框。
class BranchBox {
  const BranchBox({
    required this.polygon,
    required this.score,
    required this.branchIndex,
    required this.branchName,
  });

  /// 原图坐标系下的四个角点。
  final List<ui.Offset> polygon;

  /// 检测模型的概率均值分。
  final double score;

  /// 命中该框的分支在配置列表中的下标。
  final int branchIndex;

  final String branchName;

  ui.Rect get bounds => OcrGeometry.boundsOf(polygon);
}

/// 合并后的识别区域：同一片文字在所有分支上的框收敛成一个区域。
class MergedRegion {
  MergedRegion({
    required this.polygon,
    required this.branches,
    required this.score,
    required this.textPolygon,
  });

  /// 识别窗（已含四周与行向外扩），原图坐标系。
  List<ui.Offset> polygon;

  /// 文字本身的外接多边形（未加识别窗 padding），原图坐标系。
  ///
  /// 对外展示文字位置时必须用它而不是 [polygon]：识别窗为了给识别模型留
  /// 上下文向四周扩过，纵向常比文字行高出一倍，画出来会盖住相邻行。
  List<ui.Offset> textPolygon;

  /// 贡献过这个区域的分支配置下标。
  final Set<int> branches;

  /// 成员框的检测分数最大值。
  double score;

  ui.Rect get bounds => OcrGeometry.boundsOf(polygon);

  /// 文字本身的外接矩形。
  ui.Rect get textBounds => OcrGeometry.boundsOf(textPolygon);
}

/// 候选合并参数。
class MergeConfig {
  const MergeConfig({
    this.iouThreshold = 0.30,
    this.containThreshold = 0.75,
    this.stitchSameLine = true,
    this.lineMinYOverlap = 0.55,
    this.lineMaxGapRatio = 0.80,
    this.lineMaxHeightDiffRatio = 0.45,
    this.lineMaxWidthRatio = 6.0,
    this.regionPadRatio = 0.30,
    this.regionPadLongRatio = 1.2,
  });

  final double iouThreshold;
  final double containThreshold;
  final bool stitchSameLine;
  final double lineMinYOverlap;
  final double lineMaxGapRatio;
  final double lineMaxHeightDiffRatio;
  final double lineMaxWidthRatio;
  final double regionPadRatio;
  final double regionPadLongRatio;
}

/// 把多分支的检出框合并成识别区域。
class BoxMerger {
  BoxMerger._();

  /// 跨分支去重：重合度高或包含度高的框只保留一个，但记住全部贡献分支。
  ///
  /// 同一行文字在 raw、2x、3x 三个分支上都会被检出，直接全送识别会得到
  /// 三份重复结果；去重同时保留下所有分支下标，供后续「每个区域在哪些
  /// 图上各识别一次」使用。
  static List<MergedRegion> merge(
    List<BranchBox> boxes,
    MergeConfig config,
  ) {
    // 分数高的先占位，避免碎片框把完整框挤掉。
    final List<BranchBox> sorted = List<BranchBox>.of(boxes)
      ..sort((BranchBox a, BranchBox b) => b.score.compareTo(a.score));

    final List<MergedRegion> regions = <MergedRegion>[];
    for (final BranchBox box in sorted) {
      MergedRegion? host;
      for (final MergedRegion region in regions) {
        final double iou = polygonIoU(box.polygon, region.polygon);
        final double contain = containmentRatio(box.polygon, region.polygon);
        if (iou >= config.iouThreshold || contain >= config.containThreshold) {
          host = region;
          break;
        }
      }
      if (host == null) {
        regions.add(MergedRegion(
          polygon: List<ui.Offset>.of(box.polygon),
          textPolygon: List<ui.Offset>.of(box.polygon),
          branches: <int>{box.branchIndex},
          score: box.score,
        ));
        continue;
      }
      host.branches.add(box.branchIndex);
      host.score = math.max(host.score, box.score);
      // 成员框共同确定包围范围，最小面积方向保留文字行的倾斜。
      host.polygon = _unionPolygon(host.polygon, box.polygon);
      host.textPolygon = _unionPolygon(host.textPolygon, box.polygon);
    }
    return regions;
  }

  /// 同一行的碎片拼接：DB 对行首「一」「、」这类细笔画响应弱，常常整行
  /// 被检成「半行 + 一个孤字」。拼回整行再识别，模型才有完整上下文。
  static List<MergedRegion> stitchSameLine(
    List<MergedRegion> regions,
    MergeConfig config,
  ) {
    if (!config.stitchSameLine) {
      return regions;
    }
    final List<MergedRegion> out = List<MergedRegion>.of(regions);
    bool changed = true;
    while (changed) {
      changed = false;
      for (int i = 0; i < out.length && !changed; i++) {
        for (int j = i + 1; j < out.length; j++) {
          if (!_sameLine(out[i].bounds, out[j].bounds, config)) {
            continue;
          }
          final MergedRegion a = out[i];
          final MergedRegion b = out[j];
          final MergedRegion merged = MergedRegion(
            polygon: _unionPolygon(a.polygon, b.polygon),
            textPolygon: _unionPolygon(a.textPolygon, b.textPolygon),
            branches: <int>{...a.branches, ...b.branches},
            score: math.max(a.score, b.score),
          );
          out
            ..removeAt(j)
            ..[i] = merged;
          changed = true;
          break;
        }
      }
    }
    return out;
  }

  /// 按文字四边形分行后从左到右排序，识别窗 padding 不参与阅读顺序。
  ///
  /// 同行判定只比较成员间的局部字带重叠，不让其他区域的大标题放宽容差；
  /// 桶内所有成员都需兼容，避免逐个偏移的区域把上下两行串成一行。
  static List<MergedRegion> sortReadingOrder(List<MergedRegion> regions) {
    final List<MergedRegion> byTop = List<MergedRegion>.of(regions)
      ..sort((a, b) => a.textBounds.center.dy.compareTo(b.textBounds.center.dy));
    final List<List<MergedRegion>> rows = <List<MergedRegion>>[];
    for (final MergedRegion region in byTop) {
      List<MergedRegion>? matchingRow;
      // 倾斜同行的远端片段可能晚于其他行出现，需要检查所有已有桶。
      for (final List<MergedRegion> row in rows) {
        if (row.every((member) => _sharesReadingRow(member.textPolygon, region.textPolygon))) {
          matchingRow = row;
          break;
        }
      }
      if (matchingRow == null) {
        rows.add(<MergedRegion>[region]);
      } else {
        matchingRow.add(region);
      }
    }
    final List<MergedRegion> sorted = <MergedRegion>[];
    for (final List<MergedRegion> row in rows) {
      row.sort((a, b) => a.textBounds.left.compareTo(b.textBounds.left));
      sorted.addAll(row);
    }
    return sorted;
  }

  /// [a]/[b] 必须在双方各自的行法向上都重叠，避免单向投影把远处异向文字归入旧行。
  static bool _sharesReadingRow(List<ui.Offset> a, List<ui.Offset> b) {
    return _overlapsReadingBand(a, b) && _overlapsReadingBand(b, a);
  }

  /// 把 [a]/[b] 投影到 [a] 的行法向，比较局部字高与纵向重叠。
  ///
  /// 长倾斜行的 AABB 高度包含行向升降，不能用作同行容差；退化框各自成行。
  static bool _overlapsReadingBand(List<ui.Offset> a, List<ui.Offset> b) {
    const double minimumOverlapRatio = 0.5;
    if (a.length != 4 || b.length != 4) {
      return false;
    }
    final List<ui.Offset> ordered = orderQuadByYThenX(a);
    final ui.Offset along = ordered[1] - ordered[0] + ordered[2] - ordered[3];
    final double length = along.distance;
    if (!length.isFinite || length <= 0) {
      return false;
    }
    final ui.Offset normal = ui.Offset(-along.dy / length, along.dx / length);
    final List<ui.Offset> first = <ui.Offset>[
      for (final point in a) ui.Offset(0, point.dx * normal.dx + point.dy * normal.dy),
    ];
    final List<ui.Offset> second = <ui.Offset>[
      for (final point in b) ui.Offset(0, point.dx * normal.dx + point.dy * normal.dy),
    ];
    final ui.Rect firstBand = OcrGeometry.boundsOf(first);
    final ui.Rect secondBand = OcrGeometry.boundsOf(second);
    final double shortHeight = math.min(firstBand.height, secondBand.height);
    if (!shortHeight.isFinite || shortHeight <= 0) {
      return false;
    }
    final double overlap = math.min(firstBand.bottom, secondBand.bottom) - math.max(firstBand.top, secondBand.top);
    final double centerDistance = (firstBand.center.dy - secondBand.center.dy).abs();
    return overlap >= shortHeight * minimumOverlapRatio && centerDistance <= shortHeight * minimumOverlapRatio;
  }

  /// 构造识别窗：优先取最贴合字带的成员框，四周与行向外扩。
  ///
  /// 检测框紧贴笔画时，模型看不到字的上下沿与行首行尾，外扩能补回这部分
  /// 上下文；行向（长边方向）多给一截，是为了把 DB 漏掉的退字重新纳入。
  static List<ui.Offset> buildRecognitionWindow(
    MergedRegion region,
    MergeConfig config,
    int imageWidth,
    int imageHeight,
  ) {
    final List<ui.Offset> ordered = orderQuadByYThenX(region.polygon);
    if (ordered.length != 4) {
      return const <ui.Offset>[];
    }
    final double width = math.max((ordered[1] - ordered[0]).distance, (ordered[2] - ordered[3]).distance);
    final double height = math.max((ordered[3] - ordered[0]).distance, (ordered[2] - ordered[1]).distance);
    // 外扩量按文字局部边长计算，倾斜行的轴对齐包围盒高度不代表字高。
    final double shortSide = math.min(width, height);
    final double pad = shortSide * config.regionPadRatio;
    final double horizontal = width >= height ? shortSide * config.regionPadLongRatio : 0;
    final double vertical = height > width ? shortSide * config.regionPadLongRatio : 0;
    return padPolygon(
      ordered,
      pad,
      imageWidth,
      imageHeight,
      extraX: horizontal,
      extraY: vertical,
    );
  }

  /// 求成员框 [a]/[b] 的最小面积包围框，合并碎片时保留文字行的倾斜方向。
  static List<ui.Offset> _unionPolygon(List<ui.Offset> a, List<ui.Offset> b) {
    final List<ui.Offset> merged = OcrGeometry.minAreaRect(<ui.Offset>[...a, ...b]);
    return orderQuadByYThenX(merged);
  }

  /// 判断两个区域是否属于同一行且间隔够近。
  static bool _sameLine(ui.Rect a, ui.Rect b, MergeConfig config) {
    final double hA = math.max(a.height, 1);
    final double hB = math.max(b.height, 1);
    final double shortSide = math.min(hA, hB);
    final double longSide = math.max(hA, hB);
    if (shortSide / longSide < 1 - config.lineMaxHeightDiffRatio) {
      return false;
    }
    // 行内向：竖直重叠比例要够。
    final double overlap =
        math.min(a.bottom, b.bottom) - math.max(a.top, b.top);
    if (overlap / shortSide < config.lineMinYOverlap) {
      return false;
    }
    // 横向：间隙不能超过字高的若干倍。
    final double gap = math.max(a.left, b.left) - math.min(a.right, b.right);
    if (gap > shortSide * config.lineMaxGapRatio) {
      return false;
    }
    // 拼出来的行不能长到离谱，否则会把两段不相干的文字粘在一起。
    final double unionWidth =
        math.max(a.right, b.right) - math.min(a.left, b.left);
    return unionWidth <= shortSide * config.lineMaxWidthRatio;
  }
}

/// 候选识别结果及其打分，用于在一行文字的多个变体之间择优。
class RecognizeCandidate {
  const RecognizeCandidate({
    required this.text,
    required this.confidence,
    required this.label,
    required this.scale,
    required this.enhanced,
    required this.chars,
    required this.quad,
    required this.timesteps,
  });

  final String text;
  final double confidence;
  final String label;
  final double scale;
  final bool enhanced;

  /// 该候选解出的逐字符时间步区间，用于择优后生成字符框。
  final List<DecodedChar> chars;

  /// 识别窗在候选图坐标系下的四边形。
  final List<ui.Offset> quad;

  /// 识别输出的时间步总数，字符框按它换算回输入列。
  final int timesteps;
}

/// 择优打分。
///
/// 核心是「几何契合度」：区域长短边比给出这行文字**应当**有多少个 em，
/// 识别结果估算出的 em 数与之越接近，说明读全了；少读字或多读乱码都会
/// 让 fill 偏离 1。纯置信度不可靠 —— PP-OCR 的 CTC 置信度极易饱和，
/// 读错的行也常常给出 0.99。
double scoreVariant(
  RecognizeCandidate candidate,
  double regionLong,
  double regionShort,
) {
  const double rawCropBonus = 2.0;
  const double fillTolerance = 0.10;
  const double maxPenalty = 5.0;

  final double expectedEm = regionLong / math.max(1.0, regionShort);
  if (expectedEm <= 0.5) {
    // 区域近似一个点（竖排单字），退回「长度 × 置信度」。
    return candidate.text.length * math.max(candidate.confidence, 0.05);
  }
  final double actualEm = estimateTextWidthInEm(candidate.text);
  final double fill = actualEm / expectedEm;
  final double deviation = (fill - 1.0).abs();
  final double penalty = deviation <= fillTolerance
      ? 0.0
      : math.min(deviation - fillTolerance, maxPenalty);
  final double geometry = (5.0 - penalty) +
      0.05 * candidate.confidence +
      0.001 * candidate.text.length;
  // 原像素优先：二次二值化会偶发多吐/少吐字；平局时更高的放大倍数更可靠。
  return geometry +
      (candidate.enhanced ? 0.0 : rawCropBonus) +
      0.001 * candidate.scale;
}
