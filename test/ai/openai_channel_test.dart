import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:novel_workspace/ai/ai_channel.dart';
import 'package:novel_workspace/ai/openai_channel.dart';

final class _FakeClient extends http.BaseClient {
  _FakeClient(this._send);

  final Future<http.StreamedResponse> Function(http.BaseRequest) _send;
  bool wasClosed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _send(request);

  @override
  void close() => wasClosed = true;
}

http.StreamedResponse _response(String body, {int status = 200}) =>
    http.StreamedResponse(Stream.value(utf8.encode(body)), status);

TypeMatcher<AiException> _failure(AiFailure failure) => isA<AiException>().having(
  (exception) => exception.failure,
  'failure',
  failure,
);

const _messages = [
  AiMessage(AiRole.system, '请生成草稿'),
  AiMessage(AiRole.user, '她在水塔边等人。'),
];

void main() {
  test('posts the model and UTF-8 messages to the configured API root', () async {
    final client = _FakeClient((request) async {
      expect(request.method, 'POST');
      expect(request.url.toString(), 'https://example.test/proxy/v1/chat/completions');
      expect(request.followRedirects, isFalse);
      expect(request.headers['authorization'], 'Bearer example-key');
      expect(request.headers['content-type'], 'application/json; charset=utf-8');
      final typedRequest = request as http.Request;
      expect(jsonDecode(utf8.decode(typedRequest.bodyBytes)), {
        'model': 'custom-model',
        'stream': false,
        'messages': [
          {'role': 'system', 'content': '请生成草稿'},
          {'role': 'user', 'content': '她在水塔边等人。'},
        ],
      });
      return _response('{"choices":[{"message":{"content":"角色草稿"}}]}');
    });
    final channel = OpenAiChannel(
      baseUrl: 'https://example.test/proxy/v1/',
      model: 'custom-model',
      apiKey: 'example-key',
      client: client,
    );
    expect(await channel.complete(messages: _messages), '角色草稿');
    channel.close();
    expect(client.wasClosed, isFalse);
    await expectLater(
      channel.complete(messages: _messages),
      throwsA(_failure(AiFailure.invalidRequest)),
    );
  });

  test('rejects redirects and preserves only the provider status', () async {
    var requests = 0;
    final channel = OpenAiChannel(
      baseUrl: 'https://example.test/v1',
      model: 'custom-model',
      client: _FakeClient((request) async {
        requests++;
        expect(request.followRedirects, isFalse);
        expect(request.headers['authorization'], isNull);
        return http.StreamedResponse(
          Stream.value(utf8.encode('secret-in-provider-body')),
          302,
          headers: {'location': 'https://unrelated.test/v1'},
        );
      }),
    );
    addTearDown(channel.close);

    await expectLater(
      channel.complete(messages: _messages),
      throwsA(
        _failure(AiFailure.rejected)
            .having((error) => error.statusCode, 'statusCode', 302)
            .having((error) => error.toString(), 'display message', isNot(contains('secret'))),
      ),
    );
    expect(requests, 1);
  });

  test('validates the base URL and authorization header before sending', () {
    for (final invalid in [
      'https://example.test/v1?key=example-key',
      'https://example.test/v1#extra',
      'https://user:password@example.test/v1',
      'http://remote.example.test/v1',
      'http://127.0.0.1.example.test/v1',
      'http://localhost:65536/v1',
      'example.test/v1',
      'file:///v1',
    ]) {
      expect(
        () => OpenAiChannel(baseUrl: invalid, model: 'custom-model'),
        throwsA(_failure(AiFailure.invalidConfiguration)),
        reason: invalid,
      );
    }
    expect(
      () => OpenAiChannel(
        baseUrl: 'https://example.test/v1',
        model: 'custom-model',
        apiKey: 'example-key\nunsafe-value',
      ),
      throwsA(_failure(AiFailure.invalidConfiguration)),
    );
    for (final host in ['localhost', '127.0.0.1', '[::1]']) {
      OpenAiChannel(baseUrl: 'http://$host:11434/v1', model: 'local').close();
    }
    OpenAiChannel(
      baseUrl: 'http://remote.example.test/v1',
      model: 'remote',
      allowInsecureHttp: true,
    ).close();
  });

  test('times out while reading a response body', () async {
    final stream = StreamController<List<int>>();
    final channel = OpenAiChannel(
      baseUrl: 'https://example.test/v1',
      model: 'custom-model',
      timeout: const Duration(milliseconds: 20),
      client: _FakeClient((_) async => http.StreamedResponse(stream.stream, 200)),
    );
    addTearDown(channel.close);
    addTearDown(stream.close);

    await expectLater(
      channel.complete(messages: _messages),
      throwsA(_failure(AiFailure.timeout)),
    );
  });

  test('rejects invalid requests before calling the transport', () async {
    var requests = 0;
    final channel = OpenAiChannel(
      baseUrl: 'https://example.test/v1',
      model: 'custom-model',
      client: _FakeClient((_) async {
        requests++;
        return _response('{}');
      }),
    );
    addTearDown(channel.close);

    for (final messages in <List<AiMessage>>[
      [],
      [const AiMessage(AiRole.user, ' \n ')],
      List.filled(41, const AiMessage(AiRole.user, '素材')),
      [AiMessage(AiRole.user, List.filled(96001, '文').join())],
    ]) {
      await expectLater(
        channel.complete(messages: messages),
        throwsA(_failure(AiFailure.invalidRequest)),
      );
    }
    expect(requests, 0);
  });

  test('rejects malformed, empty, truncated, or oversized responses', () async {
    final responses = [
      _response('invalid-json'),
      _response('{"choices":[]}'),
      _response('{"choices":[{"message":{"content":"  "}}]}'),
      _response('{"choices":[{"finish_reason":"length","message":{"content":"a"}}]}'),
      http.StreamedResponse(Stream.value(List.filled(256 * 1024 + 1, 0)), 200),
    ];
    for (final response in responses) {
      final channel = OpenAiChannel(
        baseUrl: 'https://example.test/v1',
        model: 'custom-model',
        client: _FakeClient((_) async => response),
      );
      await expectLater(
        channel.complete(messages: _messages),
        throwsA(_failure(AiFailure.invalidResponse)),
      );
      channel.close();
    }
  });

  test('removes potentially sensitive transport errors from display', () async {
    final channel = OpenAiChannel(
      baseUrl: 'https://example.test/v1',
      model: 'custom-model',
      apiKey: 'example-key',
      client: _FakeClient((_) async => throw StateError('example-key')),
    );
    addTearDown(channel.close);

    await expectLater(
      channel.complete(messages: _messages),
      throwsA(
        _failure(AiFailure.connection).having(
          (error) => error.toString(),
          'display message',
          isNot(contains('example-key')),
        ),
      ),
    );
  });
}
