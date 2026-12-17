# Official multi-platform manifest for Python 3.13 slim.
FROM python:3.13-slim@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    MIK_DATA=/data \
    MIK_URL=http://localhost:8118

WORKDIR /app/Service
COPY Service/requirements.txt .
RUN python -m pip install --no-cache-dir --require-hashes -r requirements.txt \
    && groupadd --gid 10001 mik \
    && useradd --uid 10001 --gid mik --no-create-home mik \
    && install -d -m 0700 -o mik -g mik /data

COPY Service/ .
COPY sample-events.ndjson /app/
RUN MIK_DATA=/tmp/mik-build python manage.py collectstatic --noinput \
    && rm -rf /tmp/mik-build

USER mik
EXPOSE 8118
HEALTHCHECK --interval=15s --timeout=5s --start-period=20s \
    CMD ["python", "-c", "import http.client, os; from urllib.parse import urlsplit; origin = urlsplit(os.environ['MIK_URL']); connection = http.client.HTTPConnection('127.0.0.1', 8118, timeout=3); connection.request('GET', '/health/', headers={'Host': origin.netloc, 'X-Forwarded-Proto': origin.scheme}); raise SystemExit(connection.getresponse().status != 200)"]
ENTRYPOINT ["/app/Service/entrypoint.sh"]
