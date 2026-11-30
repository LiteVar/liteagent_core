import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dart_openai_sdk/dart_openai_sdk.dart';
import 'package:liteagent_core/src/core/agents/llm/model.dart';
import 'package:liteagent_core/src/core/agents/llm/openai_executor.dart';
import 'package:liteagent_core/src/core/agents/model.dart';
import 'package:liteagent_core/src/core/llm/client/adapters/openai_responses_chat_client_adapter.dart';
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

const _functionCallItem = <String, dynamic>{
  'type': 'function_call',
  'id': 'fc_1',
  'call_id': 'call_1',
  'name': 'get_weather',
  'arguments': '{"city":"Paris"}',
};

/// A GPT-6.1 Sol answer: hidden reasoning, a sentence of text and a tool call.
List<Map<String, dynamic>> _toolCallEvents() => [
  {
    'type': 'response.created',
    'response': {
      'id': 'resp_1',
      'status': 'in_progress',
      'model': 'gpt-6.1-sol',
      'output': [],
    },
  },
  {
    'type': 'response.output_item.added',
    'output_index': 0,
    'item': {'type': 'reasoning', 'id': 'rs_1', 'summary': []},
  },
  {
    'type': 'response.output_item.done',
    'output_index': 0,
    'item': {'type': 'reasoning', 'id': 'rs_1', 'summary': []},
  },
  {
    'type': 'response.output_item.added',
    'output_index': 1,
    'item': {
      'type': 'message',
      'id': 'msg_1',
      'role': 'assistant',
      'content': [],
    },
  },
  {
    'type': 'response.output_text.delta',
    'item_id': 'msg_1',
    'output_index': 1,
    'content_index': 0,
    'delta': 'Checking the weather.',
  },
  {
    'type': 'response.output_item.done',
    'output_index': 1,
    'item': {
      'type': 'message',
      'id': 'msg_1',
      'content': [
        {'type': 'output_text', 'text': 'Checking the weather.'},
      ],
    },
  },
  {
    'type': 'response.output_item.added',
    'output_index': 2,
    'item': {..._functionCallItem, 'arguments': ''},
  },
  {
    'type': 'response.function_call_arguments.delta',
    'item_id': 'fc_1',
    'output_index': 2,
    'delta': '{"city":',
  },
  {
    'type': 'response.function_call_arguments.delta',
    'item_id': 'fc_1',
    'output_index': 2,
    'delta': '"Paris"}',
  },
  {
    'type': 'response.function_call_arguments.done',
    'item_id': 'fc_1',
    'output_index': 2,
    'arguments': '{"city":"Paris"}',
  },
  {
    'type': 'response.output_item.done',
    'output_index': 2,
    'item': _functionCallItem,
  },
  {
    'type': 'response.completed',
    'response': {
      'id': 'resp_1',
      'status': 'completed',
      'model': 'gpt-6.1-sol',
      'output': [
        {
          'type': 'message',
          'content': [
            {'type': 'output_text', 'text': 'Checking the weather.'},
          ],
        },
        _functionCallItem,
      ],
      'usage': {'input_tokens': 394, 'output_tokens': 57, 'total_tokens': 451},
    },
  },
];

List<Map<String, dynamic>> _textEvents(String text) => [
  {
    'type': 'response.created',
    'response': {
      'id': 'resp_2',
      'status': 'in_progress',
      'model': 'gpt-6.1-sol',
      'output': [],
    },
  },
  {
    'type': 'response.output_item.added',
    'output_index': 0,
    'item': {'type': 'message', 'id': 'msg_2', 'content': []},
  },
  {
    'type': 'response.output_text.delta',
    'item_id': 'msg_2',
    'output_index': 0,
    'delta': text,
  },
  {
    'type': 'response.completed',
    'response': {
      'id': 'resp_2',
      'status': 'completed',
      'model': 'gpt-6.1-sol',
      'output': [
        {
          'type': 'message',
          'content': [
            {'type': 'output_text', 'text': text},
          ],
        },
      ],
      'usage': {'input_tokens': 420, 'output_tokens': 5, 'total_tokens': 425},
    },
  },
];

/// Encodes [events] as an SSE body the way the platform sends it
/// (`data:` without a space).
String _sse(List<Map<String, dynamic>> events) {
  return events
      .map((event) => 'event: ${event['type']}\ndata:${jsonEncode(event)}\n\n')
      .join();
}

Matcher _requestFailed(int statusCode, Pattern message) {
  return isA<RequestFailedException>()
      .having((e) => e.statusCode, 'statusCode', statusCode)
      .having((e) => e.message, 'message', contains(message));
}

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

  OpenAIResponsesChatClientAdapter buildAdapter(
    String baseUrl, {
    Map<String, String>? headers,
    Duration? requestsTimeout,
  }) {
    return OpenAIResponsesChatClientAdapter(
      LLMConfig(
        provider: 'lite_oneapi',
        model: 'gpt-6.1-sol',
        baseUrl: baseUrl,
        apiKey: 'aos_mk_test',
        headers: headers,
      ),
      requestsTimeout: requestsTimeout,
    );
  }

  List<OpenAIChatCompletionChoiceMessageModel> userMessages(String text) => [
    OpenAIChatCompletionChoiceMessageModel(
      role: OpenAIChatMessageRole.system,
      content: [OpenAIChatCompletionChoiceMessageContentItemModel.text('sys')],
    ),
    OpenAIChatCompletionChoiceMessageModel(
      role: OpenAIChatMessageRole.user,
      content: [OpenAIChatCompletionChoiceMessageContentItemModel.text(text)],
    ),
  ];

  const weatherTool = OpenAIToolModel(
    type: 'function',
    function: OpenAIFunctionModel(
      name: 'get_weather',
      description: 'Get the weather',
      parametersSchema: {
        'type': 'object',
        'properties': {
          'city': {'type': 'string'},
        },
        'required': ['city'],
      },
    ),
  );

  void writeJson(HttpRequest request, int status, Object body) {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
  }

  ContentType eventStream() =>
      ContentType('text', 'event-stream', charset: 'utf-8');

  Future<void> writeSse(HttpRequest request, String body) async {
    request.response
      ..statusCode = 200
      ..headers.contentType = eventStream();
    // Split in the middle of events to exercise chunk boundaries.
    final half = body.length ~/ 2;
    request.response.write(body.substring(0, half));
    await request.response.flush();
    request.response.write(body.substring(half));
    await request.response.close();
  }

  group('OpenAIResponsesChatClientAdapter.handles', () {
    bool handles({
      String provider = 'lite_oneapi',
      String? adapter,
      String model = 'gpt-6.1-sol',
    }) {
      return OpenAIResponsesChatClientAdapter.handles(
        LLMConfig(provider: provider, adapter: adapter, model: model),
      );
    }

    test('matches models that need Responses on the OpenAI protocol', () {
      expect(handles(), isTrue);
      expect(handles(adapter: 'openai'), isTrue);
      expect(handles(adapter: ' OpenAI '), isTrue);
      expect(handles(adapter: ''), isTrue);
      expect(handles(provider: 'openai'), isTrue);
      expect(handles(provider: ''), isTrue);
      expect(handles(provider: 'oneapi'), isTrue);
      expect(handles(provider: 'openai', model: 'gpt-6-astra'), isTrue);
      expect(handles(model: 'gpt-6.1-terra'), isTrue);
    });

    test('leaves other adapters, providers and models alone', () {
      expect(handles(adapter: 'anthropic'), isFalse);
      expect(handles(adapter: 'gemini'), isFalse);
      expect(handles(provider: 'unknown'), isFalse);
      expect(handles(model: 'gpt-6-luna'), isFalse);
      expect(handles(model: 'gpt-6-sol'), isFalse);
      expect(handles(provider: 'openai', model: 'gpt-4o'), isFalse);
    });
  });

  group('OpenAIResponsesChatClientAdapter.resolveEndpoint', () {
    test('appends the responses path depending on the base url', () {
      String resolve(String? url) =>
          OpenAIResponsesChatClientAdapter.resolveEndpoint(url).toString();

      expect(resolve(null), 'https://api.openai.com/v1/responses');
      expect(resolve(''), 'https://api.openai.com/v1/responses');
      expect(
        resolve('https://host.example.com'),
        'https://host.example.com/v1/responses',
      );
      expect(
        resolve('https://host.example.com/'),
        'https://host.example.com/v1/responses',
      );
      expect(
        resolve('https://host.example.com/v1'),
        'https://host.example.com/v1/responses',
      );
      expect(
        resolve('https://host.example.com/api/v1/'),
        'https://host.example.com/api/v1/responses',
      );
      expect(
        resolve('https://host.example.com/api'),
        'https://host.example.com/api/v1/responses',
      );
      expect(
        resolve('https://host.example.com/v1/responses'),
        'https://host.example.com/v1/responses',
      );
      // The AgentOS platform and the local desktop gateway.
      expect(
        resolve('https://agentos-gray.agent-os.net/agentos-server/v1'),
        'https://agentos-gray.agent-os.net/agentos-server/v1/responses',
      );
      expect(
        resolve('http://127.0.0.1:8888/modelkit/chat'),
        'http://127.0.0.1:8888/modelkit/chat/v1/responses',
      );
    });
  });

  group('create', () {
    test('sends a Responses request and converts the response', () async {
      final baseUrl = await serve((request, captured) async {
        writeJson(request, 200, {
          'id': 'resp_1',
          'object': 'response',
          'status': 'completed',
          'model': 'gpt-6.1-sol',
          'output': [
            {
              'type': 'message',
              'content': [
                {'type': 'output_text', 'text': 'Hello there'},
              ],
            },
          ],
          'usage': {'input_tokens': 12, 'output_tokens': 3, 'total_tokens': 15},
        });
        await request.response.close();
      });

      final result = await buildAdapter(baseUrl).create(
        model: 'gpt-6.1-sol',
        messages: userMessages('Hi'),
        temperature: 0.0,
        topP: 1.0,
        maxTokens: 256,
      );

      final captured = requests.single;
      expect(captured.method, 'POST');
      expect(captured.uri.path, '/v1/responses');
      expect(captured.headers.value('authorization'), 'Bearer aos_mk_test');
      expect(captured.headers.value('accept'), 'application/json');
      expect(captured.headers.contentType?.mimeType, 'application/json');
      expect(captured.body['model'], 'gpt-6.1-sol');
      expect(captured.body['stream'], isFalse);
      expect(captured.body['store'], isFalse);
      expect(captured.body['instructions'], 'sys');
      expect(captured.body['input'], [
        {
          'role': 'user',
          'content': [
            {'type': 'input_text', 'text': 'Hi'},
          ],
        },
      ]);
      // Reasoning tokens count against the cap, so it is never lowered below
      // the reserve. Sampling parameters are rejected by the model.
      expect(captured.body['max_output_tokens'], 25000);
      for (final key in ['temperature', 'top_p', 'messages', 'max_tokens']) {
        expect(captured.body.containsKey(key), isFalse, reason: key);
      }

      expect(result.id, 'resp_1');
      expect(result.choices.single.message.content!.first.text, 'Hello there');
      expect(result.choices.single.finishReason, 'stop');
      expect(result.usage.promptTokens, 12);
      expect(result.usage.completionTokens, 3);
    });

    test('sends function tools and returns the model tool calls', () async {
      final baseUrl = await serve((request, captured) async {
        writeJson(request, 200, {
          'id': 'resp_1',
          'status': 'completed',
          'model': 'gpt-6.1-sol',
          'output': [_functionCallItem],
          'usage': {'input_tokens': 20, 'output_tokens': 8, 'total_tokens': 28},
        });
        await request.response.close();
      });

      final result = await buildAdapter(baseUrl).create(
        model: 'gpt-6.1-sol',
        messages: userMessages('Weather in Paris?'),
        tools: const [weatherTool],
      );

      expect(requests.single.body['tools'], [
        {
          'type': 'function',
          'name': 'get_weather',
          'description': 'Get the weather',
          'parameters': {
            'type': 'object',
            'properties': {
              'city': {'type': 'string'},
            },
            'required': ['city'],
          },
          'strict': false,
        },
      ]);
      // No `reasoning_effort`: it is what Chat Completions rejects.
      expect(requests.single.body.containsKey('reasoning_effort'), isFalse);

      final choice = result.choices.single;
      expect(choice.finishReason, 'tool_calls');
      final call = choice.message.toolCalls!.single;
      expect(call.id, 'call_1');
      expect(call.function.name, 'get_weather');
      expect(jsonDecode(call.function.arguments!), {'city': 'Paris'});
    });

    test('lets configured headers override defaults', () async {
      final baseUrl = await serve((request, captured) async {
        writeJson(request, 200, {
          'id': 'resp_1',
          'status': 'completed',
          'output': [],
        });
        await request.response.close();
      });

      await buildAdapter(
        baseUrl,
        headers: {'Authorization': 'Bearer custom', 'x-extra': 'yes'},
      ).create(model: 'gpt-6.1-sol', messages: userMessages('Hi'));

      final captured = requests.single;
      expect(captured.headers.value('authorization'), 'Bearer custom');
      expect(captured.headers.value('x-extra'), 'yes');
    });

    test('raises platform business errors returned with HTTP 200', () async {
      final baseUrl = await serve((request, captured) async {
        writeJson(request, 200, {
          'code': 401,
          'msg': 'ModelKit模型ApiKey无效',
          'data': null,
        });
        await request.response.close();
      });

      await expectLater(
        buildAdapter(baseUrl)
            .create(model: 'gpt-6.1-sol', messages: userMessages('Hi')),
        throwsA(_requestFailed(401, 'ModelKit模型ApiKey无效')),
      );
    });

    test('raises the upstream error instead of hiding it', () async {
      const upstream =
          'Function tools with reasoning_effort are not supported for '
          'gpt-6.1-sol in /v1/chat/completions.';
      final baseUrl = await serve((request, captured) async {
        writeJson(request, 400, {
          'error': {'message': upstream, 'type': 'invalid_request_error'},
        });
        await request.response.close();
      });

      await expectLater(
        buildAdapter(baseUrl)
            .create(model: 'gpt-6.1-sol', messages: userMessages('Hi')),
        throwsA(_requestFailed(400, upstream)),
      );
    });

    test('raises a platform failure framed as an SSE data line', () async {
      final baseUrl = await serve((request, captured) async {
        request.response
          ..statusCode = 500
          ..headers.contentType = eventStream()
          ..write('data:{"code":500,"message":"系统异常"}\n\n');
        await request.response.close();
      });

      await expectLater(
        buildAdapter(baseUrl)
            .create(model: 'gpt-6.1-sol', messages: userMessages('Hi')),
        throwsA(_requestFailed(500, '系统异常')),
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
        buildAdapter(baseUrl)
            .create(model: 'gpt-6.1-sol', messages: userMessages('Hi')),
        throwsA(
          isA<RequestFailedException>()
              .having((e) => e.message, 'message', 'HTTP 502: Bad Gateway')
              .having((e) => e.statusCode, 'statusCode', 502),
        ),
      );
    });

    test('rejects a successful response without output', () async {
      final baseUrl = await serve((request, captured) async {
        writeJson(request, 200, {'unexpected': true});
        await request.response.close();
      });

      await expectLater(
        buildAdapter(baseUrl)
            .create(model: 'gpt-6.1-sol', messages: userMessages('Hi')),
        throwsA(_requestFailed(502, 'Unexpected OpenAI Responses response')),
      );
    });

    test('honours the request timeout', () async {
      final baseUrl = await serve((request, captured) async {
        // Never answer; the server is closed by tearDown.
        await Completer<void>().future;
      });

      await expectLater(
        buildAdapter(
          baseUrl,
          requestsTimeout: const Duration(milliseconds: 150),
        ).create(model: 'gpt-6.1-sol', messages: userMessages('Hi')),
        throwsA(isA<TimeoutException>()),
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
          'id': 'resp_1',
          'status': 'completed',
          'output': [
            {
              'type': 'message',
              'content': [
                {'type': 'output_text', 'text': 'pong'},
              ],
            },
          ],
        });
        await request.response.close();
      });

      final adapter = buildAdapter(baseUrl);
      expect(await adapter.testConnection(), isTrue);
      expect(requests.single.body['max_output_tokens'], 25000);

      fail = true;
      expect(await adapter.testConnection(), isFalse);
    });
  });

  group('createStream', () {
    test('converts the SSE stream into OpenAI chunks', () async {
      final baseUrl = await serve((request, captured) async {
        await writeSse(request, _sse(_toolCallEvents()));
      });

      final chunks = await buildAdapter(baseUrl)
          .createStream(
            model: 'gpt-6.1-sol',
            messages: userMessages('Weather?'),
            tools: const [weatherTool],
            temperature: 0.0,
            topP: 1.0,
            maxTokens: 4096,
            streamOptions: {'include_usage': true},
          )
          .toList();

      final captured = requests.single;
      expect(captured.uri.path, '/v1/responses');
      expect(captured.headers.value('accept'), 'text/event-stream');
      expect(captured.body['stream'], isTrue);
      expect(captured.body['max_output_tokens'], 25000);
      expect(captured.body.containsKey('stream_options'), isFalse);
      expect((captured.body['tools'] as List).single['name'], 'get_weather');

      final text = chunks
          .expand((c) => c.choices)
          .map((c) => c.delta.content?.first?.text ?? '')
          .join();
      expect(text, 'Checking the weather.');

      final toolCalls = chunks
          .expand((c) => c.choices)
          .expand((c) => c.delta.toolCalls ?? <OpenAIResponseToolCall>[])
          .toList();
      expect(toolCalls.first.id, 'call_1');
      expect(toolCalls.first.function.name, 'get_weather');
      final arguments = toolCalls.map((c) => c.function.arguments ?? '').join();
      expect(jsonDecode(arguments), {'city': 'Paris'});

      final finish = chunks[chunks.length - 2].choices.single;
      expect(finish.finishReason, 'tool_calls');
      expect(chunks.last.choices, isEmpty);
      expect(chunks.last.usage!.promptTokens, 394);
      expect(chunks.last.usage!.completionTokens, 57);
    });

    test('parses OpenAI style SSE with comments, CRLF and [DONE]', () async {
      final events = _textEvents('Hi there');
      final body = StringBuffer(': keep-alive\r\n\r\n');
      for (final event in events) {
        body
          ..write('event: ${event['type']}\r\n')
          ..write('data: ${jsonEncode(event)}\r\n\r\n');
      }
      body.write('data: [DONE]\r\n\r\n');
      final baseUrl = await serve((request, captured) async {
        await writeSse(request, body.toString());
      });

      final chunks = await buildAdapter(baseUrl)
          .createStream(model: 'gpt-6.1-sol', messages: userMessages('Hi'))
          .toList();

      final text = chunks
          .expand((c) => c.choices)
          .map((c) => c.delta.content?.first?.text ?? '')
          .join();
      expect(text, 'Hi there');
      expect(chunks[chunks.length - 2].choices.single.finishReason, 'stop');
      expect(chunks.last.usage!.totalTokens, 425);
    });

    test(
      'raises business errors returned as JSON for stream requests',
      () async {
        final baseUrl = await serve((request, captured) async {
          writeJson(request, 200, {
            'code': 400,
            'msg': 'ModelKit模型不可用',
            'data': null,
          });
          await request.response.close();
        });

        await expectLater(
          buildAdapter(baseUrl)
              .createStream(model: 'gpt-6.1-sol', messages: userMessages('Hi'))
              .toList(),
          throwsA(_requestFailed(400, 'ModelKit模型不可用')),
        );
      },
    );

    test('raises the upstream error of a rejected stream request', () async {
      const upstream = 'Unsupported parameter: temperature';
      final baseUrl = await serve((request, captured) async {
        writeJson(request, 400, {
          'error': {'message': upstream, 'type': 'invalid_request_error'},
        });
        await request.response.close();
      });

      await expectLater(
        buildAdapter(baseUrl)
            .createStream(model: 'gpt-6.1-sol', messages: userMessages('Hi'))
            .toList(),
        throwsA(_requestFailed(400, upstream)),
      );
    });

    test('raises a platform failure framed as an SSE data line', () async {
      final baseUrl = await serve((request, captured) async {
        request.response
          ..statusCode = 500
          ..headers.contentType = eventStream()
          ..write('data:{"code":500,"message":"系统异常"}\n\n');
        await request.response.close();
      });

      await expectLater(
        buildAdapter(baseUrl)
            .createStream(model: 'gpt-6.1-sol', messages: userMessages('Hi'))
            .toList(),
        throwsA(_requestFailed(500, '系统异常')),
      );
    });

    test('raises HTTP failures with an empty body', () async {
      final baseUrl = await serve((request, captured) async {
        request.response.statusCode = 500;
        await request.response.close();
      });

      await expectLater(
        buildAdapter(baseUrl)
            .createStream(model: 'gpt-6.1-sol', messages: userMessages('Hi'))
            .toList(),
        throwsA(
          isA<RequestFailedException>()
              .having((e) => e.message, 'message', 'HTTP 500: ')
              .having((e) => e.statusCode, 'statusCode', 500),
        ),
      );
    });

    test('raises failed response events', () async {
      final baseUrl = await serve((request, captured) async {
        await writeSse(
          request,
          _sse([
            {
              'type': 'response.created',
              'response': {'id': 'resp_1', 'model': 'gpt-6.1-sol'},
            },
            {
              'type': 'response.failed',
              'response': {
                'id': 'resp_1',
                'status': 'failed',
                'error': {
                  'code': 'server_error',
                  'message': 'The model failed to respond.',
                },
              },
            },
          ]),
        );
      });

      await expectLater(
        buildAdapter(baseUrl)
            .createStream(model: 'gpt-6.1-sol', messages: userMessages('Hi'))
            .toList(),
        throwsA(_requestFailed(500, 'The model failed to respond.')),
      );
    });

    test('raises when the stream is empty or cut off', () async {
      var cutOff = false;
      final baseUrl = await serve((request, captured) async {
        await writeSse(
          request,
          cutOff ? _sse(_textEvents('partial').sublist(0, 3)) : '',
        );
      });

      await expectLater(
        buildAdapter(baseUrl)
            .createStream(model: 'gpt-6.1-sol', messages: userMessages('Hi'))
            .toList(),
        throwsA(_requestFailed(502, 'Empty OpenAI Responses stream')),
      );

      cutOff = true;
      await expectLater(
        buildAdapter(baseUrl)
            .createStream(model: 'gpt-6.1-sol', messages: userMessages('Hi'))
            .toList(),
        throwsA(_requestFailed(502, 'ended before response.completed')),
      );
    });

    test('cancelActiveRequests aborts an in-flight stream', () async {
      final release = Completer<void>();
      final baseUrl = await serve((request, captured) async {
        request.response
          ..statusCode = 200
          ..headers.contentType = eventStream();
        request.response.write(_sse(_toolCallEvents().take(1).toList()));
        await request.response.flush();
        await release.future;
        await request.response.close();
      });

      final adapter = buildAdapter(baseUrl);
      final done = adapter
          .createStream(model: 'gpt-6.1-sol', messages: userMessages('Hi'))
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
        final input = captured.body['input'] as List;
        final hasToolResult = input.any(
          (item) => item is Map && item['type'] == 'function_call_output',
        );
        await writeSse(
          request,
          _sse(hasToolResult ? _textEvents('It is sunny.') : _toolCallEvents()),
        );
      });

      // The platform model of the bug report: GPT-6.1 Sol reached through the
      // lite_oneapi provider with its default `openai` adapter.
      final executor = OpenAIExecutor(
        LLMConfig(
          provider: 'lite_oneapi',
          model: 'gpt-6.1-sol',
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
      )).toList();

      expect(
        chunks
            .where((c) => c.type == AgentMessageType.TEXT)
            .map((c) => c.part)
            .join(),
        'Checking the weather.',
      );
      final toolMessage = firstTurn.singleWhere(
        (m) => m.type == AgentMessageType.TOOL_CALLS,
      );
      final calls = toolMessage.content as List<FunctionCall>;
      expect(calls.single.id, 'call_1');
      expect(calls.single.name, 'get_weather');
      expect(calls.single.arguments, {'city': 'Paris'});
      expect(toolMessage.completions!.tokenUsage.promptTokens, 394);

      expect(requests.single.uri.path, '/v1/responses');
      expect(requests.single.body['max_output_tokens'], 25000);
      expect(requests.single.body.containsKey('temperature'), isFalse);
      final tools = requests.single.body['tools'] as List;
      expect((tools.single as Map)['name'], 'get_weather');
      expect((tools.single as Map)['strict'], isFalse);

      // Turn 2: the tool result is sent back and the model gives the answer.
      final secondTurn = await (await executor.requestByStream(
        agentMessageList: [
          userMessage,
          toolMessage,
          agentMessage(
            role: AgentRoleType.TOOL,
            type: AgentMessageType.TOOL_RETURN,
            content: ToolReturn(id: 'call_1', result: {'weather': 'sunny'}),
          ),
        ],
        functionModelList: functionModels,
      )).toList();

      final input = (requests.last.body['input'] as List).cast<Map>();
      expect(input.first['role'], 'user');
      final functionCall = input.singleWhere(
        (item) => item['type'] == 'function_call',
      );
      expect(functionCall['call_id'], 'call_1');
      expect(functionCall['name'], 'get_weather');
      expect(jsonDecode(functionCall['arguments'] as String), {
        'city': 'Paris',
      });
      // Replaying `fc_...` ids would require the original reasoning items.
      expect(functionCall.containsKey('id'), isFalse);
      final output = input.singleWhere(
        (item) => item['type'] == 'function_call_output',
      );
      expect(output, {
        'type': 'function_call_output',
        'call_id': 'call_1',
        'output': '{"weather":"sunny"}',
      });
      // The call precedes its output.
      expect(input.indexOf(functionCall), lessThan(input.indexOf(output)));

      final answer = secondTurn.singleWhere(
        (m) => m.type == AgentMessageType.TEXT,
      );
      expect(answer.content, 'It is sunny.');
    });
  });
}
