import os
DEBUG = False
SECRET_KEY = os.environ["HORIZON_SECRET_KEY"]
ALLOWED_HOSTS = ["*"]
DATABASES = {"default": {"ENGINE": "django.db.backends.sqlite3", "NAME": "/var/lib/horizon/horizon.db"}}
SESSION_ENGINE = "django.contrib.sessions.backends.db"
# no SESSION_TIMEOUT: Horizon keeps its own default (3600 s idle); the session ends with the Keystone token
OPENSTACK_KEYSTONE_URL = "http://keystone:5000/v3"
OPENSTACK_API_VERSIONS = {"identity": 3}
OPENSTACK_KEYSTONE_DEFAULT_ROLE = "member"
OPENSTACK_ENDPOINT_TYPE = "publicURL"
WEBSSO_ENABLED = True
WEBSSO_INITIAL_CHOICE = "openid"
WEBSSO_KEYSTONE_URL = "https://keystone.proof.test/v3"
# the same line the chart sets (files/openstack-cr-external.yaml, componentValues.horizon...config.raw): Horizon asks Keystone at its configured address, not at the Referer
WEBSSO_USE_HTTP_REFERER = 0
WEBSSO_CHOICES = (("credentials", "Keystone Credentials"), ("openid", "Platform"))
WEBSSO_IDP_MAPPING = {"openid": ("platform", "openid")}
SECURE_PROXY_SSL_HEADER = ("HTTP_X_FORWARDED_PROTO", "https")
CSRF_TRUSTED_ORIGINS = ["https://horizon.proof.test"]
CSRF_COOKIE_SECURE = True
SESSION_COOKIE_SECURE = True
SESSION_COOKIE_HTTPONLY = True
COMPRESS_OFFLINE = False
COMPRESS_ENABLED = False
LOGGING = {"version": 1, "disable_existing_loggers": False,
           "handlers": {"console": {"class": "logging.StreamHandler"}},
           "root": {"handlers": ["console"], "level": "WARNING"},
           "loggers": {"django.request": {"handlers": ["console"], "level": "ERROR", "propagate": False},
                       "openstack_auth": {"handlers": ["console"], "level": "DEBUG", "propagate": False},
                       "openstack_dashboard.local.krateo_backchannel": {"handlers": ["console"], "level": "DEBUG", "propagate": False}}}
CACHES = {"default": {"BACKEND": "django.core.cache.backends.locmem.LocMemCache"}}
