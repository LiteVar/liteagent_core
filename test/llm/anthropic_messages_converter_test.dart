import 'dart:convert';

import 'package:dart_openai_sdk/dart_openai_sdk.dart';
import 'package:liteagent_core/src/core/llm/client/anthropic/anthropic_messages_converter.dart';
import 'package:test/test.dart';

/// A tool call stream captured from the platform (Bedrock backend), reduced to
/// the fields the converter reads.
const _toolUseStream = <List<Object>>[
  [
    'message_start',
    {
      'type': 'message_start',
      'message': {
        'id': 'msg_01',
        'type': 'message',
        'role': 'assistant',
        'model': 'claude-haiku-5-5',
        'content': [],
        'stop_reason': null,
        'usage': {'input_tokens': 390, 'output_tokens': 1},
      },
    },
  ],
  [
    'content_block_start',
    {
      'type': 'content_block_start',
      'index': 0,
      'content_block': {'type': 'text', 'text': ''},
    },
  ],
  [
    'content_block_delta',
    {
      'type': 'content_block_delta',
      'index': 0,
      'delta': {'type': 'text_delta', 'text': 'Checking '},
    },
  ],
  [
    'content_block_delta',
    {
      'type': 'content_block_delta',
      'index': 0,
      'delta': {'type': 'text_delta', 'text': 'the weather.'},
    },
  ],
  [
    'content_block_stop',
    {'type': 'content_block_stop', 'index': 0},
  ],
  [
    'content_block_start',
    {
      'type': 'content_block_start',
      'index': 1,
      'content_block': {
        'type': 'tool_use',
        'id': 'toolu_01',
        'name': 'get_weather',
        'input': {},
      },
    },
  ],
  [
    'content_block_delta',
    {
      'type': 'content_block_delta',
      'index': 1,
      'delta': {'type': 'input_json_delta', 'partial_json': ''},
    },
  ],
  [
    'content_block_delta',
    {
      'type': 'content_block_delta',
      'index': 1,
      'delta': {'type': 'input_json_delta', 'partial_json': '{"city":'},
    },
  ],
  [
    'content_block_delta',
    {
      'type': 'content_block_delta',
      'index': 1,
      'delta': {'type': 'input_json_delta', 'partial_json': '"Paris"}'},
    },
  ],
  [
    'content_block_stop',
    {'type': 'content_block_stop', 'index': 1},
  ],
  [
    'message_delta',
    {
      'type': 'message_delta',
      'delta': {'stop_reason': 'tool_use', 'stop_sequence': null},
      'usage': {'input_tokens': 394, 'output_tokens': 57},
    },
  ],
  [
    'message_stop',
    {'type': 'message_stop'},
  ],
];

List<Map<String, dynamic>> _convertAll(
  AnthropicStreamConverter converter,
  List<List<Object>> events,
) {
  final chunks = <Map<String, dynamic>>[];
  for (final event in events) {
    chunks.addAll(
      converter.convert(event[0] as String, event[1] as Map<String, dynamic>),
    );
  }
  return chunks;
}

Map<String, dynamic> _delta(Map<String, dynamic> chunk) {
  return (chunk['choices'] as List).first['delta'] as Map<String, dynamic>;
}

void main() {
  group('AnthropicMessagesConverter.buildRequest', () {
    test('moves system messages to the top level and keeps only temperature',
        () {
      final request = AnthropicMessagesConverter.buildRequest(
        model: 'claude-haiku-5-5',
        messages: [
          {'role': 'system', 'content': 'You are helpful.'},
          {
            'role': 'developer',
            'content': [
              {'type': 'text', 'text': 'Be brief.'},
            ],
          },
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'Hi'},
            ],
          },
        ],
        maxTokens: 4096,
        temperature: 0.0,
        stream: true,
      );

      expect(request['model'], 'claude-haiku-5-5');
      expect(request['max_tokens'], 4096);
      expect(request['stream'], isTrue);
      expect(request['system'], 'You are helpful.\n\nBe brief.');
      expect(request['temperature'], 0.0);
      expect(request.containsKey('top_p'), isFalse);
      expect(request.containsKey('tools'), isFalse);
      expect(request['messages'], [
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'Hi'},
          ],
        },
      ]);
    });

    test('converts tool calls, tool results and merges adjacent messages', () {
      final request = AnthropicMessagesConverter.buildRequest(
        model: 'claude-haiku-5-5',
        messages: [
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'Weather in Paris and Rome?'},
            ],
          },
          // Text and tool calls of one turn arrive as two assistant messages.
          {
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': 'Let me check.'},
            ],
          },
          {
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': ''},
            ],
            'tool_calls': [
              {
                'id': 'call.1',
                'type': 'function',
                'function': {
                  'name': 'get_weather',
                  'arguments': '{"city":"Paris"}',
                },
              },
              {
                'id': 'call:2',
                'type': 'function',
                'function': {'name': 'get_time', 'arguments': ''},
              },
            ],
          },
          {
            'role': 'tool',
            'tool_call_id': 'call.1',
            'content': [
              {'type': 'text', 'text': 'Sunny'},
            ],
          },
          {
            'role': 'tool',
            'tool_call_id': 'call:2',
            'content': [
              {'type': 'text', 'text': ''},
            ],
          },
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'Thanks'},
            ],
          },
        ],
        maxTokens: 1024,
        stream: false,
      );

      expect(request.containsKey('temperature'), isFalse);
      expect(request['messages'], [
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'Weather in Paris and Rome?'},
          ],
        },
        {
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': 'Let me check.'},
            {
              'type': 'tool_use',
              'id': 'call_1',
              'name': 'get_weather',
              'input': {'city': 'Paris'},
            },
            {
              'type': 'tool_use',
              'id': 'call_2',
              'name': 'get_time',
              'input': <String, dynamic>{},
            },
          ],
        },
        {
          'role': 'user',
          'content': [
            {
              'type': 'tool_result',
              'tool_use_id': 'call_1',
              'content': 'Sunny',
            },
            {'type': 'tool_result', 'tool_use_id': 'call_2'},
            {'type': 'text', 'text': 'Thanks'},
          ],
        },
      ]);
    });

    test('puts tool results before text when a user message precedes them', () {
      final request = AnthropicMessagesConverter.buildRequest(
        model: 'claude-haiku-5-5',
        messages: [
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'Question'},
            ],
          },
          {
            'role': 'assistant',
            'tool_calls': [
              {
                'id': 'a',
                'type': 'function',
                'function': {'name': 'f', 'arguments': '{}'},
              },
            ],
          },
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'Interjection'},
            ],
          },
          {'role': 'tool', 'tool_call_id': 'a', 'content': 'done'},
        ],
        maxTokens: 10,
        stream: false,
      );

      final last = (request['messages'] as List).last as Map;
      expect(last['role'], 'user');
      expect((last['content'] as List).map((b) => (b as Map)['type']), [
        'tool_result',
        'text',
      ]);
    });

    test('converts data url and http images', () {
      final request = AnthropicMessagesConverter.buildRequest(
        model: 'claude-haiku-5-5',
        messages: [
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'Look'},
              {
                'type': 'image_url',
                'image_url': {'url': 'data:image/png;base64,QUJD'},
              },
              {
                'type': 'image_url',
                'image_url': {'url': 'https://example.com/a.jpg'},
              },
              {
                'type': 'image_url',
                'image_url': {'url': 'file:///tmp/a.jpg'},
              },
            ],
          },
        ],
        maxTokens: 10,
        stream: false,
      );

      final content = ((request['messages'] as List).single as Map)['content'];
      expect(content, [
        {'type': 'text', 'text': 'Look'},
        {
          'type': 'image',
          'source': {
            'type': 'base64',
            'media_type': 'image/png',
            'data': 'QUJD',
          },
        },
        {
          'type': 'image',
          'source': {'type': 'url', 'url': 'https://example.com/a.jpg'},
        },
      ]);
    });

    test('converts tools to input_schema', () {
      final request = AnthropicMessagesConverter.buildRequest(
        model: 'claude-haiku-5-5',
        messages: [
          {'role': 'user', 'content': 'Hi'},
        ],
        tools: [
          {
            'type': 'function',
            'function': {
              'name': 'get_weather',
              'description': 'Get the weather',
              'parameters': {
                'type': 'object',
                'properties': {
                  'city': {'type': 'string'},
                },
                'required': ['city'],
              },
            },
          },
          {
            'type': 'function',
            'function': {
              'name': 'ping',
              'parameters': {'required': []},
            },
          },
        ],
        maxTokens: 10,
        stream: false,
      );

      expect(request['tools'], [
        {
          'name': 'get_weather',
          'description': 'Get the weather',
          'input_schema': {
            'type': 'object',
            'properties': {
              'city': {'type': 'string'},
            },
            'required': ['city'],
          },
        },
        {
          'name': 'ping',
          'input_schema': {
            'type': 'object',
            'properties': <String, dynamic>{},
          },
        },
      ]);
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
          content: [
            OpenAIChatCompletionChoiceMessageContentItemModel.text(''),
          ],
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

      final request = AnthropicMessagesConverter.buildRequest(
        model: 'm',
        messages: messages.map((m) => m.toMap()).toList(),
        tools: tools.map((t) => t.toMap()).toList(),
        maxTokens: 10,
        stream: false,
      );

      expect(request['system'], 'sys');
      expect(request['messages'], [
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'hello'},
          ],
        },
        {
          'role': 'assistant',
          'content': [
            {
              'type': 'tool_use',
              'id': 'call_1',
              'name': 'f',
              'input': {'a': 1},
            },
          ],
        },
        {
          'role': 'user',
          'content': [
            {'type': 'tool_result', 'tool_use_id': 'call_1', 'content': 'ok'},
          ],
        },
      ]);
      expect((request['tools'] as List).single['name'], 'f');
    });
  });

  group('AnthropicMessagesConverter.toChatCompletion', () {
    test('maps text, thinking, tool_use and usage', () {
      final completion = AnthropicMessagesConverter.toChatCompletion({
        'id': 'msg_1',
        'type': 'message',
        'role': 'assistant',
        'model': 'claude-haiku-5-5',
        'content': [
          {'type': 'thinking', 'thinking': 'hmm', 'signature': 'sig'},
          {'type': 'text', 'text': 'Checking.'},
          {
            'type': 'tool_use',
            'id': 'toolu_1',
            'name': 'get_weather',
            'input': {'city': 'Paris'},
          },
        ],
        'stop_reason': 'tool_use',
        'usage': {
          'input_tokens': 10,
          'cache_creation_input_tokens': 5,
          'cache_read_input_tokens': 20,
          'output_tokens': 7,
        },
      }, created: 123);

      final model = OpenAIChatCompletionModel.fromMap(completion);
      final choice = model.choices.single;
      expect(model.id, 'msg_1');
      expect(model.usage.promptTokens, 35);
      expect(model.usage.completionTokens, 7);
      expect(model.usage.totalTokens, 42);
      expect(choice.finishReason, 'tool_calls');
      expect(choice.message.content!.first.text, 'Checking.');
      expect(choice.message.reasoningContent, 'hmm');
      final call = choice.message.toolCalls!.single;
      expect(call.id, 'toolu_1');
      expect(call.function.name, 'get_weather');
      expect(jsonDecode(call.function.arguments), {'city': 'Paris'});
    });

    test('plain text answer maps to stop', () {
      final completion = AnthropicMessagesConverter.toChatCompletion({
        'id': 'msg_2',
        'model': 'm',
        'content': [
          {'type': 'text', 'text': 'Hello'},
        ],
        'stop_reason': 'end_turn',
        'usage': {'input_tokens': 1, 'output_tokens': 2},
      });

      final choice =
          OpenAIChatCompletionModel.fromMap(completion).choices.single;
      expect(choice.finishReason, 'stop');
      expect(choice.message.content!.first.text, 'Hello');
      expect(choice.message.toolCalls, isNull);
    });
  });

  group('AnthropicMessagesConverter.mapStopReason', () {
    test('maps known stop reasons', () {
      expect(AnthropicMessagesConverter.mapStopReason(null), isNull);
      expect(AnthropicMessagesConverter.mapStopReason('end_turn'), 'stop');
      expect(AnthropicMessagesConverter.mapStopReason('stop_sequence'), 'stop');
      expect(AnthropicMessagesConverter.mapStopReason('pause_turn'), 'stop');
      expect(AnthropicMessagesConverter.mapStopReason('max_tokens'), 'length');
      expect(
        AnthropicMessagesConverter.mapStopReason(
            'model_context_window_exceeded'),
        'length',
      );
      expect(
          AnthropicMessagesConverter.mapStopReason('tool_use'), 'tool_calls');
      expect(
        AnthropicMessagesConverter.mapStopReason('refusal'),
        'content_filter',
      );
      expect(AnthropicMessagesConverter.mapStopReason('unknown'), 'stop');
    });
  });

  group('AnthropicMessagesConverter.throwIfError', () {
    void expectFailure(
      Map<String, dynamic> body,
      int statusCode, {
      required String message,
      required int expectedStatus,
    }) {
      expect(
        () => AnthropicMessagesConverter.throwIfError(
          body,
          statusCode: statusCode,
        ),
        throwsA(
          isA<RequestFailedException>()
              .having((e) => e.message, 'message', message)
              .having((e) => e.statusCode, 'statusCode', expectedStatus),
        ),
      );
    }

    test('recognises Anthropic errors', () {
      expectFailure(
        {
          'type': 'error',
          'error': {'type': 'invalid_request_error', 'message': 'bad'},
        },
        400,
        message: 'bad',
        expectedStatus: 400,
      );
      expectFailure(
        {
          'type': 'error',
          'error': {'type': 'overloaded_error', 'message': 'Overloaded'},
        },
        200,
        message: 'Overloaded',
        expectedStatus: 529,
      );
    });

    test('recognises platform business errors returned with HTTP 200', () {
      expectFailure(
        {'code': 400, 'msg': 'Anthropic模型请使用Messages接口', 'data': null},
        200,
        message: 'Anthropic模型请使用Messages接口',
        expectedStatus: 400,
      );
    });

    test('ignores successful payloads', () {
      expect(
        () => AnthropicMessagesConverter.throwIfError({
          'id': 'msg_1',
          'type': 'message',
          'content': [],
        }, statusCode: 200),
        returnsNormally,
      );
      expect(
        () => AnthropicMessagesConverter.throwIfError({
          'code': 200,
          'msg': 'ok',
        }, statusCode: 200),
        returnsNormally,
      );
    });
  });

  group('AnthropicStreamConverter', () {
    test('converts a text + tool_use stream into OpenAI chunks', () {
      final converter = AnthropicStreamConverter(created: 1);
      final chunks = _convertAll(converter, _toolUseStream);
      expect(converter.finish(), isEmpty);

      // The first chunk carries the assistant role.
      expect(
          _delta(chunks.first), {'role': 'assistant', 'content': 'Checking '});
      expect(_delta(chunks[1]), {'content': 'the weather.'});

      // Tool call header chunk: id / type / name, empty arguments.
      final header = _delta(chunks[2])['tool_calls'] as List;
      expect(header.single, {
        'index': 0,
        'id': 'toolu_01',
        'type': 'function',
        'function': {'name': 'get_weather', 'arguments': ''},
      });

      // Empty `partial_json` is ignored; fragments are appended as is.
      final arguments = chunks
          .skip(3)
          .map((c) => (c['choices'] as List).isEmpty ? null : _delta(c))
          .where((d) => d != null && d.containsKey('tool_calls'))
          .map((d) => ((d!['tool_calls'] as List).single as Map)['function'])
          .map((f) => (f as Map)['arguments'])
          .join();
      expect(jsonDecode(arguments), {'city': 'Paris'});

      // finish_reason chunk first, then the usage-only chunk.
      final finish = chunks[chunks.length - 2];
      expect((finish['choices'] as List).single['finish_reason'], 'tool_calls');
      final usage = chunks.last;
      expect(usage['choices'], isEmpty);
      expect(usage['usage'], {
        'prompt_tokens': 394,
        'completion_tokens': 57,
        'total_tokens': 451,
      });

      // Every chunk can be parsed by the OpenAI sdk model.
      final models =
          chunks.map(OpenAIStreamChatCompletionModel.fromMap).toList();
      expect(models.last.choices, isEmpty);
      expect(models.last.usage!.promptTokens, 394);
      expect(models.first.id, 'msg_01');
    });

    test('fills empty arguments for tools without parameters', () {
      final converter = AnthropicStreamConverter(created: 1);
      final chunks = _convertAll(converter, [
        [
          'message_start',
          {
            'type': 'message_start',
            'message': {
              'id': 'msg_2',
              'model': 'm',
              'usage': {'input_tokens': 1, 'output_tokens': 1},
            },
          },
        ],
        [
          'content_block_start',
          {
            'type': 'content_block_start',
            'index': 0,
            'content_block': {
              'type': 'tool_use',
              'id': 'toolu_a',
              'name': 'file_pwd',
              'input': {},
            },
          },
        ],
        [
          'content_block_stop',
          {'type': 'content_block_stop', 'index': 0},
        ],
        [
          'content_block_start',
          {
            'type': 'content_block_start',
            'index': 1,
            'content_block': {
              'type': 'tool_use',
              'id': 'toolu_b',
              'name': 'list_cron_tasks',
              'input': {},
            },
          },
        ],
        [
          'content_block_delta',
          {
            'type': 'content_block_delta',
            'index': 1,
            'delta': {'type': 'input_json_delta', 'partial_json': '{}'},
          },
        ],
        [
          'content_block_stop',
          {'type': 'content_block_stop', 'index': 1},
        ],
        [
          'message_delta',
          {
            'type': 'message_delta',
            'delta': {'stop_reason': 'tool_use'},
            'usage': {'output_tokens': 9},
          },
        ],
        [
          'message_stop',
          {'type': 'message_stop'},
        ],
      ]);

      final toolChunks = chunks
          .where((c) => (c['choices'] as List).isNotEmpty)
          .map(_delta)
          .where((d) => d.containsKey('tool_calls'))
          .map((d) => (d['tool_calls'] as List).single as Map)
          .toList();

      // Tool 0: header + `{}`; tool 1: header + `{}` (from the delta only).
      expect(toolChunks.map((t) => t['index']), [0, 0, 1, 1]);
      expect(toolChunks[1]['function'], {'arguments': '{}'});
      expect(toolChunks[3]['function'], {'arguments': '{}'});
      expect(chunks.last['usage']['prompt_tokens'], 1);
      expect(chunks.last['usage']['completion_tokens'], 9);
    });

    test('maps thinking deltas to reasoning_content', () {
      final converter = AnthropicStreamConverter(created: 1);
      final chunks = converter.convert('content_block_delta', {
        'type': 'content_block_delta',
        'index': 0,
        'delta': {'type': 'thinking_delta', 'thinking': 'hmm'},
      });
      expect(_delta(chunks.single), {
        'role': 'assistant',
        'reasoning_content': 'hmm',
      });
    });

    test('ignores ping and unknown events', () {
      final converter = AnthropicStreamConverter(created: 1);
      expect(converter.convert('ping', {'type': 'ping'}), isEmpty);
      expect(converter.convert('something_new', {'type': 'something_new'}),
          isEmpty);
    });

    test('throws on error events', () {
      final converter = AnthropicStreamConverter(created: 1);
      expect(
        () => converter.convert('error', {
          'type': 'error',
          'error': {'type': 'overloaded_error', 'message': 'Overloaded'},
        }),
        throwsA(
          isA<RequestFailedException>()
              .having((e) => e.message, 'message', 'Overloaded')
              .having((e) => e.statusCode, 'statusCode', 529),
        ),
      );
    });

    test('finish throws when the stream is empty or truncated', () {
      expect(
        () => AnthropicStreamConverter(created: 1).finish(),
        throwsA(isA<RequestFailedException>()),
      );

      final truncated = AnthropicStreamConverter(created: 1);
      truncated.convert('message_start', {
        'type': 'message_start',
        'message': {'id': 'm', 'model': 'x'},
      });
      truncated.convert('content_block_delta', {
        'type': 'content_block_delta',
        'index': 0,
        'delta': {'type': 'text_delta', 'text': 'partial'},
      });
      expect(truncated.finish, throwsA(isA<RequestFailedException>()));
    });

    test('finish flushes usage when message_stop is missing', () {
      final converter = AnthropicStreamConverter(created: 1);
      _convertAll(
        converter,
        _toolUseStream.where((e) => e[0] != 'message_stop').toList(),
      );
      final rest = converter.finish();
      expect(rest.single['choices'], isEmpty);
      expect(rest.single['usage']['completion_tokens'], 57);
    });
  });
}
