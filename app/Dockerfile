FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app

COPY app/requirements.txt ./requirements.txt
RUN pip install --no-cache-dir --upgrade pip \
    && pip install --no-cache-dir -r requirements.txt

COPY app/ ./
COPY etl/ ./etl/

EXPOSE 8000 8443

# HTTPS on 8443 when PORTAL_TLS_CERT and PORTAL_TLS_KEY are set; see serve.py.
CMD ["python", "serve.py"]
