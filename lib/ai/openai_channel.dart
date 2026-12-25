import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'ai_channel.dart';

/// A non-streaming OpenAI-compatible chat completions channel.
///
/// [baseUrl] is the provider's API root, such as `https://api.openai.com/v1`.
/// An injected [client] remains caller-owned and must honor redirect settings.
final class OpenAiChannel implements AiChannel {
  OpenAiChannel({
    required String baseUrl,
    required String model,
    String apiKey = '',
    bool allowInsecureHttp = false,
    http.Client? client,
    Duration timeout = const Duration(seconds: 45),
  }) : _endpoint = _chatEndpoint(baseUrl, allowInsecureHttp),
       _model = model.trim(),
       _apiKey = apiKey.trim(),
       _client = client,
       _timeout = timeout {
    if (_model.isEmpty ||
        _model.length > 200 ||
        _controlCharacters.hasMatch(_model) ||
        _apiKey.length > 4096 ||
        _invalidHeaderCharacters.hasMatch(_apiKey) ||
        timeout <= Duration.zero) {
      throw const AiException(AiFailure.invalidConfiguration);
    }
  }

  static final _controlCharacters = RegExp(r'[\x00-\x1f\x7f]');
  static final _invalidHeaderCharacters = RegExp(r'[^\x21-\x7e]');
  static const _maxResponseBytes = 256 * 1024;
  // Leaves room for the character task's worst-case JSON escaping.
  static const _maxInputLength = 96000;
  final Uri _endpoint;
  final String _model;
  final String _apiKey;
  final http.Client? _client;
  final Duration _timeout;
  final _ownedClients = <http.Client>{};
  bool _closed = false;

  static Uri _chatEndpoint(String raw, bool allowInsecureHttp) {
    final base = Uri.tryParse(raw.trim());
    if (base == null ||
        !base.hasAuthority ||
        base.host.isEmpty ||
        base.port > 65535 ||
        base.authority.contains('@') ||
        base.hasQuery ||
        base.hasFragment ||
        (base.scheme != 'https' &&
            (base.scheme != 'http' ||
                (!allowInsecureHttp && !_isLoopback(base.host))))) {
      throw const AiException(AiFailure.invalidConfiguration);
    }

    final segments = base.pathSegments.toList();
    while (segments.isNotEmpty && segments.last.isEmpty) {
      segments.removeLast();
    }
    return base.replace(pathSegments: [...segments, 'chat', 'completions']);
  }

  static bool _isLoopback(String host) {
    // Keep this an explicit allowlist rather than resolving arbitrary hosts.
    return host == 'localhost' || host == '127.0.0.1' || host == '::1';
  }

  @override
  Future<String> complete({required List<AiMessage> messages}) async {
    if (_closed || messages.isEmpty || messages.length > 40) {
      throw const AiException(AiFailure.invalidRequest);
    }
    var length = 0;
    for (final message in messages) {
      length += message.text.length;
      if (length > _maxInputLength || message.text.trim().isEmpty) {
        throw const AiException(AiFailure.invalidRequest);
      }
    }

    http.Client? ownedClient;
    try {
      final client = _client ?? (ownedClient = http.Client());
      if (ownedClient != null) _ownedClients.add(ownedClient);
      return await _request(client, messages).timeout(_timeout);
    } on TimeoutException {
      throw const AiException(AiFailure.timeout);
    } on AiException {
      rethrow;
    } catch (_) {
      // Transport errors can contain the authorization header or endpoint.
      throw const AiException(AiFailure.connection);
    } finally {
      if (ownedClient != null && _ownedClients.remove(ownedClient)) {
        ownedClient.close();
      }
    }
  }

  Future<String> _request(http.Client client, List<AiMessage> messages) async {
    final request = http.Request('POST', _endpoint)
      ..followRedirects = false
      ..headers['Accept'] = 'application/json'
      ..headers['Content-Type'] = 'application/json; charset=utf-8'
      ..body = jsonEncode({
        'model': _model,
        'stream': false,
        'messages': [
          for (final message in messages)
            {'role': message.role.name, 'content': message.text},
        ],
      });
    if (_apiKey.isNotEmpty) {
      request.headers['Authorization'] = 'Bearer $_apiKey';
    }

    final response = await client.send(request);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      await _discard(response);
      throw AiException(AiFailure.rejected, statusCode: response.statusCode);
    }
    if ((response.contentLength ?? 0) > _maxResponseBytes) {
      await _discard(response);
      throw const AiException(AiFailure.invalidResponse);
    }

    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.stream) {
      if (bytes.length + chunk.length > _maxResponseBytes) {
        throw const AiException(AiFailure.invalidResponse);
      }
      bytes.add(chunk);
    }

    try {
      final payload = jsonDecode(utf8.decode(bytes.takeBytes()));
      if (payload is Map<String, dynamic>) {
        final choices = payload['choices'];
        if (choices is List<dynamic> && choices.isNotEmpty) {
          final first = choices.first;
          if (first is Map<String, dynamic> &&
              first['finish_reason'] != 'length' &&
              first['finish_reason'] != 'content_filter') {
            final message = first['message'];
            if (message is Map<String, dynamic>) {
              final content = message['content'];
              if (content is String && content.trim().isNotEmpty) {
                return content;
              }
            }
          }
        }
      }
    } on FormatException {
      // Parsing exceptions may include the provider's raw response.
    }
    throw const AiException(AiFailure.invalidResponse);
  }

  Future<void> _discard(http.StreamedResponse response) async {
    // Cancel the body stream without reading or logging any error content.
    await response.stream.listen(null, onError: (Object _) {}).cancel();
  }

  void close() {
    _closed = true;
    for (final client in _ownedClients) {
      client.close();
    }
    _ownedClients.clear();
  }
}
