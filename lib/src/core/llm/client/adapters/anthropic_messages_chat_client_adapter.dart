import 'dart:async';
import 'dart:convert';

import 'package:dart_openai_sdk/dart_openai_sdk.dart';
import 'package:http/http.dart' as http;

import '../../model.dart';
import '../anthropic/anthropic_messages_converter.dart';
import '../chat_completions_client.dart';

/// [ChatCompletionsClient] that talks to an Anthropic Messages endpoint
/// (`POST {baseUrl}/v1/messages`).
///
/// The agent core works with OpenAI Chat Completions models, so requests and
/// responses are converted at this boundary by [AnthropicMessagesConverter]
/// and [AnthropicStreamConverter].
class AnthropicMessagesChatClientAdapter implements ChatCompletionsClient {
  /// Value of `LLMConfig.adapter` that selects this client.
  static const String adapterName = 'anthropic';

  /// Used when the caller does not provide `maxTokens`; the Messages protocol
  /// requires `max_tokens`.
  static const int defaultMaxTokens = 4096;

  static const String _defaultBaseUrl = 'https://api.anthropic.com';

  final LLMConfig llmConfig;
  final Duration? _requestsTimeout;
  final http.Client Function() _clientFactory;
  final Set<http.Client> _activeClients = {};

  AnthropicMessagesChatClientAdapter(
    this.llmConfig, {
    Duration? requestsTimeout,
    http.Client Function()? clientFactory,
  })  : _requestsTimeout = requestsTimeout,
        _clientFactory = clientFactory ?? http.Client.new;

  /// Whether [adapter] (from `LLMConfig.adapter`) selects the Messages client.
  static bool handles(String? adapter) {
    return adapter?.trim().toLowerCase() == adapterName;
  }

  /// Resolves the Messages endpoint from a configured base URL.
  ///
  /// - ends with `/messages` -> used as is
  /// - ends with a version segment (`/v1`) -> `/messages` is appended
  /// - otherwise -> `/v1/messages` is appended
  static Uri resolveEndpoint(String? baseUrl) {
    final trimmed = baseUrl?.trim() ?? '';
    final uri = Uri.parse(trimmed.isEmpty ? _defaultBaseUrl : trimmed);
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segments.isNotEmpty && segments.last == 'messages') {
      // Already a full endpoint.
    } else if (segments.isNotEmpty &&
        RegExp(r'^v\d+$').hasMatch(segments.last)) {
      segments.add('messages');
    } else {
      segments.addAll(const ['v1', 'messages']);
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
          maxTokens: maxTokens,
          stream: false,
        ),
        stream: false,
      );
      final rawBody = await _readBody(response);
      final decoded = _decodeBody(rawBody, response.statusCode);
      if (decoded == null || decoded['content'] is! List) {
        throw RequestFailedException(
          'Unexpected Anthropic Messages response: $rawBody',
          502,
        );
      }
      return OpenAIChatCompletionModel.fromMap(
        AnthropicMessagesConverter.toChatCompletion(decoded),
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
          maxTokens: maxTokens,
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
          AnthropicMessagesConverter.throwIfError(
            decoded,
            statusCode: response.statusCode,
          );
        }
        throw RequestFailedException(
          'Unexpected Anthropic Messages response: $rawBody',
          _isSuccess(response.statusCode) ? 502 : response.statusCode,
        );
      }

      final converter = AnthropicStreamConverter();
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
    required int? maxTokens,
    required bool stream,
  }) {
    return AnthropicMessagesConverter.buildRequest(
      model: model,
      messages: messages.map((m) => m.toMap()).toList(),
      tools: tools?.map((t) => t.toMap()).toList(),
      maxTokens: maxTokens ?? defaultMaxTokens,
      // Sampling parameters (`temperature` / `top_p`) are deliberately not
      // forwarded. The agent config always carries OpenAI-style defaults
      // (temperature 0.0, top_p 1.0), and current Claude models reject
      // non-default sampling values; behind the AgentOS platform this shows up
      // as an intermittent opaque `502 Upstream request failed`.
      stream: stream,
    );
  }

  Map<String, String> _headers({required bool stream}) {
    final headers = <String, String>{
      'content-type': 'application/json',
      'accept': stream ? 'text/event-stream' : 'application/json',
      'anthropic-version': AnthropicMessagesConverter.anthropicVersion,
    };
    final apiKey = llmConfig.apiKey?.trim();
    if (apiKey != null && apiKey.isNotEmpty) {
      // Official Anthropic endpoints read `x-api-key`; gateways and relays
      // read `Authorization: Bearer`. Sending both works for either.
      headers['x-api-key'] = apiKey;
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
  static Map<String, dynamic>? _decodeBody(String rawBody, int statusCode) {
    Map<String, dynamic>? decoded;
    try {
      final value = jsonDecode(rawBody);
      if (value is Map) {
        decoded = value.map((key, v) => MapEntry('$key', v));
      }
    } catch (_) {
      decoded = null;
    }

    if (decoded != null) {
      AnthropicMessagesConverter.throwIfError(decoded, statusCode: statusCode);
    }
    if (!_isSuccess(statusCode)) {
      throw RequestFailedException('HTTP $statusCode: $rawBody', statusCode);
    }
    return decoded;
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
