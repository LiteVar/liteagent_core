import 'package:dart_openai_sdk/dart_openai_sdk.dart';
import 'package:liteagent_core/src/core/llm/client/openai/openai_responses_converter.dart';
import 'package:test/test.dart';

Map<String, dynamic> _user(String text) => {
  'role': 'user',
  'content': [
    {'type': 'text', 'text': text},
  ],
};

Map<String, dynamic> _build({
  List<Map<String, dynamic>>? messages,
  List<Map<String, dynamic>>? tools,
  Object? responseFormat,
  int? maxTokens,
  bool? enableThinking,
  String model = 'gpt-6.1-sol',
  bool stream = false,
}) {
  return OpenAIResponsesConverter.buildRequest(
    model: model,
    messages: messages ?? [_user('hi')],
    tools: tools,
    responseFormat: responseFormat,
    maxTokens: maxTokens,
    enableThinking: enableThinking,
    stream: stream,
  );
}

Matcher _requestFailed(int statusCode, [Pattern? message]) {
  return isA<RequestFailedException>()
      .having((e) => e.statusCode, 'statusCode', statusCode)
      .having(
        (e) => e.message,
        'message',
        message == null ? anything : contains(message),
      );
}

void main() {
  group('OpenAIResponsesConverter.requiresResponsesApi', () {
    test('matches the models whose function calling needs Responses', () {
      for (final model in [
        'gpt-6.1-sol',
        'GPT-6.1-SOL',
        ' gpt-6.1-sol ',
        'openai/gpt-6.1-sol',
        'gpt-6.1-sol-2026-10-01',
        'gpt-6-astra',
        'gpt-6.2-astra',
        'gpt-6.2-sol',
        'gpt-6.1-terra',
        'gpt-6.3-terra',
      ]) {
        expect(
          OpenAIResponsesConverter.requiresResponsesApi(model),
          isTrue,
          reason: model,
        );
      }
    });

    test('leaves models that can call functions on Chat Completions alone', () {
      for (final model in [
        'gpt-6-sol',
        'gpt-6-luna',
        'gpt-6.1-luna',
        'gpt-6.1-solar',
        'gpt-5.6-terra',
        'gpt-4o',
        'claude-haiku-5-5',
        'deepseek-v4-flash',
        '',
      ]) {
        expect(
          OpenAIResponsesConverter.requiresResponsesApi(model),
          isFalse,
          reason: model,
        );
      }
      expect(OpenAIResponsesConverter.requiresResponsesApi(null), isFalse);
    });
  });

  group('OpenAIResponsesConverter.buildRequest', () {
    test('moves system text to instructions and drops sampling parameters', () {
      final request = _build(
        messages: [
          {
            'role': 'system',
            'content': [
              {'type': 'text', 'text': 'sys one'},
            ],
          },
          {'role': 'developer', 'content': 'sys two'},
          _user('hello'),
        ],
        stream: true,
      );

      expect(request['model'], 'gpt-6.1-sol');
      expect(request['instructions'], 'sys one\n\nsys two');
      expect(request['input'], [
        {
          'role': 'user',
          'content': [
            {'type': 'input_text', 'text': 'hello'},
          ],
        },
      ]);
      expect(request['stream'], isTrue);
      expect(request['store'], isFalse);
      // Rejected by reasoning models and meaningless without a Responses
      // counterpart.
      for (final key in [
        'temperature',
        'top_p',
        'seed',
        'stream_options',
        'max_tokens',
        'reasoning',
        'tools',
        'text',
      ]) {
        expect(request.containsKey(key), isFalse, reason: key);
      }
    });

    test('never caps the output below the reasoning budget', () {
      expect(_build()['max_output_tokens'], 25000);
      expect(_build(maxTokens: 4096)['max_output_tokens'], 25000);
      expect(_build(maxTokens: 1)['max_output_tokens'], 25000);
      expect(_build(maxTokens: 25000)['max_output_tokens'], 25000);
      expect(_build(maxTokens: 64000)['max_output_tokens'], 64000);
    });

    test('converts images and ignores empty or unknown parts', () {
      final request = _build(
        messages: [
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'look'},
              {'type': 'text', 'text': ''},
              {
                'type': 'image_url',
                'image_url': {
                  'url': 'data:image/png;base64,AAA',
                  'detail': 'low',
                },
              },
              {'type': 'image_url', 'image_url': 'https://example.com/a.png'},
              {'type': 'input_audio', 'input_audio': {}},
            ],
          },
          {'role': 'user', 'content': ''},
        ],
      );

      expect(request['input'], [
        {
          'role': 'user',
          'content': [
            {'type': 'input_text', 'text': 'look'},
            {
              'type': 'input_image',
              'image_url': 'data:image/png;base64,AAA',
              'detail': 'low',
            },
            {'type': 'input_image', 'image_url': 'https://example.com/a.png'},
          ],
        },
      ]);
    });

    test('converts tool calls and tool results without function call ids', () {
      final request = _build(
        messages: [
          _user('weather?'),
          {
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': 'Let me check.'},
            ],
            'tool_calls': [
              {
                'id': 'call_1',
                'type': 'function',
                'function': {
                  'name': 'get_weather',
                  'arguments': '{"city":"Paris"}',
                },
              },
              {
                'id': 'call_2',
                'type': 'function',
                'function': {'name': 'ping', 'arguments': ''},
              },
            ],
          },
          {
            'role': 'tool',
            'tool_call_id': 'call_1',
            'content': [
              {'type': 'text', 'text': '{"temp":18}'},
            ],
          },
          {
            'role': 'tool',
            'tool_call_id': 'call_2',
            'content': [
              {'type': 'text', 'text': 'pong'},
            ],
          },
        ],
      );

      expect(request['input'], [
        {
          'role': 'user',
          'content': [
            {'type': 'input_text', 'text': 'weather?'},
          ],
        },
        {
          'role': 'assistant',
          'content': [
            {'type': 'output_text', 'text': 'Let me check.'},
          ],
        },
        // No `id`: replaying `fc_...` would require its reasoning item.
        {
          'type': 'function_call',
          'call_id': 'call_1',
          'name': 'get_weather',
          'arguments': '{"city":"Paris"}',
        },
        {
          'type': 'function_call',
          'call_id': 'call_2',
          'name': 'ping',
          'arguments': '{}',
        },
        {
          'type': 'function_call_output',
          'call_id': 'call_1',
          'output': '{"temp":18}',
        },
        {'type': 'function_call_output', 'call_id': 'call_2', 'output': 'pong'},
      ]);
    });

    test('keeps tool call and result ids matching when they are sanitized', () {
      final longId = 'call:${'x' * 80}';
      final request = _build(
        messages: [
          {
            'role': 'assistant',
            'content': null,
            'tool_calls': [
              {
                'id': longId,
                'type': 'function',
                'function': {
                  'name': 'f',
                  'arguments': {'a': 1},
                },
              },
            ],
          },
          {'role': 'tool', 'tool_call_id': longId, 'content': 'ok'},
        ],
      );

      final items = request['input'] as List;
      final callId = (items[0] as Map)['call_id'] as String;
      expect(callId.length, 64);
      expect(callId, matches(RegExp(r'^[A-Za-z0-9_-]+$')));
      expect((items[0] as Map)['arguments'], '{"a":1}');
      expect((items[1] as Map)['call_id'], callId);
      expect(OpenAIResponsesConverter.sanitizeCallId(null), 'call');
    });

    test('flattens function tools and writes strict explicitly', () {
      final request = _build(
        tools: [
          {
            'type': 'function',
            'function': {
              'name': 'list_cron_tasks',
              'description': 'List cron tasks',
              'parameters': {
                'type': 'object',
                'properties': {
                  'limit': {'type': 'integer'},
                },
                'required': [],
              },
            },
          },
          {
            'type': 'function',
            'function': {'name': 'no_params'},
          },
          {'type': 'web_search'},
          {
            'type': 'function',
            'function': {'name': ''},
          },
        ],
      );

      expect(request['tools'], [
        {
          'type': 'function',
          'name': 'list_cron_tasks',
          'description': 'List cron tasks',
          'parameters': {
            'type': 'object',
            'properties': {
              'limit': {'type': 'integer'},
            },
          },
          'strict': false,
        },
        {
          'type': 'function',
          'name': 'no_params',
          'parameters': {'type': 'object', 'properties': <String, dynamic>{}},
          'strict': false,
        },
      ]);
    });

    test('turns thinking off only for models that accept effort none', () {
      Object? reasoning(String model, bool? enableThinking) =>
          _build(model: model, enableThinking: enableThinking)['reasoning'];

      expect(reasoning('gpt-6.1-terra', false), {'effort': 'none'});
      expect(reasoning('gpt-6.1-terra', true), isNull);
      expect(reasoning('gpt-6.1-terra', null), isNull);
      // GPT-6.1 Sol and GPT-6 Astra reject `none`; the hint is dropped.
      expect(reasoning('gpt-6.1-sol', false), isNull);
      expect(reasoning('gpt-6-astra', false), isNull);
    });

    test('maps response_format onto text.format', () {
      expect(
        _build(responseFormat: {'type': 'text'}).containsKey('text'),
        isFalse,
      );
      expect(_build(responseFormat: {'type': 'json_object'})['text'], {
        'format': {'type': 'json_object'},
      });
      expect(
        _build(
          responseFormat: {
            'type': 'json_schema',
            'json_schema': {
              'name': 'answer',
              'description': 'The answer',
              'schema': {'type': 'object'},
              'strict': true,
            },
          },
        )['text'],
        {
          'format': {
            'type': 'json_schema',
            'name': 'answer',
            'schema': {'type': 'object'},
            'description': 'The answer',
            'strict': true,
          },
        },
      );
    });

    test('accepts maps produced by the OpenAI sdk models', () {
      final messages = [
        OpenAIChatCompletionChoiceMessageModel(
          role: OpenAIChatMessageRole.system,
          content: [
            OpenAIChatCompletionChoiceMessageContentItemModel.text('sys'),
          ],
        ),
        OpenAIChatCompletionChoiceMessageModel(
          role: OpenAIChatMessageRole.user,
          content: [
            OpenAIChatCompletionChoiceMessageContentItemModel.text('hello'),
          ],
        ),
        OpenAIChatCompletionChoiceMessageModel(
          role: OpenAIChatMessageRole.assistant,
          content: [OpenAIChatCompletionChoiceMessageContentItemModel.text('')],
          toolCalls: [
            OpenAIResponseToolCall.fromMap({
              'id': 'call_1',
              'type': 'function',
              'function': {'name': 'f', 'arguments': '{"a":1}'},
            }),
          ],
        ),
        RequestFunctionMessage(
          role: OpenAIChatMessageRole.tool,
          content: [
            OpenAIChatCompletionChoiceMessageContentItemModel.text('ok'),
          ],
          toolCallId: 'call_1',
        ),
      ];
      final tools = [
        const OpenAIToolModel(
          type: 'function',
          function: OpenAIFunctionModel(
            name: 'f',
            parametersSchema: {'type': 'object', 'properties': {}},
          ),
        ),
      ];

      final request = _build(
        messages: messages.map((m) => m.toMap()).toList(),
        tools: tools.map((t) => t.toMap()).toList(),
      );

      expect(request['instructions'], 'sys');
      expect(request['input'], [
        {
          'role': 'user',
          'content': [
            {'type': 'input_text', 'text': 'hello'},
          ],
        },
        {
          'type': 'function_call',
          'call_id': 'call_1',
          'name': 'f',
          'arguments': '{"a":1}',
        },
        {'type': 'function_call_output', 'call_id': 'call_1', 'output': 'ok'},
      ]);
      expect((request['tools'] as List).single['name'], 'f');
    });
  });

  group('OpenAIResponsesConverter.toChatCompletion', () {
    test('maps text, reasoning summary, function calls and usage', () {
      final completion = OpenAIResponsesConverter.toChatCompletion({
        'id': 'resp_1',
        'object': 'response',
        'created_at': 1796000000,
        'status': 'completed',
        'model': 'gpt-6.1-sol',
        'output': [
          {
            'type': 'reasoning',
            'id': 'rs_1',
            'summary': [
              {'type': 'summary_text', 'text': 'Need the weather.'},
            ],
            'encrypted_content': 'opaque',
          },
          {
            'type': 'message',
            'id': 'msg_1',
            'content': [
              {'type': 'output_text', 'text': 'Checking '},
              {'type': 'output_text', 'text': 'now.'},
            ],
          },
          {
            'type': 'function_call',
            'id': 'fc_1',
            'call_id': 'call_1',
            'name': 'get_weather',
            'arguments': '{"city":"Paris"}',
          },
        ],
        'usage': {
          'input_tokens': 394,
          'output_tokens': 57,
          'total_tokens': 451,
        },
      });

      expect(completion['object'], 'chat.completion');
      expect(completion['id'], 'resp_1');
      expect(completion['created'], 1796000000);
      expect(completion['model'], 'gpt-6.1-sol');
      final choice = (completion['choices'] as List).single as Map;
      expect(choice['finish_reason'], 'tool_calls');
      expect(choice['message'], {
        'role': 'assistant',
        'content': 'Checking now.',
        'reasoning_content': 'Need the weather.',
        'tool_calls': [
          {
            'id': 'call_1',
            'type': 'function',
            'function': {
              'name': 'get_weather',
              'arguments': '{"city":"Paris"}',
            },
          },
        ],
      });
      expect(completion['usage'], {
        'prompt_tokens': 394,
        'completion_tokens': 57,
        'total_tokens': 451,
      });
    });

    test(
      'leaves content null for a tool-only answer and fills empty arguments',
      () {
        final completion = OpenAIResponsesConverter.toChatCompletion({
          'id': 'resp_2',
          'status': 'completed',
          'model': 'gpt-6.1-sol',
          'output': [
            {'type': 'function_call', 'call_id': 'call_9', 'name': 'ping'},
          ],
        });

        final message =
            ((completion['choices'] as List).single as Map)['message'] as Map;
        expect(message['content'], isNull);
        expect(((message['tool_calls'] as List).single as Map)['function'], {
          'name': 'ping',
          'arguments': '{}',
        });
        expect(completion['usage'], {
          'prompt_tokens': 0,
          'completion_tokens': 0,
          'total_tokens': 0,
        });
      },
    );

    test('maps incomplete responses and refusals', () {
      String finishReason(Map<String, dynamic> body) {
        final completion = OpenAIResponsesConverter.toChatCompletion(body);
        return ((completion['choices'] as List).single as Map)['finish_reason']
            as String;
      }

      expect(
        finishReason({
          'status': 'incomplete',
          'incomplete_details': {'reason': 'max_output_tokens'},
          'output': [],
        }),
        'length',
      );
      expect(
        finishReason({
          'status': 'incomplete',
          'incomplete_details': {'reason': 'content_filter'},
          'output': [],
        }),
        'content_filter',
      );
      expect(finishReason({'status': 'completed', 'output': []}), 'stop');

      final refusal = OpenAIResponsesConverter.toChatCompletion({
        'status': 'completed',
        'output': [
          {
            'type': 'message',
            'content': [
              {'type': 'refusal', 'refusal': 'I cannot help with that.'},
            ],
          },
        ],
      });
      expect(
        (((refusal['choices'] as List).single as Map)['message']
            as Map)['content'],
        'I cannot help with that.',
      );
    });
  });

  group('OpenAIResponsesConverter.throwIfError', () {
    test('recognises OpenAI error payloads', () {
      expect(
        () => OpenAIResponsesConverter.throwIfError({
          'error': {
            'message': 'Function tools with reasoning_effort are not supported for gpt-6.1-sol in /v1/chat/completions.',
            'type': 'invalid_request_error',
          },
        }, statusCode: 200),
        throwsA(_requestFailed(400, 'Function tools with reasoning_effort')),
      );
      expect(
        () => OpenAIResponsesConverter.throwIfError({
          'error': {'message': 'slow down', 'code': 'rate_limit_exceeded'},
        }, statusCode: 200),
        throwsA(_requestFailed(429, 'slow down')),
      );
      // A real HTTP failure status always wins.
      expect(
        () => OpenAIResponsesConverter.throwIfError({
          'error': {'message': 'bad key', 'type': 'invalid_request_error'},
        }, statusCode: 401),
        throwsA(_requestFailed(401, 'bad key')),
      );
    });

    test('recognises failed responses and stream error events', () {
      expect(
        () => OpenAIResponsesConverter.throwIfError({
          'status': 'failed',
          'error': {'code': 'server_error', 'message': 'The model failed.'},
        }, statusCode: 200),
        throwsA(_requestFailed(500, 'The model failed.')),
      );
      expect(
        () => OpenAIResponsesConverter.throwIfError({
          'type': 'error',
          'code': 'invalid_prompt',
          'message': 'Bad prompt',
        }, statusCode: 0),
        throwsA(_requestFailed(400, 'Bad prompt')),
      );
      expect(
        () => OpenAIResponsesConverter.throwIfError({
          'status': 'failed',
          'error': null,
        }, statusCode: 200),
        throwsA(_requestFailed(500)),
      );
    });

    test('recognises platform business errors returned with HTTP 200', () {
      expect(
        () => OpenAIResponsesConverter.throwIfError({
          'code': 401,
          'msg': 'ModelKit模型ApiKey无效',
          'data': null,
        }, statusCode: 200),
        throwsA(_requestFailed(401, 'ModelKit模型ApiKey无效')),
      );
      expect(
        () => OpenAIResponsesConverter.throwIfError({
          'code': 500,
          'message': '系统异常',
          'data': null,
        }, statusCode: 200),
        throwsA(_requestFailed(500, '系统异常')),
      );
    });

    test('ignores successful payloads', () {
      OpenAIResponsesConverter.throwIfError({
        'id': 'resp_1',
        'status': 'completed',
        'error': null,
        'output': [],
      }, statusCode: 200);
      OpenAIResponsesConverter.throwIfError({
        'code': 200,
        'msg': 'ok',
      }, statusCode: 200);
    });
  });

  group('OpenAIResponsesStreamConverter', () {
    Map<String, dynamic> created() => {
      'type': 'response.created',
      'response': {
        'id': 'resp_1',
        'status': 'in_progress',
        'model': 'gpt-6.1-sol',
        'output': [],
      },
    };

    Map<String, dynamic> completed({
      List<Map<String, dynamic>> output = const [],
      Map<String, dynamic>? usage,
      String status = 'completed',
      Map<String, dynamic>? incompleteDetails,
    }) => {
      'type': status == 'incomplete'
          ? 'response.incomplete'
          : 'response.completed',
      'response': {
        'id': 'resp_1',
        'status': status,
        'model': 'gpt-6.1-sol',
        'output': output,
        if (incompleteDetails != null) 'incomplete_details': incompleteDetails,
        'usage':
            usage ??
            {'input_tokens': 394, 'output_tokens': 57, 'total_tokens': 451},
      },
    };

    List<Map<String, dynamic>> run(
      List<Map<String, dynamic>> events, {
      bool finish = true,
    }) {
      final converter = OpenAIResponsesStreamConverter(created: 1796000000);
      final chunks = <Map<String, dynamic>>[];
      for (final event in events) {
        chunks.addAll(converter.convert('', event));
      }
      if (finish) chunks.addAll(converter.finish());
      return chunks;
    }

    Map<String, dynamic> delta(Map<String, dynamic> chunk) {
      return ((chunk['choices'] as List).single as Map)['delta']
          as Map<String, dynamic>;
    }

    String? finishReason(Map<String, dynamic> chunk) {
      final choices = chunk['choices'] as List;
      return choices.isEmpty
          ? null
          : (choices.single as Map)['finish_reason'] as String?;
    }

    test('converts a reasoning + text + function call stream', () {
      final chunks = run([
        created(),
        {
          'type': 'response.in_progress',
          'response': {'id': 'resp_1'},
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
          'item': {'type': 'message', 'id': 'msg_1', 'content': []},
        },
        {
          'type': 'response.content_part.added',
          'output_index': 1,
          'part': {'type': 'output_text', 'text': ''},
        },
        {
          'type': 'response.output_text.delta',
          'item_id': 'msg_1',
          'output_index': 1,
          'delta': 'Checking ',
        },
        {
          'type': 'response.output_text.delta',
          'item_id': 'msg_1',
          'output_index': 1,
          'delta': 'the weather.',
        },
        {
          'type': 'response.output_text.done',
          'output_index': 1,
          'text': 'Checking the weather.',
        },
        {
          'type': 'response.output_item.added',
          'output_index': 2,
          'item': {
            'type': 'function_call',
            'id': 'fc_1',
            'call_id': 'call_1',
            'name': 'get_weather',
            'arguments': '',
          },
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
          'item': {
            'type': 'function_call',
            'id': 'fc_1',
            'call_id': 'call_1',
            'name': 'get_weather',
            'arguments': '{"city":"Paris"}',
          },
        },
        completed(
          output: [
            {
              'type': 'message',
              'content': [
                {'type': 'output_text', 'text': 'Checking the weather.'},
              ],
            },
            {
              'type': 'function_call',
              'call_id': 'call_1',
              'name': 'get_weather',
              'arguments': '{"city":"Paris"}',
            },
          ],
        ),
      ]);

      expect(chunks.map((c) => c['object']).toSet(), {'chat.completion.chunk'});
      expect(chunks.first['id'], 'resp_1');
      expect(chunks.first['model'], 'gpt-6.1-sol');
      expect(chunks.first['created'], 1796000000);

      // Role is sent once, on the first content-bearing chunk.
      expect(delta(chunks[0]), {'role': 'assistant', 'content': 'Checking '});
      expect(delta(chunks[1]), {'content': 'the weather.'});
      expect(delta(chunks[2]), {
        'tool_calls': [
          {
            'index': 0,
            'id': 'call_1',
            'type': 'function',
            'function': {'name': 'get_weather', 'arguments': ''},
          },
        ],
      });
      expect(delta(chunks[3]), {
        'tool_calls': [
          {
            'index': 0,
            'function': {'arguments': '{"city":'},
          },
        ],
      });
      expect(delta(chunks[4]), {
        'tool_calls': [
          {
            'index': 0,
            'function': {'arguments': '"Paris"}'},
          },
        ],
      });

      // The completed object repeats text and call; nothing is emitted twice.
      expect(chunks.length, 7);
      expect(finishReason(chunks[5]), 'tool_calls');
      expect(delta(chunks[5]), isEmpty);
      expect(chunks[6]['choices'], isEmpty);
      expect(chunks[6]['usage'], {
        'prompt_tokens': 394,
        'completion_tokens': 57,
        'total_tokens': 451,
      });
    });

    test('fills empty arguments for tools without parameters', () {
      final chunks = run([
        created(),
        {
          'type': 'response.output_item.added',
          'output_index': 0,
          'item': {
            'type': 'function_call',
            'id': 'fc_1',
            'call_id': 'call_1',
            'name': 'ping',
            'arguments': '',
          },
        },
        {
          'type': 'response.function_call_arguments.done',
          'item_id': 'fc_1',
          'output_index': 0,
          'arguments': '',
        },
        {
          'type': 'response.output_item.done',
          'output_index': 0,
          'item': {
            'type': 'function_call',
            'id': 'fc_1',
            'call_id': 'call_1',
            'name': 'ping',
            'arguments': '',
          },
        },
        completed(),
      ]);

      expect(delta(chunks[1]), {
        'tool_calls': [
          {
            'index': 0,
            'function': {'arguments': '{}'},
          },
        ],
      });
      expect(finishReason(chunks[2]), 'tool_calls');
    });

    test('uses the arguments of the done event when no deltas arrived', () {
      final chunks = run([
        created(),
        {
          'type': 'response.output_item.added',
          'output_index': 0,
          'item': {
            'type': 'function_call',
            'id': 'fc_1',
            'call_id': 'call_1',
            'name': 'f',
          },
        },
        {
          'type': 'response.function_call_arguments.done',
          'item_id': 'fc_1',
          'arguments': '{"a":1}',
        },
        {
          'type': 'response.output_item.done',
          'output_index': 0,
          'item': {
            'type': 'function_call',
            'id': 'fc_1',
            'call_id': 'call_1',
            'name': 'f',
            'arguments': '{"a":1}',
          },
        },
        completed(),
      ]);

      final arguments = chunks
          .where((c) => (c['choices'] as List).isNotEmpty)
          .map(delta)
          .expand((d) => (d['tool_calls'] as List? ?? const []).cast<Map>())
          .map((call) => (call['function'] as Map)['arguments'])
          .toList();
      expect(arguments, ['', '{"a":1}']);
    });

    test('emits the whole call when only the done item event is sent', () {
      final chunks = run([
        created(),
        {
          'type': 'response.output_item.done',
          'output_index': 0,
          'item': {
            'type': 'function_call',
            'id': 'fc_1',
            'call_id': 'call_1',
            'name': 'f',
            'arguments': '{"a":1}',
          },
        },
        completed(),
      ]);

      // The first chunk of the stream also carries the assistant role.
      expect(delta(chunks[0])['role'], 'assistant');
      expect(delta(chunks[0])['tool_calls'], [
        {
          'index': 0,
          'id': 'call_1',
          'type': 'function',
          'function': {'name': 'f', 'arguments': ''},
        },
      ]);
      // Arguments that arrive with the item are not emitted twice.
      expect(delta(chunks[1]), {
        'tool_calls': [
          {
            'index': 0,
            'function': {'arguments': '{"a":1}'},
          },
        ],
      });
      expect(finishReason(chunks[2]), 'tool_calls');
    });

    test('backfills text and calls that only exist in the final response', () {
      final chunks = run([
        completed(
          output: [
            {
              'type': 'message',
              'content': [
                {'type': 'output_text', 'text': 'Done.'},
              ],
            },
            {
              'type': 'function_call',
              'call_id': 'call_1',
              'name': 'f',
              'arguments': '{"a":1}',
            },
          ],
        ),
      ]);

      expect(delta(chunks[0]), {'role': 'assistant', 'content': 'Done.'});
      expect(delta(chunks[1])['tool_calls'], [
        {
          'index': 0,
          'id': 'call_1',
          'type': 'function',
          'function': {'name': 'f', 'arguments': ''},
        },
      ]);
      expect(delta(chunks[2]), {
        'tool_calls': [
          {
            'index': 0,
            'function': {'arguments': '{"a":1}'},
          },
        ],
      });
      expect(finishReason(chunks[3]), 'tool_calls');
      expect(chunks[4]['usage'], isNotNull);
    });

    test('maps an incomplete response to finish_reason length', () {
      final chunks = run([
        created(),
        {
          'type': 'response.output_text.delta',
          'output_index': 0,
          'delta': 'Partial',
        },
        completed(
          status: 'incomplete',
          incompleteDetails: {'reason': 'max_output_tokens'},
          usage: {'input_tokens': 10, 'output_tokens': 25000},
        ),
      ]);

      expect(finishReason(chunks[1]), 'length');
      expect(chunks[2]['usage'], {
        'prompt_tokens': 10,
        'completion_tokens': 25000,
        'total_tokens': 25010,
      });
    });

    test('maps reasoning text deltas to reasoning_content', () {
      final chunks = run([
        created(),
        {'type': 'response.reasoning_summary_text.delta', 'delta': 'Thinking'},
        {'type': 'response.reasoning_text.delta', 'delta': ' more'},
        completed(),
      ]);

      expect(delta(chunks[0]), {
        'role': 'assistant',
        'reasoning_content': 'Thinking',
      });
      expect(delta(chunks[1]), {'reasoning_content': ' more'});
      expect(finishReason(chunks[2]), 'stop');
    });

    test('uses the SSE event name when the payload has no type', () {
      final converter = OpenAIResponsesStreamConverter(created: 1);
      final chunks = converter.convert('response.output_text.delta', {
        'delta': 'Hi',
      });
      expect(delta(chunks.single), {'role': 'assistant', 'content': 'Hi'});
    });

    test('ignores events the agent core does not need', () {
      final converter = OpenAIResponsesStreamConverter(created: 1);
      for (final event in [
        {'type': 'response.content_part.added'},
        {'type': 'response.output_text.done', 'text': 'x'},
        {'type': 'response.content_part.done'},
        {'type': 'response.web_search_call.in_progress'},
        {'type': 'something.new'},
      ]) {
        expect(converter.convert('', event), isEmpty);
      }
    });

    test('throws on failed responses and error events', () {
      expect(
        () => run([
          created(),
          {
            'type': 'response.failed',
            'response': {
              'id': 'resp_1',
              'status': 'failed',
              'error': {'code': 'server_error', 'message': 'The model failed.'},
            },
          },
        ]),
        throwsA(_requestFailed(500, 'The model failed.')),
      );
      expect(
        () => run([
          {
            'type': 'error',
            'code': 'rate_limit_exceeded',
            'message': 'Slow down',
          },
        ]),
        throwsA(_requestFailed(429, 'Slow down')),
      );
      expect(
        () => run([
          {
            'type': 'response.failed',
            'response': {'id': 'resp_1'},
          },
        ]),
        throwsA(_requestFailed(500)),
      );
    });

    test('finish throws when the stream is empty or truncated', () {
      expect(
        () => OpenAIResponsesStreamConverter().finish(),
        throwsA(_requestFailed(502, 'Empty OpenAI Responses stream')),
      );
      expect(
        () => run([
          created(),
          {'type': 'response.output_text.delta', 'delta': 'cut'},
        ]),
        throwsA(_requestFailed(502, 'ended before response.completed')),
      );
    });

    test('finish and repeated terminal events are no-ops after completion', () {
      final converter = OpenAIResponsesStreamConverter(created: 1);
      converter.convert('', created());
      expect(converter.convert('', completed()), hasLength(2));
      expect(converter.convert('', completed()), isEmpty);
      expect(converter.finish(), isEmpty);
    });
  });
}
