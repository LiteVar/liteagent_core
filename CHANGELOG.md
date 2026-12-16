## 3.1.2

- upgrade `dart_openai_sdk` to `^7.1.0` and `lite_oneapi` to `^0.6.0`

## 3.1.1

- upgrade `lite_oneapi` to `^0.4.0`

## 3.1.0

- add an Anthropic Messages client: with `provider: lite_oneapi` and `adapter: anthropic` the agent core now calls `/v1/messages` (and converts requests, responses and SSE streams to the OpenAI model) instead of Chat Completions, which gateways such as AgentOS reject for Claude models with an empty-body HTTP 500 on streaming requests
- the Anthropic Messages client does not forward `temperature` / `top_p` (the agent config always carries OpenAI-style defaults and current Claude models reject non-default sampling values, which the AgentOS platform reports as an intermittent `502 Upstream request failed`)
- recognize gateway business errors (`{"code": 400, "msg": ...}` returned with HTTP 200) and Anthropic error payloads as `RequestFailedException`
- add an OpenAI Responses client: GPT-6.1 Sol / Terra and GPT-6 Astra (reached with `provider: openai`, or `provider: lite_oneapi` with the default `openai` adapter) now call `/v1/responses` (and convert requests, responses and SSE streams to the OpenAI model) instead of Chat Completions, which rejects function tools for these always-reasoning models with `Function tools with reasoning_effort are not supported ... use /v1/responses`
- the Responses client does not forward `temperature` / `top_p` (rejected by reasoning models), writes `strict: false` for function tools, replays tool calls without `fc_` ids, and never requests fewer than 25,000 `max_output_tokens` because the cap also covers hidden reasoning tokens (the agent default of 4,096 would end the response as `incomplete` with no visible text)

When upgrading, check that the gateway at `baseUrl` supports the endpoint selected for each affected configuration. A gateway that only exposes Chat Completions will fail for configurations routed to Messages or Responses. See the [LLM endpoint routing guide](README.md#llm-endpoint-routing).

## 3.0.2

- upgrade lite_oneapi to 0.3.3, which ignores thinking-off controls for OpenAI-compatible models without a reasoning switch

## 3.0.1

- upgrade dart_openai_sdk to 6.2.0

## 3.0.0

- remove built-in Llamadart local inference provider and its provider aliases
- update dependency versions, including MCP and Lite OneAPI

## 2.0.0

- replace sessionId-referenced sub-agents with recursive inline subAgentList
- add runtime Agent tree inspection and transactional tree cleanup
- reject inline sub-agents for AutoMultiAgent

## 1.0.0

- separate MultiAgent from ToolAgent
- add parentTaskId in messages
- change listen from initSession to startSession

## 0.9.0

- remove client taskId
- follow dependencies
- add SubAgent Role

## 0.8.0

- add MCP stdio tools support
- add Client callback tool return support

## 0.7.0

- add serial port driver supported
- add dynamic libs driver supported
- add chunk data supported

## 0.6.1

- add tasks and tools pipeline support

## 0.6.0

- add text and tool reflection
- fixed api check issue

## 0.5.1

- change listen AgentMessage to AgentMessageDto

## 0.5.0 

- add simple agent supported
- add multi agent supported

## 0.4.0

- add multi agent supported

## 0.3.0

- adapt OpenTool support
- add pure text agent support

## 0.2.0

- add multi tasks supported

## 0.1.1

- Format codes

## 0.1.0

- Init.
