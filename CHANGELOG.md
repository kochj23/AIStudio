# Changelog

## 2.6.0 (build 9), 2026-12-01

- **Image → Video (LTX-Video)**: a new mode in the Videos tab animates a start image with Lightricks LTX-Video
  through ComfyUI's built-in LTXV nodes. Sizes are snapped to multiples of 32 and frames to 8·n + 1. A pre-flight
  check names the missing node, checkpoint or text encoder. Measured: 17 frames at 512×320, 12 steps, 88 s from cold.
- **Batch**: prompt × seed × model grids (seed lists, ranges, `random N`); ComfyUI API workflows saved as
  one-click presets with `{{prompt}}`, `{{negative}}` and `{{seed}}` placeholders; a scheduled (overnight) queue start
  that keeps the Mac from idle-sleeping while it runs. The queue holds 500 items, persists pending work and
  restores it paused. Each queued image records its checkpoint in its metadata.
- **Workflow sandboxing**: imported workflows are validated as untrusted input: API format only, at most 2 MB and
  400 nodes, link checks, no code-execution, network or file node types, no path-shaped inputs. They are checked
  against the server's node list before every run.
- **Inpaint / outpaint canvas**: from any gallery image, paint a mask (brush, eraser, undo) and/or extend the
  canvas up to 1024 px per side, then regenerate through ComfyUI core nodes. Unmasked pixels are pasted back
  untouched. Results go to the gallery and can be edited again.
- **Narrated slideshow**: topic → script → one image and one narration per scene, an optional music bed, then MP4.
  The script comes from NovaAIKit; with AI off or unavailable, each sentence becomes a scene and the status says why.
  Narration uses MLX TTS (Kokoro) or the built-in macOS voice as an automatic fallback. Music is MusicGen.
- **Gallery**: Find Similar (Vision feature-print embeddings, cached per file version, not CLIP) and filters on
  seed, model, sampler, size and minimum steps.
- ComfyUI service: generic `execute(workflow:)`, image upload, node and option discovery, and execution errors
  are reported instead of waiting for a timeout.
- Fixes: gallery items now carry the file's date, so Newest and Oldest sorting work (it used the scan time for
  every item). The type picker can select All again. Two stale NovaAIKit backend-count tests are updated (15
  backends). 24 test-target warnings are fixed.
- Tests: ImageToVideo, Batch (grid, sanitizer, queue), Inpaint, Story chain, Gallery search suites, plus opt-in
  end-to-end tests against a real ComfyUI (`TEST_RUNNER_AISTUDIO_COMFY=1`).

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
