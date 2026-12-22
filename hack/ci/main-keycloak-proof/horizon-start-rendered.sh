#!/bin/bash
# Runs INSIDE the Horizon container. Real Horizon with the settings, snippets and receiver package the CHARTS rendered (/rendered).
# What this script adds is listed under OVERLAY and nothing else is changed.
set -ex
SP=$(python -c "from sysconfig import get_path; print(get_path('platlib'))")
L=$SP/openstack_dashboard/local
mkdir -p $L/local_settings.d /var/lib/horizon
rm -f $L/local_settings.py
cp /rendered/local_settings.py $L/local_settings.py
cp /rendered/local_settings.d/*.py $L/local_settings.d/
for pkg in krateo_backchannel krateo_home; do mkdir -p $L/$pkg; cp /rendered/$pkg/*.py $L/$pkg/; done
# OVERLAY: what a pod gets from elsewhere (sqlite instead of MariaDB, local cache instead of memcached, the secret key from the
# environment, the Keystone address of this proof, no asset compression) and logging for the proof.
cat > $L/local_settings.d/_99_proof_overlay.py <<'PY'
import os
DATABASES = {"default": {"ENGINE": "django.db.backends.sqlite3", "NAME": "/var/lib/horizon/horizon.db"}}
CACHES = {"default": {"BACKEND": "django.core.cache.backends.locmem.LocMemCache"}}
SECRET_KEY = os.environ["HORIZON_SECRET_KEY"]
OPENSTACK_KEYSTONE_URL = "http://keystone:5000/v3"
COMPRESS_OFFLINE = False
COMPRESS_ENABLED = False
LOGGING = {"version": 1, "disable_existing_loggers": False,
           "handlers": {"console": {"class": "logging.StreamHandler"}},
           "root": {"handlers": ["console"], "level": "WARNING"},
           "loggers": {"django.request": {"handlers": ["console"], "level": "ERROR", "propagate": False},
                       "openstack_auth": {"handlers": ["console"], "level": "DEBUG", "propagate": False},
                       "openstack_dashboard.local.krateo_backchannel": {"handlers": ["console"], "level": "DEBUG", "propagate": False}}}
PY
# The control of the Referer cases: the same Horizon with the setting turned back on (Horizon's default)
if [ "${REFERER_CONTROL:-0}" = 1 ]; then echo "WEBSSO_USE_HTTP_REFERER = True" > $L/local_settings.d/_98_referer_control.py; fi
cd $SP
export DJANGO_SETTINGS_MODULE=openstack_dashboard.settings
django-admin migrate --noinput
exec django-admin runserver --noreload --insecure 0.0.0.0:8000
