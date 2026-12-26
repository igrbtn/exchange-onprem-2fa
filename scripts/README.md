# Scripts

All scripts are parameterized with placeholder defaults (`corp.example`, `CORP`, `sts...`).
Edit the parameters (or pass them) for your environment. **No secrets are stored in any
script** - credentials come from your secret store / env vars at runtime.

Run order:

| Step | Script | Where |
| --- | --- | --- |
| 1 | `keycloak/create-saml-client.sh` | host with kcadm |
| 2 | `adfs/setup-claims-provider-trust.ps1` | AD FS server |
| 3 | `exchange/configure-modern-auth.ps1` | Exchange (EMS) |
| 4 | `adfs/add-application-group-outlook.ps1` | AD FS server |
| 5 | `adfs/add-relying-party-owa-ecp.ps1` | AD FS server |
| 6 | `exchange/configure-owa-ecp-adfs.ps1` | Exchange (EMS) |
| 7 | `client/enable-modern-auth-client.ps1` | Windows 11 client |

Optional, instead of the rules from step 5 when the UPN differs from the e-mail address
(see [../docs/12-upn-email-mismatch.md](../docs/12-upn-email-mismatch.md)):
`adfs/set-owa-ecp-claims-ad-lookup.ps1` on the AD FS server - replaces the OWA/ECP issuance
rules with an AD lookup (by `mail` by default), backs up the current rules, `-DebugRule` shows
the incoming claims in the token.

PowerShell scripts assume the AD FS module / Exchange Management Shell is available. The shell
script needs `kcadm.sh` on PATH and Keycloak admin credentials in environment variables.

Optional, RDP through the same 2FA (see [../docs/13-rd-gateway.md](../docs/13-rd-gateway.md)):
`keycloak/create-rdgw-client.sh` - OIDC client, role `rdgw-users` and the login flow that enforces it.
The same script creates the client for [14](../docs/14-guacamole.md) (`CLIENT_ID`, `REDIRECT_URI`, `IMPLICIT`).
`keycloak/create-otp-grant-client.sh` - client for the RD Web sign-in page, see [15](../docs/15-rd-web-access.md).

## WAP variant (alternative to HAProxy)

If you use AD FS Web Application Proxy instead of HAProxy (see
[../docs/10-wap-variant.md](../docs/10-wap-variant.md)), run these on the WAP server (workgroup)
and the AD FS server:

| Step | Script | Where |
| --- | --- | --- |
| a | `wap/import-certs.ps1` | WAP server |
| b | `wap/install-wap.ps1` | WAP server |
| c | `wap/publish-apps.ps1` | WAP server |
| d | `wap/harden-wap-schannel.ps1` (then reboot) | WAP server |
| e | `wap/harden-adfs.ps1` | AD FS server |

## Native AD FS TOTP variant (no external IdP)

To use a native AD FS MFA adapter (adfsmfa) instead of Keycloak (see
[../docs/11-native-adfs-totp.md](../docs/11-native-adfs-totp.md)), after installing the adfsmfa MSI:

| Step | Script | Where | Note |
| --- | --- | --- | --- |
| a | `adfs-mfa/configure-adfsmfa.ps1` | AD FS server | **run locally** - `*-MFA*` cmdlets are not remotable |
| b | `adfs-mfa/grant-permissions.ps1` | AD FS server / DC | delegate AD attrs + config.db ACL |
| c | `adfs-mfa/enforce-mfa-adfs.ps1` | AD FS server | local auth + require-MFA Access Control Policy |
