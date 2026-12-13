# syntax=docker/dockerfile:1.7
#
# release-probe image: multi-stage, slim, non-root, read-only-rootfs friendly.
#   docker build -t release-probe:dev --build-arg APP_VERSION=dev --build-arg BUILD_SHA=$(git rev-parse --short HEAD) .

# ---------------------------------------------------------------- build stage
FROM python:3.13-slim-trixie AS build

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

# ------------------------------------------------------- runtime base stage
# Patch the OS and remove what the app never needs, then flatten (below), so
# the removed files are not still shipped in a lower layer of the image.
FROM python:3.13-slim-trixie AS runtime-base

# Debian security fixes newer than the base image. The app runs from /opt/venv
# and never installs anything at runtime, so the system pip (and the copy
# ensurepip bundles) is only attack surface.
RUN apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && rm -rf /var/lib/apt/lists/* \
    && rm -rf /usr/local/lib/python3.13/site-packages/pip \
              /usr/local/lib/python3.13/site-packages/pip-*.dist-info \
              /usr/local/lib/python3.13/ensurepip \
              /usr/local/bin/pip /usr/local/bin/pip3*

# Fixed numeric UID/GID so Kubernetes runAsNonRoot can verify it.
RUN groupadd --system --gid 10001 app \
    && useradd --system --uid 10001 --gid app --no-create-home --shell /usr/sbin/nologin app

# -------------------------------------------------------------- runtime stage
# One flattened layer: no trace of the removed packages anywhere in the image.
FROM scratch AS runtime
# Copying the whole filesystem is the point here (flattening), not an accident.
# hadolint ignore=DL3067
COPY --from=runtime-base / /

ARG APP_VERSION=dev
ARG BUILD_SHA=unknown

LABEL org.opencontainers.image.title="release-probe" \
      org.opencontainers.image.description="Tiny FastAPI service for zero-downtime rollout demos" \
      org.opencontainers.image.source="https://github.com/DevVratCSE/k8s-zero-downtime" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.revision="${BUILD_SHA}"

ENV PATH="/opt/venv/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin" \
    LANG=C.UTF-8 \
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
