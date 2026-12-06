FROM python:3.12-slim-bookworm

ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PIP_NO_CACHE_DIR=1
RUN apt-get update && apt-get install -y --no-install-recommends ffmpeg libheif1 poppler-utils \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 1000 photos \
    && useradd --uid 1000 --gid photos --create-home photos
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY cloudphotos ./cloudphotos
RUN mkdir -p /data && chown photos:photos /data
USER photos
EXPOSE 8000
# One worker owns the preview queue and incoming-file cleanup. Do not add --workers.
CMD ["uvicorn", "cloudphotos.main:app", "--host", "0.0.0.0", "--port", "8000", "--no-access-log", "--no-proxy-headers"]
