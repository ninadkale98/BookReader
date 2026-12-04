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
    asr_recent=$(find /root/logs/asr.last -newermt '90 seconds ago' 2>/dev/null)   # word timings in progress
    if [ "${u:-0}" -lt 3 ] && [ -z "$asr_recent" ]; then idle=$((idle+30)); else idle=0; fi
    if [ $idle -ge ${POD_IDLE_SECONDS:-600} ]; then echo "idle ${idle}s: deleting pod"; selfdestruct; fi
    sleep 30
  done ) &
date; nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv
which python3 pip pip3 uv sgl-omni; python3 --version; ls /opt /opt/sglang 2>/dev/null | head -30
cd /root
export HF_HUB_ENABLE_HF_TRANSFER=1
# Network volume (if the pod has one, at /workspace): keep the model, Whisper and the Python packages there, so only the
# first GPU ever downloads them (narration.py VOLUME_ID). Without it everything goes to the pod's own disk as before.
OMNI_VENV=/root/.venv ASR_VENV=/root/asr/venv
if [ -d /workspace ] && touch /workspace/.hellobook-probe 2>/dev/null; then
  # uv's download cache only matters during an install and doubles every package: it stays on the pod's own disk
  # (an old one on the volume filled it: "Disk quota exceeded")
  rm -rf /workspace/uv-cache
  mkdir -p /workspace/.hellobook /workspace/hf /workspace/uv-python
  # the venvs AND the Python they point to live on the volume (uv's own Python would vanish with the pod)
  export HF_HOME=/workspace/hf UV_PYTHON_INSTALL_DIR=/workspace/uv-python UV_LINK_MODE=copy
  OMNI_VENV=/workspace/omni-venv ASR_VENV=/workspace/asr-venv
  echo "CACHE_VOLUME /workspace ($(du -sh /workspace/hf 2>/dev/null | cut -f1) model, $(du -sh /workspace 2>/dev/null | cut -f1) in all)"
fi
python3 -m pip install -q -U "huggingface_hub[hf_transfer]" uv || pip install -q -U "huggingface_hub[hf_transfer]" uv
(python3 -c "from huggingface_hub import snapshot_download; print(snapshot_download('fishaudio/drama-3'))" > /root/logs/download.log 2>&1; echo DL_DONE >> /root/logs/download.log) &
DL=$!
# Word timings on this GPU (docs/AUDIOBOOK.md): faster-whisper in its own venv, installed while the model downloads,
# started on :8002 once the voice server is up (so it never competes with SGLang for memory at start-up).
mkdir -p /root/asr && cat > /root/asr/server.py <<'PY'
import io, os
from fastapi import FastAPI, Request
from fastapi.concurrency import run_in_threadpool
from faster_whisper import WhisperModel
NAME, DEV = os.environ.get("ASR_MODEL", "small.en"), os.environ.get("ASR_DEV", "cuda")
model = (WhisperModel(NAME, device="cuda", compute_type="float16", num_workers=4) if DEV == "cuda"
         else WhisperModel(NAME, device="cpu", compute_type="int8", cpu_threads=16, num_workers=4))
app = FastAPI()
@app.get("/health")
def health():
    return {"ok": True, "device": DEV, "model": NAME}
@app.post("/transcribe")
async def transcribe(req: Request):
    open("/root/logs/asr.last", "w").close()        # activity for the idle watchdog (GPU % barely moves for ASR)
    data = await req.body()
    def run():
        segs, _ = model.transcribe(io.BytesIO(data), word_timestamps=True, language="en", beam_size=1, vad_filter=False)
        return [[w.start, w.end, w.word] for s in segs for w in (s.words or [])]
    return {"words": await run_in_threadpool(run)}
PY
( if "$ASR_VENV/bin/python" -c "import faster_whisper, av, uvicorn, fastapi" 2>/dev/null; then echo "ASR_INSTALLED (cached)"
  else uv venv "$ASR_VENV" -p 3.12 -q --clear && uv pip install -q --python "$ASR_VENV/bin/python" \
    "faster-whisper>=1.1" "av>=12,<16" fastapi "uvicorn[standard]" nvidia-cublas-cu12 "nvidia-cudnn-cu12==9.*" \
    && echo ASR_INSTALLED || echo ASR_INSTALL_FAILED; fi ) > /root/logs/asr.log 2>&1 &
( until curl -s -o /dev/null -w '%{http_code}' localhost:8000/health | grep -q 200; do sleep 15; done
  until grep -qE "ASR_INSTALL(ED|_FAILED)" /root/logs/asr.log; do sleep 5; done
  if ! grep -q ASR_INSTALLED /root/logs/asr.log && [ "$ASR_VENV" != /root/asr/venv ]; then   # the volume is short: local disk
    rm -rf "$ASR_VENV"; ASR_VENV=/root/asr/venv
    UV_PYTHON_INSTALL_DIR=/root/.uv-python uv venv "$ASR_VENV" -p 3.12 -q --clear && \
      UV_PYTHON_INSTALL_DIR=/root/.uv-python uv pip install -q --python "$ASR_VENV/bin/python" \
      "faster-whisper>=1.1" "av>=12,<16" fastapi "uvicorn[standard]" nvidia-cublas-cu12 "nvidia-cudnn-cu12==9.*" \
      >> /root/logs/asr.log 2>&1 && echo "ASR_INSTALLED (local disk)" >> /root/logs/asr.log
  fi
  grep -q ASR_INSTALLED /root/logs/asr.log || exit 0
  NV=$("$ASR_VENV/bin/python" -c "import nvidia, os; print(os.path.dirname(nvidia.__path__[0]))")/nvidia
  export LD_LIBRARY_PATH="$NV/cublas/lib:$NV/cudnn/lib:${LD_LIBRARY_PATH}"
  cd /root/asr
  # check in a child process (a missing CUDA library aborts the process rather than raising), decoding a real audio
  # file through av like the requests will (av 19 broke faster-whisper's decoder: av is pinned above)
  "$ASR_VENV/bin/python" -c "
import wave; w = wave.open('/root/asr/check.wav', 'wb'); w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
w.writeframes(bytes(32000)); w.close()"
  CHECK="list(m.transcribe('/root/asr/check.wav', language='en', word_timestamps=True)[0])"
  if "$ASR_VENV/bin/python" -c "from faster_whisper import WhisperModel
m = WhisperModel('${ASR_MODEL:-small.en}', device='cuda', compute_type='float16'); $CHECK; print('cuda ok')" >> /root/logs/asr.log 2>&1
  then DEV=cuda
  elif "$ASR_VENV/bin/python" -c "from faster_whisper import WhisperModel
m = WhisperModel('${ASR_MODEL:-small.en}', device='cpu', compute_type='int8'); $CHECK; print('cpu ok')" >> /root/logs/asr.log 2>&1
  then DEV=cpu
  else echo ASR_BROKEN >> /root/logs/asr.log; exit 0; fi
  echo "ASR_START $DEV" >> /root/logs/asr.log
  ASR_DEV=$DEV "$ASR_VENV/bin/python" -m uvicorn server:app --host 0.0.0.0 --port 8002 --app-dir /root/asr \
      --log-level warning --no-access-log >> /root/logs/asr.log 2>&1
  echo ASR_EXITED >> /root/logs/asr.log
) &
if [ -x /opt/omni/bin/sgl-omni ]; then          # our pre-built image (backend/gpu/Dockerfile): nothing to install
  . /opt/omni/bin/activate
elif [ -x "$OMNI_VENV/bin/sgl-omni" ] && "$OMNI_VENV/bin/python" -c "import sglang_omni, audiotools" 2>/dev/null; then
  . "$OMNI_VENV/bin/activate"; echo "venv from the cache volume"      # installed by an earlier GPU: nothing to do
else
uv venv "$OMNI_VENV" -p 3.12 --clear && . "$OMNI_VENV/bin/activate"
# sglang-omni 0.2.0's [fishaudio] extra pins descript-audiotools (protobuf<3.20) against sglang's cutlass (protobuf>=4.21):
# override protobuf; fall back to the source tree (the cookbook's install path) if the release still won't resolve
echo "protobuf>=4.21.12" > /root/overrides.txt
export UV_HTTP_TIMEOUT=300 UV_HTTP_RETRIES=8
ok=0
for attempt in 1 2 3 4; do       # community hosts can have flaky networks: retry before giving up
  if [ $attempt = 3 ] && [ "$OMNI_VENV" != /root/.venv ]; then
    # two failures on the cache volume (full?): install on the pod's own disk instead
    echo "installing on the pod's own disk"; deactivate 2>/dev/null; rm -rf "$OMNI_VENV"; OMNI_VENV=/root/.venv
    export UV_PYTHON_INSTALL_DIR=/root/.uv-python
    uv venv "$OMNI_VENV" -p 3.12 --clear && . "$OMNI_VENV/bin/activate"
  fi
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
