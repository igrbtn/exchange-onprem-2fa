# 13 - RD Gateway with the same TOTP

Publish RDP through the same HAProxy + Keycloak stack, with the same second factor users
already have for OWA. No Entra ID, no RADIUS.

This variant is for the stock mstsc client. For RDP in the browser see [14 Guacamole](14-guacamole.md)
and [15 RD Web Access](15-rd-web-access.md).

```
Browser --https://rdgw.corp.example/connect?host=rdsh01...--> HAProxy --> rdpgw
        --> Keycloak: password + TOTP + role check --> .rdp file with a short-lived token

mstsc   --opens the .rdp, WebSocket over 443--> HAProxy --> rdpgw (checks the token)
        --> rdsh01:3389 --> normal Windows sign-in (NLA)
```

The gateway is [rdpgw](https://github.com/bolkedebruin/rdpgw), an open-source implementation of
the RD Gateway protocol (MS-TSGU). It replaces the Windows RD Gateway role; the stock
`mstsc.exe` client is unchanged.

![Sign-in from the link to the server desktop](media/rdgw-2fa.gif)

*Lab recording from a Windows Server 2022 machine outside the domain, waits shortened
([MP4](media/rdgw-2fa.mp4)).*

## Why not the Windows RD Gateway role

The RD Gateway sign-in in mstsc has **no field for a one-time code**. Microsoft says the same in
the [NPS extension guide](https://learn.microsoft.com/en-us/entra/identity/authentication/howto-mfa-nps-extension-rdg).
So the code has to be entered somewhere else, or not at all:

| Option | Second factor | Catch |
| --- | --- | --- |
| **rdpgw + Keycloak** (this guide) | TOTP, in the browser | replaces the Windows role; user starts from a web link, not from a saved mstsc shortcut |
| RD Gateway + NPS -> RADIUS server | push approval only, no codes | needs a push-capable MFA server; Microsoft's own NPS extension needs Entra ID, see [17](17-entra-mfa.md) |
| RD Gateway behind [WAP](10-wap-variant.md) with AD FS pre-authentication | whatever AD FS enforces | the cookie reaches mstsc through the RDS ActiveX control: Internet Explorer or Edge IE mode only. Microsoft [requires pass-through](https://learn.microsoft.com/en-us/windows-server/remote/remote-access/web-application-proxy/publishing-applications-with-sharepoint,-exchange-and-rdg) for RemoteApp and mobile clients |

The first row is this guide, the second was tested with Entra MFA in [17](17-entra-mfa.md). The third
is summarized from vendor documentation.

This variant needs the Keycloak engine ([02](02-adfs-keycloak.md)). AD FS is not in the RDP path,
so it does not combine with [native AD FS TOTP](11-native-adfs-totp.md) as written.

## 1. Name and certificate

- DNS: `rdgw.corp.example` -> HAProxy (`10.0.0.30`).
- Certificate: add `rdgw.corp.example` to the SAN list of the HAProxy certificate, or drop a
  separate PEM next to it. Clients must trust the issuer: mstsc refuses an untrusted gateway
  certificate and offers no way to continue.

## 2. Keycloak: client, login flow, role

```bash
export KC_URL=http://10.0.0.10:8080 KC_REALM=corp RDGW_FQDN=rdgw.corp.example
export KC_ADMIN=admin KC_ADMIN_PASSWORD=...     # from your secret store
./scripts/keycloak/create-rdgw-client.sh
```

[The script](../scripts/keycloak/create-rdgw-client.sh) creates the `rdpgw` OIDC client, the realm
role `rdgw-users` and a login flow bound to this client only:

```
browser-rdgw
  REQUIRED     auth:   SSO cookie   OR   password + OTP (both required)
  CONDITIONAL  deny:   user does NOT have role rdgw-users -> Access denied
```

> **Gotcha - without this flow every Keycloak user gets in.** rdpgw has no group check: anyone
> who can sign in to the realm gets a token for any host in `Hosts`.

> **Gotcha - where the deny step sits.** Put it inside the password form block, as many examples
> do, and it is skipped for users who arrive with an SSO session (they just came from OWA). It
> has to follow the whole cookie-or-password block.

Grant the role to users or, better, to a group mapped from AD. The commands to grant it and to
read the client secret are printed at the end of the script.

SSO also means a user already signed in to OWA through Keycloak is **not asked for a code again**.
To ask every time, set the Cookie step of `browser-rdgw-auth` to `DISABLED`.

Turn on brute force detection for the realm (Realm settings -> Security defenses). It is off in a
new realm, and this page is now a password prompt for RDP on the Internet.

## 3. rdpgw

On the HAProxy host, copy [`config/rdpgw/`](../config/rdpgw/) to `/etc/rdpgw`:

```bash
cd /etc/rdpgw
cp rdpgw.yaml.example rdpgw.yaml      # fill in hosts, client secret, three keys (openssl rand -hex 16)
cp /path/to/internal-ca.pem ca.pem    # CA that issued the Keycloak certificate
chown 1001:1001 rdpgw.yaml && chmod 600 rdpgw.yaml
docker compose up -d && docker logs rdpgw
```

`TLS disabled - rdp gw connections require tls` in the log is expected: HAProxy does the TLS.

Limit where the gateway can go. `Hosts` is the allow-list rdpgw enforces; back it with a firewall
rule that lets this host reach only those RDP servers on 3389.

## 4. HAProxy

[`config/haproxy/haproxy.cfg`](../config/haproxy/haproxy.cfg) already contains the pieces: the
`h_rdgw` host ACL, a deny for `/metrics` and `/tokeninfo` (both unauthenticated in rdpgw), and the
backend with a long `timeout tunnel`.

rdpgw compares the client address at download with the address at connection, so it needs the real
one. The frontend strips the incoming `X-Forwarded-For` and sets its own; rdpgw accepts it only
from `TrustedProxies`.

mstsc on Windows 11 worked with `alpn h2,http/1.1` and `option http-buffer-request` both left on:
it uses HTTP/1.1 WebSocket. The older two-connection HTTP transport was not tested behind
`http-buffer-request`; if an old client hangs while connecting, look there first.

## 5. Use it

Give users one link per server:

```
https://rdgw.corp.example/connect?host=rdsh01.corp.example:3389
```

Password, code, the `.rdp` file downloads, open it, sign in to Windows. The file is good for one
sitting; start from the link next time.

Edge holds the download back with "could harm your device": the user has to press **Keep**, then
**Open file**. Tell users about it in advance.

mstsc warns about an **unknown publisher**, because the file is unsigned. Sign it with a
code-signing or server certificate the clients trust (`Client.SigningCert` and `Client.SigningKey`
in `rdpgw.yaml`) before rolling out, otherwise you train users to click through the warning.
Signing was not tested here.

## What was tested

Windows 11 23H2 and Windows Server 2022 clients, HAProxy 2.8, Keycloak 26.7, rdpgw 3.2.1, Windows Server 2022 target with
NLA. The refusals were tried with a scripted MS-TSGU client, not just by reading the configuration.

| Attempt | Result |
| --- | --- |
| Password + TOTP, open the file in mstsc | desktop |
| Password only | no file |
| Wrong code; same code twice | refused by Keycloak |
| User without `rdgw-users`, fresh login and existing SSO session | `Access denied` |
| `/connect` for a host not in `Hosts` | 400 |
| Tunnel without a token, or with a changed signature | refused |
| Token for host A used for host B (also in `Hosts`) | refused |
| Token used from another IP, also with a forged `X-Forwarded-For` | refused |
| Token replayed later | refused after **6 minutes** |

## Know the limits

- **The `.rdp` file is a credential** for about 6 minutes (5 minutes plus 1 minute of clock
  tolerance) and works repeatedly in that window, from the same public IP. Behind an office NAT
  that means every colleague. The Windows sign-in still stands behind it.
- **The gateway user and the Windows user are not tied together.** Someone with a valid TOTP can
  sign in to the target as any account whose password they know. The second factor proves who
  opened the tunnel, not who logged on. Keep NLA on and restrict RDP rights on the targets.
- **Revocation does not cut live sessions.** Removing the role stops new files only.
- **RDP from inside is untouched.** Users on the LAN can still reach 3389 directly unless you
  firewall it. A second factor on the server itself is described in [16](16-rdp-logon-agent.md).
- No UDP transport, so high-latency links feel slower than with the Windows role.
- macOS, iOS and Android clients were not tested. According to the rdpgw documentation they have
  to open the downloaded file; typing the gateway into the app does not work with OpenID.

## Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| rdpgw exits with `Cannot get oidc provider` | container cannot resolve `kc` or does not trust its CA | `extra_hosts`, `ca.pem` / `SSL_CERT_FILE` in the compose file |
| `Current client ip address X does not match token client ip Y` | client changed address, or rdpgw sees the proxy instead of the client | set `TrustedProxies` to the bridge gateway; for CGNAT see `ClientIpPrefixV4` |
| `token is expired (exp)` | file older than about 6 minutes | download again |
| `Client specified host ... does not match token host` | `full address` edited in the file | download a file for that host |
| `OIDC HandleCallback: unknown state` (HTTP 400) | two `/connect` tabs open in one browser, the second replaced the first | finish the newest tab |
| Tokens stop working after a restart | a key is not exactly 32 characters, so rdpgw generates a new one each start | `openssl rand -hex 16` |
