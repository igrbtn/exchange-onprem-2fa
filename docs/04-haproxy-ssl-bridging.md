# 04 - HAProxy (SSL bridging)

HAProxy terminates TLS with the multi-SAN certificate, routes by Host header to Exchange /
AD FS / Keycloak, and re-encrypts to each backend. L7 mode is what makes the WAF and the
`/common/sso/*` fix possible.

Full config: [../config/haproxy/haproxy.cfg](../config/haproxy/haproxy.cfg). It is a hardened
reference, not a minimal example - review and tune it for your environment.

## Hardening included in the reference config

- **TLS**: TLS 1.2+ only, strong cipher suites, `no-tls-tickets`, HTTP -> HTTPS redirect.
- **Security headers**: HSTS, `X-Frame-Options`, `X-Content-Type-Options`, `Referrer-Policy`,
  `Permissions-Policy`.
- **Version disclosure stripped**: `x-owa-version` (exact Exchange build), `x-feserver` (internal
  CAS hostname), `x-powered-by`, `x-calculatedbetarget`, `x-diaginfo` are removed from responses.
- **Forwarding hygiene**: strips client-supplied `X-Forwarded-*` / `X-Real-Ip` before setting
  its own, so a client cannot spoof source IP or scheme.
- **Method filtering**: denies `TRACE` / `TRACK` / `CONNECT`.
- **Rate limiting**: per-source `http_req_rate` on auth paths (`/owa/auth`, `/adfs/ls`,
  `/realms`) only - never on ActiveSync/MAPI, which generate many legitimate requests.
- **Periphery lockdown**: `/ecp` and `/powershell` restricted to the management network, `/rpc`
  (Outlook Anywhere) to trusted networks, `file://` payloads in query strings denied; AD FS
  WS-Trust Windows-transport denied everywhere, WS-Trust / `updatepassword` / JWKS /
  `federationserverservice.asmx` / `FederationMetadata.xml` / `/adfs/probe` only from trusted
  networks; Keycloak `/admin` tarpitted outside trusted networks and `/health` `/metrics` never
  proxied.
- **One Exchange backend per virtual directory** (OWA, ECP, EAS, Autodiscover, EWS, MAPI, OAB) with
  its own `healthcheck.htm` probe and NTLM-safe connection handling where it matters (see field
  notes below).
- **Health checks** per backend (`/<vdir>/healthcheck.htm`, EAS `HEAD` expecting 401,
  `/adfs/probe` on port 80, KC OIDC discovery) with `inter 5s downinter 2s fall 3 rise 2`.
- **Tarpit** default backend slow-drops unmatched/hostile requests.
- **Stats** bound to `127.0.0.1` only (reach via SSH tunnel), password set out-of-band.

Timeouts are deliberately long (`client`/`server` 1000s, `tunnel` 3600s) - Exchange
long-polling (ActiveSync heartbeat, MAPI/EWS hanging GET) requires it; do not shorten blindly.

## Certificate

Build a PEM (cert chain + private key) for HAProxy from your multi-SAN certificate:

```bash
openssl pkcs12 -in haproxy.pfx -nodes -out /etc/haproxy/certs/lab.pem
chmod 600 /etc/haproxy/certs/lab.pem
```

SAN must cover `mail`, `autodiscover`, `sts`, `kc`, `owa`, `ecp` under your domain.

## Routing

- `Host: sts.corp.example` -> AD FS backend (re-encrypt, SNI `sts.corp.example`).
- `Host: kc.corp.example` -> Keycloak backend (plain `:8080` as deployed in
  [02-adfs-keycloak.md](02-adfs-keycloak.md), add `X-Forwarded-Host`; a commented re-encrypt
  variant is in the config if Keycloak terminates TLS itself).
- `Host: mail/autodiscover.corp.example` -> per-vdir Exchange backends (re-encrypt, SNI
  `mail.corp.example`); the bare root `/` goes to OWA (Exchange redirects it to `/owa`).
- anything else -> tarpit (slow-drop), not a fast 404.

Backends need `sni str(...)` and `check-sni` - AD FS and Exchange http.sys require SNI or
they answer HTTP 400 "Invalid Hostname".

## The `/common/sso/*` fix (remove the 404 flash)

After a successful rich-client login the MSAL/WAM broker navigates to
`sts.corp.example/common/sso/final` - an Azure-AD endpoint AD FS does not have, so IIS returns
404, which flashes in the Outlook popup. The broker only reads the auth code from the URL, so
authentication is not affected; return a blank 200 to hide the flash:

```
http-request return status 200 content-type "text/html" string "<!doctype html><title>ok</title>" \
    if { hdr(host) -i sts.corp.example } { path_beg /common/sso/ }
```

## Coraza WAF hook

The config wires the Coraza SPOE filter and deny rules. The WAF runs DetectionOnly first; see
[05-browser-owa-ecp.md](05-browser-owa-ecp.md) and
[../config/coraza/](../config/coraza/). WAF inspection is scoped to `/owa` and `/ecp` only -
do not inspect the binary MAPI/EAS streams (flood of false positives).

## Validate and reload

```bash
haproxy -c -f /etc/haproxy/haproxy.cfg && systemctl reload haproxy
```

Always validate before reload (the HAProxy rule-ordering warning, "http-request rule placed
after a use_backend rule", means a rule is in the wrong block - fix it, do not ignore it).
Stats page on `127.0.0.1:9000/` - reach it over an SSH tunnel.

## Field notes

Things that cost real hours in production and are baked into the reference config.

- **NTLM / Negotiate need pinned connections.** NTLM authenticates a *connection*, not a
  request: the Type3 response must arrive on the same backend connection that received the 401
  challenge. If the proxy closes or reuses backend connections in between, the Type3 lands on a
  fresh connection (possibly on the other Exchange server) and the client loops on 401. Outlook
  for Mac and EWS integrations then report "unknown user name or bad password" with correct
  credentials. The EWS / MAPI / EAS / Autodiscover backends therefore use
  `option http-keep-alive` + `option prefer-last-server` + `http-reuse never`, and never
  `option http-server-close`. OAuth clients do not care, but there is always some NTLM client
  left (Mac, scanners, line-of-business apps).
- **Root ACL must be exact.** `acl p_root path_beg -i /` matches *every* path; it silently
  routed `/powershell` and all unknown URLs to the OWA backend instead of the tarpit. Use
  `acl p_root path /` (exact match).
- **AD FS behind a plain-HTTP DMZ frontend needs a static SNI.** When an upstream box
  terminates TLS and HAProxy receives plain HTTP, `ssl_fc_sni` is empty. With
  `sni ssl_fc_sni` on the AD FS server line the handshake has no SNI, http.sys drops it, and you
  get random 503s that are hard to reproduce. Always `sni str(sts.corp.example)` (the config
  does this on every backend).
- **Probe AD FS on `/adfs/probe`, port 80, plain HTTP.** It is the supported load-balancer
  probe and keeps working after you disable `IdpInitiatedSignon` (which you should). Probing
  the sign-on page marks the farm down the day you harden it.
- **Extended Protection: leave both products at their defaults.** Exchange EP stays at
  `Require` - OAuth Bearer requests carry no channel-binding token, so bridging does not break
  the modern-auth path ([03-exchange-modern-auth.md](03-exchange-modern-auth.md)). On AD FS keep
  `ExtendedProtectionTokenCheck` at `Allow` and do not raise it to `Require`: that enforces
  channel binding on Windows-integrated auth, which cannot survive an L7 re-encrypting proxy
  (the client's TLS channel ends at HAProxy). The only WIA endpoint that could hit this,
  `windowstransport`, is denied at the proxy anyway.
- **Rate-limit auth paths only.** `/owa/auth`, `/adfs/ls`, `/realms` get 20 requests / 10 s
  per source. ActiveSync and MAPI produce dozens of legitimate requests per minute per device;
  limiting them produces a helpdesk queue, not security.
- **Long timeouts are a feature.** `client`/`server` 1000 s and `tunnel` 3600 s cover EAS
  heartbeat and MAPI/EWS hanging GETs. Shorter values look harmless in a test and then show up
  as Outlook "Disconnected" flickers and phone battery drain in production.
- **Basic auth cannot be fixed at the proxy.** If Exchange still accepts Basic on EAS/EWS,
  HAProxy cannot turn it into modern auth; disable it in the Exchange authentication policy
  (`Set-AuthenticationPolicy -BlockLegacyAuth*`, see
  [03-exchange-modern-auth.md](03-exchange-modern-auth.md)) and only then rely on the proxy rules.
- **Strip version headers.** `x-owa-version` maps the exact Exchange build to applicable CVEs
  in every external scanner report; `x-feserver` leaks the internal CAS name. Dropping them does
  not slow down a determined attacker, but it stops the free intelligence.
- **DMZ variant.** If TLS is terminated upstream, copy `fe_https` into a plain `frontend fe_dmz`
  (template at the end of the frontend section): drop the HTTPS redirect, keep everything else
  identical, keep the static SNI on the backends.
