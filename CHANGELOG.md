# Changelog

## 2.5.0 (build 8), 2026-11-11

- AI: migrated to NovaAIKit 1.0.0 (AI on/off, built-in offline assistant, backend picker with Auto / Ollama / MLX /
  TinyLLM / TinyChat / OpenWebUI / Nova Gateway / OpenRouter / OpenAI, model picker, editable URLs, Keychain-only
  keys under `com.jkoch.aistudio.*` sent only over https, status indicator, Auto failover with timeouts and retries,
  reply validation).
- Chat: when AI is off or every backend is down, the built-in assistant answers; the prompt templates still produce
  a usable result. Each reply is labelled with its source ("AI · backend (model)" or "Built-in").
- Settings: new **AI** tab (NovaAISettingsView) and **Chat** tab (temperature, max tokens, system prompt) replace
  the LLM tab.
- Removed: LLMBackendManager, OpenRouterProvider, ModelRegistry/LoadBalancer, KeychainStore, LLMBackendType,
  LLMBackendStatusMenu, LLMSettingsView and the subprocess `mlx_lm.generate` path (MLX now goes through
  mlx_lm.server). The balancer-pool toggles are gone; use Auto.
- Migration (first launch, once): the old chat settings in `AppSettingsJSON` (backend, Ollama/TinyLLM/TinyChat/
  OpenWebUI/OpenRouter/Nova Gateway URLs, Ollama and OpenRouter models) move into NovaAIKit. The OpenRouter key
  already lived at `com.jkoch.aistudio.openrouter` / `apiKey`, NovaAIKit's own location, so it is used as-is.
  Any plaintext OpenAI key in UserDefaults moves to the Keychain.
- Fixed all compiler warnings (Swift 6 concurrency in the Python daemon, RetryHandler and widget data managers,
  deprecated `onChange`, missing WidgetBackground color).
- Tests: new AIKitAdoptionTests (security, performance, retry, unit, integration, functional, frame/UI state);
  load-balancer/OpenRouter tests rewritten against NovaAIKit.

## 2.4.0

- Multi-model load balancing (ModelRegistry + LoadBalancer), pool toggles, Nova Gateway backend; OpenRouter
  frontier models with a Keychain key and health-checked failover.

## 2.3.2 and earlier

See the version table in the README.
