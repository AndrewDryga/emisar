ARG PACKTEST_IMAGE
FROM ${PACKTEST_IMAGE}
RUN rm -f /etc/apt/sources.list.d/pgdg.list && apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends patroni etcd-server python3-etcd curl \
    && rm -rf /var/lib/apt/lists/*
COPY fixtures/ /srv/
USER postgres
ENTRYPOINT ["/bin/sh", "/srv/start.sh"]
