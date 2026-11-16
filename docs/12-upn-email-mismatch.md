# 12 - When the UPN is not the e-mail address

The default path in [02](02-adfs-keycloak.md) assumes Keycloak's username **is** the UPN, so
the SAML `NameID` can be passed to Exchange as the UPN unchanged. Many directories do not look
like that:

| | Example |
| --- | --- |
| `userPrincipalName` | `u1234@corp.example` (employee number) |
| `mail` / primary SMTP | `j.doe@corp.example` |
| What users type / what the IdP knows them by | the e-mail address, or a display-style username |

Exchange does not care how the user signed in. It needs exactly two claims in the token: the
**real AD UPN** and the **primarysid**. If AD FS forwards an e-mail address (or anything else)
as the UPN, or forwards nothing, sign-in to OWA ends on:

```
https://mail.corp.example/owa/auth/errorfe.aspx?msg=UpnClaimMissing
```

The fix is to let the IdP send a value that identifies the user uniquely in AD (the e-mail
address) and have **AD FS resolve it to UPN + SID** with an attribute-store lookup.

```
Keycloak --NameID = j.doe@corp.example--> AD FS --lookup AD by mail--> upn = u1234@corp.example
                                                                        primarysid = S-1-5-21-...
                                                                   --> Exchange OWA / ECP
```

Field-tested in production for the browser path (OWA over WS-Federation). See
[the note on rich clients](#5-rich-clients-oauth) before applying it to the Outlook OAuth path.

## 1. Find out what the IdP actually sends

Do not assume. A Keycloak SAML client with default settings sends `NameID = <Keycloak
username>` plus a `Role` attribute - **no e-mail at all**, whatever the user typed on the login
page. Look at the token before writing rules.

Turn on the debug rules:

```powershell
.\set-owa-ecp-claims-ad-lookup.ps1 -NetBios CORP -DebugRule
```

Sign in to OWA in a private window with the browser dev tools open (Network, preserve log).
Find the `POST` to `https://mail.corp.example/owa` that follows AD FS, copy the value of the
`wresult` form field (use "Copy value" - the dev tools truncate long values on screen) and look
for the attribute named `incoming`:

```xml
<saml:Attribute AttributeName="incoming" AttributeNamespace="http://debug.local/claims">
  <saml:AttributeValue>Role = offline_access</saml:AttributeValue>
  <saml:AttributeValue>http://schemas.xmlsoap.org/ws/2005/05/identity/claims/nameidentifier = j.doe@corp.example</saml:AttributeValue>
</saml:Attribute>
```

Each value is `<claim type> = <claim value>` for one claim that reached the Relying Party
Trust. The token is signed but not encrypted by default, so this is readable as plain XML.

> Gotcha: do **not** debug with a plain pass-all rule (`c:[] => issue(claim = c);`) on the OWA
> trust. A WS-Federation token is SAML 1.1, where every claim type must look like
> `namespace/name`. Keycloak's `Role` attribute does not, and AD FS fails the whole sign-in
> with **ID4216** "The ClaimType 'Role' must be of format 'namespace'/'name'". The debug rule
> the script installs re-issues every claim under one well-formed type instead:
>
> ```
> c:[] => issue(Type = "http://debug.local/claims/incoming", Value = c.Type + " = " + c.Value);
> ```

Remove the debug rules when done (run the script again without `-DebugRule`).

## 2. Make Keycloak send the e-mail address

Realm -> **Clients** -> the AD FS SAML client (`http://sts.corp.example/adfs/services/trust`)
-> **Settings** -> **SAML capabilities**:

| Setting | Value |
| --- | --- |
| Name ID format | `email` |
| Force name ID format | `On` |

Set both. With `Force` on, Keycloak ignores whatever NameID format the AuthnRequest from AD FS
asks for and always sends the e-mail address.

The value comes from the Keycloak user's **Email** field, which the LDAP federation fills from
AD `mail` (User federation -> LDAP -> Mappers -> `email`). A user with an empty Email cannot
sign in through this path.

### Sign-in by AD logon name, by e-mail, or both

What the user types on the Keycloak page is independent of what goes into the NameID. With the
lookup in place the Keycloak username no longer has to be the UPN, so it can be the familiar
AD logon name:

| Setting | Value | Effect |
| --- | --- | --- |
| User federation -> LDAP -> **Username LDAP attribute** | `sAMAccountName` | users sign in with the AD logon name |
| Realm settings -> Login -> **Login with email** | `On` | the same field also accepts the e-mail address |
| Realm settings -> Login -> **Email as username** | `Off` | |

Field-tested: changing the Username LDAP attribute alone was enough, existing users were not
re-imported, and both forms of sign-in work. "Login with email" requires unique e-mail
addresses in the realm (it cannot be combined with "Duplicate emails").

The NameID stays `email` whichever way the user signed in, so the AD FS rule below is
unaffected.

## 3. AD FS: resolve the e-mail to UPN + SID

The Claims Provider Trust already passes `nameidentifier` through
([02](02-adfs-keycloak.md), section 4). Only the Relying Party Trusts change: the
"Passthrough UPN" and "PrimarySID from AD by UPN" rules from [05](05-browser-owa-ecp.md) are
replaced by one lookup rule.

```powershell
.\set-owa-ecp-claims-ad-lookup.ps1 -NetBios CORP
```

Script: [../scripts/adfs/set-owa-ecp-claims-ad-lookup.ps1](../scripts/adfs/set-owa-ecp-claims-ad-lookup.ps1).
It saves the current rules to `C:\AdfsClaimRules\<timestamp>\` first. The rule it installs:

```
@RuleName = "UPN and PrimarySID from AD (Mail)"
c:[Type == "http://schemas.xmlsoap.org/ws/2005/05/identity/claims/nameidentifier"]
 => issue(store = "Active Directory",
    types = ("http://schemas.xmlsoap.org/ws/2005/05/identity/claims/upn",
             "http://schemas.microsoft.com/ws/2008/06/identity/claims/primarysid"),
    query = "(&(objectCategory=person)(objectClass=user)(mail={0}));userPrincipalName,objectSid;CORP\adfs_any",
    param = c.Value);
```

How to read the `query`: `<LDAP filter>;<attributes to return>;<DOMAIN\account>`. The attributes
map positionally onto `types`. The account after `CORP\` only tells AD FS which domain to
search - it does not have to exist.

Because the old "Passthrough UPN" rule is gone, the bogus `upn = <e-mail>` claim that the
Claims Provider Trust still emits for the OAuth anchor never reaches Exchange.

Other lookups the script can install:

| Situation | Parameters |
| --- | --- |
| Users sign in with a secondary address that is not in `mail` | `-LookupBy ProxyAddress` |
| The IdP sends the AD logon name (sAMAccountName) | `-LookupBy Account` |
| The address arrives as a separate attribute named `.../claims/emailaddress` | `-SourceClaim Email` |
| The address arrives under another attribute name | `-SourceClaim "<name>"` (it must also be passed through by the Claims Provider Trust) |

Only the default (`NameID` + `Mail`) is field-tested.

## 4. Data requirements and failure modes

The lookup is only as good as the attribute it searches.

| AD state | Result in the token | What the user sees |
| --- | --- | --- |
| exactly one user has this `mail` | one `upn`, one `primarysid` | mailbox opens |
| nobody has this `mail` (empty attribute, alias, typo) | no attribute statement at all | `UpnClaimMissing` |
| two users share this `mail` (a classic: the regular and the admin account of one person) | two `upn` values | sign-in fails |

> Gotcha: an attribute-store query that finds nothing is **not an error** for AD FS. The token
> is issued without the claims and the AD FS page shows no error; the only symptom is
> `UpnClaimMissing` on the Exchange side. The same happens when the rule looks up by the wrong attribute - for
> example the `DOMAIN\user` query from [05](05-browser-owa-ecp.md) fed with an e-mail address.

Check the data before go-live:

```powershell
# duplicates
Get-ADUser -Filter 'mail -like "*"' -Properties mail | Group-Object mail | Where-Object Count -gt 1
# mailbox users without mail
Get-ADUser -LDAPFilter '(&(msExchMailboxGuid=*)(!(mail=*)))' | Select-Object SamAccountName, UserPrincipalName
# one user, exactly as AD FS will search
Get-ADUser -LDAPFilter '(mail=j.doe@corp.example)' | Select-Object SamAccountName, UserPrincipalName, SID
```

To confirm the result, read `wresult` again (without the debug rules): it must contain
`AttributeName="upn"` with the real UPN and `AttributeName="primarysid"`.

## 5. Rich clients (OAuth)

The Outlook path ([06](06-rich-client-outlook.md)) builds an `id_token` anchored on the UPN
claim, which the Claims Provider Trust derives from the NameID. With the NameID switched to
the e-mail address that anchor becomes the e-mail address too, and the Application Group rules
"PrimarySID from AD by UPN" (regex to `DOMAIN\user`) stop matching.

The same lookup has to be applied to the Application Group's issuance rules. This combination
has **not** been field-tested here - the production deployment this section comes from uses
the browser path only. Verify in a lab before enabling it for Outlook.

## 6. Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| `errorfe.aspx?msg=UpnClaimMissing` for everyone | IdP does not send the e-mail, or the rule looks up by the wrong attribute | section 1, then 2 or 3 |
| `UpnClaimMissing` for some users | empty or duplicate `mail`, or empty Email in Keycloak | section 4 |
| **ID4216** on the AD FS page | a pass-all rule on a WS-Fed trust forwards a claim type without a namespace | remove it; debug with `-DebugRule` |
| NameID is still the username after section 2 | `Force name ID format` is off, or the wrong client was edited | check the `nameidentifier` line in the debug output |
