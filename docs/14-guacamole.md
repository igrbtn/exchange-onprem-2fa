# 14 - RDP in the browser with Apache Guacamole

The whole RDP session runs in a browser tab. Users sign in to Keycloak with password + TOTP, the
same as in [13](13-rd-gateway.md), but there is no mstsc and no `.rdp` file to hand out.

![RDP in a browser tab after password and TOTP](media/guac-2fa.gif)

*Lab recording, waits shortened ([MP4](media/guac-2fa.mp4)).*

```
Browser --https://guac.corp.example--> HAProxy --> Guacamole --> Keycloak: password + TOTP + role
        --WebSocket, same address----> HAProxy --> Guacamole --> guacd --> rdsh01:3389 (NLA)
```

## Which RDP variant to pick

| | [13 rdpgw](13-rd-gateway.md) | **14 Guacamole** | [15 RD Web Access](15-rd-web-access.md) |
| --- | --- | --- | --- |
| Client | stock mstsc | browser | browser |
| Windows roles needed | none | none | full RDS deployment |
| RDS CALs | as usual | as usual | as usual, per user |
| Password typed | in Keycloak and in Windows | in Keycloak and in Windows | once |
| User is limited to their own account | no | name is filled in by Keycloak | the page passes on the same account |
| Several monitors, USB, best performance | yes | no | no |

All three guard the entrance from outside. For RDP from inside the LAN see [16](16-rdp-logon-agent.md),
an in-house agent on the server.
With Entra MFA instead of Keycloak: [17](17-entra-mfa.md).

## 1. Name and certificate

`guac.corp.example` -> HAProxy, and a certificate for that name, as in [13](13-rd-gateway.md).

## 2. Keycloak

```bash
export KC_URL=http://10.0.0.10:8080 KC_REALM=corp RDGW_FQDN=rdgw.corp.example
export KC_ADMIN=admin KC_ADMIN_PASSWORD=...     # from your secret store
CLIENT_ID=guacamole IMPLICIT=true REDIRECT_URI=https://guac.corp.example/ \
  ./scripts/keycloak/create-rdgw-client.sh
```

The client uses the login flow from [13](13-rd-gateway.md): TOTP always, and access only with the
role `rdgw-users`. The script also passes the realm roles to the application as `groups`.

Guacamole 1.6 supports only the OpenID **implicit flow**: Keycloak returns the token in the URL
fragment. It is not sent to HAProxy or written to its logs, but it is visible in the address bar and
stays in the browser history. Keep the token lifetime short.

## 3. Guacamole

Copy [`config/guacamole/`](../config/guacamole/) to `/etc/guacamole` on the HAProxy host:

```bash
cd /etc/guacamole
cp .env.example .env && chmod 600 .env          # names, addresses, database password
IMG=guacamole/guacamole:1.6.0

# schema only, WITHOUT the script that creates guacadmin
docker run --rm --entrypoint cat $IMG \
  /opt/guacamole/extensions/guacamole-auth-jdbc/postgresql/schema/001-create-schema.sql > 001-create-schema.sql

# Java trust store with the CA that issued the Keycloak certificate
docker run --rm -u 0 --entrypoint keytool -v "$PWD:/out" $IMG -importcert -noprompt -alias ca \
  -file /out/ca.pem -keystore /out/trust.p12 -storetype PKCS12 -storepass changeit
chmod 644 001-create-schema.sql trust.p12

docker compose up -d && docker logs guacamole
```

> **Gotcha - the default admin walks around 2FA.** `EXTENSION_PRIORITY: openid` hides the login
> form, but `POST /api/tokens` still checks user names and passwords from the database. The
> documented setup script creates `guacadmin` / `guacadmin` there. That is why only the first schema
> file is loaded. Never create database users with a password.

Publish a server to everyone with the role (repeat for each server):

```bash
docker exec guac-db pg_dump -U guacamole guacamole > guacamole-$(date +%F).sql
docker exec -i guac-db psql -U guacamole -d guacamole -v ON_ERROR_STOP=1 \
  -v name=rdsh01 -v host=rdsh01.corp.example < add-server.sql
```

The user name on the server is taken from Keycloak, so the person who passed TOTP is the person who
logs on; only the Windows password is asked for. This closes the gap described at the end of
[13](13-rd-gateway.md). It needs `preferred_username` in Keycloak to be the AD UPN.

A user with exactly one server lands in it right after the code, without a list.

## 4. HAProxy

[`config/haproxy/haproxy.cfg`](../config/haproxy/haproxy.cfg) contains the `h_guac` ACL and `be_guac`.
A long `timeout tunnel` matters here too, the session is one WebSocket.

## What was tested

Guacamole 1.6.0, Keycloak 26.7, HAProxy 2.8, Edge on Windows Server 2022, target Windows Server
2022 with NLA.

| Attempt | Result |
| --- | --- |
| Password + TOTP, then the Windows password | desktop in the tab |
| `guacadmin` / `guacadmin` over the API | 403 |
| Correct AD password over the API, no TOTP | 403 |
| Unsigned, forged `id_token` | 403 |
| WebSocket tunnel without a session | closed, status 769 (unauthorized) |
| Client address in the Guacamole log | the real one |

## Know the limits

- **The user types the domain password twice**: in Keycloak and for the server. Guacamole does not
  get the password from Keycloak.
- `cert-tofu` accepts the server certificate on first connection and remembers it only until the
  container is recreated. For production, issue RDP certificates from your CA and pin
  `cert-fingerprints`.
- File transfer and recording are off in this configuration. The clipboard works if the browser
  allows it.
- RDP from inside the network is untouched, see [13](13-rd-gateway.md#know-the-limits).
