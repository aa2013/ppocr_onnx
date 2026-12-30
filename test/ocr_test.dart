import 'dart:typed_data';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:ppocr_onnx/src/ocr/ctc_decoder.dart';
import 'package:ppocr_onnx/src/ocr/char_box_mapper.dart';
import 'package:ppocr_onnx/src/ocr/ocr_engine.dart';
import 'package:ppocr_onnx/src/ocr/branch_preprocessor.dart';
import 'package:ppocr_onnx/src/ocr/db_postprocess.dart';
import 'package:ppocr_onnx/src/ocr/image_preprocessor.dart';
import 'package:ppocr_onnx/src/ocr/ocr_geometry.dart';
import 'package:ppocr_onnx/src/ocr/perspective.dart';
import 'package:ppocr_onnx/src/ocr/result_merger.dart';

// 坐标容差只吸收双精度透视求解误差，不容纳像素级偏移。
const double _geometryTolerance = 1e-6;
const double _scalarTolerance = 1e-9;

const List<ui.Offset> _projectiveWindowCorners = <ui.Offset>[
  ui.Offset(0, 0), ui.Offset(1, 0), ui.Offset(1, 1), ui.Offset(0, 1),
];
const List<ui.Offset> _projectiveTextCorners = <ui.Offset>[
  ui.Offset(0.10, 0.20), ui.Offset(0.90, 0.30), ui.Offset(0.85, 0.80), ui.Offset(0.15, 0.75),
];
const List<DecodedChar> _projectiveResponses = <DecodedChar>[
  DecodedChar(text: '甲', startStep: 1, endStep: 3, confidence: 1),
  DecodedChar(text: '乙', startStep: 8, endStep: 12, confidence: 1),
  DecodedChar(text: '丙', startStep: 15, endStep: 17, confidence: 1),
];
const int _testTimesteps = 20;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('快速模式仅用原图，高精度保留五分支', () {
    final engine = OcrEngine();
    expect(engine.branchesFor(OcrMode.fast).map((b) => b.kind),
        <OcrBranchKind>[OcrBranchKind.raw]);
    expect(engine.branchesFor(OcrMode.accurate), OcrBranch.surveillance);
    expect(engine.branchesFor(OcrMode.accurate), hasLength(5));
  });


  test('从指定路径读取字典字符', () async {
    final CtcDecoder decoder = await CtcDecoder.load(File('test/fixtures/dict.txt').absolute.path);
    // 独立夹具验证字典读取，不要求下载真实模型。
    expect(decoder.dictionarySize, 3);
  });

  test('检测输入按 BGR 归一化且尺寸对齐 32', () {
    final img.Image image = img.Image(width: 1000, height: 500);
    img.fill(image, color: img.ColorRgb8(0, 0, 255));
    final DetInput input = OcrPreprocessor.buildDetInput(image);

    expect(input.width % 32, 0);
    expect(input.height % 32, 0);
    expect(input.data.length, input.width * input.height * 3);
    // 纯蓝像素 (R=0,G=0,B=255)：BGR 首通道为 B，第二个通道为 G。
    final int plane = input.width * input.height;
    expect(input.data[0], closeTo((1 - 0.485) / 0.229, 0.01));
    expect(input.data[plane], closeTo((0 - 0.456) / 0.224, 0.01));
    expect(input.scaleX, closeTo(1000 / input.width, 1e-9));
    expect(input.scaleY, closeTo(500 / input.height, 1e-9));
  });

  test('检测坐标只反转有效图缩放，右下补白不改变比例', () {
    // 第一组包含非整数缩放与高度补白；另两组隔离仅补白和无需补白的路径。
    const cases = <({int width, int height, int resizedWidth, int resizedHeight, int inputWidth, int inputHeight})>[
      (width: 1124, height: 750, resizedWidth: 960, resizedHeight: 641, inputWidth: 960, inputHeight: 672),
      (width: 101, height: 67, resizedWidth: 101, resizedHeight: 67, inputWidth: 128, inputHeight: 96),
      (width: 960, height: 640, resizedWidth: 960, resizedHeight: 640, inputWidth: 960, inputHeight: 640),
    ];
    for (final sample in cases) {
      final image = img.Image(width: sample.width, height: sample.height);
      final input = OcrPreprocessor.buildDetInput(image);
      expect(input.width, sample.inputWidth, reason: '$sample');
      expect(input.height, sample.inputHeight, reason: '$sample');
      expect(input.scaleX, closeTo(sample.width / sample.resizedWidth, _scalarTolerance));
      expect(input.scaleY, closeTo(sample.height / sample.resizedHeight, _scalarTolerance));
      expect(sample.resizedWidth * input.scaleX, closeTo(sample.width, _geometryTolerance));
      expect(sample.resizedHeight * input.scaleY, closeTo(sample.height, _geometryTolerance));
      final plane = input.width * input.height;
      final lastImagePixel = (sample.resizedHeight - 1) * input.width + sample.resizedWidth - 1;
      for (int channel = 0; channel < OcrPreprocessor.detMean.length; channel++) {
        final mean = OcrPreprocessor.detMean[channel];
        final std = OcrPreprocessor.detStd[channel];
        expect(input.data[channel * plane + lastImagePixel], closeTo(-mean / std, _geometryTolerance));
        if (sample.resizedWidth < input.width) {
          expect(input.data[channel * plane + sample.resizedWidth], closeTo((1 - mean) / std, _geometryTolerance));
        }
        if (sample.resizedHeight < input.height) {
          final firstBottomPadding = channel * plane + sample.resizedHeight * input.width;
          expect(input.data[firstBottomPadding], closeTo((1 - mean) / std, _geometryTolerance));
        }
      }
    }
  });

  test('DB 后处理从合成概率图提取并外扩文本框', () {
    const int width = 64;
    const int height = 64;
    final List<double> prob = List<double>.filled(width * height, 0);
    for (int y = 27; y < 37; y++) {
      for (int x = 17; x < 47; x++) {
        prob[y * width + x] = 1.0;
      }
    }

    final List<List<Offset>> boxes = DbPostprocessor.extractBoxes(
      Float32List.fromList(prob),
      width,
      height,
      scaleX: 1,
      scaleY: 1,
    );

    expect(boxes.length, 1);
    final List<Offset> box = boxes.first;
    expect(box.length, 4);

    final List<double> xs = box.map((Offset p) => p.dx).toList()..sort();
    final List<double> ys = box.map((Offset p) => p.dy).toList()..sort();
    // unclip 后应比原始 30x10 更大，中心保持在 (32, 32) 附近。
    expect(xs.last - xs.first, greaterThan(30));
    expect(ys.last - ys.first, greaterThan(10));
    expect((xs.first + xs.last) / 2, closeTo(32, 2));
    expect((ys.first + ys.last) / 2, closeTo(32, 2));
    expect(xs.first, greaterThanOrEqualTo(0));
    expect(ys.first, greaterThanOrEqualTo(0));
  });

  test('识别输入宽度按文本真实宽高比扩展，不压缩长文本', () {
    final img.Image image = img.Image(width: 400, height: 40);
    img.fill(image, color: img.ColorRgb8(255, 255, 255));

    // 宽高比 40 的长文本，宽度应扩展到 48*40 的量级而非被压到 320。
    final List<Offset> quad = <Offset>[
      const Offset(0, 10),
      const Offset(400, 10),
      const Offset(400, 30),
      const Offset(0, 30),
    ];
    final int width = OcrPreprocessor.recOutputWidth(quad);
    expect(width, 960);

    final Float32List data = OcrPreprocessor.buildRecInput(image, quad);
    expect(data.length, 3 * 48 * width);
    // 白色像素归一化后落在 [-1,1] 的上界。
    expect(data[0], closeTo(1.0, 1e-6));
  });

  test('CTC 解码合并重复并丢弃空白', () {
    // 类别 0=blank，1='!'，2='"'；序列 blank,!,!,blank,",! 应解出 '!"!'。
    final CtcDecoder decoder = CtcDecoder(<String>['!', '"']);
    final Float32List probs = Float32List.fromList(<double>[
      0.9, 0.05, 0.05, // blank
      0.1, 0.8, 0.1, // !
      0.1, 0.8, 0.1, // ! 连续重复，应被合并
      0.9, 0.05, 0.05, // blank
      0.1, 0.05, 0.85, // "
      0.1, 0.8, 0.1, // !
    ]);
    final DecodedText decoded = decoder.decode(probs, 6, 3);
    expect(decoded.text, '!"!');
    expect(decoded.confidence, greaterThan(0.7));
  });

  test('直接读取插件数值视图与原 Float32 路径的 CTC 文字和置信度一致', () {
    final decoder = CtcDecoder(<String>['甲', '乙']);
    // 覆盖空白、连续重复、重复间空白、空格和最高值并列。
    const classes = 4;
    final original = Float32List.fromList(<double>[
      0.9, 0.02, 0.03, 0.05,
      0.1, 0.7, 0.1, 0.1,
      0.1, 0.7, 0.1, 0.1,
      0.9, 0.02, 0.03, 0.05,
      0.1, 0.7, 0.1, 0.1,
      0.1, 0.1, 0.1, 0.7,
      0.1, 0.1, 0.7, 0.1,
      0.0, 0.5, 0.5, 0.0,
    ]);
    // 插件返回 Float32 数值提升后的 Dart double；模拟相同的原始列表。
    final List<dynamic> raw = original.toList();
    final legacy = decoder.decode(Float32List.fromList(raw.cast<double>()),
        original.length ~/ classes, classes);
    final direct = decoder.decode(raw.cast<num>(), raw.length ~/ classes, classes);
    expect(direct.text, '甲甲 乙甲');
    expect(direct.text, legacy.text);
    expect(direct.confidence, legacy.confidence);
    expect(decoder.decode(<num>[], 0, classes).text, isEmpty);
  });

  test('CTC 解码记录每个字符的时间步区间', () {
    // 类别 0=blank，1='!'，2='"'；每个字符占据连续时间步时区间应被合并。
    final CtcDecoder decoder = CtcDecoder(<String>['!', '"']);
    final Float32List probs = Float32List.fromList(<double>[
      0.9, 0.05, 0.05, // blank
      0.1, 0.8, 0.1, // ! 起始
      0.1, 0.7, 0.2, // ! 延续，区间扩展到 [1,3)
      0.9, 0.05, 0.05, // blank
      0.1, 0.05, 0.85, // " 起始
    ]);
    final DecodedText decoded = decoder.decode(probs, 5, 3);
    expect(decoded.text, '!"');
    expect(decoded.chars, hasLength(2));
    expect(decoded.chars[0].text, '!');
    expect(decoded.chars[0].startStep, 1);
    expect(decoded.chars[0].endStep, 3);
    expect(decoded.chars[0].confidence, closeTo(0.75, 1e-9));
    expect(decoded.chars[1].text, '"');
    expect(decoded.chars[1].startStep, 4);
    expect(decoded.chars[1].endStep, 5);
  });

  test('字符时间步在空白插入重复字符时重新开始区间', () {
    final CtcDecoder decoder = CtcDecoder(<String>['甲']);
    final Float32List probs = Float32List.fromList(<double>[
      0.1, 0.9, // 甲
      0.9, 0.1, // blank 分隔，同一字符需要重新输出
      0.1, 0.9, // 甲
    ]);
    final DecodedText decoded = decoder.decode(probs, 3, 2);
    expect(decoded.text, '甲甲');
    expect(decoded.chars.map((c) => [c.startStep, c.endStep]), [
      [0, 1],
      [2, 3],
    ]);
  });

  test('识别列以有效 copyWidth 还原像素边界并保留小数', () {
    final wide = _rectQuad(0, 0, 100, 20);
    final wideGeometry = OcrPreprocessor.recGeometryOf(wide);
    expect(wideGeometry.cropWidth, 100);
    expect(wideGeometry.cropHeight, 20);
    expect(wideGeometry.scaledWidth, 240);
    expect(wideGeometry.outWidth, 240);
    expect(wideGeometry.copyWidth, 240);
    expect(OcrPreprocessor.cropXOfColumn(120.5, wideGeometry), closeTo(120.5 * 100 / 240, _scalarTolerance));

    // 极窄识别窗的有效列仅 5 列，剩余 27 列是右侧补白，不属于文字。
    final narrowGeometry = OcrPreprocessor.recGeometryOf(_rectQuad(0, 0, 5, 48));
    expect(narrowGeometry.scaledWidth, 5);
    expect(narrowGeometry.outWidth, OcrPreprocessor.recMinInputWidth);
    expect(narrowGeometry.copyWidth, 5);
    expect(OcrPreprocessor.cropXOfColumn(2.5, narrowGeometry), closeTo(2.5, _scalarTolerance));
    expect(OcrPreprocessor.cropXOfColumn(20, narrowGeometry), closeTo(5, _scalarTolerance));
    expect(OcrPreprocessor.cropXOfColumn(-5, narrowGeometry), 0);
  });

  test('非均匀 CTC 响应以相邻中心中点切分而非字符数等分', () {
    final quad = _rectQuad(0, 0, 240, 48);
    final mapper = OcrCharMapper.forQuad(quad);
    expect(mapper, isNotNull);
    const timesteps = 24;
    const chars = <DecodedChar>[
      DecodedChar(text: 'a', startStep: 1, endStep: 3, confidence: 1),
      DecodedChar(text: 'b', startStep: 7, endStep: 8, confidence: 1),
      DecodedChar(text: 'c', startStep: 18, endStep: 22, confidence: 1),
    ];
    final quads = mapper!.quadsOf(chars, timesteps: timesteps, textQuad: quad);

    // 响应中心为 2、7.5、20，边界为 4.75、13.75 步；CTC 仅提供近似单元。
    // 张量列先还原 pixel boundary，再乘 (cropWidth-1)/cropWidth 才能输入 warp。
    const boundaries = <double>[0, 47.5, 137.5, 240];
    expect(quads, hasLength(chars.length));
    for (int i = 0; i < chars.length; i++) {
      _expectQuadClose(quads[i], _rectQuad(boundaries[i], 0, boundaries[i + 1], 48));
    }
    _expectCellsCover(quads, quad);
  });

  test('长 blank、重复空格和多码位 token 保留各自响应区间与几何单元', () {
    // 字典类别为 1=甲、2=多码位 token、3=空格；blank 间隔不能被当成字符响应。
    const timesteps = 32;
    final classes = List<int>.filled(timesteps, CtcDecoder.blankIndex);
    classes.fillRange(1, 3, 1);
    classes.fillRange(10, 12, 3);
    classes[18] = 3;
    classes.fillRange(27, 30, 2);
    final decoded = _decodeClasses(<String>['甲', '\u{1f469}\u200d\u{1f4bb}'], classes);
    expect(decoded.text, '甲  \u{1f469}\u200d\u{1f4bb}');
    expect(decoded.chars.map((item) => item.text), <String>['甲', ' ', ' ', '\u{1f469}\u200d\u{1f4bb}']);
    expect(decoded.chars.map((item) => <int>[item.startStep, item.endStep]), <List<int>>[
      <int>[1, 3], <int>[10, 12], <int>[18, 19], <int>[27, 30],
    ]);
    final quad = _rectQuad(0, 0, 320, 48);
    final mapper = OcrCharMapper.forQuad(quad)!;
    final quads = mapper.quadsOf(decoded.chars, timesteps: timesteps, textQuad: quad);
    const boundaries = <double>[0, 65, 147.5, 235, 320];
    expect(quads, hasLength(decoded.chars.length));
    for (int i = 0; i < decoded.chars.length; i++) {
      _expectQuadClose(quads[i], _rectQuad(boundaries[i], 0, boundaries[i + 1], 48));
    }
    _expectCellsCover(quads, quad);
  });

  test('字符单元覆盖 textQuad 而非识别窗且不重分配响应中心', () {
    final recognitionQuad = _rectQuad(0, 0, 200, 80);
    final textQuad = _rectQuad(20, 20, 180, 60);
    final mapper = OcrCharMapper.forQuad(recognitionQuad)!;
    const chars = <DecodedChar>[
      DecodedChar(text: 'a', startStep: 1, endStep: 3, confidence: 1),
      DecodedChar(text: 'b', startStep: 11, endStep: 15, confidence: 1),
    ];
    final quads = mapper.quadsOf(chars, timesteps: _testTimesteps, textQuad: textQuad);

    // 识别窗宽 200，中心 2、13 的中点是 7.5 步，故分界在 x=75 而非文字框中心 100。
    expect(quads, hasLength(chars.length));
    _expectQuadClose(quads[0], _rectQuad(20, 20, 75, 60));
    _expectQuadClose(quads[1], _rectQuad(75, 20, 180, 60));
    _expectCellsCover(quads, textQuad);
  });

  test('窄图有效响应使用 copyWidth 且补白响应整行降级', () {
    final quad = _rectQuad(10, 20, 15, 68);
    final mapper = OcrCharMapper.forQuad(quad)!;
    const valid = <DecodedChar>[
      DecodedChar(text: '甲', startStep: 0, endStep: 1, confidence: 1),
      DecodedChar(text: '乙', startStep: 2, endStep: 3, confidence: 1),
    ];
    final quads = mapper.quadsOf(valid, timesteps: 32, textQuad: quad);
    expect(quads, hasLength(valid.length));
    _expectQuadClose(quads[0], _rectQuad(10, 20, 11.5, 68));
    _expectQuadClose(quads[1], _rectQuad(11.5, 20, 15, 68));
    _expectCellsCover(quads, quad);

    // 即使只有一个 token，落在张量补白中的中心也不能直接返回文字框。
    const padding = DecodedChar(text: '伪', startStep: 10, endStep: 12, confidence: 1);
    expect(mapper.quadsOf(const <DecodedChar>[padding], timesteps: 32, textQuad: quad), isEmpty);
    expect(mapper.quadsOf(<DecodedChar>[valid.first, padding], timesteps: 32, textQuad: quad), isEmpty);

    final image = img.Image(width: 20, height: 80);
    final data = OcrPreprocessor.buildRecInput(image, quad);
    const plane = OcrPreprocessor.recMinInputWidth * OcrPreprocessor.recInputHeight;
    for (int channel = 0; channel < 3; channel++) {
      expect(data[channel * plane + 4], closeTo(-1, _geometryTolerance));
      expect(data[channel * plane + 5], closeTo(1, _geometryTolerance));
      expect(data[channel * plane + OcrPreprocessor.recMinInputWidth - 1], closeTo(1, _geometryTolerance));
    }
  });

  test('超长图压缩完整 crop 到 2048 有效列而不是截取前半行', () {
    const cropWidth = OcrPreprocessor.recMaxInputWidth * 2;
    const cropHeight = OcrPreprocessor.recInputHeight;
    final quad = _rectQuad(0, 0, cropWidth.toDouble(), cropHeight.toDouble());
    final geometry = OcrPreprocessor.recGeometryOf(quad);
    expect(geometry.cropWidth, cropWidth);
    expect(geometry.scaledWidth, cropWidth);
    expect(geometry.outWidth, OcrPreprocessor.recMaxInputWidth);
    expect(geometry.copyWidth, OcrPreprocessor.recMaxInputWidth);
    expect(OcrPreprocessor.cropXOfColumn(1536.5, geometry), closeTo(3073, _scalarTolerance));
    expect(OcrPreprocessor.cropXOfColumn(2048, geometry), closeTo(cropWidth, _scalarTolerance));

    // 尾部四分之一涂白：截断实现的末列仍为黑色，完整横向缩放的末列则为白色。
    final image = img.Image(width: cropWidth + 1, height: cropHeight + 1);
    img.fillRect(image, x1: cropWidth * 3 ~/ 4, y1: 0, x2: cropWidth, y2: cropHeight, color: img.ColorRgb8(255, 255, 255));
    final data = OcrPreprocessor.buildRecInput(image, quad);
    final plane = geometry.outWidth * cropHeight;
    for (int channel = 0; channel < 3; channel++) {
      expect(data[channel * plane], closeTo(-1, _geometryTolerance));
      expect(data[channel * plane + geometry.outWidth - 1], closeTo(1, _geometryTolerance));
    }
    const chars = <DecodedChar>[
      DecodedChar(text: '首', startStep: 0, endStep: 512, confidence: 1),
      DecodedChar(text: '尾', startStep: 1536, endStep: 2048, confidence: 1),
    ];
    final mapper = OcrCharMapper.forQuad(quad)!;
    final quads = mapper.quadsOf(chars, timesteps: OcrPreprocessor.recMaxInputWidth, textQuad: quad);
    expect(quads, hasLength(chars.length));
    _expectQuadClose(quads[0], _rectQuad(0, 0, 2048, 48));
    _expectQuadClose(quads[1], _rectQuad(2048, 0, 4096, 48));
    _expectCellsCover(quads, quad);
  });

  test('透视切分取投影文字框上下边交点且保留首尾与共享边', () {
    // 独立解析投影给出源图坐标，避免用被测 warp 自己计算期望几何。
    final recognitionQuad = _projectQuad(_projectiveWindowCorners);
    const projectedText = _projectiveTextCorners;
    final textQuad = _projectQuad(projectedText);
    final geometry = OcrPreprocessor.recGeometryOf(recognitionQuad);
    expect(geometry.outWidth, geometry.copyWidth);
    final warp = PerspectiveWarp.forQuad(recognitionQuad, geometry.cropWidth, geometry.cropHeight)!;
    for (int i = 0; i < textQuad.length; i++) {
      final cropPoint = warp.cropAt(textQuad[i]);
      expect(cropPoint.dx, closeTo(projectedText[i].dx * (geometry.cropWidth - 1), _geometryTolerance));
      expect(cropPoint.dy, closeTo(projectedText[i].dy * (geometry.cropHeight - 1), _geometryTolerance));
      _expectPointClose(warp.sourceAt(cropPoint.dx, cropPoint.dy), textQuad[i]);
    }

    const chars = _projectiveResponses;
    final mapper = OcrCharMapper.forQuad(recognitionQuad)!;
    final quads = mapper.quadsOf(chars, timesteps: _testTimesteps, textQuad: textQuad);
    expect(quads, hasLength(chars.length));
    // 中心 2、10、16 的中点对应归一化 crop x=0.30、0.65。
    const cuts = <double>[0.30, 0.65];
    for (int i = 0; i < cuts.length; i++) {
      final u = cuts[i];
      final topV = 0.20 + (u - 0.10) / (0.90 - 0.10) * (0.30 - 0.20);
      final bottomV = 0.75 + (u - 0.15) / (0.85 - 0.15) * (0.80 - 0.75);
      _expectPointClose(quads[i][1], _projectivePoint(u, topV));
      _expectPointClose(quads[i][2], _projectivePoint(u, bottomV));
    }
    _expectCellsCover(quads, textQuad);
  });

  test('透视字符几何对整体平移等变', () {
    final recognitionQuad = _projectQuad(_projectiveWindowCorners);
    final textQuad = _projectQuad(_projectiveTextCorners);
    const chars = _projectiveResponses;
    final mapper = OcrCharMapper.forQuad(recognitionQuad)!;
    final original = mapper.quadsOf(chars, timesteps: _testTimesteps, textQuad: textQuad);
    expect(original, hasLength(chars.length));
    for (final shift in <ui.Offset>[const ui.Offset(137.25, 63.5), const ui.Offset(-57.75, -41.25)]) {
      final shiftedRecognition = _transformQuad(recognitionQuad, shift: shift);
      final shiftedText = _transformQuad(textQuad, shift: shift);
      final shiftedMapper = OcrCharMapper.forQuad(shiftedRecognition)!;
      final shifted = shiftedMapper.quadsOf(chars, timesteps: _testTimesteps, textQuad: shiftedText);
      expect(shifted, hasLength(original.length));
      for (int i = 0; i < original.length; i++) {
        _expectQuadClose(shifted[i], _transformQuad(original[i], shift: shift));
      }
      _expectCellsCover(shifted, shiftedText);
    }
  });

  test('透视 1x 2x 3x 候选回原图后边界一致', () {
    final recognitionQuad = _projectQuad(_projectiveWindowCorners);
    final textQuad = _projectQuad(_projectiveTextCorners);
    const chars = _projectiveResponses;
    final mapper = OcrCharMapper.forQuad(recognitionQuad)!;
    final original = mapper.quadsOf(chars, timesteps: _testTimesteps, textQuad: textQuad);
    expect(original, hasLength(chars.length));
    for (final scale in <double>[1, 2, 3]) {
      final scaledRecognition = _transformQuad(recognitionQuad, scale: scale);
      final scaledText = _transformQuad(textQuad, scale: scale);
      final geometry = OcrPreprocessor.recGeometryOf(scaledRecognition);
      expect(geometry.copyWidth, geometry.outWidth);
      final scaledMapper = OcrCharMapper.forQuad(scaledRecognition)!;
      final scaled = scaledMapper.quadsOf(chars, timesteps: _testTimesteps, textQuad: scaledText);
      expect(scaled, hasLength(original.length));
      // crop 尺寸虽离散，未补白时 outWidth/copyWidth 为 1，像素边界与索引换算抵消。
      // 此处仅允许透视求解的浮点误差，不可用放宽容差掩盖半像素或比例错误。
      for (int i = 0; i < original.length; i++) {
        _expectQuadClose(_transformQuad(scaled[i], scale: 1 / scale), original[i]);
      }
    }
  });

  test('窄图 1x 2x 3x 的离散有效列误差有解析上界', () {
    final recognitionQuad = _rectQuad(0, 0, 21.7, 47.3);
    const chars = <DecodedChar>[
      DecodedChar(text: '甲', startStep: 2, endStep: 3, confidence: 1),
      DecodedChar(text: '乙', startStep: 8, endStep: 9, confidence: 1),
      DecodedChar(text: '丙', startStep: 16, endStep: 17, confidence: 1),
    ];
    const cuts = <double>[5.5, 12.5];
    const expectedCopyWidths = <int>[21, 21, 22];
    for (int index = 0; index < expectedCopyWidths.length; index++) {
      final scale = (index + 1).toDouble();
      final quad = _transformQuad(recognitionQuad, scale: scale);
      final geometry = OcrPreprocessor.recGeometryOf(quad);
      expect(geometry.copyWidth, expectedCopyWidths[index]);
      expect(geometry.outWidth, OcrPreprocessor.recMinInputWidth);
      final mapper = OcrCharMapper.forQuad(quad)!;
      final quads = mapper.quadsOf(chars, timesteps: 32, textQuad: quad);
      expect(quads, hasLength(chars.length));
      for (int i = 0; i < cuts.length; i++) {
        final normalizedX = quads[i][1].dx / scale;
        final expectedX = 21.7 * cuts[i] / expectedCopyWidths[index];
        expect(normalizedX, closeTo(expectedX, _geometryTolerance));
        // 缩放后离散 copyWidth 从 21 到 22，差值严格由 1/copyWidth 的变化给出。
        // 这是量化导致的可计算误差，不是允许任意像素漂移的宽松容差。
        final baselineX = 21.7 * cuts[i] / expectedCopyWidths.first;
        final quantizationBound = 21.7 * cuts[i] * (1 / expectedCopyWidths[index] - 1 / expectedCopyWidths.first).abs();
        expect((normalizedX - baselineX).abs(), lessThanOrEqualTo(quantizationBound + _geometryTolerance));
      }
      _expectCellsCover(quads, quad);
    }
  });

  test('单 token 返回原 textQuad 但仍验证时间区间', () {
    final recognitionQuad = _rectQuad(0, 0, 200, 80);
    const textQuad = <ui.Offset>[
      ui.Offset(20, 20), ui.Offset(180, 25), ui.Offset(175, 65), ui.Offset(25, 60),
    ];
    final mapper = OcrCharMapper.forQuad(recognitionQuad)!;
    const chars = <DecodedChar>[
      DecodedChar(text: '\u{1f469}\u200d\u{1f4bb}', startStep: 3, endStep: 7, confidence: 1),
    ];
    final quads = mapper.quadsOf(chars, timesteps: _testTimesteps, textQuad: textQuad);
    expect(quads, hasLength(1));
    _expectQuadClose(quads.single, textQuad);
  });

  test('非法时间区间、空 token 与乱序响应整行降级而非生成伪框', () {
    final quad = _rectQuad(0, 0, 240, 48);
    final mapper = OcrCharMapper.forQuad(quad)!;
    const valid = DecodedChar(text: '甲', startStep: 1, endStep: 3, confidence: 1);
    const invalidChars = <String, List<DecodedChar>>{
      '负起点': <DecodedChar>[DecodedChar(text: '甲', startStep: -1, endStep: 1, confidence: 1)],
      '空区间': <DecodedChar>[DecodedChar(text: '甲', startStep: 2, endStep: 2, confidence: 1)],
      '反向区间': <DecodedChar>[DecodedChar(text: '甲', startStep: 5, endStep: 3, confidence: 1)],
      '越过总步数': <DecodedChar>[DecodedChar(text: '甲', startStep: 19, endStep: 21, confidence: 1)],
      '空 token': <DecodedChar>[DecodedChar(text: '', startStep: 1, endStep: 3, confidence: 1)],
      '后继空 token': <DecodedChar>[valid, DecodedChar(text: '', startStep: 4, endStep: 6, confidence: 1)],
      '乱序区间': <DecodedChar>[
        DecodedChar(text: '甲', startStep: 8, endStep: 10, confidence: 1), valid,
      ],
      '重叠区间': <DecodedChar>[
        valid, DecodedChar(text: '乙', startStep: 2, endStep: 6, confidence: 1),
      ],
    };
    for (final entry in invalidChars.entries) {
      expect(mapper.quadsOf(entry.value, timesteps: _testTimesteps, textQuad: quad), isEmpty, reason: entry.key);
    }
    expect(mapper.quadsOf(const <DecodedChar>[], timesteps: _testTimesteps, textQuad: quad), isEmpty);
    for (final timesteps in <int>[0, -1]) {
      expect(mapper.quadsOf(const <DecodedChar>[valid], timesteps: timesteps, textQuad: quad), isEmpty);
    }
  });

  test('退化与非有限几何不生成字符单元', () {
    final validQuad = _rectQuad(0, 0, 240, 48);
    final mapper = OcrCharMapper.forQuad(validQuad)!;
    const chars = <DecodedChar>[DecodedChar(text: '甲', startStep: 1, endStep: 3, confidence: 1)];
    final invalidQuads = <List<ui.Offset>>[
      <ui.Offset>[],
      const <ui.Offset>[ui.Offset.zero, ui.Offset(1, 1), ui.Offset(2, 2)],
      _rectQuad(0, 0, 0, 48),
      _rectQuad(0, 0, 240, 0),
      const <ui.Offset>[ui.Offset(0, 0), ui.Offset(40, 1), ui.Offset(80, 2), ui.Offset(120, 3)],
      <ui.Offset>[const ui.Offset(double.nan, 0), ...validQuad.skip(1)],
      <ui.Offset>[const ui.Offset(0, double.infinity), ...validQuad.skip(1)],
    ];
    for (final quad in invalidQuads) {
      expect(OcrCharMapper.forQuad(quad), isNull, reason: '$quad');
      expect(mapper.quadsOf(chars, timesteps: _testTimesteps, textQuad: quad), isEmpty, reason: '$quad');
    }
    // 宽/高只有一个像素时，warp 的首末索引重合，不能构成可逆透视变换。
    for (final quad in <List<ui.Offset>>[_rectQuad(0, 0, 1, 48), _rectQuad(0, 0, 240, 1)]) {
      expect(OcrCharMapper.forQuad(quad), isNull);
    }
  });

  test('clampToImage 逐角点裁限负值与右下越界并保持输入次序', () {
    const imageWidth = 100;
    const imageHeight = 80;
    // 从右下角起始而非左上角，裁限只能逐点夹取，不能重新排序或改成 AABB。
    const quad = <ui.Offset>[
      ui.Offset(120, 90), ui.Offset(-6, 100), ui.Offset(-5, 7), ui.Offset(40, -3),
    ];
    const expected = <ui.Offset>[
      ui.Offset(99, 79), ui.Offset(0, 79), ui.Offset(0, 7), ui.Offset(40, 0),
    ];
    final clamped = OcrGeometry.clampToImage(quad, imageWidth, imageHeight);
    _expectQuadClose(clamped, expected);
    _expectQuadClose(OcrGeometry.clampToImage(clamped, imageWidth, imageHeight), expected);
    expect(quad.first, const ui.Offset(120, 90));

    // 全部在图内的倾斜四边形，包括原始角点起点，都应原样保留。
    const inside = <ui.Offset>[
      ui.Offset(70, 65), ui.Offset(10, 50), ui.Offset(15, 10), ui.Offset(75, 25),
    ];
    _expectQuadClose(OcrGeometry.clampToImage(inside, imageWidth, imageHeight), inside);
    _expectQuadClose(OcrGeometry.clampToImage(quad, 1, 1), List<ui.Offset>.filled(quad.length, ui.Offset.zero));
  });

  test('clampToImage 对非有限坐标和无效图像尺寸返回空几何', () {
    final quad = _rectQuad(10, 20, 60, 70);
    const validWidth = 100;
    const validHeight = 80;
    for (final value in <double>[double.nan, double.infinity, double.negativeInfinity]) {
      for (final point in <ui.Offset>[ui.Offset(value, 20), ui.Offset(10, value)]) {
        final invalid = <ui.Offset>[...quad.take(3), point];
        expect(OcrGeometry.clampToImage(invalid, validWidth, validHeight), isEmpty, reason: '$point');
      }
    }
    // 任一边长非正都没有有效像素索引范围，不能仅把 maxX/maxY 当作零处理。
    const invalidSizes = <({int width, int height})>[
      (width: 0, height: validHeight), (width: -1, height: validHeight),
      (width: validWidth, height: 0), (width: validWidth, height: -1),
    ];
    for (final size in invalidSizes) {
      expect(OcrGeometry.clampToImage(quad, size.width, size.height), isEmpty, reason: '$size');
    }
    expect(OcrGeometry.clampToImage(const <ui.Offset>[], validWidth, validHeight), isEmpty);
  });

  test('长倾斜四边形排序、字符映射与外扩保持左右端和倾斜方向', () {
    // 左下角 y=40 小于右上角 y=80，按全局 y 分组会把左右短边误当作上下长边。
    const quad = <ui.Offset>[
      ui.Offset(20, 20), ui.Offset(220, 80), ui.Offset(214, 100), ui.Offset(14, 40),
    ];
    const expectedCells = <List<ui.Offset>>[
      <ui.Offset>[ui.Offset(20, 20), ui.Offset(80, 38), ui.Offset(74, 58), ui.Offset(14, 40)],
      <ui.Offset>[ui.Offset(80, 38), ui.Offset(150, 59), ui.Offset(144, 79), ui.Offset(74, 58)],
      <ui.Offset>[ui.Offset(150, 59), ui.Offset(220, 80), ui.Offset(214, 100), ui.Offset(144, 79)],
    ];
    final inputs = <List<ui.Offset>>[
      quad, <ui.Offset>[quad[2], quad[0], quad[3], quad[1]], quad.reversed.toList(),
    ];
    for (final input in inputs) {
      _expectQuadClose(OcrGeometry.orderQuad(input), quad);
      _expectQuadClose(orderQuadByYThenX(input), quad);
      final geometry = OcrPreprocessor.recGeometryOf(input);
      expect(geometry.cropWidth, 208);
      expect(geometry.cropHeight, 20);
      final mapper = OcrCharMapper.forQuad(input);
      expect(mapper, isNotNull);
      final cells = mapper!.quadsOf(_projectiveResponses, timesteps: _testTimesteps, textQuad: input);
      expect(cells, hasLength(expectedCells.length));
      // 中心中点位于行长的 0.30、0.65 处，解析角点约束映射方向而不只检查 AABB。
      for (int i = 0; i < expectedCells.length; i++) {
        _expectQuadClose(cells[i], expectedCells[i]);
        _expectParallelEdges(cells[i], quad);
      }
      _expectCellsCover(cells, quad);
      _expectQuadClose(padPolygon(input, 0, 300, 150), quad);
      final padded = padPolygon(input, 3, 300, 150, extraX: 2, extraY: 1);
      _expectParallelEdges(padded, quad);
      expect((padded[1] - padded[0]).distance, greaterThan((quad[1] - quad[0]).distance));
      expect((padded[3] - padded[0]).distance, greaterThan((quad[3] - quad[0]).distance));
      _expectPointClose((padded[0] + padded[2]) / 2, (quad[0] + quad[2]) / 2);
    }
  });

  test('阅读顺序不让远处大标题把相邻小字行放进同桶', () {
    final heading = _readingRegion(_rectQuad(20, 10, 350, 110));
    final upper = _readingRegion(_rectQuad(150, 160, 350, 178));
    final lower = _readingRegion(_rectQuad(20, 190, 300, 208));
    final laterHeading = _readingRegion(_rectQuad(130, 300, 350, 340));
    final laterBody = _readingRegion(_rectQuad(20, 350, 350, 368));
    final expected = <MergedRegion>[heading, upper, lower, laterHeading, laterBody];
    final input = expected.reversed.toList();
    expect(BoxMerger.sortReadingOrder(input), orderedEquals(expected));
    // 排序不就地改写调用方列表，也不修改文字或识别窗。
    expect(input, orderedEquals(expected.reversed));
  });

  test('阅读顺序与识别窗 padding 无关且同行大小字仍从左到右', () {
    for (final padding in <double>[0, 20, 120]) {
      final left = _readingRegion(_rectQuad(20, 100, 100, 120), padding: padding);
      final right = _readingRegion(_rectQuad(140, 98, 240, 122), padding: padding * 2);
      final next = _readingRegion(_rectQuad(0, 130, 230, 150), padding: padding * 3);
      final input = <MergedRegion>[next, right, left];
      expect(BoxMerger.sortReadingOrder(input), orderedEquals(<MergedRegion>[left, right, next]));
    }
    expect(BoxMerger.sortReadingOrder(const <MergedRegion>[]), isEmpty);
  });

  test('长倾斜字带按局部法向分行而非按轴对齐高度混排', () {
    final upper = _readingRegion(_orientedQuad(50, 250, 12));
    final lowerQuad = _transformQuad(_orientedQuad(0, 200, 12), shift: const ui.Offset(-8.4, 28.8));
    final lower = _readingRegion(lowerQuad);
    // 两行 AABB 纵向高度大量重叠，实际法向相隔 30 像素，字高仅 12。
    expect(upper.textBounds.overlaps(lower.textBounds), isTrue);
    expect(BoxMerger.sortReadingOrder(<MergedRegion>[lower, upper]), orderedEquals(<MergedRegion>[upper, lower]));

    final left = _readingRegion(_orientedQuad(0, 80, 12));
    final right = _readingRegion(_orientedQuad(100, 180, 12));
    expect(BoxMerger.sortReadingOrder(<MergedRegion>[right, left]), orderedEquals(<MergedRegion>[left, right]));
  });

  test('倾斜同行片段被其他行穿插遍历时仍归入已有兼容桶', () {
    final a = _readingRegion(const <ui.Offset>[
      ui.Offset(0, 0), ui.Offset(100, 2), ui.Offset(100, 12), ui.Offset(0, 10),
    ]);
    final b = _readingRegion(const <ui.Offset>[
      ui.Offset(0, 19), ui.Offset(100, 21), ui.Offset(100, 31), ui.Offset(0, 29),
    ]);
    final c = _readingRegion(const <ui.Offset>[
      ui.Offset(1000, 20), ui.Offset(1100, 22), ui.Offset(1100, 32), ui.Offset(1000, 30),
    ]);
    // 中心 y 为 6、25、26；A/C 同在 y=0.02x 的字带，不能被先遇到的 B 隔开。
    expect(BoxMerger.sortReadingOrder(<MergedRegion>[a, b, c]), orderedEquals(<MergedRegion>[a, c, b]));
  });

  test('不同方向远框需同时满足双方字带避免提前跨行', () {
    final slanted = _readingRegion(const <ui.Offset>[
      ui.Offset(0, 0), ui.Offset(100, 20), ui.Offset(98, 30), ui.Offset(-2, 10),
    ]);
    final middle = _readingRegion(_rectQuad(0, 50, 100, 60));
    final distant = _readingRegion(_rectQuad(1000, 210, 1100, 220));
    // 远框落在斜框延长带内，但斜框不在远框的水平字带内，二者不能归为同行。
    final input = <MergedRegion>[distant, middle, slanted];
    final expected = <MergedRegion>[slanted, middle, distant];
    expect(BoxMerger.sortReadingOrder(input), orderedEquals(expected));
  });

  test('结果合并按检测分数优先处理高质量框', () {
    final List<ui.Offset> low = <ui.Offset>[
      const ui.Offset(0, 0),
      const ui.Offset(20, 0),
      const ui.Offset(20, 10),
      const ui.Offset(0, 10),
    ];
    final List<ui.Offset> high = <ui.Offset>[
      const ui.Offset(1, 1),
      const ui.Offset(19, 1),
      const ui.Offset(19, 9),
      const ui.Offset(1, 9),
    ];

    final List<MergedRegion> regions = BoxMerger.merge(<BranchBox>[
      BranchBox(
        polygon: low,
        score: 0.51,
        branchIndex: 0,
        branchName: 'low',
      ),
      BranchBox(
        polygon: high,
        score: 0.96,
        branchIndex: 1,
        branchName: 'high',
      ),
    ], const MergeConfig());

    expect(regions, hasLength(1));
    expect(regions.single.score, closeTo(0.96, 1e-9));
    expect(regions.single.branches, containsAll(<int>[0, 1]));
  });

  test('倾斜框去重合并保留行向并覆盖两侧成员', () {
    // 两框共用旋转基底但首尾不同，合并不能只保留高分框或退化为 AABB。
    final high = _orientedQuad(0, 80, 40);
    final low = _orientedQuad(-5, 90, 40);
    final regions = BoxMerger.merge(<BranchBox>[
      BranchBox(polygon: low, score: 0.65, branchIndex: 0, branchName: 'low'),
      BranchBox(polygon: high, score: 0.96, branchIndex: 1, branchName: 'high'),
    ], const MergeConfig());
    expect(regions, hasLength(1));
    final region = regions.single;
    expect(region.score, closeTo(0.96, _scalarTolerance));
    expect(region.branches, containsAll(<int>[0, 1]));
    _expectParallelEdges(region.polygon, high);
    _expectParallelEdges(region.textPolygon, high);
    _expectQuadClose(region.polygon, low);
    _expectQuadClose(region.textPolygon, low);
  });

  test('倾斜同行碎片拼接不把文字框变成轴对齐矩形', () {
    final first = _orientedQuad(0, 60, 40);
    final second = _orientedQuad(65, 120, 40);
    final regions = BoxMerger.merge(<BranchBox>[
      BranchBox(polygon: first, score: 0.95, branchIndex: 0, branchName: 'first'),
      BranchBox(polygon: second, score: 0.90, branchIndex: 1, branchName: 'second'),
    ], const MergeConfig());
    expect(regions, hasLength(2));
    final stitched = BoxMerger.stitchSameLine(regions, const MergeConfig());
    expect(stitched, hasLength(1));
    final expected = _orientedQuad(0, 120, 40);
    _expectQuadClose(stitched.single.polygon, expected);
    _expectQuadClose(stitched.single.textPolygon, expected);
    _expectParallelEdges(stitched.single.polygon, first);
    expect(stitched.single.branches, containsAll(<int>[0, 1]));
    expect(stitched.single.score, closeTo(0.95, _scalarTolerance));
  });

  test('padPolygon 与识别窗外扩保留行向和文字多边形', () {
    final quad = _orientedQuad(0, 80, 40);
    final padded = padPolygon(quad, 10, 800, 600, extraX: 20, extraY: 5);
    _expectParallelEdges(padded, quad);
    expect((padded[1] - padded[0]).distance, greaterThan((quad[1] - quad[0]).distance));
    expect((padded[3] - padded[0]).distance, greaterThan((quad[3] - quad[0]).distance));
    _expectPointClose((padded[0] + padded[2]) / 2, (quad[0] + quad[2]) / 2);
    _expectQuadClose(padPolygon(quad, 0, 800, 600), quad);

    final regions = BoxMerger.merge(<BranchBox>[
      BranchBox(polygon: quad, score: 0.9, branchIndex: 0, branchName: 'raw'),
    ], const MergeConfig());
    final region = regions.single;
    final window = BoxMerger.buildRecognitionWindow(region, const MergeConfig(), 800, 600);
    _expectParallelEdges(window, quad);
    expect((window[1] - window[0]).distance, greaterThan((quad[1] - quad[0]).distance));
    expect((window[3] - window[0]).distance, greaterThan((quad[3] - quad[0]).distance));
    _expectQuadClose(region.textPolygon, quad);

    // 图像边缘裁限可以改变局部边长，但每个角点仍必须落在有效像素索引内。
    final clipped = padPolygon(_transformQuad(quad, shift: const ui.Offset(-170, -175)), 30, 100, 100);
    for (final point in clipped) {
      expect(point.dx, inInclusiveRange(0, 99));
      expect(point.dy, inInclusiveRange(0, 99));
    }
  });
}

/// 用 [quad] 构造阅读排序区域，[padding] 仅改变识别窗，不改变文字四边形。
MergedRegion _readingRegion(List<ui.Offset> quad, {double padding = 0}) {
  final bounds = OcrGeometry.boundsOf(quad).inflate(padding);
  return MergedRegion(
    polygon: _rectQuad(bounds.left, bounds.top, bounds.right, bounds.bottom),
    textPolygon: List<ui.Offset>.of(quad),
    branches: <int>{0},
    score: 1,
  );
}

/// 用源图中的左右上下边界构造有序轴对齐四边形。
List<ui.Offset> _rectQuad(double left, double top, double right, double bottom) {
  return <ui.Offset>[ui.Offset(left, top), ui.Offset(right, top), ui.Offset(right, bottom), ui.Offset(left, bottom)];
}

/// 把每步的最高类别 [classes] 编为确定概率，blank 和空格遵循真实 CTC 类别布局。
DecodedText _decodeClasses(List<String> dictionary, List<int> classes) {
  final classCount = dictionary.length + 2;
  final data = Float32List(classes.length * classCount);
  for (int step = 0; step < classes.length; step++) {
    data[step * classCount + classes[step]] = 1;
  }
  return CtcDecoder(dictionary).decode(data, classes.length, classCount);
}

/// 在同一源图坐标系中对 [quad] 执行缩放和平移，不改变角点次序。
List<ui.Offset> _transformQuad(List<ui.Offset> quad, {double scale = 1, ui.Offset shift = ui.Offset.zero}) {
  return quad.map((point) => point * scale + shift).toList();
}

/// 独立解析透视：将归一化裁剪坐标 [u]、[v] 投到非平行上下边的源图四边形。
ui.Offset _projectivePoint(double u, double v) {
  final denominator = 1 + 0.18 * u + 0.07 * v;
  return ui.Offset((30 + 240 * u + 16 * v) / denominator, (50 + 18 * u + 100 * v) / denominator);
}

/// 把归一化四边形 [quad] 经独立解析投影转换到源图坐标。
List<ui.Offset> _projectQuad(List<ui.Offset> quad) {
  return quad.map((point) => _projectivePoint(point.dx, point.dy)).toList();
}

/// 旋转基底中的矩形，行向范围为 [start] 到 [end]，法向范围为 0 到 [height]。
List<ui.Offset> _orientedQuad(double start, double end, double height) {
  const origin = ui.Offset(180, 180);
  const along = ui.Offset(0.96, 0.28);
  const normal = ui.Offset(-0.28, 0.96);
  return <ui.Offset>[
    origin + along * start,
    origin + along * end,
    origin + along * end + normal * height,
    origin + along * start + normal * height,
  ];
}

/// 逐坐标比较实际点 [actual] 和解析期望 [expected]，不掩盖非有限坐标。
void _expectPointClose(ui.Offset actual, ui.Offset expected) {
  expect(actual.dx.isFinite && actual.dy.isFinite, isTrue);
  expect(actual.dx, closeTo(expected.dx, _geometryTolerance));
  expect(actual.dy, closeTo(expected.dy, _geometryTolerance));
}

/// 比较两个有序四边形，角点次序和几何位置都必须一致。
void _expectQuadClose(List<ui.Offset> actual, List<ui.Offset> expected) {
  expect(actual, hasLength(4));
  expect(expected, hasLength(4));
  for (int i = 0; i < expected.length; i++) {
    _expectPointClose(actual[i], expected[i]);
  }
}

/// 验证 [cells] 首尾使用 [textQuad] 原角点，相邻单元共享完整上下分界边。
void _expectCellsCover(List<List<ui.Offset>> cells, List<ui.Offset> textQuad) {
  expect(cells, isNotEmpty);
  _expectPointClose(cells.first[0], textQuad[0]);
  _expectPointClose(cells.first[3], textQuad[3]);
  _expectPointClose(cells.last[1], textQuad[1]);
  _expectPointClose(cells.last[2], textQuad[2]);
  for (int i = 1; i < cells.length; i++) {
    _expectPointClose(cells[i - 1][1], cells[i][0]);
    _expectPointClose(cells[i - 1][2], cells[i][3]);
  }
}

/// 验证 [actual] 各边与 [reference] 同向平行；归一化叉积避免依赖边长。
void _expectParallelEdges(List<ui.Offset> actual, List<ui.Offset> reference) {
  expect(actual, hasLength(4));
  for (int i = 0; i < actual.length; i++) {
    final next = (i + 1) % actual.length;
    final actualEdge = actual[next] - actual[i];
    final referenceEdge = reference[next] - reference[i];
    final lengthProduct = actualEdge.distance * referenceEdge.distance;
    expect(lengthProduct, greaterThan(0));
    final cross = actualEdge.dx * referenceEdge.dy - actualEdge.dy * referenceEdge.dx;
    final dot = actualEdge.dx * referenceEdge.dx + actualEdge.dy * referenceEdge.dy;
    expect(cross / lengthProduct, closeTo(0, _scalarTolerance));
    expect(dot, greaterThan(0));
  }
}
