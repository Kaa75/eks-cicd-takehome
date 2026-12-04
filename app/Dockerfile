# syntax=docker/dockerfile:1

# Base pinned by digest: the same bytes on every build. Dependabot bumps it.
ARG PYTHON_IMAGE=python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016

# ---- Stage 1: install dependencies into a virtualenv ----
FROM ${PYTHON_IMAGE} AS build
WORKDIR /build
COPY requirements.txt .
# pip is removed from the venv after install: the runtime image never installs anything.
RUN python -m venv /venv \
 && /venv/bin/pip install --no-cache-dir -r requirements.txt \
 && /venv/bin/pip uninstall -y pip

# ---- Stage 2: runtime, only the venv and the code ----
FROM ${PYTHON_IMAGE} AS runtime
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PATH="/venv/bin:$PATH"

# Apply Debian security fixes released after the pinned base was built.
# Fixed numeric UID/GID so Kubernetes runAsNonRoot can verify it.
# Remove the base image's pip too: less code, fewer CVEs.
RUN apt-get update \
 && apt-get upgrade -y --no-install-recommends \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd --gid 10001 app \
 && useradd --uid 10001 --gid 10001 --no-create-home --shell /usr/sbin/nologin app \
 && python -m pip uninstall -y pip

WORKDIR /app
COPY --from=build /venv /venv
COPY main.py .

USER 10001:10001
EXPOSE 8080

# One process per container: Kubernetes (HPA) scales by adding pods.
# Uvicorn's own access log is off: the app logs requests as JSON.
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8080", "--no-access-log", "--timeout-graceful-shutdown", "20"]
