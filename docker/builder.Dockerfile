FROM oci.17166969.xyz/fleet/alpine@sha256:2d75a80170d9754876d0afe00242df944d95f78d69098c39b1651fcb5aa789c4 AS base

FROM oci.17166969.xyz/owned-tools@sha256:17b15658eaa48a259182d74f7b3cef5269a3f706f88a29ac07ce511db32ede1e AS tools
FROM base
COPY --from=tools /opt/laputa/cpython/ /usr/
COPY --from=tools /opt/laputa/cmake /opt/laputa/cmake
COPY apks/ /tmp/apks/

RUN set -eux; \
    apk add --no-cache --no-scripts --repositories-file /dev/null /tmp/apks/*.apk; \
    ln -s /opt/laputa/cmake/bin/cmake /usr/bin/cmake; \
    rm -rf /tmp/apks

RUN set -eux; \
    for tool in gcc cc g++ c++ ld as ar; do if command -v "$tool"; then exit 1; fi; done; \
    for pkg in gcc binutils musl-dev libstdc++-dev openssl openssl-dev libssl3 libcrypto3; do if apk info -e "$pkg"; then exit 1; fi; done

ENV TMPDIR=/src/.work/tmp
WORKDIR /src
