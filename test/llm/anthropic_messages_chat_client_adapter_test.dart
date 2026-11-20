import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dart_openai_sdk/dart_openai_sdk.dart';
import 'package:liteagent_core/src/core/agents/llm/model.dart';
import 'package:liteagent_core/src/core/agents/llm/openai_executor.dart';
import 'package:liteagent_core/src/core/agents/model.dart';
import 'package:liteagent_core/src/core/llm/client/adapters/anthropic_messages_chat_client_adapter.dart';
import 'package:liteagent_core/src/core/llm/model.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

class _CapturedRequest {
  _CapturedRequest(this.method, this.uri, this.headers, this.body);

  final String method;
  final Uri uri;
  final HttpHeaders headers;
  final Map<String, dynamic> body;
}

typedef _Handler = Future<void> Function(
  HttpRequest request,
  _CapturedRequest captured,
);

const _toolUseSse = '''
event: message_start
data:{"type":"message_start","message":{"id":"msg_01","type":"message","role":"assistant","model":"claude-haiku-5-5","content":[],"stop_reason":null,"usage":{"input_tokens":390,"output_tokens":1}}}

event: content_block_start
data:{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

event: ping
data:{"type":"ping"}

event: content_block_delta
data:{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Checking the weather."}}

event: content_block_stop
data:{"type":"content_block_stop","index":0}

event: content_block_start
data:{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_01","name":"get_weather","input":{}}}

event: content_block_delta
data:{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":""}}

event: content_block_delta
data:{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\"city\\":"}}

event: content_block_delta
data:{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"\\"Paris\\"}"}}

event: content_block_stop
data:{"type":"content_block_stop","index":1}

event: message_delta
data:{"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"input_tokens":394,"output_tokens":57}}

event: message_stop
data:{"type":"message_stop"}

''';

void main() {
  HttpServer? server;
  var requests = <_CapturedRequest>[];

  Future<String> serve(_Handler handler) async {
    requests = [];
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server = httpServer;
    httpServer.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      final captured = _CapturedRequest(
        request.method,
        request.uri,
        request.headers,
        raw.isEmpty ? <String, dynamic>{} : jsonDecode(raw),
      );
      requests.add(captured);
      await handler(request, captured);
    });
    return 'http://${httpServer.address.host}:${httpServer.port}';
  }

  tearDown(() async {
    await server?.close(force: true);
    server = null;
  });

  AnthropicMessagesChatClientAdapter buildAdapter(
    String baseUrl, {
    Map<String, String>? headers,
  }) {
    return AnthropicMessagesChatClientAdapter(
      LLMConfig(
        provider: 'lite_oneapi',
        adapter: 'anthropic',
        model: 'claude-haiku-5-5',
        baseUrl: baseUrl,
        apiKey: 'aos_mk_test',
        headers: headers,
      ),
    );
  }

  List<OpenAIChatCompletionChoiceMessageModel> userMessages(String text) => [
        OpenAIChatCompletionChoiceMessageModel(
          role: OpenAIChatMessageRole.system,
          content: [
            OpenAIChatCompletionChoiceMessageContentItemModel.text('sys'),
          ],
        ),
        OpenAIChatCompletionChoiceMessageModel(
          role: OpenAIChatMessageRole.user,
          content: [
            OpenAIChatCompletionChoiceMessageContentItemModel.text(text),
          ],
        ),
      ];

  void writeJson(HttpRequest request, int status, Object body) {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
  }

  Future<void> writeSse(HttpRequest request, String body) async {
    request.response
      ..statusCode = 200
      ..headers.contentType = ContentType('text', 'event-stream');
    // Split in the middle of events to exercise chunk boundaries.
    final half = body.length ~/ 2;
    request.response.write(body.substring(0, half));
    await request.response.flush();
    request.response.write(body.substring(half));
    await request.response.close();
  }

  group('AnthropicMessagesChatClientAdapter.handles', () {
    test('matches the anthropic adapter name only', () {
      expect(AnthropicMessagesChatClientAdapter.handles('anthropic'), isTrue);
      expect(AnthropicMessagesChatClientAdapter.handles(' Anthropic '), isTrue);
      expect(AnthropicMessagesChatClientAdapter.handles('openai'), isFalse);
      expect(AnthropicMessagesChatClientAdapter.handles(null), isFalse);
    });
  });

  group('AnthropicMessagesChatClientAdapter.resolveEndpoint', () {
    test('appends the messages path depending on the base url', () {
      String resolve(String? url) =>
          AnthropicMessagesChatClientAdapter.resolveEndpoint(url).toString();

      expect(resolve(null), 'https://api.anthropic.com/v1/messages');
      expect(resolve('https://host.example.com'),
          'https://host.example.com/v1/messages');
      expect(resolve('https://host.example.com/'),
          'https://host.example.com/v1/messages');
      expect(resolve('https://host.example.com/v1'),
          'https://host.example.com/v1/messages');
      expect(resolve('https://host.example.com/api/v1/'),
          'https://host.example.com/api/v1/messages');
      expect(resolve('https://host.example.com/api'),
          'https://host.example.com/api/v1/messages');
      expect(resolve('https://host.example.com/v1/messages'),
          'https://host.example.com/v1/messages');
      expect(resolve('http://127.0.0.1:8888/modelkit/chat'),
          'http://127.0.0.1:8888/modelkit/chat/v1/messages');
    });
  });

  group('create', () {
    test('sends a Messages request and converts the response', () async {
      final baseUrl = await serve((request, captured) async {
        writeJson(request, 200, {
          'id': 'msg_1',
          'type': 'message',
          'role': 'assistant',
          'model': 'claude-haiku-5-5',
          'content': [
            {'type': 'text', 'text': 'Hello there'},
          ],
          'stop_reason': 'end_turn',
          'usage': {'input_tokens': 12, 'output_tokens': 3},
        });
        await request.response.close();
      });

      final result = await buildAdapter(baseUrl).create(
        model: 'claude-haiku-5-5',
        messages: userMessages('Hi'),
        temperature: 0.0,
        topP: 1.0,
        maxTokens: 256,
      );

      final captured = requests.single;
      expect(captured.method, 'POST');
      expect(captured.uri.path, '/v1/messages');
      expect(captured.headers.value('x-api-key'), 'aos_mk_test');
      expect(captured.headers.value('authorization'), 'Bearer aos_mk_test');
      expect(captured.headers.value('anthropic-version'), '2023-06-01');
      expect(captured.body['model'], 'claude-haiku-5-5');
      expect(captured.body['max_tokens'], 256);
      expect(captured.body['stream'], isFalse);
      expect(captured.body['system'], 'sys');
      // Sampling parameters are not forwarded: current Claude models reject
      // non-default values.
      expect(captured.body.containsKey('temperature'), isFalse);
      expect(captured.body.containsKey('top_p'), isFalse);

      expect(result.choices.single.message.content!.first.text, 'Hello there');
      expect(result.choices.single.finishReason, 'stop');
      expect(result.usage.promptTokens, 12);
      expect(result.usage.completionTokens, 3);
    });

    test('lets configured headers override defaults', () async {
      final baseUrl = await serve((request, captured) async {
        writeJson(request, 200, {
          'id': 'msg_1',
          'content': [
            {'type': 'text', 'text': 'ok'},
          ],
          'stop_reason': 'end_turn',
          'usage': {'input_tokens': 1, 'output_tokens': 1},
        });
        await request.response.close();
      });

      await buildAdapter(
        baseUrl,
        headers: {'Anthropic-Version': '2099-01-01', 'x-extra': 'yes'},
      ).create(model: 'claude-haiku-5-5', messages: userMessages('Hi'));

      final captured = requests.single;
      expect(captured.headers.value('anthropic-version'), '2099-01-01');
      expect(captured.headers.value('x-extra'), 'yes');
      expect(captured.body['max_tokens'], 4096);
    });

    test('raises platform business errors returned with HTTP 200', () async {
      final baseUrl = await serve((request, captured) async {
        writeJson(request, 200, {
          'code': 400,
          'msg': 'Anthropic模型请使用Messages接口',
          'data': null,
        });
        await request.response.close();
      });

      await expectLater(
        buildAdapter(baseUrl).create(
          model: 'claude-haiku-5-5',
          messages: userMessages('Hi'),
        ),
        throwsA(
          isA<RequestFailedException>()
              .having((e) => e.message, 'message', 'Anthropic模型请使用Messages接口')
              .having((e) => e.statusCode, 'statusCode', 400),
        ),
      );
    });

    test('raises Anthropic error responses', () async {
      final baseUrl = await serve((request, captured) async {
        writeJson(request, 429, {
          'type': 'error',
          'error': {'type': 'rate_limit_error', 'message': 'Too many requests'},
        });
        await request.response.close();
      });

      await expectLater(
        buildAdapter(baseUrl).create(
          model: 'claude-haiku-5-5',
          messages: userMessages('Hi'),
        ),
        throwsA(
          isA<RequestFailedException>()
              .having((e) => e.message, 'message', 'Too many requests')
              .having((e) => e.statusCode, 'statusCode', 429),
        ),
      );
    });

    test('keeps the raw body for non-JSON failures', () async {
      final baseUrl = await serve((request, captured) async {
        request.response
          ..statusCode = 502
          ..write('Bad Gateway');
        await request.response.close();
      });

      await expectLater(
        buildAdapter(baseUrl).create(
          model: 'claude-haiku-5-5',
          messages: userMessages('Hi'),
        ),
        throwsA(
          isA<RequestFailedException>()
              .having((e) => e.message, 'message', 'HTTP 502: Bad Gateway')
              .having((e) => e.statusCode, 'statusCode', 502),
        ),
      );
    });

    test('testConnection reports success and failure', () async {
      var fail = false;
      final baseUrl = await serve((request, captured) async {
        if (fail) {
          request.response.statusCode = 500;
          await request.response.close();
          return;
        }
        writeJson(request, 200, {
          'id': 'msg_1',
          'content': [
            {'type': 'text', 'text': 'pong'},
          ],
          'stop_reason': 'end_turn',
          'usage': {'input_tokens': 1, 'output_tokens': 1},
        });
        await request.response.close();
      });

      final adapter = buildAdapter(baseUrl);
      expect(await adapter.testConnection(), isTrue);
      expect(requests.single.body['max_tokens'], 1);

      fail = true;
      expect(await adapter.testConnection(), isFalse);
    });
  });

  group('createStream', () {
    test('converts the SSE stream into OpenAI chunks', () async {
      final baseUrl = await serve((request, captured) async {
        await writeSse(request, _toolUseSse);
      });

      final chunks = await buildAdapter(baseUrl).createStream(
        model: 'claude-haiku-5-5',
        messages: userMessages('Weather?'),
        temperature: 0.0,
        topP: 1.0,
        maxTokens: 4096,
        streamOptions: {'include_usage': true},
      ).toList();

      final captured = requests.single;
      expect(captured.headers.value('accept'), 'text/event-stream');
      expect(captured.body['stream'], isTrue);
      expect(captured.body.containsKey('stream_options'), isFalse);

      final text = chunks
          .expand((c) => c.choices)
          .map((c) => c.delta.content?.first?.text ?? '')
          .join();
      expect(text, 'Checking the weather.');

      final toolCalls = chunks
          .expand((c) => c.choices)
          .expand((c) => c.delta.toolCalls ?? <OpenAIResponseToolCall>[])
          .toList();
      expect(toolCalls.first.id, 'toolu_01');
      expect(toolCalls.first.function.name, 'get_weather');
      final arguments = toolCalls.map((c) => c.function.arguments ?? '').join();
      expect(jsonDecode(arguments), {'city': 'Paris'});

      final finish = chunks[chunks.length - 2].choices.single;
      expect(finish.finishReason, 'tool_calls');
      expect(chunks.last.choices, isEmpty);
      expect(chunks.last.usage!.promptTokens, 394);
      expect(chunks.last.usage!.completionTokens, 57);
    });

    test('raises business errors returned as JSON for stream requests',
        () async {
      final baseUrl = await serve((request, captured) async {
        writeJson(request, 200, {
          'code': 400,
          'msg': 'Anthropic模型请使用Messages接口',
          'data': null,
        });
        await request.response.close();
      });

      await expectLater(
        buildAdapter(baseUrl)
            .createStream(
              model: 'claude-haiku-5-5',
              messages: userMessages('Hi'),
            )
            .toList(),
        throwsA(
          isA<RequestFailedException>().having(
            (e) => e.message,
            'message',
            'Anthropic模型请使用Messages接口',
          ),
        ),
      );
    });

    test('raises HTTP failures with an empty body', () async {
      final baseUrl = await serve((request, captured) async {
        request.response.statusCode = 500;
        await request.response.close();
      });

      await expectLater(
        buildAdapter(baseUrl)
            .createStream(
              model: 'claude-haiku-5-5',
              messages: userMessages('Hi'),
            )
            .toList(),
        throwsA(
          isA<RequestFailedException>()
              .having((e) => e.message, 'message', 'HTTP 500: ')
              .having((e) => e.statusCode, 'statusCode', 500),
        ),
      );
    });

    test('raises stream error events', () async {
      final baseUrl = await serve((request, captured) async {
        await writeSse(
          request,
          'event: message_start\n'
          'data:{"type":"message_start","message":{"id":"m","model":"x","usage":{"input_tokens":1,"output_tokens":1}}}\n\n'
          'event: error\n'
          'data:{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}\n\n',
        );
      });

      await expectLater(
        buildAdapter(baseUrl)
            .createStream(
              model: 'claude-haiku-5-5',
              messages: userMessages('Hi'),
            )
            .toList(),
        throwsA(
          isA<RequestFailedException>()
              .having((e) => e.message, 'message', 'Overloaded')
              .having((e) => e.statusCode, 'statusCode', 529),
        ),
      );
    });

    test('cancelActiveRequests aborts an in-flight stream', () async {
      final release = Completer<void>();
      final baseUrl = await serve((request, captured) async {
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType('text', 'event-stream');
        request.response.write(
          'event: message_start\n'
          'data:{"type":"message_start","message":{"id":"m","model":"x","usage":{"input_tokens":1,"output_tokens":1}}}\n\n',
        );
        await request.response.flush();
        await release.future;
        await request.response.close();
      });

      final adapter = buildAdapter(baseUrl);
      final done = adapter
          .createStream(
            model: 'claude-haiku-5-5',
            messages: userMessages('Hi'),
          )
          .toList();
      final expectation = expectLater(done, throwsA(isA<Exception>()));

      // Wait until the request reached the server, then cancel it.
      while (requests.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await adapter.cancelActiveRequests();
      await expectation;
      release.complete();
    });
  });

  group('OpenAIExecutor integration', () {
    AgentMessage agentMessage({
      required String role,
      required String type,
      required dynamic content,
    }) {
      return AgentMessage(
        sessionId: 'session-1',
        originalTaskId: 'original-1',
        parentTaskId: 'parent-1',
        taskId: 'task-1',
        role: role,
        to: role == AgentRoleType.AGENT
            ? AgentRoleType.LLM
            : AgentRoleType.AGENT,
        type: type,
        content: content,
      );
    }

    test('runs a tool call round trip through the agent core', () async {
      final baseUrl = await serve((request, captured) async {
        final messages = captured.body['messages'] as List;
        final lastContent = (messages.last as Map)['content'] as List;
        final hasToolResult =
            lastContent.any((b) => (b as Map)['type'] == 'tool_result');
        await writeSse(
          request,
          hasToolResult
              ? 'event: message_start\n'
                  'data:{"type":"message_start","message":{"id":"msg_02","model":"claude-haiku-5-5","usage":{"input_tokens":420,"output_tokens":1}}}\n\n'
                  'event: content_block_start\n'
                  'data:{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n'
                  'event: content_block_delta\n'
                  'data:{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"It is sunny."}}\n\n'
                  'event: content_block_stop\n'
                  'data:{"type":"content_block_stop","index":0}\n\n'
                  'event: message_delta\n'
                  'data:{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":5}}\n\n'
                  'event: message_stop\n'
                  'data:{"type":"message_stop"}\n\n'
              : _toolUseSse,
        );
      });

      final executor = OpenAIExecutor(
        LLMConfig(
          provider: 'lite_oneapi',
          adapter: 'anthropic',
          model: 'claude-haiku-5-5',
          baseUrl: baseUrl,
          apiKey: 'aos_mk_test',
        ),
      );
      final functionModels = [
        FunctionModel(
          name: 'get_weather',
          description: 'Get the weather',
          parameters: [],
        ),
      ];
      final userMessage = agentMessage(
        role: AgentRoleType.AGENT,
        type: AgentMessageType.TEXT,
        content: 'Weather in Paris?',
      );

      // Turn 1: the model answers with text followed by a tool call.
      final chunks = <AgentMessageChunk>[];
      final firstTurn = await (await executor.requestByStream(
        agentMessageList: [userMessage],
        functionModelList: functionModels,
        listenChunk: chunks.add,
      ))
          .toList();

      expect(
        chunks
            .where((c) => c.type == AgentMessageType.TEXT)
            .map((c) => c.part)
            .join(),
        'Checking the weather.',
      );
      final toolMessage =
          firstTurn.singleWhere((m) => m.type == AgentMessageType.TOOL_CALLS);
      final calls = toolMessage.content as List<FunctionCall>;
      expect(calls.single.id, 'toolu_01');
      expect(calls.single.name, 'get_weather');
      expect(calls.single.arguments, {'city': 'Paris'});
      expect((toolMessage.completions!.tokenUsage.promptTokens), 394);

      expect(requests.single.uri.path, '/v1/messages');
      final tools = requests.single.body['tools'] as List;
      expect((tools.single as Map)['name'], 'get_weather');

      // Turn 2: the tool result is sent back and the model gives the answer.
      final secondTurn = await (await executor.requestByStream(
        agentMessageList: [
          userMessage,
          toolMessage,
          agentMessage(
            role: AgentRoleType.TOOL,
            type: AgentMessageType.TOOL_RETURN,
            content: ToolReturn(id: 'toolu_01', result: {'weather': 'sunny'}),
          ),
        ],
        functionModelList: functionModels,
      ))
          .toList();

      final messages = requests.last.body['messages'] as List;
      expect(messages.map((m) => (m as Map)['role']), [
        'user',
        'assistant',
        'user',
      ]);
      expect(((messages[1] as Map)['content'] as List).single, {
        'type': 'tool_use',
        'id': 'toolu_01',
        'name': 'get_weather',
        'input': {'city': 'Paris'},
      });
      expect(((messages[2] as Map)['content'] as List).single, {
        'type': 'tool_result',
        'tool_use_id': 'toolu_01',
        'content': '{"weather":"sunny"}',
      });

      final answer =
          secondTurn.singleWhere((m) => m.type == AgentMessageType.TEXT);
      expect(answer.content, 'It is sunny.');
    });
  });
}
