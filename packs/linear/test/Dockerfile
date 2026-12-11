ARG PACKTEST_IMAGE
FROM ${PACKTEST_IMAGE}
RUN pip install --no-cache-dir graphql-core==3.3.2
ADD --chmod=0444 https://raw.githubusercontent.com/linear/linear/63a5eabc37c5798436cbd002e93a989bbd3a6c2b/packages/sdk/src/schema.graphql /schema.graphql
RUN echo '675d9fc67f5db74acbbb0f5d41c0d6f55becbfd6ee5959fd3860eab423514eef  /schema.graphql' | sha256sum -c -
