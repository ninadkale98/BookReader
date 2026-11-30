#!/bin/bash
# Boot script for a Runpod GPU pod: install SGLang-Omni, download Fish Drama 3 (full FP8 checkpoint), serve on :8000.
# Its own log is served on :8001 (/boot.log) so we can follow it without pod log/exec permissions.
mkdir -p /root/logs
exec > >(tee -a /root/logs/boot.log) 2>&1
(cd /root/logs && python3 -m http.server 8001 >/dev/null 2>&1 || /opt/sglang/bin/python -m http.server 8001 >/dev/null 2>&1) &
set -x
# Self-destruct (no orphaned GPUs, even if the server that started this pod dies): the pod deletes itself with its own
# pod-scoped key after POD_MAX_MINUTES, or after 10 idle minutes (GPU at 0%) once the server is up.
selfdestruct() {
  { set +x; } 2>/dev/null                     # never echo the key into the (published) boot log
  code=$(curl -s -o /dev/null -w '%{http_code}' -X DELETE -H "Authorization: Bearer $RUNPOD_API_KEY" \
         "https://api.runpod.io/v2/pods/$RUNPOD_POD_ID")
  echo "self-destruct: HTTP $code"
  [ "${code:-0}" -lt 300 ] 2>/dev/null || runpodctl remove pod "$RUNPOD_POD_ID"
}
( set +x; sleep $(( ${POD_MAX_MINUTES:-60} * 60 )); echo "max lifetime reached: deleting pod"; selfdestruct ) &
( set +x; idle=0
  until curl -s -o /dev/null -w '%{http_code}' localhost:8000/health | grep -q 200; do sleep 20; done
  while true; do
    u=$(nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits | head -1 | tr -d ' ')
    if [ "${u:-0}" -lt 3 ]; then idle=$((idle+30)); else idle=0; fi
    if [ $idle -ge ${POD_IDLE_SECONDS:-600} ]; then echo "idle ${idle}s: deleting pod"; selfdestruct; fi
    sleep 30
  done ) &
date; nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv
which python3 pip pip3 uv sgl-omni; python3 --version; ls /opt /opt/sglang 2>/dev/null | head -30
cd /root
export HF_HUB_ENABLE_HF_TRANSFER=1
python3 -m pip install -q -U "huggingface_hub[hf_transfer]" uv || pip install -q -U "huggingface_hub[hf_transfer]" uv
(python3 -c "from huggingface_hub import snapshot_download; print(snapshot_download('fishaudio/drama-3'))" > /root/logs/download.log 2>&1; echo DL_DONE >> /root/logs/download.log) &
DL=$!
if [ -x /opt/omni/bin/sgl-omni ]; then          # our pre-built image (backend/gpu/Dockerfile): nothing to install
  . /opt/omni/bin/activate
else
uv venv .venv -p 3.12 && . .venv/bin/activate
# sglang-omni 0.2.0's [fishaudio] extra pins descript-audiotools (protobuf<3.20) against sglang's cutlass (protobuf>=4.21):
# override protobuf; fall back to the source tree (the cookbook's install path) if the release still won't resolve
echo "protobuf>=4.21.12" > /root/overrides.txt
export UV_HTTP_TIMEOUT=300 UV_HTTP_RETRIES=8
ok=0
for attempt in 1 2 3 4; do       # community hosts can have flaky networks: retry before giving up
  uv pip install --prerelease=allow --override /root/overrides.txt "sglang-omni[fishaudio]==0.2.0" && { ok=1; break; }
  echo "install attempt $attempt failed"; sleep 10
done
[ $ok = 1 ] || { echo INSTALL_FAILED; sleep infinity; }
python -c "import sglang_omni, audiotools; print('imports ok')" || echo IMPORT_CHECK_FAILED
fi
echo INSTALL_DONE; which sgl-omni
wait $DL; tail -3 /root/logs/download.log
sgl-omni serve --help | grep -E -- "--host|--port" | head -3
ARGS="--model-path fishaudio/drama-3 --port 8000"
sgl-omni serve --help 2>&1 | grep -q -- "--host" && ARGS="$ARGS --host 0.0.0.0"
echo SERVE_START; date
sgl-omni serve $ARGS
echo SERVE_EXITED
sleep infinity
