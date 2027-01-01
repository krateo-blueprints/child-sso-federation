#!/bin/bash
# Runs INSIDE the keystone-oidc container (as root): Keystone and Apache with the configuration the charts rendered (/rendered, see render.py).
# What this script adds is listed under OVERLAY; the policy file is the chart's, unchanged.
set -ex
mkdir -p /etc/keystone/domains /var/lib/keystone /var/www/cgi-bin/keystone
cp /rendered/keystone.conf /rendered/logging.conf /rendered/sso_callback_template.html /rendered/policy.yaml /etc/keystone/
cp /rendered/wsgi.py /var/www/cgi-bin/keystone/wsgi.py
cp /rendered/wsgi-keystone.conf /rendered/oidc-secrets.conf /rendered/security.conf /etc/apache2/conf-enabled/
: > /etc/apache2/ports.conf
# OVERLAY 1: what a pod gets from elsewhere: the database, no memcached, no message queue.
# OVERLAY 2: only with METHODS (step 3, the control): another list of sign-in methods. Otherwise auth.methods is what the chart rendered.
python3 - <<'PY'
import configparser, os
c = configparser.RawConfigParser(strict=False)
c.optionxform = str
c.read("/etc/keystone/keystone.conf")
c["database"]["connection"] = "mysql+pymysql://root:%s@mariadb/keystone" % os.environ["DB_PASSWORD"]
c["cache"]["enabled"] = "false"
c["DEFAULT"].pop("transport_url", None)
if os.environ.get("METHODS"):
    c["auth"]["methods"] = os.environ["METHODS"]
print("sign-in methods: " + c["auth"]["methods"])
c.write(open("/etc/keystone/keystone.conf", "w"))
PY
keystone-manage db_sync
keystone-manage fernet_setup --keystone-user root --keystone-group root
keystone-manage credential_setup --keystone-user root --keystone-group root
set +x
keystone-manage bootstrap --bootstrap-password "$ADMIN_PASSWORD" --bootstrap-username admin \
  --bootstrap-project-name admin --bootstrap-role-name admin --bootstrap-service-name keystone \
  --bootstrap-region-id RegionOne --bootstrap-admin-url http://keystone:5000/v3 \
  --bootstrap-internal-url http://keystone:5000/v3 --bootstrap-public-url http://keystone:5000/v3
set -x
chmod -R a+rwX /var/lib/keystone /etc/keystone/fernet-keys /etc/keystone/credential-keys /etc/keystone/domains
a2enmod wsgi auth_openidc >/dev/null || true
a2dissite 000-default >/dev/null 2>&1 || true
source /etc/apache2/envvars
apache2ctl -t
rm -f /var/run/apache2/apache2.pid
exec apache2 -DFOREGROUND
