# 16 - TOTP right at the RDP logon (in-house agent)

Variants [13](13-rd-gateway.md), [14](14-guacamole.md) and [15](15-rd-web-access.md) protect the way in
from outside. Someone already on the LAN can still open 3389 with a password alone. This variant
puts the second factor on the server itself: every RDP logon needs a code, wherever it comes from.

> **The agent is an in-house development and is not published.** This repository has no binaries or
> source for it. The page describes how it works, what it was tested for and where it stops, so that
> you can compare it with the other variants or judge a similar product.

![mstsc with name and password, then only a code on the server](media/rdp-agent-2fa.gif)

*Lab recording, waits shortened ([MP4](media/rdp-agent-2fa.mp4)).*

```
mstsc: name + password (NLA) --> server logon screen: TOTP code only
                                   |
                                   +--https--> Keycloak: name + password + code
                                   |
                                   +--accepted--> Windows logon
```

## How it works

The agent is a Windows credential provider with a credential provider filter, installed on each
server. There is nothing to install on the client.

- The filter hides the stock password tile for RDP sessions and hands the credentials that came with
  NLA over to the agent. The name and password are typed once, in mstsc.
- The agent asks for the code and checks name, password and code together in the same Keycloak realm
  as OWA, with a direct grant. All three steps are REQUIRED, as in the flow made by
  [create-otp-grant-client.sh](../scripts/keycloak/create-otp-grant-client.sh).
- The code is checked for the same account that logs on to Windows, not for a name typed separately.

## Tested

Windows Server 2022, NLA on, Keycloak 26.7, stock mstsc:

| Case | Result |
| --- | --- |
| Right code | logon |
| Wrong or already used code | refused |
| Locked session, reconnect to a disconnected session | a new code is needed |
| Keycloak unreachable | refused by default; can be set to allow, or to allow users with a recent successful code |
| Emergency account from the exempt list | password only, with its own event in the log |
| Console of the VM | password only, on purpose: this is the way back in |

Not tested: Windows Server 2019, smart cards, Restricted Admin and Remote Credential Guard.

## Know the limits

- It protects logons that have a logon screen. **WinRM, SMB, WMI and scheduled tasks are not covered**;
  close them with the firewall.
- An administrator of the server can remove it.
- The servers must reach Keycloak over HTTPS. Plan the emergency account before the rollout and keep
  console access.
- It does not check a Keycloak role. Who may use RDP is decided by Windows, as before.
- It does not publish anything. For access from outside combine it with 13, 14 or 15; the user then
  enters a code twice, at the entrance and on the server.
