import 'ai_channel.dart';
import 'character_draft.dart';

const clueStates = ['未确认', '未回收', '已呼应', '已回收', '存疑'];

/// Missing evidence for a payoff does not establish that a clue is unresolved.
final class ForeshadowDraft {
  ForeshadowDraft({
    required this.title,
    required this.summary,
    required this.first,
    required this.people,
    required this.echoes,
    required this.status,
  }) {
    if (!clueStates.contains(status)) throw const AiException(AiFailure.invalidDraft);
  }

  final String title, summary, first, people, echoes, status;

  String toMarkdown() {
    final escape = CharacterDraft.escapeMarkdown;
    return '''# ${escape(title)}

## 线索概述

${escape(summary)}

## 首次出现（所选范围）

${escape(first)}

## 相关人物

${escape(people)}

## 后续呼应

${escape(echoes)}

## 当前状态

$status
''';
  }
}
