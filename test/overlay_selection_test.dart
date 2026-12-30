import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary, RendererBinding;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:ppocr_onnx/src/ocr/ocr_result.dart';
import 'package:ppocr_onnx/src/widgets/ocr_overlay_viewer.dart';

const _imageSize = ui.Size(200, 300);
const _tapRecognitionWait = Duration(milliseconds: 400);
const _betweenTaps = Duration(milliseconds: 100);
const _pointerFrame = Duration(milliseconds: 30);

/// 构造两字符行，字符框水平平分，便于按坐标定位拖选目标。
const _rowLine = OcrLine(
  text: 'ab',
  confidence: 0.9,
  polygon: <ui.Offset>[
    ui.Offset(0, 0),
    ui.Offset(200, 0),
    ui.Offset(200, 50),
    ui.Offset(0, 50),
  ],
  chars: <OcrChar>[
    OcrChar(
      text: 'a',
      confidence: 0.9,
      polygon: <ui.Offset>[
        ui.Offset(0, 0),
        ui.Offset(100, 0),
        ui.Offset(100, 50),
        ui.Offset(0, 50),
      ],
    ),
    OcrChar(
      text: 'b',
      confidence: 0.9,
      polygon: <ui.Offset>[
        ui.Offset(100, 0),
        ui.Offset(200, 0),
        ui.Offset(200, 50),
        ui.Offset(100, 50),
      ],
    ),
  ],
);

/// 倾斜行的字符共享中间边，可同时验证轮廓、低端字高与内部描边。
const _slantedLine = OcrLine(
  text: 'ab',
  confidence: 0.9,
  polygon: <ui.Offset>[ui.Offset(20, 60), ui.Offset(180, 140), ui.Offset(180, 180), ui.Offset(20, 100)],
  chars: <OcrChar>[
    OcrChar(
      text: 'a',
      confidence: 0.9,
      polygon: <ui.Offset>[ui.Offset(20, 60), ui.Offset(100, 100), ui.Offset(100, 140), ui.Offset(20, 100)],
    ),
    OcrChar(
      text: 'b',
      confidence: 0.9,
      polygon: <ui.Offset>[ui.Offset(100, 100), ui.Offset(180, 140), ui.Offset(180, 180), ui.Offset(100, 140)],
    ),
  ],
);

/// 用单个选择单元模拟单字行或缺少字符几何时的整行回退。
OcrLine _singleUnitLine(String text, double top, {bool withChar = true}) {
  final polygon = <ui.Offset>[ui.Offset(20, top), ui.Offset(180, top), ui.Offset(180, top + 40), ui.Offset(20, top + 40)];
  return OcrLine(
    text: text,
    confidence: 0.9,
    polygon: polygon,
    chars: withChar ? <OcrChar>[OcrChar(text: text, confidence: 0.9, polygon: polygon)] : const <OcrChar>[],
  );
}

/// 200×300 的纯色图，供组件解析固有尺寸与排版。
Uint8List _imageBytes() {
  return Uint8List.fromList(img.encodePng(img.Image(width: 200, height: 300)));
}

/// 把组件放进固定 200×300 的盒子，图片按 contain 铺满全盒。
Widget _host(Widget child) {
  return MaterialApp(
    home: Center(
      child: SizedBox(width: 200, height: 300, child: child),
    ),
  );
}

void main() {
  testWidgets('悬停文字时切换为文本光标，离开后恢复默认', (tester) async {
    int? hovered;
    await tester.pumpWidget(_host(OcrOverlayViewer(
      image: MemoryImage(_imageBytes()),
      imageSize: _imageSize,
      lines: const <OcrLine>[_rowLine],
      onHovered: (index) => hovered = index,
    )));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    await mouse.addPointer(location: origin + const Offset(500, 500));

    // 文字行位于图片顶部 50 像素内，落点取该区域中心。
    await mouse.moveTo(origin + const Offset(100, 25));
    await tester.pump();
    expect(hovered, 0);
    expect(_cursorOf(tester), SystemMouseCursors.text);

    // 移出文字区回到底部空白，光标与高亮都应恢复。
    await mouse.moveTo(origin + const Offset(100, 250));
    await tester.pump();
    expect(hovered, isNull);
    expect(_cursorOf(tester), isNot(SystemMouseCursors.text));
    await mouse.removePointer();
  });

  testWidgets('拖动按字符连续选中并回传文本', (tester) async {
    OcrTextSelection? selection;
    await tester.pumpWidget(_host(OcrOverlayViewer(
      image: MemoryImage(_imageBytes()),
      imageSize: _imageSize,
      lines: const <OcrLine>[_rowLine],
      selectionEnabled: true,
      onSelectionChanged: (value) => selection = value,
    )));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    // 从第一个字符拖到第二个字符，选区应覆盖整行文本。
    final gesture = await tester.startGesture(origin + const Offset(40, 25));
    // 真实拖拽会连续派发移动事件；一次跳跃会让手势在越过滑动阈值后才接管。
    await gesture.moveTo(origin + const Offset(80, 25));
    await tester.pump();
    await gesture.moveTo(origin + const Offset(160, 25));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    expect(selection, isNotNull);
    expect(selection!.text, 'ab');
    // 同一行的字符合并成一条连续高亮带，而不是每字符一个框。
    expect(selection!.rects, hasLength(1));
  });

  testWidgets('单击清除已有选区并回传行下标', (tester) async {
    OcrTextSelection? selection;
    int? selectedLine;
    await tester.pumpWidget(_host(OcrOverlayViewer(
      image: MemoryImage(_imageBytes()),
      imageSize: _imageSize,
      lines: const <OcrLine>[_rowLine],
      selectionEnabled: true,
      onSelectionChanged: (value) => selection = value,
      onSelected: (index) => selectedLine = index,
    )));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    final gesture = await tester.startGesture(origin + const Offset(40, 25));
    await gesture.moveTo(origin + const Offset(80, 25));
    await tester.pump();
    await gesture.moveTo(origin + const Offset(160, 25));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(selection?.text, 'ab');

    await tester.tapAt(origin + const Offset(40, 25));
    // 组件同时支持双击整行选择，单击需等双击判定超时后才派发。
    await tester.pump(_tapRecognitionWait);
    await tester.pumpAndSettle();
    expect(selection, isNull);
    expect(selectedLine, 0);
  });

  for (final reverse in <bool>[false, true]) {
    testWidgets('InteractiveViewer 鼠标${reverse ? '反向' : '正向'}文字起拖无需 hover 且不平移图片', (tester) async {
      final controller = TransformationController();
      addTearDown(controller.dispose);
      OcrTextSelection? selection;
      final phases = <bool>[];
      await tester.pumpWidget(_interactiveHost(
        controller: controller,
        onSelection: (value) => selection = value,
        onDrag: phases.add,
      ));
      final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
      final from = Offset(reverse ? 160 : 40, 25);
      final to = Offset(reverse ? 40 : 160, 25);
      final gesture = await tester.startGesture(origin + from, kind: ui.PointerDeviceKind.mouse);
      expect(phases, <bool>[true]);
      await tester.pump();
      await gesture.moveTo(origin + to);
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(selection?.text, 'ab');
      expect(selection?.bounds, const Rect.fromLTWH(0, 0, 200, 50));
      expect(phases, <bool>[true, false]);
      expect(controller.value.getTranslation().x, 0);
      expect(controller.value.getTranslation().y, 0);
    });
  }

  testWidgets('InteractiveViewer 空白起拖经过文字不抢手势，紧邻文字的空白也可平移', (tester) async {
    final controller = TransformationController();
    addTearDown(controller.dispose);
    final phases = <bool>[];
    final selections = <OcrTextSelection?>[];
    await tester.pumpWidget(_interactiveHost(controller: controller, onSelection: selections.add, onDrag: phases.add));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    // y=54 仍在字符吸附半径内，但不在文字轮廓内，不应成为拖选起点。
    final gesture = await tester.startGesture(origin + const Offset(100, 54), kind: ui.PointerDeviceKind.mouse);
    await gesture.moveTo(origin + const Offset(100, 25));
    await tester.pump();
    await gesture.moveTo(origin + const Offset(100, 5));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(controller.value.getTranslation().y.abs(), greaterThan(0));
    expect(phases, isEmpty);
    expect(selections.whereType<OcrTextSelection>(), isEmpty);
  });

  testWidgets('文字轮廓内外的边缘光标与拖选命中一致', (tester) async {
    final phases = <bool>[];
    await tester.pumpWidget(_host(OcrOverlayViewer(
      image: MemoryImage(_imageBytes()),
      imageSize: _imageSize,
      lines: const <OcrLine>[_slantedLine],
      selectionEnabled: true,
      onSelectionDragChanged: phases.add,
    )));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    await mouse.addPointer(location: origin + const Offset(40, 68));
    await tester.pump();
    expect(_cursorOf(tester), isNot(SystemMouseCursors.text));
    await mouse.down(origin + const Offset(40, 68));
    await mouse.moveTo(origin + const Offset(160, 155));
    await mouse.up();
    await tester.pumpAndSettle();
    expect(phases, isEmpty);
    await mouse.moveTo(origin + const Offset(40, 72));
    await tester.pump();
    expect(_cursorOf(tester), SystemMouseCursors.text);
    await mouse.down(origin + const Offset(40, 72));
    expect(phases, <bool>[true]);
    await mouse.cancel();
    await tester.pump(_tapRecognitionWait);
    expect(phases, <bool>[true, false]);
    await mouse.removePointer();
  });

  testWidgets('PointerCancel 不提交文字且只结束一次拖选生命周期', (tester) async {
    final selections = <OcrTextSelection?>[];
    final phases = <bool>[];
    await tester.pumpWidget(_host(OcrOverlayViewer(
      image: MemoryImage(_imageBytes()),
      imageSize: _imageSize,
      lines: const <OcrLine>[_rowLine],
      selectionEnabled: true,
      onSelectionChanged: selections.add,
      onSelectionDragChanged: phases.add,
    )));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    final gesture = await tester.startGesture(origin + const Offset(40, 25));
    await gesture.moveTo(origin + const Offset(160, 25));
    await tester.pump();
    await gesture.cancel();
    await tester.pumpAndSettle();
    expect(selections.whereType<OcrTextSelection>(), isEmpty);
    expect(phases, <bool>[true, false]);
  });

  testWidgets('单字拖动、跨行换行与缺少字符几何的整行选择', (tester) async {
    final lines = <OcrLine>[_singleUnitLine('甲', 20), _singleUnitLine('乙丙', 120, withChar: false)];
    OcrTextSelection? selection;
    await tester.pumpWidget(_host(OcrOverlayViewer(
      image: MemoryImage(_imageBytes()),
      imageSize: _imageSize,
      lines: lines,
      selectionEnabled: true,
      onSelectionChanged: (value) => selection = value,
    )));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    await _dragSelection(tester, origin + const Offset(40, 40), origin + const Offset(90, 40));
    expect(selection?.text, '甲');
    expect(selection?.rects, hasLength(1));
    await _dragSelection(tester, origin + const Offset(40, 40), origin + const Offset(90, 140));
    expect(selection?.text, '甲\n乙丙');
    expect(selection?.rects, hasLength(2));
    await _dragSelection(tester, origin + const Offset(90, 140), origin + const Offset(40, 40));
    expect(selection?.text, '甲\n乙丙');
  });

  testWidgets('倾斜高亮保留 quad 轮廓且不在字符共享边重复描边', (tester) async {
    final boundaryKey = GlobalKey();
    OcrTextSelection? selection;
    await tester.pumpWidget(_host(RepaintBoundary(
      key: boundaryKey,
      child: OcrOverlayViewer(
        image: MemoryImage(_imageBytes()),
        imageSize: _imageSize,
        lines: const <OcrLine>[_slantedLine],
        selectionEnabled: true,
        selectionColor: Colors.red,
        onSelectionChanged: (value) => selection = value,
      ),
    )));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    await _dragSelection(tester, origin + const Offset(40, 90), origin + const Offset(160, 150));
    expect(selection?.text, 'ab');
    expect(selection?.bounds, const Rect.fromLTRB(20, 60, 180, 180));
    final boundary = boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    await tester.runAsync(() async {
      final image = await boundary.toImage();
      final data = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      // 首字外、水平外接框内的空白不得着色；末字较低部分必须保留。
      expect(_redAt(data, image.width, 40, 130), 0);
      expect(_redAt(data, image.width, 40, 90), greaterThan(40));
      expect(_redAt(data, image.width, 160, 160), greaterThan(40));
      expect(_redAt(data, image.width, 100, 120), closeTo(_redAt(data, image.width, 40, 90), 2));
      image.dispose();
    });
  });

  testWidgets('PageView touch 文字起拖选择，空白起拖仍可翻页', (tester) async {
    final pages = PageController();
    addTearDown(pages.dispose);
    final image = MemoryImage(_imageBytes());
    var dragging = false;
    OcrTextSelection? selection;
    final phases = <bool>[];
    await tester.pumpWidget(_host(StatefulBuilder(builder: (context, setHostState) {
      return PageView(
        controller: pages,
        physics: dragging ? const NeverScrollableScrollPhysics() : const PageScrollPhysics(),
        children: <Widget>[
          OcrOverlayViewer(
            image: image,
            imageSize: _imageSize,
            lines: const <OcrLine>[_rowLine],
            selectionEnabled: true,
            onSelectionChanged: (value) => selection = value,
            onSelectionDragChanged: (value) {
              phases.add(value);
              setHostState(() => dragging = value);
            },
          ),
          const ColoredBox(color: Colors.blue),
        ],
      );
    })));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    final gesture = await tester.startGesture(origin + const Offset(160, 25));
    await tester.pump();
    await gesture.moveTo(origin + const Offset(40, 25));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(selection?.text, 'ab');
    expect(phases, <bool>[true, false]);
    expect(pages.page, 0);
    final blank = await tester.startGesture(origin + const Offset(180, 250));
    // 翻页手势在首段位移越过 slop 后接管，后续实际滚动仍需超过半页。
    await blank.moveTo(origin + const Offset(120, 250));
    await tester.pump(_pointerFrame);
    await blank.moveTo(origin + const Offset(60, 250));
    await tester.pump(_pointerFrame);
    await blank.moveTo(origin + const Offset(5, 250));
    await blank.up();
    await tester.pumpAndSettle();
    expect(pages.page, 1);
    expect(phases, <bool>[true, false]);
  });

  testWidgets('PageView 内双指从文字开始可缩放 InteractiveViewer，不提交也不翻页', (tester) async {
    final controller = TransformationController();
    final pages = PageController();
    addTearDown(controller.dispose);
    addTearDown(pages.dispose);
    final selections = <OcrTextSelection?>[];
    final phases = <bool>[];
    await tester.pumpWidget(_interactiveHost(controller: controller, onSelection: selections.add, onDrag: phases.add, pages: pages));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    final first = await tester.startGesture(origin + const Offset(60, 25), pointer: 1);
    await tester.pump();
    final second = await tester.startGesture(origin + const Offset(140, 25), pointer: 2);
    await tester.pump();
    expect(phases, <bool>[true, false]);
    await first.moveTo(origin + const Offset(30, 25));
    await second.moveTo(origin + const Offset(170, 25));
    await tester.pump();
    await first.moveTo(origin + const Offset(10, 25));
    await second.moveTo(origin + const Offset(190, 25));
    await tester.pump();
    await first.up();
    await second.up();
    await tester.pumpAndSettle();
    expect(controller.value.getMaxScaleOnAxis(), greaterThan(1));
    expect(pages.page, 0);
    expect(selections.whereType<OcrTextSelection>(), isEmpty);
    expect(phases, <bool>[true, false]);
  });

  testWidgets('已拖选后加入第二触点只取消，不把旧焦点提交为选区', (tester) async {
    final selections = <OcrTextSelection?>[];
    final phases = <bool>[];
    await tester.pumpWidget(_host(OcrOverlayViewer(
      image: MemoryImage(_imageBytes()),
      imageSize: _imageSize,
      lines: const <OcrLine>[_rowLine],
      selectionEnabled: true,
      onSelectionChanged: selections.add,
      onSelectionDragChanged: phases.add,
    )));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    final first = await tester.startGesture(origin + const Offset(40, 25), pointer: 1);
    await first.moveTo(origin + const Offset(160, 25));
    await tester.pump();
    final second = await tester.startGesture(origin + const Offset(100, 150), pointer: 2);
    await first.moveTo(origin + const Offset(180, 25));
    await first.up();
    await second.up();
    await tester.pumpAndSettle();
    expect(selections.whereType<OcrTextSelection>(), isEmpty);
    expect(phases, <bool>[true, false]);
  });

  testWidgets('触控板 PointerPanZoom、右键和滚轮不触发选字且保留宿主入口', (tester) async {
    final phases = <bool>[];
    final controller = TransformationController();
    addTearDown(controller.dispose);
    var secondaryTaps = 0;
    var signals = 0;
    await tester.pumpWidget(Listener(
      onPointerSignal: (_) => signals++,
      child: GestureDetector(
        onSecondaryTapUp: (_) => secondaryTaps++,
        child: _interactiveHost(controller: controller, onSelection: (_) {}, onDrag: phases.add),
      ),
    ));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    final trackpad = await tester.createGesture(kind: ui.PointerDeviceKind.trackpad);
    await trackpad.panZoomStart(origin + const Offset(100, 25));
    await trackpad.panZoomUpdate(origin + const Offset(100, 25), scale: 1.5);
    await tester.pump();
    await trackpad.panZoomUpdate(origin + const Offset(100, 25), scale: 2);
    await tester.pump();
    await trackpad.panZoomEnd();
    await tester.pumpAndSettle();
    expect(controller.value.getMaxScaleOnAxis(), greaterThan(1));
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await mouse.down(origin + const Offset(100, 25));
    await mouse.up();
    await tester.pumpAndSettle();
    expect(secondaryTaps, 1);
    await tester.sendEventToBinding(PointerScrollEvent(position: origin + const Offset(100, 25), scrollDelta: const Offset(0, -40)));
    await tester.pumpAndSettle();
    expect(signals, 1);
    expect(phases, isEmpty);
  });

  testWidgets('双击保留整行选择，单字行也可双击复制', (tester) async {
    OcrTextSelection? selection;
    final single = _singleUnitLine('甲', 120);
    await tester.pumpWidget(_host(OcrOverlayViewer(
      image: MemoryImage(_imageBytes()),
      imageSize: _imageSize,
      lines: <OcrLine>[_rowLine, single],
      selectionEnabled: true,
      onSelectionChanged: (value) => selection = value,
    )));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    await tester.tapAt(origin + const Offset(40, 25));
    await tester.pump(_betweenTaps);
    await tester.tapAt(origin + const Offset(40, 25));
    await tester.pumpAndSettle();
    expect(selection?.text, 'ab');
    await tester.pump(_tapRecognitionWait);
    await tester.tapAt(origin + const Offset(40, 140));
    await tester.pump(_betweenTaps);
    await tester.tapAt(origin + const Offset(40, 140));
    await tester.pumpAndSettle();
    expect(selection?.text, '甲');
  });

  testWidgets('活动拖选时关闭入口帧后结束生命周期，指针抬起不提交旧选区', (tester) async {
    final image = MemoryImage(_imageBytes());
    var enabled = true;
    var dragging = false;
    final phases = <bool>[];
    final selections = <OcrTextSelection?>[];
    late StateSetter updateHost;
    await tester.pumpWidget(_host(StatefulBuilder(builder: (context, setHostState) {
      updateHost = setHostState;
      return OcrOverlayViewer(
        image: image,
        imageSize: _imageSize,
        lines: const <OcrLine>[_rowLine],
        selectionEnabled: enabled,
        onSelectionChanged: selections.add,
        onSelectionDragChanged: (value) {
          phases.add(value);
          setHostState(() => dragging = value);
        },
      );
    })));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    final gesture = await tester.startGesture(origin + const Offset(40, 25));
    await tester.pump();
    await gesture.moveTo(origin + const Offset(160, 25));
    await tester.pump();
    expect(dragging, isTrue);
    updateHost(() => enabled = false);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(dragging, isFalse);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(phases, <bool>[true, false]);
    expect(selections.whereType<OcrTextSelection>(), isEmpty);
  });

  testWidgets('currentSelection 在 viewport 重排后返回最新局部 bounds 且不额外通知', (tester) async {
    final viewerKey = GlobalKey<OcrOverlayViewerState>();
    final image = MemoryImage(_imageBytes());
    var viewport = _imageSize;
    var notifications = 0;
    OcrTextSelection? notifiedSelection;
    late StateSetter updateHost;
    await tester.pumpWidget(MaterialApp(home: Center(child: StatefulBuilder(builder: (context, setHostState) {
      updateHost = setHostState;
      return SizedBox(
        width: viewport.width,
        height: viewport.height,
        child: OcrOverlayViewer(
          key: viewerKey,
          image: image,
          imageSize: _imageSize,
          lines: const <OcrLine>[_rowLine],
          selectionEnabled: true,
          onSelectionChanged: (value) {
            notifications++;
            notifiedSelection = value;
          },
        ),
      );
    }))));
    expect(viewerKey.currentState!.currentSelection, isNull);
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    await _dragSelection(tester, origin + const Offset(40, 25), origin + const Offset(160, 25));
    final before = viewerKey.currentState!.currentSelection!;
    expect(before.text, notifiedSelection!.text);
    expect(before.rects, notifiedSelection!.rects);
    expect(before.bounds, const Rect.fromLTWH(0, 0, 200, 50));
    final beforeNotifications = notifications;
    updateHost(() => viewport = const Size(400, 300));
    await tester.pump();
    final after = viewerKey.currentState!.currentSelection!;
    expect(after.text, 'ab');
    expect(after.bounds, const Rect.fromLTWH(100, 0, 200, 50));
    expect(notifications, beforeNotifications);
    viewerKey.currentState!.clearSelection();
    await tester.pump();
    expect(viewerKey.currentState!.currentSelection, isNull);
  });

  testWidgets('父组件 build 时切换文字可安全清除选区并在帧后通知', (tester) async {
    final image = MemoryImage(_imageBytes());
    final replacement = <OcrLine>[_singleUnitLine('新', 80)];
    var lines = const <OcrLine>[_rowLine];
    OcrTextSelection? selection;
    late StateSetter updateHost;
    await tester.pumpWidget(_host(StatefulBuilder(builder: (context, setHostState) {
      updateHost = setHostState;
      return OcrOverlayViewer(
        image: image,
        imageSize: _imageSize,
        lines: lines,
        selectionEnabled: true,
        onSelectionChanged: (value) => setHostState(() => selection = value),
      );
    })));
    final origin = tester.getTopLeft(find.byType(OcrOverlayViewer));
    await _dragSelection(tester, origin + const Offset(40, 25), origin + const Offset(160, 25));
    expect(selection?.text, 'ab');
    updateHost(() => lines = replacement);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(selection, isNull);
  });
}

/// 组合真实图片缩放与可选翻页宿主，按下生命周期只暂停单指导航，不关闭缩放。
Widget _interactiveHost({
  required TransformationController controller,
  required ValueChanged<OcrTextSelection?> onSelection,
  required ValueChanged<bool> onDrag,
  PageController? pages,
}) {
  final image = MemoryImage(_imageBytes());
  var dragging = false;
  return _host(StatefulBuilder(builder: (context, setHostState) {
    final viewer = InteractiveViewer(
      transformationController: controller,
      boundaryMargin: const EdgeInsets.all(500),
      panEnabled: !dragging,
      child: OcrOverlayViewer(
        image: image,
        imageSize: _imageSize,
        lines: const <OcrLine>[_rowLine],
        selectionEnabled: true,
        onSelectionChanged: onSelection,
        onSelectionDragChanged: (value) {
          onDrag(value);
          setHostState(() => dragging = value);
        },
      ),
    );
    if (pages == null) {
      return viewer;
    }
    return PageView(
      controller: pages,
      physics: dragging ? const NeverScrollableScrollPhysics() : const PageScrollPhysics(),
      children: <Widget>[viewer, const ColoredBox(color: Colors.blue)],
    );
  }));
}

/// 单次位移跨过拖动阈值，验证锚点来自 PointerDown 而非接管后的坐标。
Future<void> _dragSelection(WidgetTester tester, Offset from, Offset to) async {
  final gesture = await tester.startGesture(from);
  await gesture.moveTo(to);
  await tester.pump();
  await gesture.up();
  await tester.pumpAndSettle();
}

/// 读取截图指定像素的红色通道，坐标使用组件的逻辑像素。
int _redAt(ByteData data, int width, int x, int y) => data.getUint8((y * width + x) * 4);

/// 读取当前鼠标光标形状；组件自身不缓存光标，只能从渲染绑定的鼠标追踪器取。
MouseCursor? _cursorOf(WidgetTester tester) {
  final binding = tester.binding as RendererBinding;
  return binding.mouseTracker.debugDeviceActiveCursor(1);
}
