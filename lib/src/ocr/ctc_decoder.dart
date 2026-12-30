import 'dart:convert';
import 'model_reader.dart';

/// CTC 解码器：把识别模型输出的概率张量转换为文本。
///
/// 索引 0 为 CTC blank，后续类别与字典对应，最后一类为空格。
/// 模型输出类别数必须等于字典字符数加二。
class CtcDecoder {
  /// 用给定的字典创建解码器；下标 0 对应模型类别 1。
  ///
  /// 通用入口请使用 [load]，此处公开构造便于单元测试注入小字典。
  CtcDecoder(this._characters);

  /// 模型字典文件的资源路径，与 pubspec 中的声明保持一致。
  static const String dictAssetPath = 'assets/models/ppocr_dict.txt';

  /// CTC 空白符类别索引。
  static const int blankIndex = 0;

  /// 字典内容，下标 0 对应模型类别 1。
  final List<String> _characters;

  /// 从资源加载字典；文件为空或读取失败时抛出异常。
  static Future<CtcDecoder> load([String path = dictAssetPath]) async {
    final String raw = await _readText(path);
    final List<String> characters = raw
        .replaceAll('\r\n', '\n')
        .split('\n')
      ..removeWhere((String line) => line.isEmpty);
    if (characters.isEmpty) {
      throw StateError('Character dictionary is empty: $path');
    }
    return CtcDecoder(characters);
  }

  /// 根据路径类型读取字典，绝对路径不写入应用缓存。
  static Future<String> _readText(String path) {
    return readModelBytes(path).then((data) => utf8.decode(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes)));
  }

  /// 字典字符数量，用于校验模型输出维度。
  int get dictionarySize => _characters.length;

  /// 解码单个样本的输出。
  ///
  /// [timesteps] 为时间步数量，[classCount] 为每个时间步的类别数，
  /// [data] 为按 `[T, C]` 顺序展开的扁平数据。返回文本与平均置信度。
  /// 可直接读取插件的数值列表，避免为解码再创建整份 Float32 数组。
  ///
  /// 同时记录每个输出字符占据的时间步区间 [DecodedChar.startStep]、
  /// [DecodedChar.endStep]，供上层把字符映射回图像的横向列区间。
  DecodedText decode(List<num> data, int timesteps, int classCount) {
    if (classCount <= 1 || timesteps <= 0) {
      return const DecodedText(text: '', confidence: 0, chars: <DecodedChar>[]);
    }

    final StringBuffer buffer = StringBuffer();
    final List<DecodedChar> chars = <DecodedChar>[];
    double scoreSum = 0;
    int scoreCount = 0;
    int previousIndex = -1;
    // 当前字符所属类别与其累计置信度，被同字符的后续时间步持续扩大区间。
    int currentIndex = -1;
    double currentScoreSum = 0;
    int currentScoreCount = 0;

    for (int t = 0; t < timesteps; t++) {
      final int offset = t * classCount;
      int bestIndex = 0;
      double bestScore = data[offset].toDouble();
      for (int c = 1; c < classCount; c++) {
        final double value = data[offset + c].toDouble();
        if (value > bestScore) {
          bestScore = value;
          bestIndex = c;
        }
      }

      // CTC 规则：跳过空白符，并合并连续重复的同一字符。
      if (bestIndex != blankIndex && bestIndex != previousIndex) {
        final String character = _characterAt(bestIndex, classCount);
        buffer.write(character);
        scoreSum += bestScore;
        scoreCount++;
        currentIndex = bestIndex;
        currentScoreSum = bestScore;
        currentScoreCount = 1;
        // 步区间按半开区间 [start, end) 记录，起始时间步即当前时间步。
        chars.add(DecodedChar(
          text: character,
          startStep: t,
          endStep: t + 1,
          confidence: bestScore,
        ));
      } else if (bestIndex != blankIndex && bestIndex == currentIndex) {
        // 同一字符连续占用的时间步向右延伸区间，置信度按步数平均。
        currentScoreSum += bestScore;
        currentScoreCount++;
        final DecodedChar last = chars.last;
        chars[chars.length - 1] = DecodedChar(
          text: last.text,
          startStep: last.startStep,
          endStep: t + 1,
          confidence: currentScoreSum / currentScoreCount,
        );
      }
      previousIndex = bestIndex;
    }

    return DecodedText(
      text: buffer.toString(),
      confidence: scoreCount == 0 ? 0 : scoreSum / scoreCount,
      chars: chars,
    );
  }

  /// 把模型类别索引换算为字符。
  ///
  /// 模型类别布局固定为：0 为 blank、1..字典长度 对应字典、最后一个类别为空格。
  String _characterAt(int index, int classCount) {
    final int dictIndex = index - 1;
    if (dictIndex < _characters.length) {
      return _characters[dictIndex];
    }
    return index == classCount - 1 ? ' ' : '';
  }
}

/// 单行文本的解码结果。
class DecodedText {
  const DecodedText({
    required this.text,
    required this.confidence,
    this.chars = const <DecodedChar>[],
  });

  final String text;
  final double confidence;

  /// 解码出的字符序列及其时间步区间，顺序与 [text] 的字符顺序一致。
  final List<DecodedChar> chars;
}

/// 单个输出字符及其在识别输出中占据的时间步区间。
class DecodedChar {
  const DecodedChar({
    required this.text,
    required this.startStep,
    required this.endStep,
    required this.confidence,
  });

  final String text;

  /// 起始时间步，闭区间端点。
  final int startStep;

  /// 结束时间步，开区间端点，实际占用 `[startStep, endStep)`。
  final int endStep;

  /// 该字符各时间步最高概率的平均值。
  final double confidence;
}
