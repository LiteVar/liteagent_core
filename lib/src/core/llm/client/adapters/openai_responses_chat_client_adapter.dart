import 'dart:async';
import 'dart:convert';

import 'package:dart_openai_sdk/dart_openai_sdk.dart';
import 'package:http/http.dart' as http;

import '../../model.dart';
import '../chat_completions_client.dart';
import '../llm_provider_type.dart';
import '../openai/openai_responses_converter.dart';

/// [ChatCompletionsClient] that talks to an OpenAI Responses endpoint
/// (`POST {baseUrl}/v1/responses`).
///
/// GPT-6.1 Sol and its siblings reject function tools on Chat Completions
/// ("Function tools with reasoning_effort are not supported ... use
/// /v1/responses"), and they never accept `reasoning_effort: none`, so the
/// only way to give them tools is the Responses protocol. The agent core works
/// with OpenAI Chat Completions models, so requests and responses are
/// converted at this boundary by [OpenAIResponsesConverter] and
/// [OpenAIResponsesStreamConverter].
class OpenAIResponsesChatClientAdapter implements ChatCompletionsClient {
  static const String _defaultBaseUrl = 'https://api.openai.com';

  final LLMConfig llmConfig;
  final Duration? _requestsTimeout;
  final http.Client Function() _clientFactory;
  final Set<http.Client> _activeClients = {};

  OpenAIResponsesChatClientAdapter(
    this.llmConfig, {
    Duration? requestsTimeout,
    http.Client Function()? clientFactory,
  }) : _requestsTimeout = requestsTimeout,
       _clientFactory = clientFactory ?? http.Client.new;

  /// Whether [config] selects the Responses client.
  ///
  /// True for OpenAI models that need Responses for function calling (see
  /// [OpenAIResponsesConverter.requiresResponsesApi]) when they are reached
  /// through the OpenAI protocol: `provider: openai`, or `provider:
  /// lite_oneapi` with the `openai` adapter (the default). Other adapters keep
  /// their own protocol.
  static bool handles(LLMConfig config) {
    if (!OpenAIResponsesConverter.requiresResponsesApi(config.model)) {
      return false;
    }
    switch (LLMProviderType.normalize(config.provider)) {
      case LLMProviderType.openai:
        return true;
      case LLMProviderType.liteOneApi:
        final adapter = config.adapter?.trim().toLowerCase();
        return adapter == null || adapter.isEmpty || adapter == 'openai';
      default:
        return false;
    }
  }

  /// Resolves the Responses endpoint from a configured base URL.
  ///
  /// - ends with `/responses` -> used as is
  /// - ends with a version segment (`/v1`) -> `/responses` is appended
  /// - otherwise -> `/v1/responses` is appended
  static Uri resolveEndpoint(String? baseUrl) {
    final trimmed = baseUrl?.trim() ?? '';
    final uri = Uri.parse(trimmed.isEmpty ? _defaultBaseUrl : trimmed);
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segments.isNotEmpty && segments.last == 'responses') {
      // Already a full endpoint.
    } else if (segments.isNotEmpty &&
        RegExp(r'^v\d+$').hasMatch(segments.last)) {
      segments.add('responses');
    } else {
      segments.addAll(const ['v1', 'responses']);
    }
    return Uri(
      scheme: uri.scheme,
      userInfo: uri.userInfo,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      pathSegments: segments,
    );
  }

  @override
  Future<OpenAIChatCompletionModel> create({
    required String model,
    required List<OpenAIChatCompletionChoiceMessageModel> messages,
    List<OpenAIToolModel>? tools,
    Object? responseFormat,
    double? temperature,
    int? maxTokens,
    double? topP,
    bool? enableThinking,
  }) async {
    final requestClient = _clientFactory();
    _activeClients.add(requestClient);
    try {
      final response = await _send(
        requestClient,
        _buildBody(
          model: model,
          messages: messages,
          tools: tools,
          responseFormat: responseFormat,
          maxTokens: maxTokens,
          enableThinking: enableThinking,
          stream: false,
        ),
        stream: false,
      );
      final rawBody = await _readBody(response);
      final decoded = _decodeBody(rawBody, response.statusCode);
      if (decoded == null || decoded['output'] is! List) {
        throw RequestFailedException(
          'Unexpected OpenAI Responses response: $rawBody',
          502,
        );
      }
      return OpenAIChatCompletionModel.fromMap(
        OpenAIResponsesConverter.toChatCompletion(decoded),
      );
    } finally {
      _activeClients.remove(requestClient);
      requestClient.close();
    }
  }

  @override
  Stream<OpenAIStreamChatCompletionModel> createStream({
    required String model,
    required List<OpenAIChatCompletionChoiceMessageModel> messages,
    List<OpenAIToolModel>? tools,
    Object? responseFormat,
    double? temperature,
    int? maxTokens,
    double? topP,
    bool? enableThinking,
    Map<String, dynamic>? streamOptions,
  }) async* {
    final requestClient = _clientFactory();
    _activeClients.add(requestClient);
    try {
      final response = await _send(
        requestClient,
        _buildBody(
          model: model,
          messages: messages,
          tools: tools,
          responseFormat: responseFormat,
          maxTokens: maxTokens,
          enableThinking: enableThinking,
          stream: true,
        ),
        stream: true,
      );

      final contentType = response.headers['content-type'] ?? '';
      if (!_isSuccess(response.statusCode) ||
          contentType.toLowerCase().contains('json')) {
        // The platform reports business errors as plain JSON, even for
        // streaming requests.
        final rawBody = await _readBody(response);
        final decoded = _decodeBody(rawBody, response.statusCode);
        if (decoded != null) {
          OpenAIResponsesConverter.throwIfError(
            decoded,
            statusCode: response.statusCode,
          );
        }
        throw RequestFailedException(
          'Unexpected OpenAI Responses response: $rawBody',
          _isSuccess(response.statusCode) ? 502 : response.statusCode,
        );
      }

      final converter = OpenAIResponsesStreamConverter();
      await for (final event in _parseSse(response.stream)) {
        for (final chunk in converter.convert(event.name, event.data)) {
          yield OpenAIStreamChatCompletionModel.fromMap(chunk);
        }
      }
      for (final chunk in converter.finish()) {
        yield OpenAIStreamChatCompletionModel.fromMap(chunk);
      }
    } finally {
      _activeClients.remove(requestClient);
      requestClient.close();
    }
  }

  @override
  Future<bool> testConnection() async {
    try {
      await create(
        model: llmConfig.model,
        messages: [
          OpenAIChatCompletionChoiceMessageModel(
            role: OpenAIChatMessageRole.user,
            content: [
              OpenAIChatCompletionChoiceMessageContentItemModel.text('ping'),
            ],
          ),
        ],
        maxTokens: 1,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> cancelActiveRequests() async {
    final clients = _activeClients.toList();
    _activeClients.clear();
    for (final client in clients) {
      client.close();
    }
  }

  Map<String, dynamic> _buildBody({
    required String model,
    required List<OpenAIChatCompletionChoiceMessageModel> messages,
    required List<OpenAIToolModel>? tools,
    required Object? responseFormat,
    required int? maxTokens,
    required bool? enableThinking,
    required bool stream,
  }) {
    return OpenAIResponsesConverter.buildRequest(
      model: model,
      messages: messages.map((m) => m.toMap()).toList(),
      tools: tools?.map((t) => t.toMap()).toList(),
      responseFormat: responseFormat,
      maxTokens: maxTokens ?? llmConfig.maxTokens,
      enableThinking: enableThinking,
      stream: stream,
    );
  }

  Map<String, String> _headers({required bool stream}) {
    final headers = <String, String>{
      'content-type': 'application/json',
      'accept': stream ? 'text/event-stream' : 'application/json',
    };
    final apiKey = llmConfig.apiKey?.trim();
    if (apiKey != null && apiKey.isNotEmpty) {
      headers['authorization'] = 'Bearer $apiKey';
    }
    final custom = llmConfig.headers;
    if (custom != null) {
      for (final entry in custom.entries) {
        headers.removeWhere(
          (key, _) => key.toLowerCase() == entry.key.toLowerCase(),
        );
        headers[entry.key] = entry.value;
      }
    }
    return headers;
  }

  Future<http.StreamedResponse> _send(
    http.Client client,
    Map<String, dynamic> body, {
    required bool stream,
  }) async {
    final request = http.Request('POST', resolveEndpoint(llmConfig.baseUrl))
      ..headers.addAll(_headers(stream: stream))
      ..body = jsonEncode(body);
    final future = client.send(request);
    final timeout = _requestsTimeout;
    return timeout == null ? future : future.timeout(timeout);
  }

  static bool _isSuccess(int statusCode) =>
      statusCode >= 200 && statusCode < 300;

  static Future<String> _readBody(http.StreamedResponse response) {
    return utf8.decoder.bind(response.stream).join();
  }

  /// Decodes [rawBody] as a JSON object and raises the matching
  /// [RequestFailedException] when it is an error payload or the HTTP status
  /// is not successful. Returns `null` when the body is not a JSON object.
  ///
  /// The platform sometimes answers a failed streaming request with an SSE
  /// framed error (`data:{"code":500,"message":"..."}`), so a leading `data:`
  /// is stripped before parsing.
  static Map<String, dynamic>? _decodeBody(String rawBody, int statusCode) {
    final decoded = _tryDecodeJsonObject(rawBody);
    if (decoded != null) {
      OpenAIResponsesConverter.throwIfError(decoded, statusCode: statusCode);
    }
    if (!_isSuccess(statusCode)) {
      throw RequestFailedException('HTTP $statusCode: $rawBody', statusCode);
    }
    return decoded;
  }

  static Map<String, dynamic>? _tryDecodeJsonObject(String rawBody) {
    var text = rawBody.trim();
    if (text.startsWith('data:')) text = text.substring(5).trim();
    try {
      final value = jsonDecode(text);
      if (value is Map) {
        return value.map((key, v) => MapEntry('$key', v));
      }
    } catch (_) {
      // Not JSON.
    }
    return null;
  }

  /// Parses a `text/event-stream` byte stream into JSON events.
  static Stream<_SseEvent> _parseSse(Stream<List<int>> bytes) async* {
    String? eventName;
    final dataLines = <String>[];

    _SseEvent? flush() {
      final name = eventName;
      final lines = List<String>.of(dataLines);
      eventName = null;
      dataLines.clear();
      if (lines.isEmpty) return null;

      final payload = lines.join('\n');
      if (payload.trim() == '[DONE]') return null;
      try {
        final decoded = jsonDecode(payload);
        if (decoded is Map) {
          return _SseEvent(
            name ?? '',
            decoded.map((key, v) => MapEntry('$key', v)),
          );
        }
      } catch (_) {
        // Ignore non-JSON payloads.
      }
      return null;
    }

    await for (final line
        in utf8.decoder.bind(bytes).transform(const LineSplitter())) {
      if (line.isEmpty) {
        final event = flush();
        if (event != null) yield event;
        continue;
      }
      if (line.startsWith(':')) continue;

      final separator = line.indexOf(':');
      final field = separator < 0 ? line : line.substring(0, separator);
      var value = separator < 0 ? '' : line.substring(separator + 1);
      if (value.startsWith(' ')) value = value.substring(1);

      if (field == 'event') {
        eventName = value;
      } else if (field == 'data') {
        dataLines.add(value);
      }
    }
    final trailing = flush();
    if (trailing != null) yield trailing;
  }
}

class _SseEvent {
  _SseEvent(this.name, this.data);

  final String name;
  final Map<String, dynamic> data;
}
