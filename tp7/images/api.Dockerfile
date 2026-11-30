# API 1.1 : même code que le kit, image nettoyée.
# Build : docker build -f tp7/images/api.Dockerfile -t …/quickpoll-api:1.1 --build-arg VERSION=1.1 starter/app/api
FROM python:3.13-slim

# les correctifs Debian disponibles au moment du build
RUN apt-get update && apt-get upgrade -y && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt \
 # pip et setuptools ne servent qu'à installer : ils embarquent urllib3, msgpack...
 # qui remontaient en HIGH dans Trivy. L'API n'en a pas besoin pour tourner.
 && pip uninstall -y pip setuptools
COPY app.py .

ARG VERSION=1.1
ARG BROKEN=0
ENV APP_VERSION=$VERSION \
    BROKEN=$BROKEN \
    PYTHONUNBUFFERED=1

USER 1000:1000
EXPOSE 8000
CMD ["python", "app.py"]
