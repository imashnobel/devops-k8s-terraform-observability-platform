# syntax=docker/dockerfile:1.7
ARG PYTHON_VERSION=3.12.8
ARG ALPINE_VERSION=3.21

# ---------- build stage: install deps into an isolated venv ----------
FROM python:${PYTHON_VERSION}-alpine${ALPINE_VERSION} AS builder
ENV PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
RUN python -m venv /opt/venv
COPY app/requirements.txt /tmp/requirements.txt
RUN /opt/venv/bin/pip install -r /tmp/requirements.txt

# ---------- final stage: minimal runtime ----------
FROM python:${PYTHON_VERSION}-alpine${ALPINE_VERSION} AS runtime
ARG APP_VERSION=0.0.0-dev
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown

LABEL org.opencontainers.image.title="devops-task" \
      org.opencontainers.image.description="Small observable web service for the DevOps assessment" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.licenses="MIT"

ENV PATH="/opt/venv/bin:${PATH}" \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    APP_VERSION=${APP_VERSION} \
    PORT=8080 \
    LOG_LEVEL=INFO \
    APP_ENV=production

# Fixed non-root UID/GID so Kubernetes runAsUser can match it.
RUN addgroup -g 10001 -S app && adduser -u 10001 -S -G app -H -s /sbin/nologin app

COPY --from=builder /opt/venv /opt/venv
WORKDIR /srv
COPY --chown=app:app app ./app

USER 10001:10001
EXPOSE 8080

# No curl/wget needed: use the interpreter that is already in the image.
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
  CMD ["python", "-c", "import os,urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:'+os.environ.get('PORT','8080')+'/health',timeout=2).status==200 else 1)"]

# Exec form => python is PID 1 and receives SIGTERM directly (graceful shutdown).
ENTRYPOINT ["python", "-m", "app.main"]
