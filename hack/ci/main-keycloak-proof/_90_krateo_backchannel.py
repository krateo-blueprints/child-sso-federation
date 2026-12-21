# Same shape as horizon chart templates/_backchannel_logout.tpl renders.
import json as _j
import os
ADD_INSTALLED_APPS = list(ADD_INSTALLED_APPS) + ["openstack_dashboard.local.krateo_backchannel"]
AUTHENTICATION_URLS = list(AUTHENTICATION_URLS) + ["openstack_dashboard.local.krateo_backchannel.urls"]
KRATEO_BACKCHANNEL = _j.loads(os.environ["KRATEO_BACKCHANNEL_JSON"])
