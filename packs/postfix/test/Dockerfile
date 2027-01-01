ARG PACKTEST_VERSION=5.2.1-alpine
ARG PACKTEST_DIGEST

FROM debian:trixie-20261218-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS qshape

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        postfix \
    && rm -rf /var/lib/apt/lists/*

FROM boky/postfix:${PACKTEST_VERSION}${PACKTEST_DIGEST}

RUN apk add --no-cache perl \
    # maillog_grep's cases write their log lines here as the non-root runner.
    && install -m 0666 /dev/null /var/log/mail.log

COPY --from=qshape /usr/sbin/qshape /usr/local/bin/qshape
