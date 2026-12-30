import 'package:ppocr_onnx/src/ocr/ocr_engine.dart';

import 'multi_image_harness.dart';

/// 使用当前源码运行 manifest 中的真实图片；所有本机路径均通过 dart-define 提供。
void main() {
  registerMultiImageTests(
    createEngine: (directory) => OcrEngine(modelPath: directory),
    parseMode: (name) => OcrMode.values.byName(name),
  );
}
