#!/usr/bin/env bash
# Generates test-only TLS material for the host nginx gateway
# (k8s/gateway-nginx/): a small CA plus one leaf whose SANs cover all 13
# public hostnames of the selected RIT_ENV family (default 'dev') - i.e.
# the Gateway/HTTPRoute hosts in k8s/overlays/<env>/gateway.yaml. The
# gateway terminates TLS for those names on the dev server's host ports
# 80/443 and forwards plaintext to minikube's Traefik LoadBalancer.
#
# Install the CA ($OUT/ca.pem) into the trust store of any machine that
# should see the names as trusted (e.g. the laptop).
#
# Usage: k8s/bin/gen-gateway-tls.sh [output-dir]   (default: k8s/tls/gateway)
#        RIT_ENV=<env> k8s/bin/gen-gateway-tls.sh  (default: dev)
set -euo pipefail

cd "$(dirname "$0")/../.."
OUT="${1:-k8s/tls/gateway}"
RIT_ENV=${RIT_ENV:-dev}
mkdir -p "$OUT"

# Keep in sync with the listener hostnames in k8s/overlays/<env>/gateway.yaml
# and k8s/bin/minikube-traefik.sh.
HOSTS=(
  "app.mdr.${RIT_ENV}.dh.unimaas.nl"
  "elastic.${RIT_ENV}.dh.unimaas.nl"
  "download.${RIT_ENV}.dh.unimaas.nl"
  "upload.${RIT_ENV}.dh.unimaas.nl"
  "mdr.${RIT_ENV}.dh.unimaas.nl"
  "epicpid.${RIT_ENV}.dh.unimaas.nl"
  "help.mdr.${RIT_ENV}.dh.unimaas.nl"
  "helpbackend.${RIT_ENV}.dh.unimaas.nl"
  "${RIT_ENV}.dh.unimaas.nl"
  "keycloak.${RIT_ENV}.dh.unimaas.nl"
  "auth.${RIT_ENV}.dh.unimaas.nl"
  "admin.${RIT_ENV}.dh.unimaas.nl"
  "admintoolsbackend.${RIT_ENV}.dh.unimaas.nl"
)
SAN=""
for h in "${HOSTS[@]}"; do SAN+="DNS:$h,"; done
SAN=${SAN%,}

CA_SUBJ="/O=DataHub Maastricht/OU=gateway-dev/CN=DataHub gateway dev test CA"

if [[ ! -f "$OUT/ca.key" ]]; then
    echo "INFO: generating CA"
    openssl genrsa -out "$OUT/ca.key" 2048
    # keyUsage is REQUIRED: Python >= 3.10 default SSL contexts enable
    # X509_STRICT, which rejects CA certs without keyCertSign, and a full
    # chain check requires the CA to carry a subjectKeyIdentifier and the
    # leaves an authorityKeyIdentifier ('Missing Authority Key Identifier').
    openssl req -x509 -new -nodes -key "$OUT/ca.key" -sha256 -days 3650 \
        -subj "$CA_SUBJ" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -addext "subjectKeyIdentifier=hash" \
        -out "$OUT/ca.pem"
else
    echo "INFO: reusing existing CA ($OUT/ca.key)"
fi

# The leaf is regenerated on every run (test-only; switching RIT_ENV swaps
# the whole SAN set). Browsers/clients trust the CA, not the leaf.
echo "INFO: leaf with ${#HOSTS[@]} SANs ($RIT_ENV family)"
openssl req -new -newkey rsa:2048 -nodes -keyout "$OUT/gateway.key" \
    -subj "/O=DataHub Maastricht/OU=gateway-dev/CN=${HOSTS[0]}" -out "$OUT/gateway.csr"
openssl x509 -req -in "$OUT/gateway.csr" \
    -CA "$OUT/ca.pem" -CAkey "$OUT/ca.key" -CAcreateserial \
    -days 3650 -sha256 \
    -extfile <(printf 'subjectAltName=%s\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nauthorityKeyIdentifier=keyid' "$SAN") \
    -out "$OUT/gateway.crt"
rm -f "$OUT/gateway.csr"

echo "OK: TLS material in $OUT/"
ls -1 "$OUT"
