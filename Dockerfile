# syntax=docker/dockerfile:1.7
#
# release-probe image: multi-stage, slim, non-root, read-only-rootfs friendly.
#   docker build -t release-probe:dev --build-arg APP_VERSION=dev --build-arg BUILD_SHA=$(git rev-parse --short HEAD) .

ARG PYTHON_IMAGE=python:3.13-slim-bookworm

# ---------------------------------------------------------------- build stage
FROM ${PYTHON_IMAGE} AS build

ENV PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1 \
    PYTHONDONTWRITEBYTECODE=1

# Dependencies go into a self-contained virtualenv that is copied as one layer.
RUN python -m venv /opt/venv
ENV PATH="/opt/venv/bin:${PATH}"

COPY app/requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt \
    && find /opt/venv -type d -name "__pycache__" -prune -exec rm -rf {} + \
    && rm -rf /opt/venv/lib/python*/site-packages/pip* /opt/venv/bin/pip*

# -------------------------------------------------------------- runtime stage
FROM ${PYTHON_IMAGE} AS runtime

ARG APP_VERSION=dev
ARG BUILD_SHA=unknown

LABEL org.opencontainers.image.title="release-probe" \
      org.opencontainers.image.description="Tiny FastAPI service for zero-downtime rollout demos" \
      org.opencontainers.image.source="https://github.com/DevVratCSE/k8s-zero-downtime" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.revision="${BUILD_SHA}"

# Fixed numeric UID/GID so Kubernetes runAsNonRoot can verify it.
RUN groupadd --system --gid 10001 app \
    && useradd --system --uid 10001 --gid app --no-create-home --shell /usr/sbin/nologin app

ENV PATH="/opt/venv/bin:${PATH}" \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    APP_VERSION=${APP_VERSION} \
    BUILD_SHA=${BUILD_SHA} \
    PORT=8080

COPY --from=build /opt/venv /opt/venv
WORKDIR /srv
COPY --chown=root:root app/release_probe ./release_probe

USER 10001:10001
EXPOSE 8080

# Docker-level healthcheck (ignored by Kubernetes, which uses the chart's probes).
HEALTHCHECK --interval=10s --timeout=2s --start-period=5s --retries=3 \
    CMD ["python", "-c", "import os,urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:%s/healthz' % os.environ.get('PORT','8080'), timeout=2).status == 200 else 1)"]

# Exec form: python is PID 1 and receives SIGTERM directly.
ENTRYPOINT ["python", "-m", "release_probe"]
