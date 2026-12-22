#!/bin/bash
# Runs INSIDE the keystone-oidc container (as root). Keystone + Apache + mod_auth_openidc with the configuration the CHARTS rendered
# (/rendered, see render-from-chart.py). What this script adds is listed under OVERLAY and nothing else is changed.
set -ex
mkdir -p /etc/keystone /var/lib/keystone /var/www/cgi-bin/keystone /etc/keystone/domains
cp /rendered/keystone.conf /rendered/logging.conf /rendered/sso_callback_template.html /etc/keystone/
cp /rendered/wsgi.py /var/www/cgi-bin/keystone/wsgi.py
# the chart's mounts: wsgi-keystone.conf, oidc-secrets.conf and security.conf in conf-enabled; an empty ports.conf (the vhost has its own Listen)
cp /rendered/wsgi-keystone.conf /rendered/oidc-secrets.conf /rendered/security.conf /etc/apache2/conf-enabled/
: > /etc/apache2/ports.conf

# OVERLAY 1: what a pod gets from elsewhere: the database (MariaDB of this proof), no memcached, no message queue.
# OVERLAY 2: the control cases need application credentials as an authentication method (the chart's production list has none).
python3 - <<'PY'
import configparser, os
c = configparser.RawConfigParser(strict=False)
c.optionxform = str
c.read("/etc/keystone/keystone.conf")
c["database"]["connection"] = "mysql+pymysql://root:%s@mariadb/keystone" % os.environ["DB_PASSWORD"]
c["cache"]["enabled"] = "false"
c["DEFAULT"].pop("transport_url", None)
c["auth"]["methods"] += ",application_credential"
# OVERLAY 5 (diagnostic, the audit question): Keystone's own notifications (CADF) go to the log, to see which of them a first federated sign-in produces.
c["DEFAULT"]["notification_format"] = "cadf"
if not c.has_section("oslo_messaging_notifications"):
    c.add_section("oslo_messaging_notifications")
c["oslo_messaging_notifications"]["driver"] = "log"
c.write(open("/etc/keystone/keystone.conf", "w"))
PY
# OVERLAY 3: the policy file starts EMPTY (Keystone's defaults) for the control cases; the proof installs the chart's policy.yaml later.
echo '{}' > /etc/keystone/policy.yaml
# OVERLAY 4: diagnostics.
printf 'LogLevel warn auth_openidc:debug\n' > /etc/apache2/conf-enabled/zz-proof-diagnostics.conf

keystone-manage db_sync
keystone-manage fernet_setup --keystone-user root --keystone-group root
keystone-manage credential_setup --keystone-user root --keystone-group root
keystone-manage bootstrap --bootstrap-password "$ADMIN_PASSWORD" --bootstrap-username admin \
  --bootstrap-project-name admin --bootstrap-role-name admin --bootstrap-service-name keystone \
  --bootstrap-region-id RegionOne --bootstrap-admin-url http://keystone:5000/v3 \
  --bootstrap-internal-url http://keystone:5000/v3 --bootstrap-public-url http://keystone:5000/v3
# the CA bundle is a read-only mount: leave it alone
chmod -R a+rwX /var/lib/keystone /etc/keystone/fernet-keys /etc/keystone/credential-keys /etc/keystone/domains
a2enmod wsgi auth_openidc >/dev/null || true
a2dissite 000-default >/dev/null 2>&1 || true
source /etc/apache2/envvars
apache2ctl -t
rm -f /var/run/apache2/apache2.pid
exec apache2 -DFOREGROUND
