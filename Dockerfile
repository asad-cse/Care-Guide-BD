# syntax=docker/dockerfile:1.12
#
# Multi-stage build:
#   1. "build"  – creates a virtualenv (without pip) and installs the
#                 hash-locked dependencies into it, then copies the app code,
#                 bakes in the version and pre-compiles the bytecode.
#   2. runtime  – the same minimal Alpine Python image, with pip removed, a
#                 dedicated non-root user and only /opt/venv + /opt/app.
#
# The base image is pinned to a version tag AND an immutable digest.
# Dependabot (.github/dependabot.yml) opens PRs when a new digest is published.

ARG PYTHON_IMAGE=python:3.13.18-alpine3.25@sha256:b47659d21a60135f52f162f9a9234784dcef99bdbaf6cd57c8486bfd0eddb29d

# ---------------------------------------------------------------- build stage
FROM ${PYTHON_IMAGE} AS build

ENV PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1 \
    PYTHONDONTWRITEBYTECODE=1

# A venv without pip: the system pip installs into it, so no pip ends up in
# the runtime image.
RUN python -m venv --without-pip /opt/venv

# Dependencies first: this layer is cached until requirements.txt changes.
# --require-hashes + --no-deps: install exactly the locked, verified files.
COPY app/requirements.txt /tmp/requirements.txt
RUN --mount=type=cache,target=/root/.cache/pip \
    pip --python /opt/venv/bin/python install \
        --require-hashes --no-deps --only-binary=:all: -r /tmp/requirements.txt

COPY app/devops_task/ /opt/app/devops_task/

ARG VERSION=dev
RUN printf '__version__ = "%s"\n' "${VERSION}" > /opt/app/devops_task/_version.py \
    && python -m compileall -q /opt/app /opt/venv

# -------------------------------------------------------------- runtime stage
FROM ${PYTHON_IMAGE}

ARG VERSION=dev
ARG REVISION=unknown
ARG CREATED=unknown
LABEL org.opencontainers.image.title="devops-task" \
      org.opencontainers.image.description="Small FastAPI web service for the DevOps engineer assessment" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      org.opencontainers.image.created="${CREATED}" \
      org.opencontainers.image.base.name="docker.io/library/python:3.13.18-alpine3.25"

# pip is not needed at runtime (and is a frequent source of CVE findings);
# create an unprivileged user with a fixed UID that Kubernetes can verify.
RUN python -m pip uninstall --yes --quiet pip \
    && addgroup -S -g 65532 app \
    && adduser -S -D -H -u 65532 -G app -s /sbin/nologin app

COPY --from=build /opt/venv /opt/venv
COPY --from=build /opt/app /opt/app

# Configuration defaults – every value can be overridden at runtime.
ENV PATH="/opt/venv/bin:${PATH}" \
    PYTHONPATH=/opt/app \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PORT=8080 \
    LOG_LEVEL=info \
    APP_ENV=production

USER 65532:65532
WORKDIR /opt/app
EXPOSE 8080

# Uses the standard library (urllib), so no curl/wget is needed in the image.
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
    CMD ["python", "-m", "devops_task.healthcheck"]

ENTRYPOINT ["python", "-m", "devops_task"]
