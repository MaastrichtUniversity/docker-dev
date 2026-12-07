FROM ghcr.io/jqlang/jq:1.8.2 AS jq
FROM quay.io/keycloak/keycloak:26.8.2 AS keycloak

FROM registry.access.redhat.com/ubi9/ubi:9.9 AS sqlite-update
# Update the RPM database and libraries together. SQLite uses the existing system library path.
RUN --mount=from=keycloak,source=/var/lib/rpm,target=/base-rpmdb \
    mkdir -p /patched/var/lib/rpm /patched/usr/lib64 \
    && cp -a /base-rpmdb/. /patched/var/lib/rpm/ \
    && dnf -y --installroot=/patched --releasever=9 --setopt=reposdir=/etc/yum.repos.d \
        --setopt=tsflags=noscripts,notriggers upgrade sqlite-libs

FROM keycloak
COPY --from=sqlite-update /patched/var/lib/rpm/ /var/lib/rpm/
COPY --from=sqlite-update /patched/usr/lib64/ /usr/lib64/

# Keep the filename referenced by the Quarkus classpath while updating its contents.
ADD --chmod=0644 --checksum=sha256:b530942257fb935f8b2cfaa5f8eb5bd59c555fd8e8d01b8ce98912e077ea606c https://repo.maven.apache.org/maven2/com/google/guava/guava/33.7.2-jre/guava-33.7.2-jre.jar /opt/keycloak/lib/lib/main/com.google.guava.guava-33.6.0-jre.jar

# Baked in for k8s (docker compose bind-mounted these instead):
# the entrypoint startup.sh runs import.sh, which imports realm/users.
COPY ./realm-export.json /tmp/realm-export.json
COPY ./users.json /tmp/users.json
COPY --chmod=0755 ./import.sh /tmp/import.sh
COPY ./datahub-keycloak-theme /opt/keycloak/themes/datahub

COPY --from=jq /jq /usr/local/bin/jq
COPY --chmod=0755 dh_is_ready.sh /dh_is_ready.sh
COPY --chmod=0755 startup.sh /opt/keycloak/startup.sh

ENTRYPOINT ["/opt/keycloak/startup.sh"]
CMD ["start-dev"]
