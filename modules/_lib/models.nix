{
  pkgs,
  lib,
  # Bifrost's API root, /v1 included; the option is permafrost.inference.baseUrl.
  baseUrl,
}:

# The self-hosted inference fleet, in one place — reached through Bifrost, the
# LAN gateway that fronts vLLM (and serves the MCP endpoint on the same host).
#
# Two harnesses need this catalogue in two different shapes: pi reads a
# models.json of its own design, dsh reads an `llm-pi-ai` provider profile in
# YAML. Both ultimately drive the same library (@earendil-works/pi-ai) against
# the same endpoint, so describing the models twice invites the two copies to
# drift on a model add. Describe them once here and render per consumer.

let
  # `baseUrl` (an argument, from permafrost.inference.baseUrl) is Bifrost's
  # OpenAI-compatible surface, which forwards to vLLM. Not the bare host: pi's
  # `baseUrl` and dsh's `baseURL` are both the API root, /v1 included.
  # Bifrost passes server-specific request fields (`reasoning_effort`, and any
  # sampler field) through unchanged — the server's own validation errors come
  # back verbatim.

  # Reasoning is on by default at `medium`. The endpoint's own default is
  # xhigh, which burns most of a 128k context on thinking before the model
  # reaches the task; medium is the level these models are actually useful at.
  defaultThinkingLevel = "medium";

  # Token budget per thinking level.
  #
  # pi accepts all five. dsh's pi-ai adapter declares only four — see
  # `thinkingBudgets` in @deepseek-ai/dsh-llm-pi-ai, which is a closed schema of
  # { minimal, low, medium, high }. An xhigh key there fails config load, so
  # `dshThinkingBudgets` drops it. xhigh remains a selectable *level* in dsh
  # (ModelThinkingLevel carries it); it just has no configurable budget.
  thinkingBudgets = {
    minimal = 2048;
    low = 8192;
    medium = 24576;
    high = 65536;
    xhigh = 131072;
  };
  dshThinkingBudgets = lib.filterAttrs (name: _: name != "xhigh") thinkingBudgets;

  # The cap on one response — thinking AND answer together, not the answer
  # alone. It is the only thing bounding reasoning here, because the budgets
  # above never reach the wire: both harnesses send them only when the profile
  # names a `thinkingTokenBudgetField`, and this endpoint refuses that field
  # outright ("thinking_token_budget is not yet supported by the V2 model
  # runner"). So the models get `reasoning_effort` and think until this stops
  # them.
  #
  # Left unset, pi caps at 16384 and dsh at 32768, and neither survives a level
  # above `low`: measured at `high`, thinking alone consumed all 16384 tokens
  # and the answer never started (finish_reason "length", zero content), which
  # is the "Response was truncated before completion." the harness reports.
  #
  # So this has to be one number that serves the highest level in use, and it
  # tracks the `xhigh` row above: 131072, half the 256k window, which is what
  # that level is for. Lower levels do not reserve it — measured at `medium`,
  # a derivation that truncated at 16384 finished at 28468 tokens and stopped
  # on its own. The cap only ever ends a run that would otherwise be cut off
  # mid-thought, and both harnesses clamp it to the context left in a session,
  # so a long history shrinks it rather than overflowing the window.
  maxTokens = 131072;

  # No sampler here. Each model's sampling defaults are set by its radiance
  # profile in nix-radiance (`sampler` in nix/_profiles/*.nix), and a request
  # that names no sampler field gets them. The list now holds non-Qwen models
  # (Gemma: top_k 64; Inkling: temperature 1.0, top_p 1.0, top_k 0; Super:
  # temperature 0.8), so one shared Qwen sampler would be wrong for them, and
  # a copy per model here would drift from the profiles.

  # Every chat model Bifrost serves for agent work, from the llama-swap
  # endpoint on petunia (:7999/v1/models). `id` is the wire name: Bifrost
  # namespaces the backend, so llama-swap's `Qwen3.8` is `radiance/Qwen3.8`
  # here. Adding one reaches both harnesses. Not listed: the image generators
  # (`Qwen-Image-*`) and the Imagine pair ids, which load an image generator
  # on the second GPU beside a one-card LLM.
  #
  # Every entry takes text and image input and calls tools. Video input has no
  # field in either harness's schema. Context windows are the endpoint's
  # `context_length`. Two fields are optional per entry:
  #   reasoning  false for a model served with thinking off (default true).
  #   maxTokens  the server's --max-tokens-cap when it is below `maxTokens`
  #              above. The server cuts a larger request to its cap, so this
  #              only tells the harness the real limit.
  #
  # Each pick other than the first unloads `Qwen3.8` on petunia: llama-swap
  # keeps one tp2 model at a time.
  #
  # This list is the offline fallback for dsh and the source for pi. dsh
  # renders it into its first-boot settings.yaml and then refreshes the model
  # list from Bifrost's /v1/models (see `dsh-models` in harness/dsh.nix), so
  # the live dsh list can differ from this one; pi has no such refresh and
  # reads only this.
  #
  # The first entry is the default model, so reordering changes what runs.
  models =
    map
      (
        model:
        {
          reasoning = true;
          inherit maxTokens;
        }
        // model
      )
      [
        {
          id = "radiance/Qwen3.8";
          name = "Qwen 3.8 27B IQ4R-L (256k)";
          contextWindow = 262144;
        }
        {
          id = "radiance/Qwen3.8-Super";
          name = "Qwen 3.8 27B Super, harness adapter, IQ8R (256k)";
          contextWindow = 262144;
          maxTokens = 32768;
        }
        {
          id = "radiance/Inkling2-Mini";
          name = "Inkling 2 Mini IQ4R (512k)";
          contextWindow = 524288;
          maxTokens = 65536;
        }
        {
          id = "radiance/Qwen3.6-35B-A3B";
          name = "Qwen 3.6 35B-A3B IQ8R (256k)";
          contextWindow = 262144;
        }
        {
          id = "radiance/Qwen3.8-Flash-Next";
          name = "Qwen 3.8 Flash Next IQR (200k)";
          contextWindow = 200000;
        }
        {
          id = "radiance/Qwen3.8-Flash-Next-Uncensored";
          name = "Qwen 3.8 Flash Next Uncensored IQR (200k)";
          contextWindow = 200000;
        }
        {
          id = "radiance/Gemma4-31B";
          name = "Gemma 4 31B heretic A4 (256k)";
          contextWindow = 262144;
        }
        {
          id = "radiance/Gemma4-31B-NoThink";
          name = "Gemma 4 31B heretic A4, thinking off (256k)";
          contextWindow = 262144;
          reasoning = false;
        }
      ];

  defaultModel = (builtins.head models).id;

  # Cost is zero because the endpoint is ours; pi still wants the key present
  # or it renders the model as unpriced rather than free.
  piModel = model: {
    inherit (model)
      id
      name
      contextWindow
      reasoning
      maxTokens
      ;
    cost = {
      input = 0;
      output = 0;
      cacheRead = 0;
      cacheWrite = 0;
    };
  };
in

{
  inherit
    baseUrl
    defaultThinkingLevel
    defaultModel
    thinkingBudgets
    dshThinkingBudgets
    maxTokens
    models
    ;

  # ~/.pi/agent/models.json, as consumed by pi.
  piModelsJson = (pkgs.formats.json { }).generate "pi-models.json" {
    inherit defaultThinkingLevel thinkingBudgets;
    providers.bifrost = {
      name = "bifrost";
      inherit baseUrl;
      apiKey = "not-required";
      api = "openai-completions";
      models = map piModel models;
    };
  };
}
