ARG PACKTEST_RUNNER_IMAGE=emisar-runner-tools:latest
FROM ${PACKTEST_RUNNER_IMAGE}
USER root
ARG TARGETARCH
RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) digest=9dddf92072bba154c11a08165718fb6ee42af1f25ce4f1bb284d2fc141abcff2 ;; \
      arm64) digest=7ecb342d66e67eb236d634cd8e9741ab69c53063dc0020e7e4cde05669533404 ;; \
      *) exit 1 ;; \
    esac; \
    curl --fail --silent --show-error --location --globoff --proto '=https' \
      --proto-redir '=https' --max-redirs 5 --connect-timeout 10 --max-time 90 \
      "https://github.com/nats-io/natscli/releases/download/v0.5.2/nats-0.5.2-linux-${TARGETARCH}.zip" \
      --output /tmp/nats.zip; \
    printf '%s  /tmp/nats.zip\n' "$digest" | sha256sum -c -; \
    python3 -c 'import pathlib,zipfile; z=zipfile.ZipFile("/tmp/nats.zip"); names=[n for n in z.namelist() if n.endswith("/nats")]; assert len(names)==1; p=pathlib.Path("/usr/local/bin/nats"); p.write_bytes(z.read(names[0])); p.chmod(0o755)'; \
    rm /tmp/nats.zip; \
    nats --version
USER packtest
