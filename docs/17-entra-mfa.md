# 17 - RDP with Microsoft Entra MFA instead of Keycloak

If your users are already synchronized to Microsoft Entra ID and use Microsoft Authenticator, the
second factor for RDP can come from there. Four entrances were built and tested against one tenant:

| | [A. RD Gateway + NPS](#a-windows-rd-gateway-with-the-nps-extension) | [B. rdpgw](#b-rdpgw) | [C. Guacamole](#c-guacamole) | [D. RD Web + App Proxy](#d-rd-web-through-application-proxy) |
| --- | --- | --- | --- | --- |
| Client | stock mstsc | browser, then mstsc | browser | browser |
| Second factor | Approve / Deny on the phone | Microsoft sign-in page, number matching | same | same |
| Windows password typed | once | in Entra and in Windows | in Entra and in Windows | in Entra and in the portal |
| Conditional Access | no | yes | yes | yes |
| Inbound 443 from the Internet | yes | yes | yes | **no**, outbound connector |
| Windows roles | RD Gateway, separate NPS | none | none | full RDS deployment |

**Which one:** A if people must keep their saved mstsc shortcuts. B or C if you want number matching
and Conditional Access without extra Windows roles. D if you already run RDS and do not want to open ports.

All of them guard the entrance. RDP from inside the LAN still works with a password alone: close
3389 with the firewall, or put the second factor on the server itself. Our in-house agent does that
with Entra ID too, see [16](16-rdp-logon-agent.md#entra-id-instead-of-keycloak).

## What you need

- Entra ID **P1** or P2 for the users (the NPS extension, Application Proxy and Conditional Access need it).
- For A, users synchronized from AD: the extension looks the user up by the AD UPN, so the UPN has to
  be the same in Entra ID. Entra Cloud Sync is enough. If the AD suffix is not a domain verified in the
  tenant, add a suffix that is, and set it on the users.
- A sign-in method registered **before** the first RDP logon. A has no page to register one on.

For B, C and D make a Conditional Access policy: the group of RDP users, the three applications,
grant **Require multifactor authentication**. Without it Entra decides by itself when to ask.

## A. Windows RD Gateway with the NPS extension

![mstsc, one password, then Approve on the phone](media/rdg-entra.gif)

*Lab recording, waits shortened ([MP4](media/rdg-entra.mp4)).*

```
mstsc --443--> RD Gateway --RADIUS--> NPS + Entra MFA extension --https--> Entra ID --push--> phone
                                        +--> AD: password, group
```

1. **RD Gateway:** a server with the RD Gateway role, a trusted certificate, a CAP for the group of
   users and a RAP that lists the servers.
2. **NPS on another server.** Microsoft does not support the extension on the gateway itself, and it
   demands MFA for every RADIUS client of that NPS, so do not put it on an NPS that serves Wi-Fi or VPN.
   Register the NPS in AD (group *RAS and IAS Servers*).
3. **The extension:** install it, then run `AzureMfaNpsExtnConfigSetup.ps1` from
   `C:\Program Files\Microsoft\AzureMfa\Config` and sign in as a Global Administrator.
4. **Push, not codes.** RD Gateway cannot show a field for a code. On the NPS:

   ```powershell
   Set-ItemProperty HKLM:\SOFTWARE\Microsoft\AzureMfa OVERRIDE_NUMBER_MATCHING_WITH_OTP 'FALSE'
   Restart-Service IAS
   ```

5. **Central policy:** RD Gateway Manager -> Properties -> RD CAP Store -> central server running NPS,
   with a shared secret. Add the gateway as a RADIUS client on the NPS and create the same network
   policy there.
6. **Timeout.** The default is 3 seconds, nobody approves that fast. On the gateway, in the NPS console:
   RADIUS server group *TS GATEWAY SERVER GROUP* -> Load Balancing -> 60 seconds in both fields.
7. In the `.rdp` file: `gatewayhostname:s:rdg.corp.example`, `gatewayusagemethod:i:1`,
   `gatewaycredentialssource:i:0`, `promptcredentialonce:i:1`. The last one makes one password serve both.

| Case | Result |
| --- | --- |
| Approve | desktop |
| Deny | refused, NPS event 6273, gateway error 23003 |
| No answer on the phone | no desktop, NPS drops the request (6274) |
| Right password, user not in Entra ID | refused |

> **Approve / Deny is the weakest of these variants.** There is no number to match, so a tired user can
> approve somebody else's logon. Teach people to press Deny when they are not logging on. After no
> answer mstsc may send one more request.

Microsoft's guide: [Integrate RD Gateway with the NPS extension](https://learn.microsoft.com/en-us/entra/identity/authentication/howto-mfa-nps-extension-rdg).

## B. rdpgw

![Microsoft sign-in with number matching, then mstsc](media/rdpgw-entra.gif)

*Lab recording, waits shortened ([MP4](media/rdpgw-entra.mp4)).*

Everything from [13](13-rd-gateway.md) except the Keycloak part. In Entra: **App registrations** ->
New, single tenant, Web redirect URI `https://rdgw.corp.example/callback`, a client secret, delegated
permissions `openid profile email` with admin consent. In `rdpgw.yaml`:

```yaml
OpenId:
  ProviderUrl: https://login.microsoftonline.com/<TENANT_ID>/v2.0
  ClientId: <APPLICATION_ID>
  ClientSecret: CHANGE_ME
```

In `docker-compose.yml` remove `SSL_CERT_FILE`, the `ca.pem` volume and `extra_hosts`: Microsoft has a
public certificate, and `SSL_CERT_FILE` would replace the system bundle. The container needs outbound 443.

> **Gotcha - without assignment the whole tenant gets in.** rdpgw has no group check. Open **Enterprise
> applications** -> the app -> Properties -> **Assignment required: Yes**, and assign the group of RDP users.

Checked: without a sign-in `/connect` leads to Microsoft; mstsc sent straight to the gateway with the
right Windows password but no token is refused.

## C. Guacamole

![RDP in a browser tab after the Microsoft sign-in](media/guac-entra.gif)

*Lab recording, waits shortened ([MP4](media/guac-entra.mp4)).*

Everything from [14](14-guacamole.md) except the Keycloak part. The app registration is as in B, with
redirect URI `https://guac.corp.example/` and **ID tokens** enabled (Authentication -> Implicit grant).
Set **Assignment required** here too. In the compose file:

```yaml
      OPENID_ISSUER: https://login.microsoftonline.com/<TENANT_ID>/v2.0
      OPENID_AUTHORIZATION_ENDPOINT: https://login.microsoftonline.com/<TENANT_ID>/oauth2/v2.0/authorize
      OPENID_JWKS_ENDPOINT: https://login.microsoftonline.com/<TENANT_ID>/discovery/v2.0/keys
      OPENID_CLIENT_ID: <APPLICATION_ID>
      OPENID_USERNAME_CLAIM_TYPE: preferred_username
```

- Remove `OPENID_GROUPS_CLAIM_TYPE` and the trust store options with their volume and `extra_hosts`.
- There are no Keycloak roles here, so [`add-server.sql`](../config/guacamole/add-server.sql), which
  grants a server to the group `rdgw-users`, has nothing to match. In the lab the user was created in
  the Guacamole database under the UPN and got the connection directly.
- The token returns in the URL fragment and is visible in the address bar, as with Keycloak.

## D. RD Web through Application Proxy

![RD Web after the Microsoft sign-in, no inbound ports](media/rdweb-entra.gif)

*Lab recording, waits shortened ([MP4](media/rdweb-entra.mp4)).*

```
Browser --> Entra sign-in + MFA --> Application Proxy <==outbound 443== connector --> rds01: /RDWeb, gateway
```

The RDS deployment is as in [15](15-rd-web-access.md), section 1, without `rdweb-gate`.

1. Install the private network connector (1.5.1975 or later for the HTML5 client) on a server near RDS.
2. Publish **one** application with pre-authentication *Microsoft Entra ID*. RD Web and RD Gateway have to
   be under the same name, and the internal and the external URL have to be **the same**, for example
   `https://rds.corp.example/`. On rds01 this needs a certificate for that name; on the connector
   the name has to resolve to rds01. Translate URLs in headers: on, in the body: off.
3. Point the deployment at the same name:

   ```powershell
   Set-RDDeploymentGatewayConfiguration -GatewayMode Custom -GatewayExternalFqdn rds.corp.example `
     -LogonMethod Password -UseCachedCredentials $true -BypassLocal $false -ConnectionBroker rds01.corp.example -Force
   ```

4. Give **admin consent** to `User.Read` of the application. Without it users pass MFA and stop at
   *Need admin approval*.
5. Assignment required: Yes, and assign the group.
6. Let only the connector reach 443 of rds01.

The portal asks for the Windows password again: Application Proxy does not know it. To have one
sign-in, use [15](15-rd-web-access.md) with Keycloak.

Checked without a sign-in: `/RDWeb`, `/rpc` and `/remoteDesktopGateway` all lead to Microsoft.

Microsoft's guide: [Publish Remote Desktop with Application Proxy](https://learn.microsoft.com/en-us/entra/identity/app-proxy/application-proxy-integrate-with-remote-desktop-services).

## What users will see

- After the first password Entra may offer to improve the account security (**Not now** works) and asks
  *Stay signed in?*. Answer No on a shared PC.
- In B, Edge holds the `.rdp` as a dangerous file: **Keep**, then **Open file**.

## Not tested

- A user of the tenant who is not assigned to the application, in B, C and D.
- An attempt to reach a server outside the allow-list with an Entra token (it was refused with Keycloak in 13).
- RemoteApp, macOS and mobile clients.
- **AD FS with Entra MFA for OWA.** It needs a domain verified in Entra ID and federated with AD FS, which
  an isolated lab domain cannot be.
