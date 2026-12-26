#!/usr/bin/env bash
# Create the Keycloak side of the RD Gateway variant (docs/13-rd-gateway.md):
#   - realm role  rdgw-users
#   - login flow  browser-rdgw: (SSO cookie OR password + mandatory OTP), then DENY without the role
#   - OIDC client rdpgw, bound to that flow
# The deny step sits AFTER the cookie/forms block on purpose. Inside the forms block it
# would be skipped for a user who already has an SSO session (for example from OWA).
#
# Usage:
#   export KC_URL=http://10.0.0.10:8080 KC_REALM=corp RDGW_FQDN=rdgw.corp.example
#   export KC_ADMIN=admin KC_ADMIN_PASSWORD=...        # never put the password on the command line
#   ./create-rdgw-client.sh
# Needs kcadm.sh in PATH, or set KCADM=/opt/keycloak/bin/kcadm.sh. No Keycloak at hand - use its image:
#   docker run --rm -i -e KC_URL -e KC_REALM -e RDGW_FQDN -e CLIENT_ID -e IMPLICIT -e REDIRECT_URI -e KC_ADMIN -e KC_ADMIN_PASSWORD \
#     -e KCADM=/opt/keycloak/bin/kcadm.sh --entrypoint bash quay.io/keycloak/keycloak:26.7 -s < create-rdgw-client.sh
# The other web variants use the same flow and role with their own client:
#   CLIENT_ID=guacamole IMPLICIT=true REDIRECT_URI=https://guac.corp.example/
#   CLIENT_ID=rdweb REDIRECT_URI=https://rds.corp.example/oauth2/callback
# Safe to re-run: existing objects are kept. The client secret is NOT printed; the last
# line shows the command that reads it.
set -euo pipefail

KCADM="${KCADM:-kcadm.sh}"
: "${KC_URL:?}" "${KC_REALM:?}" "${RDGW_FQDN:?}" "${KC_ADMIN:?}" "${KC_ADMIN_PASSWORD:?}"
ROLE="${ROLE:-rdgw-users}"
FLOW="${FLOW:-browser-rdgw}"
CLIENT_ID="${CLIENT_ID:-rdpgw}"
REDIRECT_URI="${REDIRECT_URI:-https://$RDGW_FQDN/callback}"
IMPLICIT="${IMPLICIT:-false}"      # true only for Guacamole: it knows no other OIDC flow
if [ "$IMPLICIT" = true ]; then CODE=false; else CODE=true; fi
CFG="$(mktemp)"
trap 'rm -f "$CFG"' EXIT

kc() { local c="$1"; shift; "$KCADM" "$c" "$@" --config "$CFG"; }
csv() { kc get "$1" -r "$KC_REALM" --fields "$2" --format csv --noquotes; }
# pick <name>: from "id,name" lines print the id of <name> (no awk in the Keycloak image)
pick() { local i n; while IFS=, read -r i n; do if [ "$n" = "$1" ]; then echo "$i"; fi; done; }
# add_exec <parent alias> <provider> <requirement>
add_exec() {
  local id
  id="$(kc create "authentication/flows/$1/executions/execution" -r "$KC_REALM" -s "provider=$2" -i)"
  require "$1" "$id" "$3"
}
# add_flow <parent alias> <new alias> <requirement>
add_flow() {
  kc create "authentication/flows/$1/executions/flow" -r "$KC_REALM" \
    -s "alias=$2" -s type=basic-flow -s provider=registration-page-form >/dev/null
  local id
  id="$(csv "authentication/flows/$1/executions" id,displayName | pick "$2")"
  require "$1" "$id" "$3"
}
require() { kc update "authentication/flows/$1/executions" -r "$KC_REALM" -n -s "id=$2" -s "requirement=$3"; }

KC_CLI_PASSWORD="$KC_ADMIN_PASSWORD" "$KCADM" config credentials --config "$CFG" \
  --server "$KC_URL" --realm master --user "$KC_ADMIN" >/dev/null

kc get "roles/$ROLE" -r "$KC_REALM" >/dev/null 2>&1 ||
  kc create roles -r "$KC_REALM" -s "name=$ROLE" -s "description=May use the RD Gateway"

flow_id="$(csv authentication/flows id,alias | pick "$FLOW")"
if [ -z "$flow_id" ]; then
  flow_id="$(kc create authentication/flows -r "$KC_REALM" -s "alias=$FLOW" -s providerId=basic-flow \
    -s topLevel=true -s builtIn=false -s "description=RD Gateway: OTP always, role required" -i)"
  add_flow "$FLOW" "$FLOW-auth" REQUIRED
  add_exec "$FLOW-auth" auth-cookie ALTERNATIVE
  add_flow "$FLOW-auth" "$FLOW-forms" ALTERNATIVE
  add_exec "$FLOW-forms" auth-username-password-form REQUIRED
  add_exec "$FLOW-forms" auth-otp-form REQUIRED
  add_flow "$FLOW" "$FLOW-deny" CONDITIONAL
  add_exec "$FLOW-deny" conditional-user-role REQUIRED
  add_exec "$FLOW-deny" deny-access-authenticator REQUIRED
  cond_id="$(csv "authentication/flows/$FLOW-deny/executions" id,providerId | pick conditional-user-role)"
  kc create "authentication/executions/$cond_id/config" -r "$KC_REALM" -b \
    "{\"alias\":\"$FLOW-no-role\",\"config\":{\"condUserRole\":\"$ROLE\",\"negate\":\"true\"}}"
fi

client="$(csv "clients?clientId=$CLIENT_ID" id)"
if [ -z "$client" ]; then
  client="$(kc create clients -r "$KC_REALM" -i -s "clientId=$CLIENT_ID" -s "name=$CLIENT_ID" \
    -s protocol=openid-connect -s "publicClient=$IMPLICIT" -s "standardFlowEnabled=$CODE" \
    -s "implicitFlowEnabled=$IMPLICIT" -s directAccessGrantsEnabled=false -s serviceAccountsEnabled=false \
    -s "redirectUris=[\"$REDIRECT_URI\"]")"
fi
mapped=no
while IFS=, read -r _ n; do if [ "$n" = realm-roles ]; then mapped=yes; fi; done \
  <<<"$(csv "clients/$client/protocol-mappers/models" id,name)"
if [ "$mapped" = no ]; then
  # the applications see the realm roles as "groups"
  kc create "clients/$client/protocol-mappers/models" -r "$KC_REALM" -b '{"name":"realm-roles","protocol":"openid-connect","protocolMapper":"oidc-usermodel-realm-role-mapper","config":{"claim.name":"groups","multivalued":"true","jsonType.label":"String","id.token.claim":"true","access.token.claim":"true","userinfo.token.claim":"true"}}' >/dev/null
fi
kc update "clients/$client" -r "$KC_REALM" -s "authenticationFlowBindingOverrides={\"browser\":\"$flow_id\"}"

echo "flow:   $FLOW ($flow_id)"
csv "authentication/flows/$FLOW/executions" level,requirement,displayName
echo "client: $CLIENT_ID ($client)"
echo "Grant access:  $KCADM add-roles -r $KC_REALM --uusername <user> --rolename $ROLE"
echo "Read secret:   $KCADM get clients/$client/client-secret -r $KC_REALM --fields value"
