import 'package:liteagent_core/src/core/llm/client/adapters/anthropic_messages_chat_client_adapter.dart';
import 'package:liteagent_core/src/core/llm/client/adapters/dart_openai_chat_client_adapter.dart';
import 'package:liteagent_core/src/core/llm/client/adapters/lite_oneapi_chat_client_adapter.dart';
import 'package:liteagent_core/src/core/llm/client/adapters/openai_responses_chat_client_adapter.dart';
import 'package:liteagent_core/src/core/llm/client/llm_client_factory.dart';
import 'package:liteagent_core/src/core/llm/client/llm_provider_type.dart';
import 'package:liteagent_core/src/core/llm/model.dart';
import 'package:test/test.dart';

void main() {
  group('LLMClientFactory', () {
    test('defaults to openai when provider is omitted', () {
      final client = LLMClientFactory.create(
        LLMConfig(model: 'gpt-4o-mini', baseUrl: 'https://api.openai.com/v1', apiKey: 'sk-test'),
      );

      expect(client, isA<DartOpenAIChatClientAdapter>());
    });

    test('routes to lite_oneapi and defaults adapter to openai', () {
      final config = LLMConfig(
        provider: LLMProviderType.liteOneApi,
        model: 'qwen-plus',
        baseUrl: 'https://gateway.example.com/v1',
        apiKey: 'sk-test',
      );

      final client = LLMClientFactory.create(config);

      expect(client, isA<LiteOneApiChatClientAdapter>());
      expect(config.adapter, isNull);
    });

    test('routes lite_oneapi with anthropic adapter to the Messages client', () {
      final config = LLMConfig(
        provider: LLMProviderType.liteOneApi,
        adapter: ' Anthropic ',
        model: 'claude-haiku-5-5',
        baseUrl: 'https://gateway.example.com',
        apiKey: 'sk-test',
      );

      final client = LLMClientFactory.create(config);

      expect(client, isA<AnthropicMessagesChatClientAdapter>());
    });

    test('keeps other lite_oneapi adapters on the Chat Completions client', () {
      final config = LLMConfig(
        provider: LLMProviderType.liteOneApi,
        adapter: 'openai',
        model: 'gpt-4o-mini',
        baseUrl: 'https://gateway.example.com/v1',
        apiKey: 'sk-test',
      );

      expect(LLMClientFactory.create(config), isA<LiteOneApiChatClientAdapter>());
    });

    test('routes GPT-6.1 Sol on lite_oneapi to the Responses client', () {
      // Function tools on Chat Completions fail for this model with
      // "Function tools with reasoning_effort are not supported".
      for (final adapter in <String?>[null, 'openai']) {
        final config = LLMConfig(
          provider: LLMProviderType.liteOneApi,
          adapter: adapter,
          model: 'gpt-6.1-sol',
          baseUrl: 'https://agentos-gray.agent-os.net/agentos-server/v1',
          apiKey: 'aos_mk_test',
        );

        expect(
          LLMClientFactory.create(config),
          isA<OpenAIResponsesChatClientAdapter>(),
          reason: 'adapter: $adapter',
        );
      }
    });

    test('routes GPT-6.1 Sol on the openai provider to the Responses client', () {
      final config = LLMConfig(
        provider: LLMProviderType.openai,
        model: 'gpt-6.1-sol',
        baseUrl: 'https://api.openai.com/v1',
        apiKey: 'sk-test',
      );

      expect(LLMClientFactory.create(config), isA<OpenAIResponsesChatClientAdapter>());
    });

    test('keeps models that can use Chat Completions on their client', () {
      expect(
        LLMClientFactory.create(
          LLMConfig(
            provider: LLMProviderType.liteOneApi,
            model: 'gpt-6-luna',
            baseUrl: 'https://gateway.example.com/v1',
            apiKey: 'sk-test',
          ),
        ),
        isA<LiteOneApiChatClientAdapter>(),
      );
      expect(
        LLMClientFactory.create(
          LLMConfig(
            provider: LLMProviderType.openai,
            model: 'gpt-4o',
            baseUrl: 'https://api.openai.com/v1',
            apiKey: 'sk-test',
          ),
        ),
        isA<DartOpenAIChatClientAdapter>(),
      );
    });

    test('does not override an explicit non-openai adapter', () {
      expect(
        LLMClientFactory.create(
          LLMConfig(
            provider: LLMProviderType.liteOneApi,
            adapter: 'anthropic',
            model: 'gpt-6.1-sol',
            baseUrl: 'https://gateway.example.com',
            apiKey: 'sk-test',
          ),
        ),
        isA<AnthropicMessagesChatClientAdapter>(),
      );
      expect(
        LLMClientFactory.create(
          LLMConfig(
            provider: LLMProviderType.liteOneApi,
            adapter: 'gemini',
            model: 'gpt-6.1-sol',
            baseUrl: 'https://gateway.example.com',
            apiKey: 'sk-test',
          ),
        ),
        isA<LiteOneApiChatClientAdapter>(),
      );
    });
  });
}
