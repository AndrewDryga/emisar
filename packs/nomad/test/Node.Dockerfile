ARG PACKTEST_VERSION=2.1.1
ARG PACKTEST_DIGEST
FROM hashicorp/nomad:${PACKTEST_VERSION}${PACKTEST_DIGEST} AS nomad

# The Node runtime is an independent fixture dependency, not the Nomad version.
FROM node:26.15.1-bookworm-slim@sha256:f0998f07e1c8e9b5a537a36d4ca451c4a396716763543034a03d417f437af702
COPY --from=nomad /bin/nomad /usr/local/bin/nomad
USER node
