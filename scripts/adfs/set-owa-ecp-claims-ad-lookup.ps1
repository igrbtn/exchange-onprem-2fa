<#
.SYNOPSIS
    OWA/ECP issuance rules for directories where the UPN is NOT what the IdP sends
    (typically: users sign in by e-mail, and e-mail != userPrincipalName).
.DESCRIPTION
    Replaces the Issuance Transform Rules of the OWA/ECP Relying Party Trusts with a single
    rule that looks the user up in AD by the value in the incoming claim and issues the real
    UPN + primarysid. See docs/12-upn-email-mismatch.md.

    Current rules are saved to a timestamped backup folder before any change. The Claims
    Provider Trust is only touched by -DebugRule (a temporary pass-all rule is appended, and
    removed again on the next run without the switch).
.PARAMETER LookupBy
    AD attribute compared with the incoming value:
      Mail         - "mail" (default)
      ProxyAddress - any SMTP address in "proxyAddresses"
      Account      - sAMAccountName
.PARAMETER SourceClaim
    Incoming claim that carries the value: NameID (default), Email, or a full claim type URI.
.PARAMETER DebugRule
    Adds temporary rules that expose every incoming claim in the WS-Fed token as
    "<type> = <value>" under one attribute named "incoming". Run again without the switch
    to remove them.
.PARAMETER ReportOnly
    Write the backup and the new rule text to files, change nothing.
.EXAMPLE
    .\set-owa-ecp-claims-ad-lookup.ps1 -NetBios CORP
.EXAMPLE
    .\set-owa-ecp-claims-ad-lookup.ps1 -NetBios CORP -DebugRule
.NOTES
    Run on the primary AD FS server as admin. Restore: feed a backup file back with
    Set-AdfsRelyingPartyTrust -TargetName <name> -IssuanceTransformRules (Get-Content <file> -Raw)
#>
[CmdletBinding()]
param(
    [ValidateSet('Mail', 'ProxyAddress', 'Account')]
    [string]$LookupBy = 'Mail',
    [string]$SourceClaim = 'NameID',
    [string[]]$RpName = @('Exchange OWA', 'Exchange ECP'),
    [string]$CpName = 'Keycloak-corp',
    [string]$NetBios = 'CORP',
    [switch]$DebugRule,
    [switch]$ReportOnly,
    [string]$OutRoot = "$env:SystemDrive\AdfsClaimRules"
)

$ErrorActionPreference = 'Stop'
Import-Module ADFS

$typeEmail  = 'http://schemas.xmlsoap.org/ws/2005/05/identity/claims/emailaddress'
$typeNameId = 'http://schemas.xmlsoap.org/ws/2005/05/identity/claims/nameidentifier'
$typeUpn    = 'http://schemas.xmlsoap.org/ws/2005/05/identity/claims/upn'
$typeSid    = 'http://schemas.microsoft.com/ws/2008/06/identity/claims/primarysid'

switch ($SourceClaim.ToLower()) {
    'email'  { $srcType = $typeEmail }
    'nameid' { $srcType = $typeNameId }
    default  { $srcType = $SourceClaim }
}
if ($srcType.Contains('"')) { throw "SourceClaim is not usable: $SourceClaim" }
if ($NetBios -notmatch '^[A-Za-z0-9_.-]+$') { throw "NetBios is not usable: $NetBios" }

# The account name after DOMAIN\ in a filter query only selects the domain; it need not exist.
switch ($LookupBy) {
    'Mail' {
        $query = '(&(objectCategory=person)(objectClass=user)(mail={0}));userPrincipalName,objectSid;__NB__\adfs_any'
        $param = 'c.Value'
    }
    'ProxyAddress' {
        $query = '(&(objectCategory=person)(objectClass=user)(proxyAddresses=smtp:{0}));userPrincipalName,objectSid;__NB__\adfs_any'
        $param = 'c.Value'
    }
    'Account' {
        $query = ';userPrincipalName,objectSid;{0}'
        $param = 'RegExReplace(c.Value, "^(.+)$", "__NB__\$1")'
    }
}
$rpRules = @'
@RuleName = "UPN and PrimarySID from AD (__MODE__)"
c:[Type == "__SRC__"]
 => issue(store = "Active Directory",
    types = ("__UPN__", "__SID__"),
    query = "__QUERY__",
    param = __PARAM__);
'@
$rpRules = $rpRules.Replace('__MODE__', $LookupBy).Replace('__SRC__', $srcType).Replace('__UPN__', $typeUpn).Replace('__SID__', $typeSid).Replace('__QUERY__', $query).Replace('__PARAM__', $param).Replace('__NB__', $NetBios)

# Claims Provider side: let everything in. Relying Party side: a WS-Fed token is SAML 1.1 and
# rejects claim types that are not 'namespace/name' (ID4216, e.g. Keycloak 'Role'), so every
# claim is re-issued under one safe type with the original type kept in the value.
$cpDebug = @'
@RuleName = "DEBUG pass all"
c:[]
 => issue(claim = c);
'@
$rpDebug = @'
@RuleName = "DEBUG show all"
c:[]
 => issue(Type = "http://debug.local/claims/incoming", Value = c.Type + " = " + c.Value);
'@
if ($DebugRule) { $rpRules = $rpRules + "`r`n`r`n" + $rpDebug }

$outDir = Join-Path $OutRoot (Get-Date -Format 'yyyyMMdd_HHmmss')
New-Item -ItemType Directory -Path $outDir -Force | Out-Null
Set-Content -Path (Join-Path $outDir 'new_rp_rules.txt') -Value $rpRules -Encoding ASCII
Write-Host "Backup / output folder: $outDir"

# --- Claims Provider Trust: only add or remove the DEBUG rule -----------------------------
$cp = Get-AdfsClaimsProviderTrust -Name $CpName
if (-not $cp) { throw "Claims Provider Trust '$CpName' not found." }
$cpOld = [string]$cp.AcceptanceTransformRules
Set-Content -Path (Join-Path $outDir 'backup_cp.txt') -Value $cpOld -Encoding UTF8
$cpNew = [regex]::Replace($cpOld, '(?s)\s*@RuleName\s*=\s*"DEBUG pass all".*?issue\(claim = c\);', '').Trim()
if ($DebugRule) { $cpNew = $cpNew + "`r`n`r`n" + $cpDebug }
if ($cpNew -ne $cpOld.Trim()) {
    if ($ReportOnly) {
        Write-Host "ReportOnly: Claims Provider Trust '$CpName' rules would change."
    } else {
        Set-AdfsClaimsProviderTrust -TargetName $CpName -AcceptanceTransformRules $cpNew
        Write-Host "Claims Provider Trust '$CpName': DEBUG rule $(if ($DebugRule) { 'added' } else { 'removed' })."
    }
}

# --- Relying Party Trusts ------------------------------------------------------------------
foreach ($name in $RpName) {
    $rp = Get-AdfsRelyingPartyTrust -Name $name
    if (-not $rp) {
        Write-Warning "Relying Party Trust '$name' not found - skipping."
        continue
    }
    $file = 'backup_rp_{0}.txt' -f ($name -replace '[^A-Za-z0-9_.-]', '_')
    Set-Content -Path (Join-Path $outDir $file) -Value ([string]$rp.IssuanceTransformRules) -Encoding UTF8
    if ($ReportOnly) {
        Write-Host "ReportOnly: '$name' backed up to $file, not changed."
        continue
    }
    Set-AdfsRelyingPartyTrust -TargetName $name -IssuanceTransformRules $rpRules
    Write-Host "Relying Party Trust '$name': issuance rules set (lookup by $LookupBy, source $srcType)."
}

if ($DebugRule) {
    Write-Warning 'DEBUG rules are active. Run again without -DebugRule when done.'
}
