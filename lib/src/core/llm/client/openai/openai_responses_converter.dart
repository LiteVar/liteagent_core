import 'dart:convert';

import 'package:dart_openai_sdk/dart_openai_sdk.dart'
    show RequestFailedException;

/// Converts between the OpenAI Chat Completions wire format (the internal
/// representation of the agent core) and the OpenAI Responses protocol.
///
/// Some OpenAI models cannot call functions through Chat Completions: GPT-6.1
/// Sol, GPT-6 Astra and their siblings always reason, and Chat Completions
/// rejects function tools together with a reasoning effort other than `none`
/// ("Function tools with reasoning_effort are not supported ... use
/// /v1/responses"). For these models the agent core talks Responses and this
/// converter translates at the boundary.
///
/// All methods operate on plain JSON maps so that the conversion stays
/// independent from any HTTP client and can be tested in isolation.
class OpenAIResponsesConverter {
  const OpenAIResponsesConverter._();

  /// Smallest `max_output_tokens` that is requested.
  ///
  /// On Responses the output cap also covers the hidden reasoning tokens, and
  /// a response that reaches the cap is `incomplete`, possibly before any
  /// visible text. The agent config carries a Chat Completions style default
  /// (`maxTokens: 4096`) that is far too small for a model that always
  /// reasons, so a request is never capped below the 25,000 tokens OpenAI
  /// recommends reserving for reasoning and output.
  static const int minOutputTokens = 25000;

  /// Models whose function calling requires the Responses API: GPT-6 Astra
  /// (any 6.x release) and GPT-6.x Sol / Terra from 6.1 on.
  ///
  /// `gpt-6-sol` and `gpt-6-luna` are deliberately excluded: they accept
  /// function tools on Chat Completions when `reasoning_effort` is `none`.
  static final RegExp _responsesOnlyModel = RegExp(
    r'^(?:gpt-6(?:\.\d+)?-astra|gpt-6\.[1-9]\d*-(?:sol|terra))(?:-|$)',
  );

  /// Models of [_responsesOnlyModel] that accept `reasoning.effort: none`
  /// (GPT-6 Astra and GPT-6.x Sol reject it).
  static final RegExp _noneEffortModel = RegExp(
    r'^gpt-6\.[1-9]\d*-terra(?:-|$)',
  );

  /// Whether [model] must use the Responses API for function calling.
  ///
  /// Matching ignores case and a leading `vendor/` prefix (`openai/gpt-...`).
  static bool requiresResponsesApi(String? model) {
    return _responsesOnlyModel.hasMatch(_normalizeModel(model));
  }

  /// Builds a Responses request body from OpenAI-style messages.
  ///
  /// [messages] and [tools] use the Chat Completions JSON shape
  /// (`role` / `content` / `tool_calls` / `tool_call_id`, and
  /// `{type: function, function: {...}}`).
  static Map<String, dynamic> buildRequest({
    required String model,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    Object? responseFormat,
    int? maxTokens,
    bool? enableThinking,
    required bool stream,
  }) {
    final instructions = <String>[];
    final input = <Map<String, dynamic>>[];

    for (final message in messages) {
      switch (message['role']) {
        case 'system':
        case 'developer':
          final text = _textOf(message['content']);
          if (text.isNotEmpty) instructions.add(text);
          break;
        case 'assistant':
          input.addAll(_assistantItems(message));
          break;
        case 'tool':
        case 'function':
          input.add(_toolOutputItem(message));
          break;
        default:
          final content = _userContent(message['content']);
          if (content.isNotEmpty) {
            input.add({'role': 'user', 'content': content});
          }
      }
    }

    final convertedTools = _convertTools(tools);
    final textFormat = _textFormat(responseFormat);
    // A thinking-off request can only be honoured by models that accept
    // `none`; for the others it is a best-effort hint and is dropped, exactly
    // like `lite_oneapi` does on Chat Completions.
    final disableReasoning =
        enableThinking == false &&
        _noneEffortModel.hasMatch(_normalizeModel(model));
    final requestedTokens = maxTokens ?? 0;

    // Sampling parameters (`temperature`, `top_p`) are deliberately not
    // forwarded: they are rejected whenever the reasoning effort is not
    // `none`, and the agent config always carries OpenAI-style defaults
    // (temperature 0.0, top_p 1.0). `seed` and `stream_options` have no
    // Responses counterpart.
    return <String, dynamic>{
      'model': model,
      if (instructions.isNotEmpty) 'instructions': instructions.join('\n\n'),
      'input': input,
      if (convertedTools.isNotEmpty) 'tools': convertedTools,
      if (textFormat != null) 'text': {'format': textFormat},
      if (disableReasoning) 'reasoning': {'effort': 'none'},
      'max_output_tokens': requestedTokens < minOutputTokens
          ? minOutputTokens
          : requestedTokens,
      // Chat Completions does not persist requests by default; keep parity.
      'store': false,
      'stream': stream,
    };
  }

  /// Converts a non-streaming Responses object into an OpenAI
  /// `chat.completion` map.
  static Map<String, dynamic> toChatCompletion(
    Map<String, dynamic> body, {
    int? created,
  }) {
    final text = StringBuffer();
    final reasoning = StringBuffer();
    final toolCalls = <Map<String, dynamic>>[];

    final output = body['output'];
    if (output is List) {
      for (final item in output) {
        if (item is! Map) continue;
        switch (item['type']) {
          case 'message':
            text.write(_messageText(item));
            break;
          case 'function_call':
            toolCalls.add(_toolCallOf(item, toolCalls.length));
            break;
          case 'reasoning':
            final summary = _reasoningSummary(item);
            if (summary.isNotEmpty) {
              if (reasoning.isNotEmpty) reasoning.write('\n\n');
              reasoning.write(summary);
            }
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
      'created': created ?? _intOf(body['created_at'], _nowSeconds()),
      'model': '${body['model'] ?? ''}',
      'choices': [
        {
          'index': 0,
          'message': message,
          'finish_reason': finishReasonOf(body, toolCalls.isNotEmpty),
        },
      ],
      'usage': usageOf(body['usage']),
    };
  }

  /// Maps a Responses object onto an OpenAI `finish_reason`.
  ///
  /// An `incomplete` response stopped because it reached the output cap or the
  /// context window (`length`) or was filtered (`content_filter`); otherwise
  /// the response ended on its own, with `tool_calls` when it called a
  /// function.
  static String finishReasonOf(
    Map<String, dynamic> response,
    bool hasToolCalls,
  ) {
    if (response['status'] == 'incomplete') {
      final details = response['incomplete_details'];
      final reason = details is Map ? details['reason'] : null;
      return reason == 'content_filter' ? 'content_filter' : 'length';
    }
    return hasToolCalls ? 'tool_calls' : 'stop';
  }

  /// Maps Responses `usage` onto OpenAI `usage`.
  static Map<String, dynamic> usageOf(Object? usage) {
    if (usage is! Map) {
      return {'prompt_tokens': 0, 'completion_tokens': 0, 'total_tokens': 0};
    }
    final prompt = _intOf(usage['input_tokens']);
    final completion = _intOf(usage['output_tokens']);
    return {
      'prompt_tokens': prompt,
      'completion_tokens': completion,
      'total_tokens': _intOf(usage['total_tokens'], prompt + completion),
    };
  }

  /// Throws a [RequestFailedException] when [body] is an error payload.
  ///
  /// Recognised shapes:
  /// - OpenAI: `{"error":{"type":"...","code":"...","message":"..."}}`
  /// - a failed Responses object: `{"status":"failed","error":{...}}`
  /// - a stream error event: `{"type":"error","code":"...","message":"..."}`
  /// - platform business errors (returned with HTTP 200):
  ///   `{"code":400,"msg":"..."}`
  static void throwIfError(
    Map<String, dynamic> body, {
    required int statusCode,
  }) {
    final error = body['error'];
    if (error is Map) {
      throw RequestFailedException(
        '${error['message'] ?? error['msg'] ?? jsonEncode(error)}',
        _statusOf(statusCode, error['type'], error['code']),
      );
    }
    if (body['type'] == 'error') {
      throw RequestFailedException(
        '${body['message'] ?? jsonEncode(body)}',
        _statusOf(statusCode, null, body['code']),
      );
    }
    if (body['status'] == 'failed') {
      throw RequestFailedException(
        'OpenAI Responses request failed',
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

  /// Makes a call id valid for the Responses protocol (at most 64 characters
  /// of `[a-zA-Z0-9_-]`). The same function is used for `function_call` and
  /// `function_call_output` items so that both sides keep matching.
  static String sanitizeCallId(Object? id) {
    final value = '${id ?? ''}'.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    if (value.isEmpty) return 'call';
    return value.length > 64 ? value.substring(0, 64) : value;
  }

  // ---------------------------------------------------------------------
  // Request helpers
  // ---------------------------------------------------------------------

  static String _normalizeModel(String? model) {
    final value = (model ?? '').trim().toLowerCase();
    final slash = value.lastIndexOf('/');
    return slash < 0 ? value : value.substring(slash + 1);
  }

  /// An assistant message becomes an `output_text` message plus one
  /// `function_call` item per tool call.
  ///
  /// The items carry no `id`: ids (`fc_...`) tie a function call to the
  /// reasoning item of the response that produced it, and the agent core does
  /// not keep those items, so replaying an id would make the API demand the
  /// missing reasoning item.
  static List<Map<String, dynamic>> _assistantItems(
    Map<String, dynamic> message,
  ) {
    final items = <Map<String, dynamic>>[];
    final text = _textOf(message['content']);
    if (text.isNotEmpty) {
      items.add({
        'role': 'assistant',
        'content': [
          {'type': 'output_text', 'text': text},
        ],
      });
    }
    final toolCalls = message['tool_calls'];
    if (toolCalls is List) {
      for (final call in toolCalls) {
        if (call is! Map) continue;
        final function = call['function'];
        if (function is! Map) continue;
        items.add({
          'type': 'function_call',
          'call_id': sanitizeCallId(call['id']),
          'name': '${function['name'] ?? ''}',
          'arguments': _argumentsString(function['arguments']),
        });
      }
    }
    return items;
  }

  static Map<String, dynamic> _toolOutputItem(Map<String, dynamic> message) {
    return {
      'type': 'function_call_output',
      'call_id': sanitizeCallId(message['tool_call_id']),
      'output': _textOf(message['content']),
    };
  }

  /// Converts OpenAI user message `content` (string or list of parts) into
  /// Responses `input_text` / `input_image` parts. Empty text is dropped.
  static List<Map<String, dynamic>> _userContent(Object? content) {
    final parts = <Map<String, dynamic>>[];
    if (content is String) {
      if (content.isNotEmpty)
        parts.add({'type': 'input_text', 'text': content});
      return parts;
    }
    if (content is! List) return parts;

    for (final part in content) {
      if (part is String) {
        if (part.isNotEmpty) parts.add({'type': 'input_text', 'text': part});
        continue;
      }
      if (part is! Map) continue;
      switch (part['type']) {
        case 'text':
          final text = part['text'];
          if (text is String && text.isNotEmpty) {
            parts.add({'type': 'input_text', 'text': text});
          }
          break;
        case 'image_url':
          final imageUrl = part['image_url'];
          final url = imageUrl is Map ? imageUrl['url'] : imageUrl;
          if (url is! String || url.isEmpty) break;
          final detail = imageUrl is Map ? imageUrl['detail'] : null;
          parts.add({
            'type': 'input_image',
            'image_url': url,
            if (detail is String && detail.isNotEmpty) 'detail': detail,
          });
          break;
      }
    }
    return parts;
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

  /// Flattens Chat Completions function tools into Responses function tools.
  ///
  /// `strict` is written explicitly: Responses otherwise tries to normalize a
  /// schema into strict mode (all properties required), which would change
  /// how optional parameters behave compared to Chat Completions.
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
        'type': 'function',
        'name': name,
        if (description is String && description.isNotEmpty)
          'description': description,
        'parameters': schema,
        'strict': false,
      });
    }
    return result;
  }

  /// Maps a Chat Completions `response_format` onto Responses `text.format`.
  /// Plain text is the default and needs no field.
  static Map<String, dynamic>? _textFormat(Object? responseFormat) {
    if (responseFormat is! Map) return null;
    switch (responseFormat['type']) {
      case 'json_object':
        return {'type': 'json_object'};
      case 'json_schema':
        final spec = responseFormat['json_schema'];
        if (spec is! Map) return null;
        final description = spec['description'];
        return {
          'type': 'json_schema',
          'name': '${spec['name'] ?? 'response'}',
          'schema': _asJsonMap(spec['schema']),
          if (description is String && description.isNotEmpty)
            'description': description,
          if (spec['strict'] is bool) 'strict': spec['strict'],
        };
      default:
        return null;
    }
  }

  static String _argumentsString(Object? raw) {
    if (raw is Map) return jsonEncode(raw);
    if (raw is String && raw.trim().isNotEmpty) return raw;
    return '{}';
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

  /// Visible text of a Responses `message` output item (answer and refusal).
  static String _messageText(Map item) {
    final buffer = StringBuffer();
    final content = item['content'];
    if (content is List) {
      for (final part in content) {
        if (part is! Map) continue;
        final value = part['type'] == 'refusal'
            ? part['refusal']
            : part['text'];
        if (value is String) buffer.write(value);
      }
    }
    return buffer.toString();
  }

  /// Readable reasoning summary of a Responses `reasoning` output item.
  static String _reasoningSummary(Map item) {
    final summary = item['summary'];
    if (summary is! List) return '';
    return summary
        .whereType<Map>()
        .map((part) => part['text'])
        .whereType<String>()
        .where((text) => text.isNotEmpty)
        .join('\n\n');
  }

  static Map<String, dynamic> _toolCallOf(Map item, int index) {
    return {
      'id': '${item['call_id'] ?? item['id'] ?? 'call_$index'}',
      'type': 'function',
      'function': {
        'name': '${item['name'] ?? ''}',
        'arguments': _argumentsString(item['arguments']),
      },
    };
  }

  /// HTTP status for an error: the real status when the call failed at the
  /// HTTP level, otherwise derived from the OpenAI error `type` / `code`.
  static int _statusOf(int statusCode, Object? type, Object? code) {
    if (statusCode >= 400) return statusCode;
    for (final value in [code, type]) {
      switch (value) {
        case 'invalid_request_error':
        case 'invalid_prompt':
        case 'invalid_value':
        case 'unsupported_value':
          return 400;
        case 'authentication_error':
        case 'invalid_api_key':
          return 401;
        case 'permission_error':
        case 'permission_denied':
          return 403;
        case 'not_found_error':
        case 'model_not_found':
          return 404;
        case 'rate_limit_error':
        case 'rate_limit_exceeded':
        case 'insufficient_quota':
          return 429;
      }
    }
    return 500;
  }

  static int _intOf(Object? value, [int fallback = 0]) =>
      value is num ? value.toInt() : fallback;

  static int _nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;
}

/// Converts the OpenAI Responses SSE event sequence into OpenAI
/// `chat.completion.chunk` maps.
///
/// One instance handles exactly one response stream.
class OpenAIResponsesStreamConverter {
  OpenAIResponsesStreamConverter({int? created})
    : _created = created ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;

  final int _created;

  String _id = '';
  String _model = '';

  bool _started = false;
  bool _roleSent = false;
  bool _usageSent = false;
  bool _textStreamed = false;
  bool _toolCallStreamed = false;
  int _nextToolIndex = 0;

  /// Open `function_call` items keyed by Responses output index.
  final Map<int, _ToolItem> _toolsByOutputIndex = {};

  /// The same items keyed by item id, for events that omit the output index.
  final Map<String, _ToolItem> _toolsByItemId = {};

  /// Converts one SSE event. [event] is the SSE `event:` name (used when the
  /// payload has no `type`), [data] the decoded JSON payload.
  List<Map<String, dynamic>> convert(String event, Map<String, dynamic> data) {
    final type = data['type'] is String ? data['type'] as String : event;
    switch (type) {
      case 'response.created':
      case 'response.in_progress':
        _onResponse(data['response']);
        return const [];
      case 'response.output_item.added':
        return _onOutputItemAdded(data);
      case 'response.output_text.delta':
      case 'response.refusal.delta':
        return _onTextDelta(data['delta']);
      case 'response.reasoning_summary_text.delta':
      case 'response.reasoning_text.delta':
        return _onReasoningDelta(data['delta']);
      case 'response.function_call_arguments.delta':
        return _onArgumentsDelta(data);
      case 'response.function_call_arguments.done':
        return _onArgumentsDone(data);
      case 'response.output_item.done':
        return _onOutputItemDone(data);
      case 'response.completed':
      case 'response.incomplete':
        return _onTerminal(data['response']);
      case 'response.failed':
        _onFailed(data['response']);
        throw RequestFailedException(
          'OpenAI Responses stream failed: $data',
          500,
        );
      case 'error':
        OpenAIResponsesConverter.throwIfError(data, statusCode: 0);
        throw RequestFailedException(
          'OpenAI Responses stream error: $data',
          500,
        );
      default:
        // Content part, text done and unknown events carry nothing the agent
        // core needs.
        return const [];
    }
  }

  /// Ends the stream.
  ///
  /// Every successful Responses stream ends with `response.completed` or
  /// `response.incomplete`, so reaching this point without having seen one
  /// means the stream was empty or cut off.
  List<Map<String, dynamic>> finish() {
    if (_usageSent) return const [];
    if (!_started) {
      throw RequestFailedException('Empty OpenAI Responses stream', 502);
    }
    throw RequestFailedException(
      'OpenAI Responses stream ended before response.completed',
      502,
    );
  }

  void _onResponse(Object? response) {
    _started = true;
    if (response is! Map) return;
    _id = '${response['id'] ?? _id}';
    _model = '${response['model'] ?? _model}';
  }

  List<Map<String, dynamic>> _onOutputItemAdded(Map<String, dynamic> data) {
    _started = true;
    final item = data['item'];
    if (item is! Map || item['type'] != 'function_call') return const [];
    return _startTool(
      item,
      outputIndex: OpenAIResponsesConverter._intOf(data['output_index'], -1),
    ).chunks;
  }

  List<Map<String, dynamic>> _onTextDelta(Object? delta) {
    _started = true;
    if (delta is! String || delta.isEmpty) return const [];
    _textStreamed = true;
    return [
      _contentChunk({'content': delta}),
    ];
  }

  List<Map<String, dynamic>> _onReasoningDelta(Object? delta) {
    _started = true;
    if (delta is! String || delta.isEmpty) return const [];
    return [
      _contentChunk({'reasoning_content': delta}),
    ];
  }

  List<Map<String, dynamic>> _onArgumentsDelta(Map<String, dynamic> data) {
    _started = true;
    final tool = _findTool(data);
    final delta = data['delta'];
    if (tool == null || delta is! String || delta.isEmpty) return const [];
    tool.hasArguments = true;
    return [_argumentsChunk(tool, delta)];
  }

  List<Map<String, dynamic>> _onArgumentsDone(Map<String, dynamic> data) {
    final tool = _findTool(data);
    final arguments = data['arguments'];
    // Relays that skip the deltas still send the complete arguments here.
    if (tool == null ||
        tool.hasArguments ||
        arguments is! String ||
        arguments.isEmpty) {
      return const [];
    }
    tool.hasArguments = true;
    return [_argumentsChunk(tool, arguments)];
  }

  List<Map<String, dynamic>> _onOutputItemDone(Map<String, dynamic> data) {
    final item = data['item'];
    if (item is! Map || item['type'] != 'function_call') return const [];

    final chunks = <Map<String, dynamic>>[];
    var tool = _findTool(data, itemId: item['id']);
    if (tool == null) {
      // The `added` event was skipped: emit the whole call now.
      final started = _startTool(
        item,
        outputIndex: OpenAIResponsesConverter._intOf(data['output_index'], -1),
      );
      chunks.addAll(started.chunks);
      tool = started.tool;
    }
    chunks.addAll(_completeArguments(tool, item['arguments']));
    _forgetTool(tool);
    return chunks;
  }

  List<Map<String, dynamic>> _onTerminal(Object? response) {
    if (_usageSent) return const [];
    _started = true;

    final chunks = <Map<String, dynamic>>[];
    var finishReason = 'stop';
    var usage = OpenAIResponsesConverter.usageOf(null);

    if (response is Map) {
      final body = response.map((key, v) => MapEntry('$key', v));
      _id = '${body['id'] ?? _id}';
      _model = '${body['model'] ?? _model}';
      usage = OpenAIResponsesConverter.usageOf(body['usage']);
      chunks.addAll(_backfill(body));
      finishReason = OpenAIResponsesConverter.finishReasonOf(
        body,
        _toolCallStreamed,
      );
    } else if (_toolCallStreamed) {
      finishReason = 'tool_calls';
    }

    _usageSent = true;
    chunks.add(_chunk(delta: const {}, finishReason: finishReason));
    chunks.add({
      'id': _id,
      'object': 'chat.completion.chunk',
      'created': _created,
      'model': _model,
      'choices': const [],
      'usage': usage,
    });
    return chunks;
  }

  /// Emits answer text and function calls that only appear in the final
  /// response object because the stream carried no matching delta events.
  List<Map<String, dynamic>> _backfill(Map<String, dynamic> response) {
    final output = response['output'];
    if (output is! List) return const [];

    final chunks = <Map<String, dynamic>>[];
    if (!_textStreamed) {
      final text = StringBuffer();
      for (final item in output) {
        if (item is Map && item['type'] == 'message') {
          text.write(OpenAIResponsesConverter._messageText(item));
        }
      }
      if (text.isNotEmpty) {
        _textStreamed = true;
        chunks.add(_contentChunk({'content': text.toString()}));
      }
    }
    if (!_toolCallStreamed) {
      for (final item in output) {
        if (item is! Map || item['type'] != 'function_call') continue;
        final started = _startTool(item, outputIndex: -1);
        chunks
          ..addAll(started.chunks)
          ..addAll(_completeArguments(started.tool, item['arguments']));
        _forgetTool(started.tool);
      }
    }
    return chunks;
  }

  void _onFailed(Object? response) {
    if (response is! Map) return;
    OpenAIResponsesConverter.throwIfError(
      response.map((key, v) => MapEntry('$key', v)),
      statusCode: 0,
    );
  }

  /// Opens a tool call for a `function_call` item and returns it together with
  /// the chunk that announces it.
  ({_ToolItem tool, List<Map<String, dynamic>> chunks}) _startTool(
    Map item, {
    required int outputIndex,
  }) {
    final tool = _ToolItem(index: _nextToolIndex++);
    final itemId = item['id'];
    if (outputIndex >= 0) _toolsByOutputIndex[outputIndex] = tool;
    // Backfilled calls may have neither an index nor an id; keep them findable.
    _toolsByItemId[itemId is String && itemId.isNotEmpty
            ? itemId
            : 'tool_${tool.index}'] =
        tool;
    _toolCallStreamed = true;

    final chunks = <Map<String, dynamic>>[
      _contentChunk({
        'tool_calls': [
          {
            'index': tool.index,
            'id': '${item['call_id'] ?? item['id'] ?? 'call_${tool.index}'}',
            'type': 'function',
            'function': {'name': '${item['name'] ?? ''}', 'arguments': ''},
          },
        ],
      }),
    ];
    // A non-empty `arguments` here means they were sent up front.
    final arguments = item['arguments'];
    if (arguments is String && arguments.isNotEmpty) {
      tool.hasArguments = true;
      chunks.add(_argumentsChunk(tool, arguments));
    }
    return (tool: tool, chunks: chunks);
  }

  /// Emits the arguments of [tool] when none were streamed yet. Tools without
  /// parameters must still carry a JSON object.
  List<Map<String, dynamic>> _completeArguments(
    _ToolItem tool,
    Object? finalArguments,
  ) {
    if (tool.hasArguments) return const [];
    tool.hasArguments = true;
    return [
      _argumentsChunk(
        tool,
        OpenAIResponsesConverter._argumentsString(finalArguments),
      ),
    ];
  }

  _ToolItem? _findTool(Map<String, dynamic> data, {Object? itemId}) {
    final index = OpenAIResponsesConverter._intOf(data['output_index'], -1);
    if (index >= 0 && _toolsByOutputIndex.containsKey(index)) {
      return _toolsByOutputIndex[index];
    }
    final id = data['item_id'] ?? itemId;
    return id is String ? _toolsByItemId[id] : null;
  }

  void _forgetTool(_ToolItem tool) {
    _toolsByOutputIndex.removeWhere((_, value) => identical(value, tool));
    _toolsByItemId.removeWhere((_, value) => identical(value, tool));
  }

  Map<String, dynamic> _argumentsChunk(_ToolItem tool, String arguments) {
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

class _ToolItem {
  _ToolItem({required this.index});

  /// Index of the tool call in the OpenAI `tool_calls` array.
  final int index;

  /// Whether any argument fragment was emitted for this tool call.
  bool hasArguments = false;
}
