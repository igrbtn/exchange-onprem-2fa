-- Publish one RDP server to everyone with the Keycloak role rdgw-users.
-- docker exec -i guac-db psql -U guacamole -d guacamole -v ON_ERROR_STOP=1 \
--   -v name=rdsh01 -v host=rdsh01.corp.example < add-server.sql
BEGIN;
INSERT INTO guacamole_entity (name, type) VALUES ('rdgw-users', 'USER_GROUP') ON CONFLICT DO NOTHING;
INSERT INTO guacamole_user_group (entity_id)
  SELECT entity_id FROM guacamole_entity WHERE name = 'rdgw-users' AND type = 'USER_GROUP' ON CONFLICT DO NOTHING;
WITH c AS (
  INSERT INTO guacamole_connection (connection_name, protocol) VALUES (:'name', 'rdp') RETURNING connection_id
), p AS (
  INSERT INTO guacamole_connection_parameter (connection_id, parameter_name, parameter_value)
  SELECT c.connection_id, v.k, v.v FROM c, (VALUES
    ('hostname', :'host'),
    ('port', '3389'),
    ('security', 'nla'),
    ('username', '${GUAC_USERNAME}'),   -- the Keycloak user; only the password is asked for
    ('cert-tofu', 'true'),
    ('resize-method', 'display-update')
  ) AS v(k, v)
)
INSERT INTO guacamole_connection_permission (entity_id, connection_id, permission)
  SELECT e.entity_id, c.connection_id, 'READ' FROM c, guacamole_entity e
  WHERE e.name = 'rdgw-users' AND e.type = 'USER_GROUP';
COMMIT;
