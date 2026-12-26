# 15 - Microsoft RD Web Access behind the same TOTP

The Microsoft roles stay as they are: RD Web Access, RD Gateway, Connection Broker and Session Host.
A small proxy (oauth2-proxy) in front of them lets a request through only after password + TOTP in
Keycloak. Users work in the Microsoft HTML5 client, in the browser.

![RD Web Access after password and TOTP](media/rdweb-2fa.gif)

*Lab recording, waits shortened ([MP4](media/rdweb-2fa.mp4)).*

```
Browser --https://rds.corp.example--> HAProxy --> oauth2-proxy --> Keycloak: password + TOTP + role
        --same address + cookie-----> HAProxy --> oauth2-proxy --> rds01: /RDWeb, /remoteDesktopGateway --> desktop
```

Pick this variant if you already have, or need, an RDS deployment with collections and RemoteApp. If
you only need a desktop in the browser, [14](14-guacamole.md) is much smaller. The comparison
table is [there](14-guacamole.md#which-rdp-variant-to-pick).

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
export KC_URL=http://10.0.0.10:8080 KC_REALM=corp RDGW_FQDN=rdgw.corp.example
export KC_ADMIN=admin KC_ADMIN_PASSWORD=...     # from your secret store
CLIENT_ID=rdweb REDIRECT_URI=https://rds.corp.example/oauth2/callback \
  ./scripts/keycloak/create-rdgw-client.sh
```

It is the same login flow as in [13](13-rd-gateway.md): TOTP always, access only with the role `rdgw-users`.

## 5. oauth2-proxy and HAProxy

Copy [`config/rdweb/`](../config/rdweb/) to `/etc/rdweb` on the HAProxy host, add the CA as `ca.pem`:

```bash
cd /etc/rdweb
cp .env.example .env && chmod 600 .env          # names, addresses, client and cookie secrets
docker compose up -d && docker logs oauth2-proxy
```

[`config/haproxy/haproxy.cfg`](../config/haproxy/haproxy.cfg) contains the `h_rds` ACL and `be_rdweb`.
The backend is oauth2-proxy, **not** the Windows server.

> **Gotcha - do not redirect or block `/RDWeb/Pages`.** It looks like the old portal that nobody
> needs, but the HTML5 client posts the sign-in to `/RDWeb/Pages/en-US/login.aspx`. Without it the
> client says "Sign in failed. Check if your current environment is correctly configured."

## What was tested

Windows Server 2022 with all roles on one server, web client 2.1.87, oauth2-proxy 7.12, Keycloak
26.7, HAProxy 2.8, Edge.

| Attempt | Result |
| --- | --- |
| Password + TOTP, then the Windows account in the client | desktop in the tab; events 200, 300, 302 in the RD Gateway log |
| `/RDWeb`, the feed, `/remoteDesktopGateway`, `/rpc` without the cookie | redirect to Keycloak |
| Gateway WebSocket and `RDG_OUT_DATA` without the cookie | redirect to Keycloak |
| NTLM with a correct AD password, no TOTP | redirect to Keycloak |
| Forged cookie, forged `X-Forwarded-User` / `-Groups` | redirect to Keycloak |
| HTTPS to the Windows server from another LAN host | blocked by the firewall |

Not tested: RemoteApp, several session hosts, a separate gateway server, Safari and Firefox.

## Know the limits

- **The user signs in twice**, in Keycloak and in the web client. oauth2-proxy does not pass the
  password on, and RD Web does not accept OIDC.
- **The two sign-ins are not tied together.** After TOTP as user A one can sign in to RD Web as user
  B, knowing B's password. The oauth2-proxy and RD Gateway logs show both names.
- **The cookie lives 10 hours** (`OAUTH2_PROXY_COOKIE_EXPIRE`). Disabling a user in Keycloak does not
  end it earlier; disabling the account in AD stops the Windows sign-in.
- The RD Gateway log shows the HAProxy address. The real one is in the HAProxy and oauth2-proxy logs.
- RDP from inside the network is untouched, see [13](13-rd-gateway.md#know-the-limits).
