import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:ppocr_onnx/ppocr_onnx.dart';

void main() {
  testWidgets('hover and tap use the contained image transform', (tester) async {
    int? hovered;
    int? selected;
    const line = OcrLine(text: 'Hello', confidence: 0.9, polygon: [
      ui.Offset(0, 0), ui.Offset(100, 0), ui.Offset(100, 40), ui.Offset(0, 40),
    ]);
    await tester.pumpWidget(MaterialApp(home: Center(child: SizedBox(
      width: 200,
      height: 200,
      child: OcrOverlayViewer(
        image: MemoryImage(Uint8List.fromList(img.encodePng(img.Image(width: 200, height: 100)))),
        imageSize: const ui.Size(200, 100),
        lines: const [line],
        onHovered: (index) => hovered = index,
        onSelected: (index) => selected = index,
      ),
    ))));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    await mouse.addPointer(location: origin);
    await mouse.moveTo(origin + const Offset(50, 70));
    await tester.pump();
    expect(hovered, 0);
    await tester.tapAt(origin + const Offset(50, 70));
    expect(selected, 0);
    await mouse.moveTo(origin + const Offset(50, 20));
    await tester.pump();
    expect(hovered, isNull);
    await mouse.removePointer();
  });

  testWidgets('关闭悬浮高亮后行内不留色块，选区填充不受影响', (tester) async {
    const line = OcrLine(text: 'ab', confidence: 0.9, polygon: [
      ui.Offset(0, 0), ui.Offset(200, 0), ui.Offset(200, 50), ui.Offset(0, 50),
    ], chars: <OcrChar>[
      OcrChar(
        text: 'a',
        confidence: 0.9,
        polygon: <ui.Offset>[ui.Offset(0, 0), ui.Offset(100, 0), ui.Offset(100, 50), ui.Offset(0, 50)],
      ),
      OcrChar(
        text: 'b',
        confidence: 0.9,
        polygon: <ui.Offset>[ui.Offset(100, 0), ui.Offset(200, 0), ui.Offset(200, 50), ui.Offset(100, 50)],
      ),
    ]);
    final boundaryKey = GlobalKey();
    final image = MemoryImage(Uint8List.fromList(img.encodePng(img.Image(width: 200, height: 300))));
    var highlight = true;
    late StateSetter updateHost;
    await tester.pumpWidget(MaterialApp(home: Center(child: StatefulBuilder(builder: (context, setHostState) {
      updateHost = setHostState;
      return SizedBox(
        width: 200,
        height: 300,
        child: RepaintBoundary(
          key: boundaryKey,
          child: OcrOverlayViewer(
            image: image,
            imageSize: const ui.Size(200, 300),
            lines: const [line],
            selectionEnabled: true,
            showHoverHighlight: highlight,
          ),
        ),
      );
    }))));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    await mouse.addPointer(location: origin + const Offset(0, 250));
    await mouse.moveTo(origin + const Offset(100, 25));
    await tester.pump();
    await tester.pump();
    // 开启时行上沿有描边、行内有填充，作为关闭后的对照基准。
    final hovered = await _sampleRow(tester, boundaryKey);
    expect(hovered.edge, greaterThan(hovered.fill));
    expect(hovered.fill, greaterThan(20));
    updateHost(() => highlight = false);
    await tester.pump();
    await tester.pump();
    final plain = await _sampleRow(tester, boundaryKey);
    expect(plain.edge, lessThan(80));
    expect(plain.fill, lessThan(80));
    // 选区属于独立图层，悬浮关闭后仍然可见。
    await _dragSelection(tester, origin + const Offset(40, 25), origin + const Offset(160, 25));
    final selected = await _sampleRow(tester, boundaryKey);
    expect(selected.fill, greaterThan(plain.fill + 20));
    await mouse.removePointer();
  });

  testWidgets('文字行右键回调携带行下标与全局坐标，空白右键仍交给宿主', (tester) async {
    final lineTaps = <(int, ui.Offset)>[];
    var hostSecondaryTaps = 0;
    const rowLine = OcrLine(text: 'ab', confidence: 0.9, polygon: [
      ui.Offset(0, 0), ui.Offset(200, 0), ui.Offset(200, 50), ui.Offset(0, 50),
    ], chars: <OcrChar>[
      OcrChar(
        text: 'a',
        confidence: 0.9,
        polygon: <ui.Offset>[ui.Offset(0, 0), ui.Offset(100, 0), ui.Offset(100, 50), ui.Offset(0, 50)],
      ),
      OcrChar(
        text: 'b',
        confidence: 0.9,
        polygon: <ui.Offset>[ui.Offset(100, 0), ui.Offset(200, 0), ui.Offset(200, 50), ui.Offset(100, 50)],
      ),
    ]);
    await tester.pumpWidget(MaterialApp(home: Center(child: SizedBox(
      width: 200,
      height: 300,
      child: GestureDetector(
        onSecondaryTapUp: (_) => hostSecondaryTaps++,
        child: OcrOverlayViewer(
          image: MemoryImage(Uint8List.fromList(img.encodePng(img.Image(width: 200, height: 300)))),
          imageSize: const ui.Size(200, 300),
          lines: const [rowLine],
          selectionEnabled: true,
          onLineSecondaryTap: (line, globalPosition) => lineTaps.add((line, globalPosition)),
        ),
      ),
    ))));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    final inLine = origin + const Offset(100, 25);
    // 命中文字行的右键交由行回调，页面菜单不再触发（无选区时是否回落由宿主决定）。
    await mouse.down(inLine);
    await mouse.up();
    await tester.pumpAndSettle();
    expect(lineTaps, <(int, ui.Offset)>[(0, inLine)]);
    expect(hostSecondaryTaps, 0);
    // 按住右键超过按键超时仍只有文字层回调，宿主的按下回调不会重复触发。
    await mouse.down(inLine);
    await tester.pump(const Duration(milliseconds: 200));
    await mouse.up();
    await tester.pumpAndSettle();
    expect(lineTaps, <(int, ui.Offset)>[(0, inLine), (0, inLine)]);
    expect(hostSecondaryTaps, 0);
    // 行外空白不参赛，右键照旧走宿主的页面菜单。
    await mouse.down(origin + const Offset(100, 250));
    await mouse.up();
    await tester.pumpAndSettle();
    expect(lineTaps, hasLength(2));
    expect(hostSecondaryTaps, 1);
    await mouse.removePointer();
  });
}

/// 读取截图指定像素的红色通道，坐标使用组件的逻辑像素。
int _whiteAt(ByteData data, int width, int x, int y) => data.getUint8((y * width + x) * 4);

/// 采样悬浮行上沿（描边落点）与行内（填充落点）的亮度，用于区分描边与填充。
Future<({int edge, int fill})> _sampleRow(WidgetTester tester, GlobalKey boundaryKey) async {
  final boundary = boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  late final int edge;
  late final int fill;
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    final data = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    edge = _whiteAt(data, image.width, 100, 0);
    fill = _whiteAt(data, image.width, 100, 25);
    image.dispose();
  });
  return (edge: edge, fill: fill);
}

/// 建立跨字符选区，用于制造「已有选区」的前置条件。
Future<void> _dragSelection(WidgetTester tester, Offset from, Offset to) async {
  final gesture = await tester.startGesture(from);
  await gesture.moveTo(to);
  await tester.pump();
  await gesture.up();
  await tester.pumpAndSettle();
}
