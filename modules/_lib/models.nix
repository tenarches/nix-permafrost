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

  # Sampling is client configuration: every model names its own, from its
  # model card, and does not rely on the defaults the endpoint was launched
  # with. The server validates all six keys (an out-of-range value is a 400
  # naming the parameter). Each set below is one card's recommendation.
  #
  # `samplingParams` is the thinking set. `samplingParamsOff` is the card's
  # non-thinking set, sent when pi's thinking level is `off` (pi's
  # `samplingParamsByThinkingLevel`). A card that names one set for all modes
  # gets no `samplingParamsOff`. Keys a card leaves out take the neutral value
  # (top_p 1.0, top_k 0, min_p 0.0, presence_penalty 0.0,
  # repetition_penalty 1.0), so the request still names all six.
  sampling = {
    # Qwen/Qwen3.8-27B and Qwen/Qwen3.8-Flash-Next cards, "Thinking Mode" and
    # "Instruct (or non-thinking) mode". The Qwen/Qwen4-35B-A3B card names the
    # same two sets.
    qwen38 = {
      temperature = 1.0;
      top_p = 0.95;
      top_k = 20;
      min_p = 0.0;
      presence_penalty = 0.0;
      repetition_penalty = 1.0;
    };
    qwen38Off = {
      temperature = 0.7;
      top_p = 0.8;
      top_k = 20;
      min_p = 0.0;
      presence_penalty = 1.5;
      repetition_penalty = 1.0;
    };
    # harness-hub/Qwen3.8-27B-super-adapter card: every evaluation, thinking
    # on and off, sampled at temperature 0.8 and top_p 1.0. It names no
    # other key.
    super = {
      temperature = 0.8;
      top_p = 1.0;
      top_k = 0;
      min_p = 0.0;
      presence_penalty = 0.0;
      repetition_penalty = 1.0;
    };
    # google/gemma-4-31B-it card (and the heretic-ara fine-tune's copy of
    # it): "Use the following standardized sampling configuration across all
    # use cases".
    gemma4 = {
      temperature = 1.0;
      top_p = 0.95;
      top_k = 64;
      min_p = 0.0;
      presence_penalty = 0.0;
      repetition_penalty = 1.0;
    };
  };

  # Every chat model Bifrost serves for agent work, from the llama-swap
  # endpoint on petunia (:7999/v1/models). `id` is the wire name: Bifrost
  # namespaces the backend, so llama-swap's `Qwen3.8` is `radiance/Qwen3.8`
  # here. Adding one reaches both harnesses. Not listed: the image generators
  # (`Qwen-Image-*`) and the Imagine pair ids, which load an image generator
  # on the second GPU beside a one-card LLM.
  #
  # Every entry takes text and image input and calls tools. Video input has no
  # field in either harness's schema. Context windows are the endpoint's
  # `context_length`. Every entry names its `samplingParams` (above), and
  # optionally `samplingParamsOff`. Three more fields are optional:
  #   reasoning  false for a model served with thinking off (default true).
  #   maxTokens  the server's --max-tokens-cap when it is below `maxTokens`
  #              above. The server cuts a larger request to its cap, so this
  #              only tells the harness the real limit.
  #   efforts    the reasoning efforts the model may run at, for a model
  #              trained at one effort only. pi marks every other level
  #              unsupported (thinkingLevelMap null) and clamps a session's
  #              level up to the nearest one listed.
  #   effortMap  pi level -> the reasoning_effort word the model's chat
  #              template takes, for a template with its own words. A level
  #              it leaves out is unsupported, and pi clamps it up.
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
          # nix-radiance window w28 (Gitea #6): StillDeadcode/qwen4-35b-a3b-iq8r-rtn
          # on radiance 2.5.0. It replaces Qwen3.6-35B-A3B, and it
          # is the default (the model llama-swap preloads since 2026-12-05). Its chat template
          # takes none or minimal (thinking off), low, high (the default) and
          # xhigh, and radiance refuses any other word ("off" included), so pi
          # sends none for off and clamps medium up to high.
          id = "radiance/Qwen4-35B-A3B";
          name = "Qwen 4 35B-A3B IQ8R (256k)";
          contextWindow = 262144;
          samplingParams = sampling.qwen38;
          samplingParamsOff = sampling.qwen38Off;
          effortMap = {
            off = "none";
            minimal = "minimal";
            low = "low";
            high = "high";
          };
        }
        {
          # nix-radiance window w32: davetha/Qwen4-35B-A3B-Uncensored-Radiance-IQ8R-DFlash2,
          # an abliteration of Qwen4-35B-A3B (OpenUncensored/Qwen4-35B-A3B-Uncensored)
          # served with the same keys. Its card names the base model's two sets, and
          # its chat template takes the same effort words.
          id = "radiance/Qwen4-35B-A3B-Uncensored";
          name = "Qwen 4 35B-A3B Uncensored IQ8R (256k)";
          contextWindow = 262144;
          samplingParams = sampling.qwen38;
          samplingParamsOff = sampling.qwen38Off;
          effortMap = {
            off = "none";
            minimal = "minimal";
            low = "low";
            high = "high";
          };
        }
        {
          # nix-radiance window w57: Qwen4-35B-A3B with the LoRA
          # harness-hub/Qwen4-35B-A3B-pi-adapted merged in (a local IQ8R build,
          # the stock container with the 40 adapted attention weights). The
          # adapter was trained in pi with thinking on at low / high / xhigh and
          # temperature 1.0, and it keeps the base model's chat template, so it
          # takes the base model's sampling sets and effort map. Its card needs
          # the openai-completions API, which providers.bifrost sets.
          id = "radiance/Qwen4-35B-A3B-Pi";
          name = "Qwen 4 35B-A3B Pi IQ8R (256k)";
          contextWindow = 262144;
          samplingParams = sampling.qwen38;
          samplingParamsOff = sampling.qwen38Off;
          effortMap = {
            off = "none";
            minimal = "minimal";
            low = "low";
            high = "high";
          };
        }
        {
          # nix-radiance window w58: the same pi adapter merged into the
          # abliterated OpenUncensored/Qwen4-35B-A3B-Uncensored (a local IQ8R
          # build). The adapter was trained on the stock model, and nobody
          # evaluated this pair. It takes the base model's sampling sets and
          # effort map, as the Pi entry does.
          id = "radiance/Qwen4-35B-A3B-Uncensored-Pi";
          name = "Qwen 4 35B-A3B Uncensored Pi IQ8R (256k)";
          contextWindow = 262144;
          samplingParams = sampling.qwen38;
          samplingParamsOff = sampling.qwen38Off;
          effortMap = {
            off = "none";
            minimal = "minimal";
            low = "low";
            high = "high";
          };
        }
        {
          id = "radiance/Qwen3.8";
          name = "Qwen 3.8 27B IQ4R-L (256k)";
          contextWindow = 262144;
          samplingParams = sampling.qwen38;
          samplingParamsOff = sampling.qwen38Off;
        }
        {
          id = "radiance/Qwen3.8-Super";
          name = "Qwen 3.8 27B Super, harness adapter, IQ8R (256k)";
          contextWindow = 262144;
          maxTokens = 32768;
          samplingParams = sampling.super;
        }
        {
          id = "radiance/Qwen3.8-Flash-Next";
          name = "Qwen 3.8 Flash Next IQR (200k)";
          contextWindow = 200000;
          samplingParams = sampling.qwen38;
          samplingParamsOff = sampling.qwen38Off;
        }
        {
          id = "radiance/Qwen3.8-Flash-Next-Uncensored";
          # An abliteration of Qwen3.8-Flash-Next; its own card is gated, so
          # this uses the base model's card.
          name = "Qwen 3.8 Flash Next Uncensored IQR (200k)";
          contextWindow = 200000;
          samplingParams = sampling.qwen38;
          samplingParamsOff = sampling.qwen38Off;
        }
        {
          id = "radiance/Gemma4-31B";
          name = "Gemma 4 31B heretic A4 (256k)";
          contextWindow = 262144;
          samplingParams = sampling.gemma4;
        }
        {
          id = "radiance/Gemma4-31B-NoThink";
          name = "Gemma 4 31B heretic A4, thinking off (256k)";
          contextWindow = 262144;
          reasoning = false;
          samplingParams = sampling.gemma4;
        }
      ];

  defaultModel = (builtins.head models).id;

  # Cost is zero because the endpoint is ours; pi still wants the key present
  # or it renders the model as unpriced rather than free.
  piModel =
    model:
    {
      inherit (model)
        id
        name
        contextWindow
        reasoning
        maxTokens
        samplingParams
        ;
      # Every entry takes images (see the list above). Without this key pi
      # assumes text only and does not attach images.
      input = [
        "text"
        "image"
      ];
      cost = {
        input = 0;
        output = 0;
        cacheRead = 0;
        cacheWrite = 0;
      };
    }
    // lib.optionalAttrs (model ? samplingParamsOff) {
      samplingParamsByThinkingLevel.off = model.samplingParamsOff;
    }
    // lib.optionalAttrs (model ? efforts) {
      thinkingLevelMap = lib.genAttrs piLevels (
        level: if builtins.elem level model.efforts then level else null
      );
    }
    // lib.optionalAttrs (model ? effortMap) {
      thinkingLevelMap = lib.genAttrs piLevels (level: model.effortMap.${level} or null);
    };

  # pi's thinking levels below xhigh. pi treats xhigh and max as unsupported
  # unless a model maps them, so `efforts` leaves them out.
  piLevels = [
    "off"
    "minimal"
    "low"
    "medium"
    "high"
  ];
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
