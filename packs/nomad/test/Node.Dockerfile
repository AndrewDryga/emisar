ARG PACKTEST_VERSION=2.0.7
ARG PACKTEST_DIGEST
FROM hashicorp/nomad:${PACKTEST_VERSION}${PACKTEST_DIGEST} AS nomad

# The Node runtime is an independent fixture dependency, not the Nomad version.
FROM node:26.14.0-bookworm-slim@sha256:c54438ba7af5c051f986abcbd084d07111a0c442343f3c27941806a4dddcb57c
COPY --from=nomad /bin/nomad /usr/local/bin/nomad
USER node
