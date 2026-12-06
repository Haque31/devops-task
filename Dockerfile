# ---- builder: install dependencies into an isolated prefix ----
FROM python:3.12-alpine3.22@sha256:a190708a2dec1bd18b1decb539f8e8f5407abaa9bf39cacda583f7f8c11db322 AS builder
WORKDIR /build
COPY app/requirements.txt .
RUN pip install --no-cache-dir --prefix=/install -r requirements.txt

# ---- runtime: only the installed packages and the app code ----
FROM python:3.12-alpine3.22@sha256:a190708a2dec1bd18b1decb539f8e8f5407abaa9bf39cacda583f7f8c11db322 AS runtime

ARG APP_VERSION=0.1.0
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown

LABEL org.opencontainers.image.title="devops-task" \
    org.opencontainers.image.description="FastAPI service with health and Prometheus metrics endpoints" \
    org.opencontainers.image.source="https://github.com/Haque31/devops-task" \
    org.opencontainers.image.version="${APP_VERSION}" \
    org.opencontainers.image.revision="${VCS_REF}" \
    org.opencontainers.image.created="${BUILD_DATE}"

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    APP_VERSION=${APP_VERSION} \
    PORT=8080 \
    LOG_LEVEL=INFO \
    ENVIRONMENT=production

# Fixed numeric UID/GID so Kubernetes can verify runAsNonRoot.
RUN addgroup -S -g 10001 app \
    && adduser -S -u 10001 -G app -H -s /sbin/nologin app

COPY --from=builder /install /usr/local

WORKDIR /app
# Code stays root-owned and read-only to the app user.
COPY app/main.py app/healthcheck.py ./

USER 10001:10001
EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
    CMD ["python", "/app/healthcheck.py"]

# Exec form so the app is PID 1 and receives SIGTERM directly.
CMD ["python", "main.py"]
