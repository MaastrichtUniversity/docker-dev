# nginx gateway for the minikube dev cluster

The minikube node (docker driver) and its metallb LoadBalancer IP
(`192.168.49.x`) live on a private Docker bridge that other machines cannot
route to. This container makes the public names reachable from the LAN
(laptop browser, other dev machines) on the normal ports, so no port
suffix is needed in the URL:

```
laptop browser
   |  https://app.mdr.dev.dh.unimaas.nl        (CNAME -> this machine's IP, e.g. 137.120.31.x)
this host:80/443
   |  nginx (TLS terminated here, test-only CA)
minikube metallb LB IP:80
   |  Traefik (Gateway API) routes on the Host header
pods
```

## Setup

`RIT_ENV=dev k8s/bin/dhdev.sh dev-up` does this automatically (TLS
generation if missing, then `up -d`); for manual setup or refresh:

```bash
RIT_ENV=dev k8s/bin/gen-gateway-tls.sh            # CA + leaf with all 13 SANs (dev family)
docker compose -f k8s/gateway-nginx/docker-compose.yml up -d
```

If the metallb LB IP of the `traefik` Service ever changes
(`kubectl -n default get svc traefik`), update `GATEWAY_UPSTREAM` in
`docker-compose.yml` and `up -d` again.

## DNS

The public names (`*.dev.dh.unimaas.nl`) must resolve to **this machine's
LAN IP** — as A records or CNAMEs that end in an A record for that IP.
Until DNS is in place, any client can test with
`curl --resolve <host>:443:<this-ip> https://<host>/`.

On this machine itself, /etc/hosts maps the names to the metallb LB IP
directly (the block printed by `k8s/bin/minikube-traefik.sh`), bypassing
nginx — both paths are fine.

## Trusting the test CA

The leaf cert is self-signed by the dev gateway test CA
(`k8s/tls/gateway/ca.pem`), valid for all 13 public names. Install the CA
into the laptop's trust store (macOS: Keychain Access; Linux: into
`/usr/local/share/ca-certificates` + `update-ca-certificates`; Windows:
Certificates) to get clean green-lock browsing. Alternatively just accept
the browser's certificate warning.

## Notes

- nginx passes the original `Host` header through unchanged; Traefik
  routes on it, so no per-host config is needed.
- The overlay's Gateway/HTTPRoute objects are HTTP-only: TLS for the
  public names is terminated here, not in Traefik.
- `dhdev.sh` (RIT_ENV=local) users on their own machines do not
  need this container: they resolve the `*.local...` names to their own
  minikube's LB IP via /etc/hosts.
