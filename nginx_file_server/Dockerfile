FROM debian:bookworm-slim

ARG MEDIA_UID=1000
ARG MEDIA_GID=1000

RUN apt-get update \
    && apt-get install --no-install-recommends --yes nginx-full \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid "${MEDIA_GID}" media \
    && useradd --uid "${MEDIA_UID}" --gid "${MEDIA_GID}" \
        --no-create-home --shell /usr/sbin/nologin media

COPY nginx.conf /etc/nginx/nginx.conf
COPY onion.conf /etc/nginx/conf.d/onion.conf
COPY account_locations.conf /etc/nginx/account_locations.conf
COPY account_proxy.conf /etc/nginx/account_proxy.conf

EXPOSE 8443

CMD ["nginx", "-g", "daemon off;"]
