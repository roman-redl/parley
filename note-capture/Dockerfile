FROM python:3.13-slim-bookworm
RUN apt-get update \
    && apt-get install -y --no-install-recommends git openssh-client ca-certificates \
    && rm -rf /var/lib/apt/lists/*
# The host owns the read-only clone. The local clone helper also checks its Git directory.
RUN git config --system --add safe.directory /data/source \
    && git config --system --add safe.directory /data/source/.git
COPY server.py /app/server.py
ENTRYPOINT ["python3", "/app/server.py"]
