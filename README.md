# Exchange on-prem 2FA with AD FS + Keycloak (TOTP)

Add real two-factor authentication (TOTP) to **Microsoft Exchange Server on-premises**
without Azure AD / Entra ID. Browser clients (OWA/ECP) and rich clients (Outlook desktop,
macOS/iOS Mail) authenticate through **AD FS**, which delegates the login to an external
identity provider - **Keycloak** - that enforces TOTP. Everything sits behind an
**HAProxy** reverse proxy (SSL bridging) with an optional **Coraza WAF**.

This is a field-tested reference build. It complements Microsoft's
[Enable modern authentication in Exchange Server on-premises](https://learn.microsoft.com/en-us/exchange/plan-and-deploy/post-installation-tasks/enable-modern-auth-in-exchange-server-on-premises)
with the dozen non-obvious gotchas that the official guide leaves out (see
[docs/09-troubleshooting.md](docs/09-troubleshooting.md)).

> Author: **Igor Batin** ([@igrbtn](https://github.com/igrbtn) - [batin.uz](https://batin.uz)).
> Licensed under MIT - attribution required (keep the copyright notice).

---

## Why this exists

Microsoft's cloud story for MFA is Entra ID. On-premises Exchange has **no native MFA**:
OWA forms auth and Basic auth for rich clients are single-factor. The supported path to add
MFA on-prem is *claims/OAuth via AD FS* - but AD FS itself has no built-in TOTP. This project
chains a standards-based IdP (Keycloak) behind AD FS as a **Claims Provider Trust**, so:

- **OWA / ECP** redirect to AD FS -> Keycloak -> password + TOTP.
- **Outlook desktop, EWS, MAPI, EAS, OAB** use OAuth 2.0 -> AD FS -> Keycloak -> password + TOTP.
- No cloud dependency, no per-user Entra licensing, self-hosted TOTP.

## Architecture

```
Client --443/TLS--> HAProxy (SSL bridging, WAF) --re-encrypt--> backends:
    mail / owa / ecp / autodiscover.corp.example -> Exchange
    sts.corp.example                             -> AD FS
    kc.corp.example                              -> Keycloak (TOTP)

AD FS  --Claims Provider Trust (SAML)-->  Keycloak  --LDAP-->  Active Directory
```

The diagram shows the default mode (HAProxy + Keycloak). Both the proxy and the second-factor
engine are swappable - see [Modes and paths](#modes-and-paths).

Three independent enforcement layers:

| Layer | Clients | Mechanism |
| --- | --- | --- |
| 1. Browser | OWA, ECP | WS-Federation claims -> AD FS -> Keycloak -> TOTP |
| 2. WAF | OWA web surface | Coraza + OWASP CRS v4 (DetectionOnly -> On) |
| 3. Rich client | Outlook, EWS, MAPI, EAS, OAB | OAuth 2.0 -> AD FS -> Keycloak -> TOTP |

## Client support matrix

| Protocol | Modern auth | | Client | Modern auth |
| --- | --- | --- | --- | --- |
| MAPI/HTTP | Yes | | Outlook Classic (Win) | Yes |
| EWS | Yes | | macOS Mail | Yes |
| EAS | Yes | | iOS Mail | Yes |
| OAB | Yes | | Outlook New (Win) | Falls back to Basic |
| RPC/HTTP | No | | Outlook iOS/Android | Falls back to Basic |
| IMAP / POP | No | | Gmail app | Falls back to Basic |

Rich-client modern auth on Windows **requires Windows 11 22H2+** (OS-level WAM broker) and
Outlook M365 Apps / 2021 Retail 2304+. See [docs/01-prerequisites.md](docs/01-prerequisites.md).

## Modes and paths

Two independent choices - the **second-factor engine** and the **reverse proxy** - combine
freely. All are field-tested on the same lab.

> **UPN differs from the e-mail address?** The default rules pass the IdP's NameID to Exchange
> as the UPN. If your users sign in by e-mail and `mail` != `userPrincipalName`, see
> [docs/12-upn-email-mismatch.md](docs/12-upn-email-mismatch.md) (AD FS resolves the address to
> UPN + SID).

### Second-factor engine (how TOTP is enforced)

| Mode | How | External components | Guide |
| --- | --- | --- | --- |
| **Keycloak** (external IdP) | AD FS delegates auth to Keycloak (SAML CPT); Keycloak enforces TOTP | a Keycloak server | [02](docs/02-adfs-keycloak.md) |
| **Native AD FS TOTP** | AD FS does the AD password + TOTP itself via an MFA adapter (adfsmfa); no external IdP, no SAML | none (AD attribute storage) | [11](docs/11-native-adfs-totp.md) |

### Reverse proxy (how clients reach the backends)

| Path | Notes | Guide |
| --- | --- | --- |
| **HAProxy** (default) | Linux, SSL bridging, Coraza WAF, security headers, rate limiting, per-vdir Exchange backends with NTLM-safe pinning, AD FS endpoint lockdown; handles the OWA WebSocket. Field notes from production in the guide | [04](docs/04-haproxy-ssl-bridging.md) |
| **AD FS WAP** | Microsoft's native AD FS proxy on Windows; no WAF; **browser OWA hangs on the notification WebSocket** - front OWA with HAProxy | [10](docs/10-wap-variant.md) |
| **Hybrid** | HAProxy in front of WAP - keeps the WAF + WebSocket handling and the supported AD FS proxy | [10](docs/10-wap-variant.md) |

### RDP with the same second factor

[13-rd-gateway.md](docs/13-rd-gateway.md) publishes RDP through the same HAProxy + Keycloak:
the user passes password + TOTP in the browser and opens the downloaded `.rdp` in the stock mstsc.
Uses the open-source rdpgw instead of the Windows RD Gateway role, which cannot prompt for a code.

[![RD Gateway sign-in with a password and a one-time code](docs/media/rdgw-2fa.gif)](docs/media/rdgw-2fa.mp4)

*Lab recording, waits shortened. Click for the [MP4](docs/media/rdgw-2fa.mp4).*

[14-guacamole.md](docs/14-guacamole.md) runs the same RDP session **inside the browser**, without mstsc
and without a file to download. The name on the server is taken from Keycloak, so the user who
passed TOTP is the user who logs on.

[![RDP in a browser tab after a password and a one-time code](docs/media/guac-2fa.gif)](docs/media/guac-2fa.mp4)

[15-rd-web-access.md](docs/15-rd-web-access.md) puts the **Microsoft RD Web Access and RD Gateway roles**
behind the same TOTP. One sign-in with name, password and code opens the portal and the Windows session
in the Microsoft HTML5 client; mstsc from outside is refused.

[![RD Web Access after one sign-in with a one-time code](docs/media/rdweb-2fa.gif)](docs/media/rdweb-2fa.mp4)

[16-rdp-logon-agent.md](docs/16-rdp-logon-agent.md) puts TOTP **on the server's own RDP logon**, so it also
covers connections from inside the LAN: mstsc asks for name and password, the server only for the code.
This one is an **in-house agent that is not published**; the page describes how it works and its limits.

[![mstsc with name and password, then a one-time code on the server](docs/media/rdp-agent-2fa.gif)](docs/media/rdp-agent-2fa.mp4)

[17-entra-mfa.md](docs/17-entra-mfa.md) does the same with **Microsoft Entra MFA** instead of Keycloak:
the Windows RD Gateway with the NPS extension (Approve on the phone), rdpgw and Guacamole with the
Microsoft sign-in page, and RD Web through Application Proxy without inbound ports.

[![mstsc through RD Gateway with Approve in Microsoft Authenticator](docs/media/rdg-entra.gif)](docs/media/rdg-entra.mp4)

With Entra ID the in-house agent asks for the code from Microsoft Authenticator
[right on the server](docs/16-rdp-logon-agent.md#entra-id-instead-of-keycloak), without a gateway:

[![mstsc, then a code from Microsoft Authenticator on the server](docs/media/rdp-agent-entra.gif)](docs/media/rdp-agent-entra.mp4)

### Which to pick

- **Fastest working baseline:** HAProxy + Keycloak - follow [02](docs/02-adfs-keycloak.md) -> [08](docs/08-keycloak-login-theme.md).
- **No external IdP:** HAProxy + Native AD FS TOTP - do the Exchange/proxy setup ([03](docs/03-exchange-modern-auth.md)-[05](docs/05-browser-owa-ecp.md)) then [11](docs/11-native-adfs-totp.md) instead of the Keycloak steps.
- **Microsoft-native proxy:** WAP + either engine - [10](docs/10-wap-variant.md). Because browser OWA hangs on WAP's WebSocket, use the **hybrid** (HAProxy in front) for the OWA path; rich clients (Outlook/EAS) work on WAP directly.

## Repository layout

```
docs/     step-by-step guides (00..17), media/ with the RDP demos
scripts/  PowerShell (AD FS, Exchange, client, WAP, adfs-mfa) + Keycloak helpers
config/   HAProxy, Coraza WAF, rdpgw, Guacamole, sign-in page for RD Web, Keycloak login theme (templates)
```

## Quick start

This is the default path (HAProxy + Keycloak). For the other modes, see [Modes and paths](#modes-and-paths) above.

1. Read [docs/00-overview.md](docs/00-overview.md) and [docs/01-prerequisites.md](docs/01-prerequisites.md).
2. Second-factor engine - pick one: **Keycloak** [docs/02-adfs-keycloak.md](docs/02-adfs-keycloak.md), or **native AD FS TOTP** [docs/11-native-adfs-totp.md](docs/11-native-adfs-totp.md) (no external IdP).
3. Enable modern auth on Exchange: [docs/03-exchange-modern-auth.md](docs/03-exchange-modern-auth.md).
4. Put a reverse proxy in front: [docs/04-haproxy-ssl-bridging.md](docs/04-haproxy-ssl-bridging.md) (HAProxy) or [docs/10-wap-variant.md](docs/10-wap-variant.md) (AD FS WAP / hybrid).
5. Wire browser 2FA (OWA/ECP): [docs/05-browser-owa-ecp.md](docs/05-browser-owa-ecp.md).
6. Wire rich-client 2FA (Outlook): [docs/06-rich-client-outlook.md](docs/06-rich-client-outlook.md).
7. Mobile EAS + Keycloak theming: [docs/07-eas-mobile.md](docs/07-eas-mobile.md), [docs/08-keycloak-login-theme.md](docs/08-keycloak-login-theme.md).
8. Optional, RDP through the same 2FA: [docs/13-rd-gateway.md](docs/13-rd-gateway.md) (mstsc) or [docs/14-guacamole.md](docs/14-guacamole.md) (browser) or [docs/15-rd-web-access.md](docs/15-rd-web-access.md) (Microsoft RDS). For connections from inside the LAN see [docs/16-rdp-logon-agent.md](docs/16-rdp-logon-agent.md) (in-house agent, description only). With Entra ID instead of Keycloak: [docs/17-entra-mfa.md](docs/17-entra-mfa.md).
9. When something breaks: [docs/09-troubleshooting.md](docs/09-troubleshooting.md) (+ the per-variant troubleshooting in [10](docs/10-wap-variant.md)/[11](docs/11-native-adfs-totp.md)).

## Naming convention used in docs

The guides use placeholder names - substitute your own:

| Placeholder | Meaning | Example |
| --- | --- | --- |
| `corp.example` | AD DNS domain | your AD forest |
| `CORP` | NetBIOS domain | your NetBIOS name |
| `sts.corp.example` | AD FS service FQDN | |
| `kc.corp.example` | Keycloak FQDN | |
| `mail.corp.example` | Exchange namespace | |
| `rdgw.corp.example` | RD Gateway FQDN (optional) | |
| `guac.corp.example` | Guacamole FQDN (optional) | |
| `rds.corp.example` | RD Web Access FQDN (optional) | |
| `rdg.corp.example` | Windows RD Gateway FQDN for Entra MFA (optional) | |
| `10.0.0.x` | example IPs | your subnet |

Passwords, thumbprints, and client secrets are always placeholders like
`<STRONG_PASSWORD>` / `<THUMBPRINT>`. **Never commit real secrets.**

## Status

Validated end-to-end: OWA/ECP browser TOTP, Coraza WAF on OWA, Outlook Classic modern auth
(MAPI + EWS OAuth), macOS/iOS Mail EAS, RD Gateway TOTP with mstsc on Windows 11, RDP in the browser with Guacamole and with Microsoft RD Web Access, TOTP at the RDP logon with the in-house agent, Entra MFA for RD Gateway, rdpgw, Guacamole, RD Web and the in-house agent. Contributions and issues welcome.

## License

MIT (c) 2026 Igor Batin. Attribution required - keep the copyright notice. See [LICENSE](LICENSE).
