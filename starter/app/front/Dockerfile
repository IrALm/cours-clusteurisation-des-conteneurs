FROM nginx:1.27-alpine

COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY index.html /usr/share/nginx/html/index.html

ARG VERSION=1.0
RUN echo "$VERSION" > /usr/share/nginx/html/version.txt
