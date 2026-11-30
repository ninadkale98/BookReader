# Build from the REPO ROOT:  docker build -f backend/Dockerfile -t bookreader-api .
FROM python:3.13-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
WORKDIR /srv
RUN apt-get update && apt-get install -y --no-install-recommends ffmpeg && rm -rf /var/lib/apt/lists/* \
 && pip install --no-cache-dir uv
COPY ingest/ /srv/ingest/
COPY backend/ /srv/backend/
RUN cd /srv/backend && uv pip install --system --no-cache -e ../ingest -e .
# word timings for narration (app/narration.py): bake the small alignment model into the image
RUN python -c "from faster_whisper import WhisperModel; WhisperModel('base.en', device='cpu', compute_type='int8')"
WORKDIR /srv/backend
EXPOSE 8000
# API + in-process worker by default. For a separate worker: CMD ["bookreader-worker"] with WORKER_IN_PROCESS=0 on the API.
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
