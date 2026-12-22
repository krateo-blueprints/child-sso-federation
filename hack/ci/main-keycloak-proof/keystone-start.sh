#!/bin/bash
# Runs INSIDE the keystone-oidc container (as root). Real Keystone + Apache + mod_auth_openidc, MariaDB.
# The Apache block mirrors files/openstack-cr.yaml's wsgi_keystone, minus every client secret, plus PKCE.
set -ex
mkdir -p /etc/keystone /var/lib/keystone /var/www/cgi-bin/keystone
cat > /etc/keystone/keystone.conf <<CONF
[DEFAULT]
[database]
connection = mysql+pymysql://root:${DB_PASSWORD}@mariadb/keystone
[auth]
methods = password,token,openid,application_credential
[openid]
remote_id_attribute = HTTP_OIDC_ISS
[federation]
trusted_dashboard = https://horizon.proof.test/auth/websso/
sso_callback_template = /etc/keystone/sso_callback_template.html
[token]
provider = fernet
expiration = ${SESSION_SECONDS}
CONF
cp /work/sso_callback_template.html /etc/keystone/sso_callback_template.html
cat > /var/www/cgi-bin/keystone/wsgi.py <<'PY'
import threading
from keystone.server import wsgi
application = None
lock = threading.Lock()
with lock:
    if application is None:
        application = wsgi.initialize_public_application()
PY
keystone-manage db_sync
keystone-manage fernet_setup --keystone-user root --keystone-group root
keystone-manage credential_setup --keystone-user root --keystone-group root
keystone-manage bootstrap --bootstrap-password "$ADMIN_PASSWORD" --bootstrap-username admin \
  --bootstrap-project-name admin --bootstrap-role-name admin --bootstrap-service-name keystone \
  --bootstrap-region-id RegionOne --bootstrap-admin-url http://keystone:5000/v3 \
  --bootstrap-internal-url http://keystone:5000/v3 --bootstrap-public-url http://keystone:5000/v3
chmod -R a+rwX /var/lib/keystone /etc/keystone

render_vhost() { # $1 = the token endpoint auth line, or empty
cat > /etc/apache2/sites-available/keystone.conf <<CONF
Listen 0.0.0.0:5000
ErrorLogFormat "%{cu}t %M"
ErrorLog /dev/stdout
CustomLog /dev/stdout combined
LogLevel warn auth_openidc:debug
OIDCClaimPrefix "OIDC-"
OIDCClaimDelimiter ";"
OIDCXForwardedHeaders "X-Forwarded-Proto"
OIDCResponseType "code"
OIDCScope "openid profile"
OIDCProviderMetadataURL ${ISSUER}/.well-known/openid-configuration
OIDCClientID ${CLIENT_ID}
OIDCRedirectURI https://keystone.proof.test/v3/auth/OS-FEDERATION/identity_providers/platform/protocols/openid/redirect_uri
OIDCPKCEMethod S256
OIDCSessionMaxDuration ${MODULE_SESSION_SECONDS}
$1
OIDCCryptoPassphrase \${OIDC_CRYPTO_PASSPHRASE}
OIDCCABundlePath /certs/ca.crt
<VirtualHost *:5000>
  WSGIDaemonProcess keystone-public processes=1 threads=1 user=www-data group=www-data display-name=%{GROUP}
  WSGIProcessGroup keystone-public
  WSGIScriptAlias / /var/www/cgi-bin/keystone/wsgi.py
  WSGIApplicationGroup %{GLOBAL}
  WSGIPassAuthorization On
  ErrorLog /dev/stdout
  CustomLog /dev/stdout combined
  <Location ~ "/v3/auth/OS-FEDERATION/identity_providers/platform/protocols/openid/websso">
    Require valid-user
    AuthType openid-connect
  </Location>
  <Location ~ "/v3/auth/OS-FEDERATION/websso/openid">
    Require valid-user
    AuthType openid-connect
  </Location>
  <Location ~ "/v3/auth/OS-FEDERATION/identity_providers/platform/protocols/openid/redirect_uri">
    Require valid-user
    AuthType openid-connect
  </Location>
</VirtualHost>
CONF
}
a2enmod wsgi auth_openidc >/dev/null || true
a2dissite 000-default >/dev/null 2>&1 || true
source /etc/apache2/envvars
if [ "${TOKEN_AUTH:-omit}" = none ]; then render_vhost "OIDCProviderTokenEndpointAuth none"; else render_vhost ""; fi
a2ensite keystone >/dev/null
if apache2ctl -t 2>/tmp/apache-test.log; then
  echo "PROOF-DIRECTIVE: variant ${TOKEN_AUTH:-omit}: Apache config accepted"
else
  echo "PROOF-DIRECTIVE: OIDCProviderTokenEndpointAuth none REJECTED:"; cat /tmp/apache-test.log
  render_vhost ""
  apache2ctl -t && echo "PROOF-DIRECTIVE: starts without the directive"
fi
rm -f /var/run/apache2/apache2.pid
exec apache2 -DFOREGROUND
