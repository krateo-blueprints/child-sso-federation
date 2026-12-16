# RECOVERY_STEPS: the manual recovery to run after the IdentityDomain create got a 5xx that never reached Keystone.
# This file is sourced by recovery.sh. It is EMPTY on purpose: the steps come from the rest-dynamic-controller
# owners. While it holds no commands the job prints RECOVERY-NOT-PROVIDED and fails.
#
# Available when sourced: NS (namespace), KS_DIR, and every helper in lib.sh (log, cr_states, kubectl is on PATH).
# The CRs are identitydomains.identity.openstack.krateo.io/federation-domain and
# identityprojects.identity.openstack.krateo.io/federation-project in namespace $NS.
# Do not read Secrets and do not touch Keystone directly: the point is what an operator can do through the cluster.
