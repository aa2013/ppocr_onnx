import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

// Flutter's test tooling already resolves crypto; no application dependency is required.
// ignore: depend_on_referenced_packages
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';

const _manifestPath = String.fromEnvironment('OCR_MANIFEST');
const _modelDirectory = String.fromEnvironment('OCR_MODEL_DIR');
const _outputDirectory = String.fromEnvironment('OCR_OUTPUT_DIR');
const _sourceLabel = String.fromEnvironment('OCR_SOURCE', defaultValue: 'current');
const _sourceRoot = String.fromEnvironment('OCR_SOURCE_ROOT');
const _modelFiles = <String>['ppocr_det.onnx', 'ppocr_rec.onnx', 'ppocr_dict.txt'];
const _jsonEncoder = JsonEncoder.withIndent('  ');

/// 注册真实多图推理。manifest 为 {"images":[{"imagePath":"...","modes":["fast","accurate"]}]}。
///
/// 工厂与模式解析由入口注入，使冻结的 file:// 源码和当前 package 源码共用同一测试。
/// dynamic 只跨越两个源码快照的名义类型边界，不替换模型、输入或推理结果。
void registerMultiImageTests({
  required dynamic Function(String directory) createEngine,
  required dynamic Function(String name) parseMode,
}) {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  test('manifest images execute real ONNX inference', () async {
    expect(_manifestPath, isNotEmpty, reason: 'Pass --dart-define=OCR_MANIFEST=<json>');
    expect(_modelDirectory, isNotEmpty, reason: 'Pass one complete model directory');
    expect(_outputDirectory, isNotEmpty, reason: 'Pass --dart-define=OCR_OUTPUT_DIR=<directory>');
    final manifest = jsonDecode(await File(_manifestPath).readAsString()) as Map<String, dynamic>;
    final images = manifest['images'] as List<dynamic>;
    expect(images, isNotEmpty);
    final output = await Directory(_outputDirectory).create(recursive: true);
    final model = await _fingerprintModels(_modelDirectory);
    final sourceFiles = await _fingerprintSource(_sourceRoot);
    final run = <String, dynamic>{
      'source': _sourceLabel,
      'sourceRoot': _sourceRoot,
      'sourceFiles': sourceFiles,
      'manifestPath': File(_manifestPath).absolute.path,
      'manifestSha256': sha256.convert(await File(_manifestPath).readAsBytes()).toString(),
      'startedAt': DateTime.now().toUtc().toIso8601String(),
      'platform': Platform.operatingSystem,
      'model': model,
      'results': <Map<String, dynamic>>[],
    };
    await _writeJson('${output.path}/run.json', run);
    final dynamic engine = createEngine(_modelDirectory);
    addTearDown(() async {
      await engine.dispose();
    });
    run['loadMillis'] = await engine.load();
    expect(engine.isReady, isTrue);
    final failures = <String>[];
    final outputNames = <String>{};
    for (final dynamic item in images) {
      final imagePath = item['imagePath'] as String;
      final modes = item['modes'] as List<dynamic>;
      expect(modes, isNotEmpty);
      final imageFile = File(imagePath);
      final bytes = await imageFile.readAsBytes();
      final image = img.decodeImage(bytes);
      expect(image, isNotNull, reason: 'Cannot decode $imagePath');
      final stem = imageFile.uri.pathSegments.last.replaceFirst(RegExp(r'\.[^.]+$'), '');
      final imageHash = sha256.convert(bytes).toString();
      for (final dynamic value in modes) {
        final modeName = value as String;
        final name = '$stem.$modeName';
        expect(outputNames.add(name), isTrue, reason: 'Output names must be unique: $name');
        final path = '${output.path}/$name.json';
        final watch = Stopwatch()..start();
        try {
          final dynamic result = await engine.run(bytes, mode: parseMode(modeName));
          watch.stop();
          final lines = <Map<String, dynamic>>[
            for (final dynamic line in result.lines) _serializeLine(line),
          ];
          final data = <String, dynamic>{
            'source': _sourceLabel,
            'imagePath': imageFile.absolute.path,
            'imageSha256': imageHash,
            'mode': modeName,
            'width': image!.width,
            'height': image.height,
            'model': model,
            'text': result.fullText,
            'lines': lines,
            'timing': {
              'loadMillis': run['loadMillis'],
              'wallMillis': watch.elapsedMilliseconds,
              'detectMillis': result.detectMillis,
              'recognizeMillis': result.recognizeMillis,
              'totalMillis': result.totalMillis,
            },
            'diagnostics': _serializeDiagnostics(result.diagnostics),
          };
          await _writeJson(path, data);
          await File('${output.path}/$name.txt').writeAsString(result.fullText as String);
          (run['results'] as List).add({
            'imagePath': imageFile.absolute.path,
            'mode': modeName,
            'outputPath': path,
            'lineCount': lines.length,
            'charCount': lines.fold<int>(0, (sum, line) => sum + (line['chars'] as List).length),
            'timing': data['timing'],
          });
          if (lines.isEmpty) {
            failures.add('$name: no text lines');
          }
          // ignore: avoid_print
          print('[multi-image] $_sourceLabel $name lines=${lines.length} wall=${watch.elapsedMilliseconds}ms -> $path');
        } catch (error, stack) {
          failures.add('$name: $error');
          await _writeJson(path, {
            'source': _sourceLabel,
            'imagePath': imageFile.absolute.path,
            'mode': modeName,
            'model': model,
            'error': error.toString(),
            'stack': stack.toString(),
          });
        }
        await _writeJson('${output.path}/run.json', run);
      }
    }
    run['finishedAt'] = DateTime.now().toUtc().toIso8601String();
    run['failures'] = failures;
    await _writeJson('${output.path}/run.json', run);
    expect(failures, isEmpty, reason: failures.join('\n'));
  }, timeout: const Timeout(Duration(minutes: 30)));
}

/// 对同目录的检测、识别、字典逐个计算哈希，避免不同运行悄悄混用模型。
Future<Map<String, dynamic>> _fingerprintModels(String directory) async {
  final files = <String, dynamic>{};
  for (final name in _modelFiles) {
    final file = File('$directory/$name');
    final bytes = await file.readAsBytes();
    files[name] = {'path': file.absolute.path, 'bytes': bytes.length, 'sha256': sha256.convert(bytes).toString()};
  }
  return {'directory': Directory(directory).absolute.path, 'files': files};
}

/// 可选记录实际源码快照的 Dart 文件哈希；根目录由 runner 的参数提供。
Future<Map<String, String>> _fingerprintSource(String root) async {
  final hashes = <String, String>{};
  if (root.isEmpty) {
    return hashes;
  }
  final directory = Directory(root);
  final entities = await directory.list(recursive: true, followLinks: false).toList();
  final files = entities.whereType<File>().where((file) => file.path.endsWith('.dart')).toList();
  files.sort((left, right) => left.path.compareTo(right.path));
  for (final file in files) {
    final relative = file.path.substring(directory.path.length).replaceAll('\\', '/');
    hashes[relative] = sha256.convert(await file.readAsBytes()).toString();
  }
  return hashes;
}

/// 将行与逐字符四边形按原图浮点坐标无损输出，不做修正或归一化。
Map<String, dynamic> _serializeLine(dynamic line) {
  return {
    'text': line.text,
    'confidence': line.confidence,
    'polygon': _serializePolygon(line.polygon as List<ui.Offset>),
    'chars': [
      for (final dynamic character in line.chars)
        {
          'text': character.text,
          'confidence': character.confidence,
          'polygon': _serializePolygon(character.polygon as List<ui.Offset>),
        },
    ],
  };
}

/// 按 TL/TR/BR/BL 的原始顺序保留坐标，JSON 不依赖 Dart UI 类型。
List<List<double>> _serializePolygon(List<ui.Offset> polygon) {
  return polygon.map((point) => <double>[point.dx, point.dy]).toList();
}

/// 保留完整阶段计数与步骤耗时；未提供诊断的引擎保持 null。
Map<String, dynamic>? _serializeDiagnostics(dynamic diagnostics) {
  if (diagnostics == null) {
    return null;
  }
  return {
    'accurate': diagnostics.accurate,
    'width': diagnostics.width,
    'height': diagnostics.height,
    'branchCount': diagnostics.branchCount,
    'regionCount': diagnostics.regionCount,
    'lineCount': diagnostics.lineCount,
    'detection': _serializeStage(diagnostics.detection),
    'recognition': _serializeStage(diagnostics.recognition),
  };
}

/// 步骤名称来自引擎枚举，耗时统一使用微秒，避免精度截断。
Map<String, dynamic> _serializeStage(dynamic stage) {
  final steps = <String, int>{};
  for (final dynamic entry in stage.steps.entries) {
    // Enum.name 是静态扩展成员，跨源码快照读取时仍需保留 Enum 静态类型。
    final step = entry.key as Enum;
    steps[step.name] = entry.value as int;
  }
  return {
    'totalMicros': stage.totalMicros,
    'inferenceCount': stage.inferenceCount,
    'maxInferenceMicros': stage.maxInferenceMicros,
    'averageInferenceMicros': stage.averageInferenceMicros,
    'outputElements': stage.outputElements,
    'steps': steps,
  };
}

/// 每次结果完成后立即落盘，后续某张图片失败也保留之前的真实输出。
Future<void> _writeJson(String path, Map<String, dynamic> value) async {
  await File(path).writeAsString(_jsonEncoder.convert(value));
}
