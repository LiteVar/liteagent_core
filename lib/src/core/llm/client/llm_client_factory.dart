import '../model.dart';
import 'adapters/anthropic_messages_chat_client_adapter.dart';
import 'adapters/dart_openai_chat_client_adapter.dart';
import 'adapters/lite_oneapi_chat_client_adapter.dart';
import 'adapters/openai_responses_chat_client_adapter.dart';
import 'chat_completions_client.dart';
import 'llm_provider_type.dart';

class LLMClientFactory {
  static ChatCompletionsClient create(LLMConfig llmConfig, {Duration? requestsTimeout}) {
    switch (LLMProviderType.normalize(llmConfig.provider)) {
      case LLMProviderType.openai:
        // Models such as GPT-6.1 Sol only accept function tools on the Responses API.
        if (OpenAIResponsesChatClientAdapter.handles(llmConfig)) {
          return OpenAIResponsesChatClientAdapter(llmConfig, requestsTimeout: requestsTimeout);
        }
        return DartOpenAIChatClientAdapter(llmConfig, requestsTimeout: requestsTimeout);
      case LLMProviderType.liteOneApi:
        // Anthropic models must use the Messages protocol instead of Chat Completions.
        if (AnthropicMessagesChatClientAdapter.handles(llmConfig.adapter)) {
          return AnthropicMessagesChatClientAdapter(llmConfig, requestsTimeout: requestsTimeout);
        }
        // Models such as GPT-6.1 Sol only accept function tools on the Responses API.
        if (OpenAIResponsesChatClientAdapter.handles(llmConfig)) {
          return OpenAIResponsesChatClientAdapter(llmConfig, requestsTimeout: requestsTimeout);
        }
        return LiteOneApiChatClientAdapter(llmConfig);
      default:
        throw UnsupportedError('Unsupported llm provider: ${llmConfig.provider}');
    }
  }
}
