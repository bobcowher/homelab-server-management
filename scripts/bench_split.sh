#!/usr/bin/env bash
# Benchmark one model at one GPU split, outside llama-swap, on a spare port.
# Runs ON lab. Mirrors the llama-swap command line from config.yaml.j2.
#
#   bench_split.sh <gguf-file> <split> [extra llama-server args...]
#
#   split: "fit"  -> no -ts, llama.cpp's --fit decides (the deployed default)
#          "A,B"  -> -ts A,B   (index 0 = 3060, index 1 = 3090, PCI order)
#
# Prints VRAM per card after load and prompt/generation tok/s for 3 runs of
# the same prompt bench_swap.sh uses, 200 tokens, temperature 0.
#
# BENCH_PROMPT and BENCH_TOKENS override the prompt and length. Use a coding
# prompt for coding models with speculative decoding (--spec-type draft-mtp):
# draft acceptance depends on the content, so a prose prompt undersells it.
set -uo pipefail
FILE="$1"; SPLIT="$2"; shift 2
PORT=18080
NAME=bench-split
IMAGE=ghcr.io/ggml-org/llama.cpp:server-cuda
P="${BENCH_PROMPT:-Write a detailed technical explanation of how reinforcement learning differs from behavior cloning.}"
N="${BENCH_TOKENS:-200}"

TS=()
[[ "$SPLIT" != fit ]] && TS=(-ts "$SPLIT")

docker rm -f "$NAME" >/dev/null 2>&1
# --rm removal is asynchronous; wait until the name is free again.
for _ in $(seq 1 30); do docker inspect "$NAME" >/dev/null 2>&1 || break; sleep 1; done
docker run -d --rm --name "$NAME" --network host --gpus '"all"' \
  -e CUDA_DEVICE_ORDER=PCI_BUS_ID -v /data/models:/models "$IMAGE" \
  -m "/models/$FILE" --host 127.0.0.1 --port "$PORT" "${TS[@]}" \
  -c 65536 --threads 16 "$@" >/dev/null

for _ in $(seq 1 600); do
  curl -sf "localhost:$PORT/health" >/dev/null && break
  if ! docker inspect "$NAME" >/dev/null 2>&1; then
    echo "| $FILE | $SPLIT | LOAD FAILED (container exited)"; exit 1
  fi
  sleep 1
done

VRAM=$(nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits | paste -sd+)
for i in 1 2 3; do
  curl -s -m 600 "localhost:$PORT/v1/chat/completions" -H 'Content-Type: application/json' \
    -d "{\"messages\":[{\"role\":\"user\",\"content\":\"$P\"}],\"max_tokens\":$N,\"temperature\":0}" \
    | python3 -c '
import json,sys
t=json.load(sys.stdin).get("timings",{})
a="%d/%d" % (t["draft_n_accepted"], t["draft_n"]) if t.get("draft_n") else "-"
print("%.1f %.1f %s" % (t.get("prompt_per_second",0), t.get("predicted_per_second",0), a))' 2>/dev/null || echo "ERR ERR ERR"
done | awk -v f="$FILE" -v s="$SPLIT" -v v="$VRAM" \
  '{p[NR]=$1; g[NR]=$2; d[NR]=$3} END {printf "| %s | %s | %s MiB | pp %s/%s/%s | tg %s/%s/%s | draft %s %s %s |\n", f, s, v, p[1],p[2],p[3], g[1],g[2],g[3], d[1],d[2],d[3]}'

docker stop "$NAME" >/dev/null
