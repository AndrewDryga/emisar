ARG PACKTEST_IMAGE
FROM ${PACKTEST_IMAGE}
RUN rm -f /etc/apt/sources.list.d/pgdg.list && apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends pgbackrest python3 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --uid 65532 --home-dir /tmp/packtest --create-home packtest \
    && install -d -o packtest /archive
COPY fixtures/ /srv/
ENV PATH=/opt/emisar/bin:${PATH}
USER packtest
