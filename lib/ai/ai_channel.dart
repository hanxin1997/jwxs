/// The workspace sends only the messages it explicitly prepares for a task.
abstract interface class AiChannel {
  Future<String> complete({required List<AiMessage> messages});
}

enum AiRole { system, user, assistant }

final class AiMessage {
  const AiMessage(this.role, this.text);

  final AiRole role;
  final String text;
}

enum AiFailure {
  invalidConfiguration,
  invalidRequest,
  timeout,
  connection,
  rejected,
  invalidResponse,
  invalidSource,
  invalidDraft,
}

/// Safe for the UI to display. It never holds provider text or credentials.
final class AiException implements Exception {
  const AiException(this.failure, {this.statusCode});

  final AiFailure failure;
  final int? statusCode;

  String get message => switch (failure) {
    AiFailure.invalidConfiguration => 'AI 通道配置无效，请检查地址、模型和密钥格式。',
    AiFailure.invalidRequest => 'AI 请求无效，或通道已关闭。',
    AiFailure.timeout => 'AI 请求超时，请稍后再试。',
    AiFailure.connection => '无法连接 AI 服务，请检查地址和网络。',
    AiFailure.rejected => statusCode == null
        ? 'AI 服务拒绝了请求。'
        : 'AI 服务拒绝了请求（HTTP $statusCode）。',
    AiFailure.invalidResponse => 'AI 服务的响应为空、过大或格式无效。',
    AiFailure.invalidSource => '请选择非空的小说素材，并将长度控制在 12000 以内。',
    AiFailure.invalidDraft => '资料格式或引文校验未通过，请缩小范围或重试。',
  };

  @override
  String toString() => message;
}
