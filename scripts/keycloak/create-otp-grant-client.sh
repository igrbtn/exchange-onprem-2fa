#!/usr/bin/env bash
# Keycloak client for applications with their own sign-in form (docs/15-rd-web-access.md):
#   - direct grant flow  direct-grant-otp: user name, password and OTP, all REQUIRED
#   - confidential client bound to that flow, no browser logins
# OTP is REQUIRED, not conditional: a user without an enrolled authenticator is refused.
# Usage: same variables as create-rdgw-client.sh (KC_URL KC_REALM KC_ADMIN KC_ADMIN_PASSWORD),
# optional CLIENT_ID. Safe to re-run. The client secret is NOT printed.
set -euo pipefail

KCADM="${KCADM:-kcadm.sh}"
: "${KC_URL:?}" "${KC_REALM:?}" "${KC_ADMIN:?}" "${KC_ADMIN_PASSWORD:?}"
CLIENT_ID="${CLIENT_ID:-rdweb-gate}"
FLOW="${FLOW:-direct-grant-otp}"
CFG="$(mktemp)"
trap 'rm -f "$CFG"' EXIT

kc() { local c="$1"; shift; "$KCADM" "$c" "$@" --config "$CFG"; }
csv() { kc get "$1" -r "$KC_REALM" --fields "$2" --format csv --noquotes; }
pick() { local i n; while IFS=, read -r i n; do if [ "$n" = "$1" ]; then echo "$i"; fi; done; }

KC_CLI_PASSWORD="$KC_ADMIN_PASSWORD" "$KCADM" config credentials --config "$CFG" \
  --server "$KC_URL" --realm master --user "$KC_ADMIN" >/dev/null

flow_id="$(csv authentication/flows id,alias | pick "$FLOW")"
if [ -z "$flow_id" ]; then
  flow_id="$(kc create authentication/flows -r "$KC_REALM" -s "alias=$FLOW" -s providerId=basic-flow \
    -s topLevel=true -s builtIn=false -s "description=Direct grant: password and OTP always" -i)"
  for p in direct-grant-validate-username direct-grant-validate-password direct-grant-validate-otp; do
    id="$(kc create "authentication/flows/$FLOW/executions/execution" -r "$KC_REALM" -s "provider=$p" -i)"
    kc update "authentication/flows/$FLOW/executions" -r "$KC_REALM" -n -s "id=$id" -s requirement=REQUIRED
  done
fi

# An interrupted earlier run could leave a flow without the OTP step
steps="$(csv "authentication/flows/$FLOW/executions" providerId,requirement)"
for p in username password otp; do
  if ! printf '%s\n' "$steps" | grep -qx "direct-grant-validate-$p,REQUIRED"; then
    echo "Flow $FLOW: direct-grant-validate-$p is missing or not REQUIRED. Delete the flow and run again." >&2
    exit 1
  fi
done

client="$(csv "clients?clientId=$CLIENT_ID" id)"
if [ -z "$client" ]; then
  client="$(kc create clients -r "$KC_REALM" -i -s "clientId=$CLIENT_ID" -s "name=$CLIENT_ID" \
    -s protocol=openid-connect -s publicClient=false -s standardFlowEnabled=false \
    -s implicitFlowEnabled=false -s serviceAccountsEnabled=false -s directAccessGrantsEnabled=false)"
  # the application checks the role in the token
  kc create "clients/$client/protocol-mappers/models" -r "$KC_REALM" -b '{"name":"realm-roles","protocol":"openid-connect","protocolMapper":"oidc-usermodel-realm-role-mapper","config":{"claim.name":"groups","multivalued":"true","jsonType.label":"String","id.token.claim":"false","access.token.claim":"true","userinfo.token.claim":"false"}}' >/dev/null
fi
# direct grants are switched on only together with the OTP flow
kc update "clients/$client" -r "$KC_REALM" -s directAccessGrantsEnabled=true \
  -s "authenticationFlowBindingOverrides={\"direct_grant\":\"$flow_id\"}"

echo "flow:   $FLOW ($flow_id)"
csv "authentication/flows/$FLOW/executions" requirement,displayName
echo "client: $CLIENT_ID ($client)"
echo "Read secret:   $KCADM get clients/$client/client-secret -r $KC_REALM --fields value"
