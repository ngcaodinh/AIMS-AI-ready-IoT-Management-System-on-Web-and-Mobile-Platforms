# Chỉ dùng hai image fixture đã ghim cho broker native và libpq.
FROM eclipse-mosquitto@sha256:fa12172a051310efe5bcb7a6a11b77bd5faacb82cbacd7742aa758bf024fd8e4 AS compiler
COPY cred1-alpine-packages.lock /tmp/cred1-alpine-packages.lock
RUN set -eu; \
    . /tmp/cred1-alpine-packages.lock; \
    mkdir -p /var/cache/apk; \
    rm -rf /var/cache/apk/*; \
    printf '%s\n' "$CRED1_ALPINE_REPOSITORY" > /tmp/cred1-apk-repositories; \
    apk --repositories-file /tmp/cred1-apk-repositories update; \
    set -- /var/cache/apk/APKINDEX.*.tar.gz; \
    test "$#" -eq 1 && test -f "$1"; \
    actual_index_sha256="$(sha256sum "$1" | cut -d ' ' -f 1)"; \
    test "$actual_index_sha256" = "$CRED1_APKINDEX_SHA256"; \
    set -- $CRED1_BUILD_PACKAGES; \
    apk --cache-max-age 1440 --repositories-file /tmp/cred1-apk-repositories add "$@"; \
    rm -rf /var/cache/apk/*
ADD --checksum=sha256:ca30b26ccd3041c0e11fc407fe4f2e62bc445e8d8dea94a083cc60c09bd5ea30 https://mosquitto.org/files/source/mosquitto-2.1.4.tar.gz /tmp/mosquitto.tar.gz
RUN tar -xzf /tmp/mosquitto.tar.gz -C /tmp mosquitto-2.1.4/include

FROM postgres@sha256:e80acae3f1109e8e4533618b594918936f2858c63afc7204c4773148a673add8 AS libpq
# Gom closure libpq từ image nguồn; broker giữ libssl/libcrypto của chính nó.
RUN set -eu; mkdir /pg-runtime; cp -L /usr/local/lib/libpq.so.5 /pg-runtime/libpq.so.5; \
    ldd /usr/local/lib/libpq.so.5 > /tmp/libpq-ldd; \
    awk '$2 == "=>" && $3 ~ /^\/usr\/lib\// && $1 !~ /^lib(ssl|crypto)\.so/ {print $1, $3}' /tmp/libpq-ldd \
    | while read -r name path; do cp -L "$path" "/pg-runtime/$name"; done

FROM compiler AS plugin
COPY --from=libpq /usr/local/include/ /pg-headers/
COPY --from=libpq /pg-runtime/libpq.so.5 /pg-lib/libpq.so
COPY ingress_journal_fixture.c /tmp/ingress_journal_fixture.c
COPY ingress_commit_relay_fixture.c /tmp/ingress_commit_relay_fixture.c
COPY ingress_receipt_client_fixture.c /tmp/ingress_receipt_client_fixture.c
RUN cc -std=c11 -Wall -Wextra -Werror -O2 -fPIC -shared \
    -I /tmp/mosquitto-2.1.4/include -I /pg-headers \
    -o /ingress_journal_fixture.so /tmp/ingress_journal_fixture.c /pg-lib/libpq.so; \
    readelf -h /ingress_journal_fixture.so | grep 'Advanced Micro Devices X86-64'
RUN cc -std=c11 -Wall -Wextra -Werror -O2 -o /ingress_commit_relay_fixture /tmp/ingress_commit_relay_fixture.c
RUN cc -std=c11 -Wall -Wextra -Werror -O2 -I /tmp/mosquitto-2.1.4/include \
    -o /ingress_receipt_client_fixture /tmp/ingress_receipt_client_fixture.c /usr/lib/libmosquitto.so.1

FROM eclipse-mosquitto@sha256:fa12172a051310efe5bcb7a6a11b77bd5faacb82cbacd7742aa758bf024fd8e4
COPY --from=libpq /pg-runtime/ /usr/local/lib/
COPY --from=plugin /ingress_journal_fixture.so /usr/local/lib/ingress_journal_fixture.so
COPY --from=plugin /ingress_commit_relay_fixture /usr/local/bin/ingress_commit_relay_fixture
COPY --from=plugin /ingress_receipt_client_fixture /usr/local/bin/ingress_receipt_client_fixture
RUN set -eu; ldd /usr/local/lib/libpq.so.5 > /tmp/libpq-ldd; \
    ! grep -E '(not found|Error)' /tmp/libpq-ldd; rm /tmp/libpq-ldd
