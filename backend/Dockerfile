FROM python:3.12-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends iw iproute2 \
 && apt-get clean \
 && find /var/lib/apt/lists -mindepth 1 -exec chmod u+w {} +

RUN groupadd --gid 1001 appgroup \
 && useradd --uid 1001 --gid appgroup --shell /bin/sh --create-home appuser

WORKDIR /app
COPY backend/requirements.txt ./requirements.txt
RUN pip install --no-cache-dir -r requirements.txt
COPY backend/app.py ./app.py
COPY docs ./docs

USER appuser
EXPOSE 8787
HEALTHCHECK --interval=15s --timeout=5s --start-period=10s --retries=5 \
  CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8787/health')"
CMD ["python", "app.py"]
