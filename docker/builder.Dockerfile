FROM oci.17166969.xyz/fleet/alpine@sha256:18e8d8bac0133eb0e38c6c29bf0ec278fab454b3af55de7326ef5b7afbddb793 AS base

FROM oci.17166969.xyz/owned-tools@sha256:be78618c72ffc8bba93ab4cab1ed965372d6a58050f749af1258f486513c2021 AS tools
FROM stuf148-packaged-cpython:2f8fe41a887da890 AS packaged-python
FROM base AS python
COPY --from=packaged-python /cpython.tar.gz /tmp/cpython.tar.gz
RUN set -eu; \
    echo '2f8fe41a887da890b37fb0410fc547246b8567af8ca61da74fd5a33b42e986fe  /tmp/cpython.tar.gz' | sha256sum -c -; \
    mkdir /tmp/cpython; tar -xzf /tmp/cpython.tar.gz -C /tmp/cpython; \
    set -- /tmp/cpython/*; [ "$#" -eq 1 ] && [ -d "$1" ]; \
    mkdir -p /opt/laputa; mv "$1" /opt/laputa/cpython; rm -rf /tmp/cpython /tmp/cpython.tar.gz
FROM base
COPY --from=python /opt/laputa/cpython/ /usr/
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
