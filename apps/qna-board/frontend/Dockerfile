FROM nginx:1.30.8-alpine

# The image fills in ${BACKEND_HOST} from the environment when nginx
# starts, so one image works with any name for the backend Service.
COPY nginx.conf /etc/nginx/templates/default.conf.template
COPY index.html /usr/share/nginx/html/index.html

ENV BACKEND_HOST=qna-board-backend

# nginx runs as its own user (101), not root, so it needs write access to
# its cache and configuration folders, and its PID file moves to /tmp.
RUN mkdir -p /var/cache/nginx/client_temp \
             /var/cache/nginx/proxy_temp \
             /var/cache/nginx/fastcgi_temp \
             /var/cache/nginx/uwsgi_temp \
             /var/cache/nginx/scgi_temp && \
    chown -R 101:101 /var/cache/nginx && \
    chown -R 101:101 /var/run && \
    chown -R 101:101 /etc/nginx/conf.d && \
    sed -i 's|/run/nginx.pid|/tmp/nginx.pid|' /etc/nginx/nginx.conf

USER 101
EXPOSE 80
