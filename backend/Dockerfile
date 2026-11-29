# Build from the REPO ROOT:  docker build -f backend/Dockerfile -t bookreader-api .
FROM python:3.13-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
WORKDIR /srv
RUN pip install --no-cache-dir uv
COPY ingest/ /srv/ingest/
COPY backend/ /srv/backend/
RUN cd /srv/backend && uv pip install --system --no-cache -e ../ingest -e .
WORKDIR /srv/backend
EXPOSE 8000
# API + in-process worker by default. For a separate worker: CMD ["bookreader-worker"] with WORKER_IN_PROCESS=0 on the API.
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
