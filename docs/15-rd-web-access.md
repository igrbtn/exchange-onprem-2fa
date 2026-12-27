# 15 - Microsoft RD Web Access behind the same TOTP

The Microsoft roles stay as they are: RD Web Access, RD Gateway, Connection Broker and Session Host.
Users enter name, password and one-time code **once**. Keycloak checks all three, and the same account
is passed on to the Microsoft HTML5 client and to the Windows session.

![RD Web Access after one sign-in with TOTP](media/rdweb-2fa.gif)

*Lab recording, waits shortened ([MP4](media/rdweb-2fa.mp4)).*

```
Browser --https://rds.corp.example/gate/--> HAProxy --> rdweb-gate --> Keycloak: password + TOTP
        <-- signed cookie
        --same address + cookie--> HAProxy (checks the cookie) --> rds01: /RDWeb, /remoteDesktopGateway
```

`rdweb-gate` is a small sign-in page from this repository ([`config/rdweb/gate/`](../config/rdweb/gate/)).
Why not the normal Keycloak page: OIDC never hands the password over, and the Microsoft client needs it
for RD Gateway and for the Windows logon. With a Keycloak redirect users have to type it twice.

Pick this variant if you already have, or need, an RDS deployment with collections and RemoteApp. If
you only need a desktop in the browser, [14](14-guacamole.md) is much smaller. The comparison
table is [there](14-guacamole.md#which-rdp-variant-to-pick). With Entra MFA and no inbound ports:
[17](17-entra-mfa.md#d-rd-web-through-application-proxy).

> **Only the browser client works from outside.** The 2FA result is a cookie. The browser sends it
> with the portal pages and with the gateway WebSocket. mstsc and the Remote Desktop apps open
> the gateway connection themselves, without the cookie, and are refused. For mstsc use [13](13-rd-gateway.md).

## 1. RDS deployment

One server is enough for a start. Run on the server, as a domain administrator:

```powershell
Install-WindowsFeature RDS-RD-Server,RDS-Connection-Broker,RDS-Web-Access,RDS-Gateway -IncludeManagementTools -Restart

$b = 'rds01.corp.example'; $f = 'rds.corp.example'
New-RDSessionDeployment -ConnectionBroker $b -WebAccessServer $b -SessionHost $b
New-RDSessionCollection -CollectionName 'Office Desktop' -SessionHost $b -ConnectionBroker $b
Set-RDSessionCollectionConfiguration -CollectionName 'Office Desktop' -UserGroup 'CORP\RDP-Users' -ConnectionBroker $b
Add-RDServer -Server $b -Role RDS-GATEWAY -ConnectionBroker $b -GatewayExternalFqdn $f
Set-RDDeploymentGatewayConfiguration -GatewayMode Custom -GatewayExternalFqdn $f `
  -LogonMethod Password -UseCachedCredentials $true -BypassLocal $false -ConnectionBroker $b -Force
```

These cmdlets are slow, several minutes each. That is not a hang.

Certificate: both names (`rds.corp.example` and `rds01.corp.example`) in the SAN, trusted by the
clients, set for all four roles:

```powershell
$p = Read-Host 'PFX password' -AsSecureString
'RDGateway','RDWebAccess','RDPublishing','RDRedirector' | ForEach-Object {
  Set-RDCertificate -Role $_ -ImportPath C:\temp\rds.pfx -Password $p -ConnectionBroker $b -Force }
```

RDS CALs: the web client needs **per-user** licensing.

## 2. HTML5 client

`Install-Module` asks you to accept the Microsoft licence terms. `broker.cer` is the public part of
the certificate from step 1.

```powershell
Install-Module RDWebClientManagement
Install-RDWebClientPackage
Import-RDWebClientBrokerCert C:\temp\broker.cer
Publish-RDWebClientPackage -Type Production -Latest
Set-RDWebClientDeploymentSetting -Name LaunchResourceInBrowser $true
```

The last line removes the choice "download the .rdp file", which would not work through the proxy.

## 3. Close the direct path

The Windows server must answer HTTPS **only to HAProxy**. Otherwise anyone on the LAN opens RD Web
and RD Gateway without TOTP:

```powershell
Get-NetFirewallRule -Direction Inbound -Enabled True -Action Allow | Where-Object {
  $p = $_ | Get-NetFirewallPortFilter
  $p.Protocol -in 'TCP','UDP' -and ($p.LocalPort -contains '80' -or $p.LocalPort -contains '443' -or $p.LocalPort -contains '3391')
} | Set-NetFirewallRule -RemoteAddress 10.0.0.30
```

3391/UDP is the gateway's UDP transport. It does not pass the proxy, so do not publish it.

## 4. Keycloak

```bash
export KC_URL=http://10.0.0.10:8080 KC_REALM=corp
export KC_ADMIN=admin KC_ADMIN_PASSWORD=...     # from your secret store
CLIENT_ID=rdweb-gate ./scripts/keycloak/create-otp-grant-client.sh
```

The script creates a direct-grant flow with password and OTP both REQUIRED, and a client bound to it.
Access needs the realm role `rdgw-users`, as in [13](13-rd-gateway.md); create the role there or by hand.
Turn on brute force detection in the realm.

## 5. Sign-in page and HAProxy

Copy [`config/rdweb/`](../config/rdweb/) to `/etc/rdweb` on the HAProxy host. Add `ca.pem` with the issuing CAs of
**both** certificates, Keycloak's public one and the one of the RDS server:

```bash
cd /etc/rdweb
cp .env.example .env && chmod 600 .env          # names, addresses, client secret
openssl genrsa -out gate.key 2048               # signs the cookie
openssl rsa -in gate.key -pubout -out /etc/haproxy/certs/rdweb-gate.pub.pem
chown 10001 gate.key && chmod 400 gate.key
docker compose up -d --build && docker logs rdweb-gate

sed -i 's/#RDWEB //' /etc/haproxy/haproxy.cfg   # turn on the RD Web rules
haproxy -c -f /etc/haproxy/haproxy.cfg && systemctl reload haproxy
```

[`config/haproxy/haproxy.cfg`](../config/haproxy/haproxy.cfg) contains the rules (needs HAProxy 2.5+).
Without a valid cookie only `/gate/` is reachable. HAProxy checks the RS256 signature, the audience and
the expiry itself, on every request.

How the account gets into the Microsoft client: the page puts it into the tab's `sessionStorage`, and
`sso.js`, added to the client page, removes it at once, fills in the client's form and submits it. After a
page reload the client asks for the Windows password again, without the code.

> **Gotcha - do not redirect or block `/RDWeb/Pages`.** It looks like the old portal that nobody
> needs, but the HTML5 client posts the sign-in to `/RDWeb/Pages/en-US/login.aspx`. Without it the
> client says "Sign in failed. Check if your current environment is correctly configured."

> **Gotcha - Keycloak answers 500 to a user without an enrolled authenticator** if the password is
> correct. The page gives the same reply as for a wrong password, otherwise it would confirm guesses.

## What was tested

Windows Server 2022 with all roles on one server, web client 2.1.87, Keycloak 26.7, HAProxy 2.8, Edge.

| Attempt | Result |
| --- | --- |
| Name, password, code once | portal, then the desktop, no further prompts |
| `/RDWeb`, the feed, the client without the cookie | redirect to the sign-in page |
| `/remoteDesktopGateway`, `/rpc`, `RDG_OUT_DATA` without the cookie | 403 |
| NTLM with a correct AD password, no code | 403 |
| Correct password with a wrong code, or no authenticator enrolled | refused, same reply |
| The same one-time code a second time | refused |
| 40 parallel sign-ins from one address | 10 checked, the rest 429 |
| Cookie: expired, without expiry, other audience, other key, changed, `alg: none`, HS256 with the public key | 403 |
| Path traversal through `/gate/` | 403 or 404 |
| Sign-in request from another origin | 400 |
| HTTPS to the Windows server from another LAN host | blocked by the firewall |

Not tested: RemoteApp, several session hosts, a separate gateway server, Safari and Firefox, and mstsc
itself (only its gateway request).

## Know the limits

- **The password goes through this page**, not only through Keycloak. It is not stored or logged, but the
  HAProxy host becomes as sensitive as Keycloak.
- **Sign-in is separate from OWA.** There is no Keycloak SSO session, and users enroll the authenticator
  elsewhere, for example at the first OWA sign-in.
- **`sso.js` depends on the markup of the Microsoft client.** If an update changes it, the client shows its
  own form and users type the Windows account by hand; the second factor still holds. Test after
  `Publish-RDWebClientPackage`.
- **The cookie does not limit the Windows account.** The page always passes on the account that passed
  TOTP, but someone with a valid cookie can sign in to RD Web by hand as another user, knowing that
  user's password.
- **The cookie lives 10 hours** (`COOKIE_HOURS`) and cannot be revoked one by one. Disabling the account
  in AD stops the Windows sign-in. To end all cookies, make a new `gate.key` **and** its public part as in
  step 5, reload HAProxy and run `docker compose restart`.
- **Signing out of the Microsoft client leaves the cookie.** On a shared computer close the browser or open
  `/gate/logout`.
- The limit of failed attempts (10 in 5 minutes per address) is in memory and is reset by a restart.
  HAProxy also limits `/gate/login` to 20 requests in 10 seconds.
- The RD Gateway log shows the HAProxy address. The real one is in the HAProxy and rdweb-gate logs.
- RDP from inside the network is untouched, see [13](13-rd-gateway.md#know-the-limits).
