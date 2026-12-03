#!/bin/bash
set -e

# The demo deployment mounts its existing HTTPS certificate and key here.
if [[ -f /etc/x509/https/tls.crt && -f /etc/x509/https/tls.key ]]; then
    export KC_HTTPS_CERTIFICATE_FILE=/etc/x509/https/tls.crt
    export KC_HTTPS_CERTIFICATE_KEY_FILE=/etc/x509/https/tls.key
fi

rm -f /tmp/dh_import_state
/tmp/import.sh &
exec /opt/keycloak/bin/kc.sh "$@"
