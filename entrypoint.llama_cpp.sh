#!/bin/bash
set -euo pipefail   # fail fast; catch unset vars and pipe failures too

REPO=${MODEL_REPO:-}
FILE=${MODEL_FILE:?MODEL_FILE must be set}
MODEL_PATH="/models/$FILE"

N_GPU_LAYERS=${N_GPU_LAYERS:--1}
CTX_SIZE=${CTX_SIZE:-32768}
MAX_TOKENS=${MAX_TOKENS:-}          # nullable: empty = llama-server default
N_CPU_MOE=${N_CPU_MOE:-12}
FLASH_ATTN=${FLASH_ATTN:-on}
CACHE_TYPE_K=${CACHE_TYPE_K:-q8_0}
CACHE_TYPE_V=${CACHE_TYPE_V:-q8_0}
THREADS=${THREADS:-8}
BATCH_SIZE=${BATCH_SIZE:-2048}
UBATCH_SIZE=${UBATCH_SIZE:-512}
NO_KV_OFFLOAD=${NO_KV_OFFLOAD:-off}
LOAD_MODE=${LOAD_MODE:-mmap}        # mmap (keeps the engram on SSD with --lazy-mode on) | none
MMPROJ_OFFLOAD=${MMPROJ_OFFLOAD:-on} # off = vision encoder on CPU, frees ~0.9 GB VRAM

# --- Sampling (all nullable: empty/unset = llama-server / GGUF default) ---
# Named TEMPERATURE, not TEMP: TEMP is the standard temp-folder variable, and
# Node/Python would treat "1.0" as a folder name and create it in the working dir
TEMPERATURE=${TEMPERATURE:-}
TOP_P=${TOP_P:-}
TOP_K=${TOP_K:-}
MIN_P=${MIN_P:-}
PRESENCE_PENALTY=${PRESENCE_PENALTY:-}

# --- Free-form extra flags, e.g. for Qwen4:
#     EXTRA_ARGS=--lazy-mode on -ot per_layer_token_embd=CPU --spec-type draft-mtp --spec-draft-n-max 2
EXTRA_ARGS=${EXTRA_ARGS:-}

# --- Wait for the model file to actually be present & stable (fixes mount races) ---
WAIT_TIMEOUT=${MODEL_WAIT_TIMEOUT:-60}
elapsed=0
while [ ! -f "$MODEL_PATH" ]; do
    if [ "$elapsed" -ge "$WAIT_TIMEOUT" ]; then
        echo "--- ERROR: $MODEL_PATH not found after ${WAIT_TIMEOUT}s ---"
        exit 1
    fi
    echo "--- Waiting for $MODEL_PATH to appear (mount not ready?) [$elapsed/${WAIT_TIMEOUT}s] ---"
    sleep 2
    elapsed=$((elapsed + 2))
done
echo "--- Model $FILE found at $MODEL_PATH ---"

# --- Optional mmproj (vision projector) ---
MMPROJ_ARGS=()
if [ -n "${MMPROJ_FILE:-}" ]; then
    MMPROJ_PATH="/models/$MMPROJ_FILE"
    if [ ! -f "$MMPROJ_PATH" ]; then
        echo "--- ERROR: mmproj file $MMPROJ_PATH not found ---"
        exit 1
    fi
    MMPROJ_ARGS=(--mmproj "$MMPROJ_PATH")
    case "${MMPROJ_OFFLOAD,,}" in
        off|false|no|0) MMPROJ_ARGS+=(--no-mmproj-offload)
                        echo "--- Vision projector runs on CPU (saves VRAM) ---" ;;
    esac
else
    echo "--- MMPROJ_FILE not set, skipping vision projector (text-only mode) ---"
fi

KV_OFFLOAD_ARGS=()

case "${NO_KV_OFFLOAD,,}" in
    on|true|yes|1)
        KV_OFFLOAD_ARGS=(--no-kv-offload)
        echo "--- KV cache GPU offloading: DISABLED ---"
        echo "--- KV cache will remain in system RAM ---"
        ;;

    off|false|no|0)
        echo "--- KV cache GPU offloading: ENABLED ---"
        ;;

    *)
        echo "--- ERROR: NO_KV_OFFLOAD must be on/off, true/false, yes/no, or 1/0 ---"
        exit 1
        ;;
esac

# --- Optional flags: only passed when the variable is non-empty ---
OPT_ARGS=()
add_opt() {   # add_opt <flag> <value>
    if [ -n "$2" ]; then
        OPT_ARGS+=("$1" "$2")
    fi
}
add_opt --n-predict        "$MAX_TOKENS"
add_opt --temp             "$TEMPERATURE"
add_opt --top-p            "$TOP_P"
add_opt --top-k            "$TOP_K"
add_opt --min-p            "$MIN_P"
add_opt --presence-penalty "$PRESENCE_PENALTY"

# Word-split EXTRA_ARGS into an array (no globbing)
EXTRA_ARR=()
if [ -n "$EXTRA_ARGS" ]; then
    read -r -a EXTRA_ARR <<< "$EXTRA_ARGS"
fi

show() { echo "${1:-(default)}"; }

echo "--- llama.cpp configuration ---"
echo "    Model:            $FILE"
echo "    GPU layers:       $N_GPU_LAYERS"
echo "    Context:          $CTX_SIZE"
echo "    Max tokens:       $(show "$MAX_TOKENS")"
echo "    CPU MoE layers:   $N_CPU_MOE"
echo "    Flash attention:  $FLASH_ATTN"
echo "    KV K type:        $CACHE_TYPE_K"
echo "    KV V type:        $CACHE_TYPE_V"
echo "    Threads:          $THREADS"
echo "    Batch size:       $BATCH_SIZE"
echo "    UBatch size:      $UBATCH_SIZE"
echo "    KV offload:       $NO_KV_OFFLOAD"
echo "    Load mode:        $LOAD_MODE"
echo "    Vision on GPU:    $MMPROJ_OFFLOAD"
echo "    Temperature:      $(show "$TEMPERATURE")"
echo "    Top-p:            $(show "$TOP_P")"
echo "    Top-k:            $(show "$TOP_K")"
echo "    Min-p:            $(show "$MIN_P")"
echo "    Presence penalty: $(show "$PRESENCE_PENALTY")"
echo "    Extra args:       $(show "$EXTRA_ARGS")"

echo "--- Starting llama-server ---"
# ${arr[@]+"${arr[@]}"} keeps empty arrays safe under `set -u` on older bash
exec /app/llama-server \
    -m "$MODEL_PATH" \
    ${MMPROJ_ARGS[@]+"${MMPROJ_ARGS[@]}"} \
    --host 0.0.0.0 --port 8080 \
    --n-gpu-layers "$N_GPU_LAYERS" \
    --ctx-size "$CTX_SIZE" \
    --n-cpu-moe "$N_CPU_MOE" \
    --parallel 1 \
    --flash-attn "$FLASH_ATTN" \
    --cache-type-k "$CACHE_TYPE_K" \
    --cache-type-v "$CACHE_TYPE_V" \
    ${KV_OFFLOAD_ARGS[@]+"${KV_OFFLOAD_ARGS[@]}"} \
    --threads "$THREADS" \
    --batch-size "$BATCH_SIZE" \
    --ubatch-size "$UBATCH_SIZE" \
    --load-mode "$LOAD_MODE" \
    ${OPT_ARGS[@]+"${OPT_ARGS[@]}"} \
    ${EXTRA_ARR[@]+"${EXTRA_ARR[@]}"}