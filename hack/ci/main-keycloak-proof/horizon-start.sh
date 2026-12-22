#!/bin/bash
# Runs INSIDE the Horizon container. Real Horizon + the blueprint's back-channel receiver, sqlite sessions.
set -ex
SP=$(python -c "from sysconfig import get_path; print(get_path('platlib'))")
L=$SP/openstack_dashboard/local
mkdir -p $L/local_settings.d $L/krateo_backchannel /var/lib/horizon
rm -f $L/local_settings.py
cp /work/local_settings.py $L/local_settings.py
cp /bc/*.py $L/krateo_backchannel/
# The control of the Referer cases: the same Horizon with the setting turned back on (Horizon's default)
if [ "${REFERER_CONTROL:-0}" = 1 ]; then echo "WEBSSO_USE_HTTP_REFERER = True" > $L/local_settings.d/_98_referer_control.py; fi
cp /work/_90_krateo_backchannel.py $L/local_settings.d/
cd $SP
export DJANGO_SETTINGS_MODULE=openstack_dashboard.settings
django-admin migrate --noinput
exec django-admin runserver --noreload --insecure 0.0.0.0:8000
