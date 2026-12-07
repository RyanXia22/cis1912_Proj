# The tiny app, containerized.
#
# Portability is the point: this exact image runs unchanged on a laptop
# (docker compose up) and on ECS Fargate (pulled from Amazon ECR).
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app

# Install dependencies first so code changes don't invalidate the dep layer.
COPY app/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app/ .

# APP_VERSION is baked into each release and served by /version, so a
# rollback is visible: the version reverts to the last good release.
ARG APP_VERSION=dev
ENV APP_VERSION=$APP_VERSION

# Run as a non-root user.
RUN useradd --create-home appuser
USER appuser

EXPOSE 8000

# python:3.12-slim ships no curl/wget, so the container healthcheck uses
# urllib. Failing requests raise and make the check fail.
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD ["python", "-c", "import urllib.request,sys; r=urllib.request.urlopen('http://127.0.0.1:8000/healthz', timeout=3); sys.exit(0 if r.status == 200 else 1)"]

CMD ["gunicorn", "--bind", "0.0.0.0:8000", "--workers", "2", "--access-logfile", "-", "main:app"]
