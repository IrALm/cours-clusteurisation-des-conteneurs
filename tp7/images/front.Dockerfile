# Front 1.2 : même chose que le kit, sur une base nginx maintenue.
# nginx:1.27-alpine reposait sur Alpine 3.21.3, en fin de vie (77 vulnérabilités HIGH/CRITICAL).
# Build : docker build -f tp7/images/front.Dockerfile -t …/quickpoll-front:1.2 --build-arg VERSION=1.2 starter/app/front
FROM nginx:1.30-alpine

# les paquets Alpine corrigés depuis la publication de l'image nginx
RUN apk upgrade --no-cache

COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY index.html /usr/share/nginx/html/index.html

ARG VERSION=1.2
RUN echo "$VERSION" > /usr/share/nginx/html/version.txt
