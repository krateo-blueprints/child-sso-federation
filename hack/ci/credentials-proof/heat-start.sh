#!/bin/bash
# Runs INSIDE the heat container (as root): heat-start.sh db|engine|api|cfn, with the configuration the blueprint's Heat chart rendered (/rendered).
# OVERLAY: the addresses and passwords of this proof's database, message queue and CloudFormation API; no memcached.
set -e
mkdir -p /etc/heat /var/lock
cp /rendered/* /etc/heat/
python3 - <<'PY'
import configparser, os
c = configparser.RawConfigParser(strict=False)
c.optionxform = str
c.read("/etc/heat/heat.conf")
pw = os.environ["SERVICE_PASSWORD"]
c["database"]["connection"] = "mysql+pymysql://root:%s@mariadb/heat" % os.environ["DB_PASSWORD"]
c["DEFAULT"]["transport_url"] = "rabbit://heat:%s@rabbitmq:5672/heat" % pw
c["DEFAULT"]["stack_domain_admin_password"] = pw
c["DEFAULT"]["heat_metadata_server_url"] = "http://heat-cfn:8000"
c["DEFAULT"]["heat_waitcondition_server_url"] = "http://heat-cfn:8000/v1/waitcondition"
for s in ("keystone_authtoken", "trustee"):
    c[s]["password"] = pw
for k in ("memcached_servers", "memcache_security_strategy", "memcache_secret_key"):
    c["keystone_authtoken"].pop(k, None)
c.write(open("/etc/heat/heat.conf", "w"))
PY
case $1 in
  db) exec heat-manage db_sync ;;
  engine) exec heat-engine --config-file /etc/heat/heat.conf ;;
  api) exec uwsgi --ini /etc/heat/heat-api-uwsgi.ini ;;
  cfn) exec uwsgi --ini /etc/heat/heat-api-cfn-uwsgi.ini ;;
esac
