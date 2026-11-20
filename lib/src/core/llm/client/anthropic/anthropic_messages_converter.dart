import 'dart:convert';

import 'package:dart_openai_sdk/dart_openai_sdk.dart'
    show RequestFailedException;

/// Converts between the OpenAI Chat Completions wire format (the internal
/// representation of the agent core) and the Anthropic Messages protocol.
///
/// All methods operate on plain JSON maps so that the conversion stays
/// independent from any HTTP client and can be tested in isolation.
class AnthropicMessagesConverter {
  const AnthropicMessagesConverter._();

  /// Value of the `anthropic-version` request header.
  static const String anthropicVersion = '2023-06-01';

  /// Builds an Anthropic Messages request body from OpenAI-style messages.
  ///
  /// [messages] and [tools] use the Chat Completions JSON shape
  /// (`role` / `content` / `tool_calls` / `tool_call_id`, and
  /// `{type: function, function: {...}}`).
  static Map<String, dynamic> buildRequest({
    required String model,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    required int maxTokens,
    double? temperature,
    required bool stream,
  }) {
    final systemParts = <String>[];
    final converted = <Map<String, dynamic>>[];

    for (final message in messages) {
      final role = message['role'];
      switch (role) {
        case 'system':
        case 'developer':
          final text = _textOf(message['content']);
          if (text.isNotEmpty) systemParts.add(text);
          break;
        case 'assistant':
          _appendMessage(converted, 'assistant', _assistantBlocks(message));
          break;
        case 'tool':
        case 'function':
          _appendMessage(converted, 'user', [_toolResultBlock(message)]);
          break;
        default:
          _appendMessage(
            converted,
            'user',
            _contentBlocks(message['content'], allowImages: true),
          );
      }
    }

    final convertedTools = _convertTools(tools);

    return <String, dynamic>{
      'model': model,
      'max_tokens': maxTokens,
      'messages': converted,
      if (systemParts.isNotEmpty) 'system': systemParts.join('\n\n'),
      if (convertedTools.isNotEmpty) 'tools': convertedTools,
      // Newer Claude models reject `temperature` together with `top_p`, so
      // `top_p` is never forwarded.
      if (temperature != null) 'temperature': temperature,
      'stream': stream,
    };
  }

  /// Converts a non-streaming Anthropic Messages response into an OpenAI
  /// `chat.completion` map.
  static Map<String, dynamic> toChatCompletion(
    Map<String, dynamic> body, {
    int? created,
  }) {
    final text = StringBuffer();
    final reasoning = StringBuffer();
    final toolCalls = <Map<String, dynamic>>[];

    final content = body['content'];
    if (content is List) {
      for (final block in content) {
        if (block is! Map) continue;
        switch (block['type']) {
          case 'text':
            final value = block['text'];
            if (value is String) text.write(value);
            break;
          case 'thinking':
            final value = block['thinking'];
            if (value is String) reasoning.write(value);
            break;
          case 'tool_use':
            toolCalls.add({
              'id': '${block['id'] ?? 'toolu_${toolCalls.length}'}',
              'type': 'function',
              'function': {
                'name': '${block['name'] ?? ''}',
                'arguments': jsonEncode(_asJsonMap(block['input'])),
              },
            });
            break;
        }
      }
    }

    final message = <String, dynamic>{
      'role': 'assistant',
      'content': toolCalls.isNotEmpty && text.isEmpty ? null : text.toString(),
      if (reasoning.isNotEmpty) 'reasoning_content': reasoning.toString(),
      if (toolCalls.isNotEmpty) 'tool_calls': toolCalls,
    };

    return <String, dynamic>{
      'id': '${body['id'] ?? ''}',
      'object': 'chat.completion',
      'created': created ?? _nowSeconds(),
      'model': '${body['model'] ?? ''}',
      'choices': [
        {
          'index': 0,
          'message': message,
          'finish_reason': mapStopReason(body['stop_reason'] as String?) ??
              (toolCalls.isNotEmpty ? 'tool_calls' : 'stop'),
        },
      ],
      'usage': _usageOf(body['usage']),
    };
  }

  /// Maps an Anthropic `stop_reason` onto an OpenAI `finish_reason`.
  static String? mapStopReason(String? stopReason) {
    switch (stopReason) {
      case null:
        return null;
      case 'end_turn':
      case 'stop_sequence':
      case 'pause_turn':
        return 'stop';
      case 'max_tokens':
      case 'model_context_window_exceeded':
        return 'length';
      case 'tool_use':
        return 'tool_calls';
      case 'refusal':
        return 'content_filter';
      default:
        return 'stop';
    }
  }

  /// Throws a [RequestFailedException] when [body] is an error payload.
  ///
  /// Recognised shapes:
  /// - Anthropic: `{"type":"error","error":{"type":"...","message":"..."}}`
  /// - OpenAI style: `{"error":{"message":"..."}}`
  /// - Platform business errors (returned with HTTP 200):
  ///   `{"code":400,"msg":"..."}`
  static void throwIfError(Map<String, dynamic> body,
      {required int statusCode}) {
    final error = body['error'];
    if (error is Map) {
      final type = error['type'];
      final message = error['message'] ?? error['msg'] ?? jsonEncode(error);
      throw RequestFailedException(
        '$message',
        statusCode >= 400
            ? statusCode
            : statusCodeForErrorType(type is String ? type : null),
      );
    }
    if (body['type'] == 'error') {
      throw RequestFailedException(
        '${body['message'] ?? jsonEncode(body)}',
        statusCode >= 400 ? statusCode : 500,
      );
    }

    final code = body['code'];
    if (code is int && code != 0 && code != 200) {
      final message = body['msg'] ?? body['message'];
      if (message != null) {
        throw RequestFailedException(
          '$message',
          code >= 400 && code < 600
              ? code
              : (statusCode >= 400 ? statusCode : 500),
        );
      }
    }
  }

  /// Maps an Anthropic error `type` onto an HTTP status code.
  static int statusCodeForErrorType(String? type) {
    switch (type) {
      case 'invalid_request_error':
        return 400;
      case 'authentication_error':
        return 401;
      case 'permission_error':
        return 403;
      case 'not_found_error':
        return 404;
      case 'request_too_large':
        return 413;
      case 'rate_limit_error':
        return 429;
      case 'overloaded_error':
        return 529;
      default:
        return 500;
    }
  }

  /// Makes a tool call id valid for the Messages protocol
  /// (`^[a-zA-Z0-9_-]+$`). The same function is used for `tool_use` and
  /// `tool_result` blocks so that both sides keep matching.
  static String sanitizeToolId(Object? id) {
    final value = '${id ?? ''}';
    if (value.isEmpty) return 'tool_call';
    return value.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
  }

  // ---------------------------------------------------------------------
  // Request helpers
  // ---------------------------------------------------------------------

  static List<Map<String, dynamic>> _assistantBlocks(
    Map<String, dynamic> message,
  ) {
    final blocks = <Map<String, dynamic>>[
      ..._contentBlocks(message['content'], allowImages: false),
    ];
    final toolCalls = message['tool_calls'];
    if (toolCalls is List) {
      for (final call in toolCalls) {
        if (call is! Map) continue;
        final function = call['function'];
        if (function is! Map) continue;
        blocks.add({
          'type': 'tool_use',
          'id': sanitizeToolId(call['id']),
          'name': '${function['name'] ?? ''}',
          'input': _decodeArguments(function['arguments']),
        });
      }
    }
    return blocks;
  }

  static Map<String, dynamic> _toolResultBlock(Map<String, dynamic> message) {
    final text = _textOf(message['content']);
    return {
      'type': 'tool_result',
      'tool_use_id': sanitizeToolId(message['tool_call_id']),
      if (text.isNotEmpty) 'content': text,
    };
  }

  /// Converts OpenAI message `content` (string or list of parts) into
  /// Anthropic content blocks. Empty text blocks are dropped because the
  /// Messages protocol rejects them.
  static List<Map<String, dynamic>> _contentBlocks(
    Object? content, {
    required bool allowImages,
  }) {
    final blocks = <Map<String, dynamic>>[];
    if (content is String) {
      if (content.isNotEmpty) blocks.add({'type': 'text', 'text': content});
      return blocks;
    }
    if (content is! List) return blocks;

    for (final part in content) {
      if (part is String) {
        if (part.isNotEmpty) blocks.add({'type': 'text', 'text': part});
        continue;
      }
      if (part is! Map) continue;
      switch (part['type']) {
        case 'text':
          final text = part['text'];
          if (text is String && text.isNotEmpty) {
            blocks.add({'type': 'text', 'text': text});
          }
          break;
        case 'image_url':
          if (!allowImages) {
            blocks.add({'type': 'text', 'text': '[image]'});
            break;
          }
          final imageUrl = part['image_url'];
          final url = imageUrl is Map ? imageUrl['url'] : imageUrl;
          final block = url is String ? _imageBlock(url) : null;
          if (block != null) blocks.add(block);
          break;
      }
    }
    return blocks;
  }

  static final RegExp _dataUrlPattern =
      RegExp(r'^data:([^;,]*)(?:;[^;,]+)*;base64,(.*)$', dotAll: true);

  static Map<String, dynamic>? _imageBlock(String url) {
    final dataUrl = _dataUrlPattern.firstMatch(url);
    if (dataUrl != null) {
      final mediaType = dataUrl.group(1);
      return {
        'type': 'image',
        'source': {
          'type': 'base64',
          'media_type':
              mediaType == null || mediaType.isEmpty ? 'image/jpeg' : mediaType,
          'data': dataUrl.group(2),
        },
      };
    }
    if (url.startsWith('http://') || url.startsWith('https://')) {
      return {
        'type': 'image',
        'source': {'type': 'url', 'url': url},
      };
    }
    return null;
  }

  /// Plain text of OpenAI message content (non-text parts are ignored).
  static String _textOf(Object? content) {
    if (content is String) return content;
    if (content is! List) return '';
    final buffer = StringBuffer();
    for (final part in content) {
      String? text;
      if (part is String) {
        text = part;
      } else if (part is Map && part['type'] == 'text') {
        final value = part['text'];
        if (value is String) text = value;
      }
      if (text == null || text.isEmpty) continue;
      if (buffer.isNotEmpty) buffer.write('\n');
      buffer.write(text);
    }
    return buffer.toString();
  }

  /// Appends [blocks] to [out], merging into the previous message when it has
  /// the same role (the Messages protocol requires alternating roles).
  static void _appendMessage(
    List<Map<String, dynamic>> out,
    String role,
    List<Map<String, dynamic>> blocks,
  ) {
    if (blocks.isEmpty) return;
    if (out.isNotEmpty && out.last['role'] == role) {
      final merged = <Map<String, dynamic>>[
        ...(out.last['content'] as List).cast<Map<String, dynamic>>(),
        ...blocks,
      ];
      out.last['content'] = role == 'user' ? _toolResultsFirst(merged) : merged;
      return;
    }
    out.add({
      'role': role,
      'content': role == 'user' ? _toolResultsFirst(blocks) : blocks,
    });
  }

  /// `tool_result` blocks must precede any other block of a user message.
  static List<Map<String, dynamic>> _toolResultsFirst(
    List<Map<String, dynamic>> blocks,
  ) {
    final results = blocks.where((b) => b['type'] == 'tool_result');
    final others = blocks.where((b) => b['type'] != 'tool_result');
    return [...results, ...others];
  }

  static List<Map<String, dynamic>> _convertTools(
    List<Map<String, dynamic>>? tools,
  ) {
    if (tools == null) return const [];
    final result = <Map<String, dynamic>>[];
    for (final tool in tools) {
      final type = tool['type'];
      if (type != null && type != 'function') continue;
      final function = tool['function'];
      if (function is! Map) continue;
      final name = function['name'];
      if (name is! String || name.isEmpty) continue;

      final schema = _asJsonMap(function['parameters']);
      schema.putIfAbsent('type', () => 'object');
      if (schema['type'] == 'object') {
        schema.putIfAbsent('properties', () => <String, dynamic>{});
      }
      final required = schema['required'];
      if (required is List && required.isEmpty) schema.remove('required');

      final description = function['description'];
      result.add({
        'name': name,
        if (description is String && description.isNotEmpty)
          'description': description,
        'input_schema': schema,
      });
    }
    return result;
  }

  static Map<String, dynamic> _decodeArguments(Object? raw) {
    if (raw is Map) return _asJsonMap(raw);
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) return _asJsonMap(decoded);
      } catch (_) {
        // Fall through to an empty object for malformed arguments.
      }
    }
    return <String, dynamic>{};
  }

  static Map<String, dynamic> _asJsonMap(Object? value) {
    if (value is Map) {
      return value.map((key, v) => MapEntry('$key', v));
    }
    return <String, dynamic>{};
  }

  // ---------------------------------------------------------------------
  // Response helpers
  // ---------------------------------------------------------------------

  static Map<String, dynamic> _usageOf(Object? usage) {
    if (usage is! Map) {
      return {'prompt_tokens': 0, 'completion_tokens': 0, 'total_tokens': 0};
    }
    final prompt = _promptTokens(usage);
    final completion = _intOf(usage['output_tokens']);
    return {
      'prompt_tokens': prompt,
      'completion_tokens': completion,
      'total_tokens': prompt + completion,
    };
  }

  /// Anthropic reports cached tokens separately from `input_tokens`; OpenAI's
  /// `prompt_tokens` includes them.
  static int _promptTokens(Map usage) {
    return _intOf(usage['input_tokens']) +
        _intOf(usage['cache_creation_input_tokens']) +
        _intOf(usage['cache_read_input_tokens']);
  }

  static int _intOf(Object? value) => value is num ? value.toInt() : 0;

  static int _nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;
}

/// Converts the Anthropic Messages SSE event sequence into OpenAI
/// `chat.completion.chunk` maps.
///
/// One instance handles exactly one response stream.
class AnthropicStreamConverter {
  AnthropicStreamConverter({int? created})
      : _created = created ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;

  final int _created;

  String _id = '';
  String _model = '';
  int _inputTokens = 0;
  int _outputTokens = 0;

  bool _started = false;
  bool _roleSent = false;
  bool _finishSent = false;
  bool _usageSent = false;
  int _nextToolIndex = 0;

  /// Open `tool_use` blocks keyed by Anthropic content block index.
  final Map<int, _ToolBlock> _toolBlocks = {};

  /// Converts one SSE event. [event] is the SSE `event:` name (used when the
  /// payload has no `type`), [data] the decoded JSON payload.
  List<Map<String, dynamic>> convert(String event, Map<String, dynamic> data) {
    final type = data['type'] is String ? data['type'] as String : event;
    switch (type) {
      case 'message_start':
        return _onMessageStart(data);
      case 'content_block_start':
        return _onContentBlockStart(data);
      case 'content_block_delta':
        return _onContentBlockDelta(data);
      case 'content_block_stop':
        return _onContentBlockStop(data);
      case 'message_delta':
        return _onMessageDelta(data);
      case 'message_stop':
        return _onMessageStop();
      case 'error':
        AnthropicMessagesConverter.throwIfError(data, statusCode: 0);
        throw RequestFailedException('Anthropic stream error: $data', 500);
      default:
        // `ping` and unknown events carry nothing the agent core needs.
        return const [];
    }
  }

  /// Flushes pending output when the byte stream ends.
  ///
  /// Throws when the stream ended before the model finished its answer.
  List<Map<String, dynamic>> finish() {
    if (_usageSent) return const [];
    if (!_started) {
      throw RequestFailedException('Empty Anthropic Messages stream', 502);
    }
    if (!_finishSent) {
      throw RequestFailedException(
        'Anthropic Messages stream ended before message_stop',
        502,
      );
    }
    return _onMessageStop();
  }

  List<Map<String, dynamic>> _onMessageStart(Map<String, dynamic> data) {
    _started = true;
    final message = data['message'];
    if (message is Map) {
      _id = '${message['id'] ?? _id}';
      _model = '${message['model'] ?? _model}';
      final usage = message['usage'];
      if (usage is Map) {
        _inputTokens = AnthropicMessagesConverter._promptTokens(usage);
        _outputTokens = AnthropicMessagesConverter._intOf(
          usage['output_tokens'],
        );
      }
    }
    return const [];
  }

  List<Map<String, dynamic>> _onContentBlockStart(Map<String, dynamic> data) {
    _started = true;
    final block = data['content_block'];
    if (block is! Map) return const [];

    switch (block['type']) {
      case 'text':
        final text = block['text'];
        if (text is String && text.isNotEmpty) {
          return [
            _contentChunk({'content': text})
          ];
        }
        return const [];
      case 'tool_use':
        final blockIndex = AnthropicMessagesConverter._intOf(data['index']);
        final tool = _ToolBlock(index: _nextToolIndex++);
        _toolBlocks[blockIndex] = tool;

        final chunks = <Map<String, dynamic>>[
          _contentChunk({
            'tool_calls': [
              {
                'index': tool.index,
                'id': '${block['id'] ?? 'toolu_${tool.index}'}',
                'type': 'function',
                'function': {'name': '${block['name'] ?? ''}', 'arguments': ''},
              },
            ],
          }),
        ];
        // A non-empty `input` here means the arguments were sent up front.
        final input = block['input'];
        if (input is Map && input.isNotEmpty) {
          tool.hasArguments = true;
          chunks.add(_argumentsChunk(tool, jsonEncode(input)));
        }
        return chunks;
      default:
        return const [];
    }
  }

  List<Map<String, dynamic>> _onContentBlockDelta(Map<String, dynamic> data) {
    final delta = data['delta'];
    if (delta is! Map) return const [];

    switch (delta['type']) {
      case 'text_delta':
        final text = delta['text'];
        if (text is String && text.isNotEmpty) {
          return [
            _contentChunk({'content': text})
          ];
        }
        return const [];
      case 'thinking_delta':
        final thinking = delta['thinking'];
        if (thinking is String && thinking.isNotEmpty) {
          return [
            _contentChunk({'reasoning_content': thinking})
          ];
        }
        return const [];
      case 'input_json_delta':
        final tool =
            _toolBlocks[AnthropicMessagesConverter._intOf(data['index'])];
        final partial = delta['partial_json'];
        if (tool == null || partial is! String || partial.isEmpty) {
          return const [];
        }
        tool.hasArguments = true;
        return [_argumentsChunk(tool, partial)];
      default:
        return const [];
    }
  }

  List<Map<String, dynamic>> _onContentBlockStop(Map<String, dynamic> data) {
    final tool = _toolBlocks.remove(
      AnthropicMessagesConverter._intOf(data['index']),
    );
    if (tool == null || tool.hasArguments) return const [];
    // Tools without parameters must still carry a JSON object.
    return [_argumentsChunk(tool, '{}')];
  }

  List<Map<String, dynamic>> _onMessageDelta(Map<String, dynamic> data) {
    final usage = data['usage'];
    if (usage is Map) {
      if (usage['output_tokens'] != null) {
        _outputTokens = AnthropicMessagesConverter._intOf(
          usage['output_tokens'],
        );
      }
      final prompt = AnthropicMessagesConverter._promptTokens(usage);
      if (prompt > 0) _inputTokens = prompt;
    }

    final delta = data['delta'];
    final stopReason = delta is Map ? delta['stop_reason'] as String? : null;
    _finishSent = true;
    return [
      _chunk(
        delta: const {},
        finishReason:
            AnthropicMessagesConverter.mapStopReason(stopReason) ?? 'stop',
      ),
    ];
  }

  List<Map<String, dynamic>> _onMessageStop() {
    if (_usageSent) return const [];
    final chunks = <Map<String, dynamic>>[];
    if (!_finishSent) {
      _finishSent = true;
      chunks.add(_chunk(delta: const {}, finishReason: 'stop'));
    }
    _usageSent = true;
    chunks.add({
      'id': _id,
      'object': 'chat.completion.chunk',
      'created': _created,
      'model': _model,
      'choices': const [],
      'usage': {
        'prompt_tokens': _inputTokens,
        'completion_tokens': _outputTokens,
        'total_tokens': _inputTokens + _outputTokens,
      },
    });
    return chunks;
  }

  Map<String, dynamic> _argumentsChunk(_ToolBlock tool, String arguments) {
    return _contentChunk({
      'tool_calls': [
        {
          'index': tool.index,
          'function': {'arguments': arguments},
        },
      ],
    });
  }

  /// Builds a chunk for a content-bearing delta, adding `role` to the first one.
  Map<String, dynamic> _contentChunk(Map<String, dynamic> delta) {
    if (_roleSent) return _chunk(delta: delta);
    _roleSent = true;
    return _chunk(delta: {'role': 'assistant', ...delta});
  }

  Map<String, dynamic> _chunk({
    required Map<String, dynamic> delta,
    String? finishReason,
  }) {
    return {
      'id': _id,
      'object': 'chat.completion.chunk',
      'created': _created,
      'model': _model,
      'choices': [
        {'index': 0, 'delta': delta, 'finish_reason': finishReason},
      ],
    };
  }
}

class _ToolBlock {
  _ToolBlock({required this.index});

  /// Index of the tool call in the OpenAI `tool_calls` array.
  final int index;

  /// Whether any argument fragment was emitted for this tool call.
  bool hasArguments = false;
}
