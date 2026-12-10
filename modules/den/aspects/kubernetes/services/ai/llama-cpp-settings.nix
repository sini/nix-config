# Settings for the cluster llama-cpp aspect. Surfaced onto the cluster as
# `cluster.settings.kubernetes.services.ai.llama-cpp.*`; set per cluster via
# `den.clusters.<name>.settings.kubernetes.services.ai.llama-cpp.<key>`.
#
# Distinct from `services.ai.llama-cpp`, the NixOS aspect that runs llama-server
# on a host against a discrete CUDA GPU. Same engine, different substrate.
{ lib, ... }:
{
  # One llama-server per entry. A llama-server process serves exactly one model,
  # and each node advertises exactly one amd.com/gpu which the device plugin
  # allocates exclusively — so an entry here costs a whole node's GPU, and the
  # number of entries cannot exceed the number of schedulable GPU nodes.
  den.aspects.kubernetes.services.ai.llama-cpp.settings.instances = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }:
        {
          options = {
            model = lib.mkOption {
              type = lib.types.str;
              description = ''
                Model for llama-server's -hf (LLAMA_ARG_HF_REPO), as
                `<user>/<repo>[:quant]`. Always name the quant — llama.cpp's
                documented fallback when it is omitted is "the first file in the
                repo", and these repos also carry BF16 shards and speculative
                draft weights.
              '';
            };

            modelAlias = lib.mkOption {
              type = lib.types.str;
              default = name;
              description = ''
                Name this model answers to over the OpenAI-compatible API
                (LLAMA_ARG_ALIAS). Clients must send exactly this in `model`.
              '';
            };

            contextSize = lib.mkOption {
              type = lib.types.ints.positive;
              default = 131072;
              description = ''
                Prompt context in tokens available to ONE request. KV cache
                grows linearly with this and comes out of the same pool as the
                weights, so it is not free — but sizing it below what callers
                actually send fails as a 500 rather than as truncation.

                This is NOT LLAMA_ARG_CTX_SIZE directly — see parallelSlots.
              '';
            };

            # The defect this option exists to prevent, measured 2026-08-31:
            # llama-server was started with LLAMA_ARG_CTX_SIZE=16384 and no
            # -np, and chose `n_slots = 4, n_ctx_slot = 16384,
            # kv_unified = 'true'` on its own. Under a unified KV cache the
            # 16384 cells are ONE pool shared by all four slots, while each
            # slot is told it has the full 16384 — a 4:1 oversubscription that
            # cannot be seen from the setting that caused it.
            #
            # It does not fail cleanly. The server logs "decode: failed to find
            # free space in the KV cache, retrying with smaller batch size" and
            # walks prefill down 1024 -> 512 -> ... -> 8, silently. During the
            # den-law corpus ingest that fired 305 times in 30 minutes on the
            # serving instance against 0 on the idle one.
            #
            # So contextSize is per-request and the aspect multiplies. The
            # coupling is arithmetic in one place instead of an implicit
            # relationship between one setting and a default chosen elsewhere.
            parallelSlots = lib.mkOption {
              type = lib.types.ints.positive;
              default = 2;
              description = ''
                Concurrent request slots (LLAMA_ARG_N_PARALLEL). Total KV pool
                is contextSize * parallelSlots, so each slot gets a real
                contextSize rather than competing for a shared one.

                That product is the whole budget, and how it is SLICED is free:
                a 262144-token pool costs the same as 1x262144, 2x131072 or
                4x65536. Only the per-request ceiling and the concurrency move.
                It is sliced 2x131072 here because the observed failures were
                context failures, not queueing — hindsight sends whole
                documents, and in verbatim mode the model must reproduce its
                input, so one request costs roughly twice the document.

                Slots are the wrong axis to buy throughput on anyway: measured
                aggregate on a 780M was 23.5 tok/s at 1 concurrent request,
                32.4 at 2 and 40.5 at 4 — 1.72x for 4x the load, while
                per-stream fell 23.5 -> 10.1. Decode is bandwidth-bound and
                this is a fine-grained MoE, so batching amortizes weight reads
                poorly (different sequences activate different experts). Add
                REPLICAS on other nodes instead: each brings its own memory bus
                and scales ~linearly at full per-stream rate.
              '';
            };

            replicas = lib.mkOption {
              type = lib.types.ints.positive;
              default = 1;
              description = ''
                llama-server pods for this instance, load-balanced by the
                ClusterIP service. Each replica takes a whole node's
                amd.com/gpu exclusively, so this is capped by the number of
                schedulable GPU nodes MINUS whatever other instances hold —
                and a replica over that cap sits Pending forever rather than
                failing at eval.

                Each replica gets its own weights volume (the StatefulSet's
                volumeClaimTemplate), so N replicas cost N copies of the model
                on disk.
              '';
            };

            gpuLayers = lib.mkOption {
              type = lib.types.ints.unsigned;
              default = 99;
              description = ''
                Layers to offload to the GPU (LLAMA_ARG_N_GPU_LAYERS). 99 means
                "all"; lower it if the Vulkan device heap cannot hold the model,
                0 for CPU-only. Layers left on the CPU still read from the same
                memory bus, so this costs throughput rather than failing.
              '';
            };

            memoryLimit = lib.mkOption {
              type = lib.types.str;
              default = "24Gi";
              description = ''
                Container memory ceiling. The iGPU has no memory of its own —
                weights live in GTT, which is this container's RAM — so this must
                cover the model file plus its KV cache plus compute buffers.

                The KV term is contextSize * parallelSlots, not contextSize.
              '';
            };
          };
        }
      )
    );

    # ONE model, replicated across every GPU node, rather than two models on one
    # node each. gpt-oss 20B is rank 2 of 21 on upstream's reflect board (86.3,
    # 0.3 behind gpt-oss-120b, which will not fit here).
    #
    # Qwen3.6 35B-A3B was the second instance and held a whole node for the
    # retain path. It is dropped, on three findings that landed together:
    #
    #   - Nothing routed to it. Both defaultLlmInstance and retainLlmInstance
    #     resolved to gpt-oss, so it held a third of the fleet's inference
    #     capacity serving zero requests.
    #   - First contact did not support the leaderboard. It leads the retain
    #     board on quality (59.5 / 49% against gpt-oss 20B's 56.3 / 48%), but
    #     extracting from a 136-char document took 104s and 2121 output tokens
    #     for ONE memory unit where gpt-oss produced TWO from 179. Not hidden
    #     reasoning — thoughts_tokens was 0 and the <think> blocks came back
    #     empty — just verbosity that bought nothing.
    #   - The role it was held for now has a better occupant. ninfer (see
    #     hindsight-settings.nix externalLlms) serves a stronger retain model at
    #     ~68 tok/s against this hardware's 23.5.
    #
    # To restore it, add back alongside gpt-oss and drop replicas to match the
    # GPU budget — the entry was:
    #
    #   qwen = {
    #     model = "unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M";
    #     modelAlias = "qwen3.6-35b-a3b";
    #     memoryLimit = "40Gi";   # 22.1 GB weights + ~5.2 GB KV + buffers
    #   };
    #
    # It also needs its `llama-cpp-qwen-internal` LoadBalancer address back in
    # the cluster's kubernetes-loadbalancers assignments, or eval fails.
    default = {
      "gpt-oss" = {
        model = "ggml-org/gpt-oss-20b-GGUF:MXFP4";
        modelAlias = "gpt-oss-20b";

        # 131072 is this model's NATIVE context — asking for more buys no
        # usable context without RoPE scaling. (The 262144 on cortex-cuda is
        # right for the model there; it is a per-model number, not a target.)
        # Sliced 2x131072, so the pool is 262144 either way.
        #
        # 12 GB of weights + ~6 GB KV for that pool + compute buffers. The APU
        # can afford it precisely because it is a UMA part: 62 GB addressable
        # against the 24 GB of the discrete card, which is this hardware's one
        # advantage over it.
        memoryLimit = "40Gi";

        # One per GPU node, minus the node whose iGPU Jellyfin holds (owner,
        # 2026-11-20; media/jellyfin.nix): two memory buses at full per-stream
        # rate, which is where the throughput is on this hardware (see
        # parallelSlots).
        replicas = 2;

        # One request per replica: each stream gets the whole memory bus (23.5 tok/s
        # against 10.1 at four), so an interactive retain is not slowed by a
        # background one beside it. Hindsight caps its callers to match (hindsight.nix).
        parallelSlots = 1;
      };
    };

    description = ''
      llama-server instances to run, keyed by short name. Each becomes a
      Deployment/Service pair `llama-cpp-<key>` in the `ai` namespace, reachable
      at `http://llama-cpp-<key>.ai.svc:8080/v1`.
    '';
  };
}
