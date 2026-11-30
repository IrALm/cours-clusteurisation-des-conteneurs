FROM python:3.13-slim

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py .

# scripts/build-push.sh passe ces deux valeurs
ARG VERSION=1.0
ARG BROKEN=0
ENV APP_VERSION=$VERSION \
    BROKEN=$BROKEN \
    PYTHONUNBUFFERED=1

EXPOSE 8000
CMD ["python", "app.py"]
