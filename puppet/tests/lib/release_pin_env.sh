# shellcheck shell=bash
# ------------------------------------------------------------------------------
# Test fixture (ADR 013): the live app-server always carries the Jenkins-written release-pin
# fact (/etc/puppetlabs/facter/facts.d/gra_release.yaml) consumed by hieradata/nodes/app-server.yaml.
# Suites that compile the production site.pp for app-server against the repo Hiera data need the
# same input; without it catalog compilation fails closed BY DESIGN (see test_release_pin_fact.sh).
# Values mirror the currently deployed release. Facter reads FACTER_<name> environment facts.
# ------------------------------------------------------------------------------
export FACTER_gra_release_version="${FACTER_gra_release_version:-20261129-123918}"
export FACTER_gra_release_sha256="${FACTER_gra_release_sha256:-a78ab0565bdb7d7638542b00606dc9942e1c0917946e447c40792d8a2b8992b1}"
# Public origin (application::cors_origin): test-only hostname, deliberately not an IP address.
export FACTER_gra_public_origin="${FACTER_gra_public_origin:-http://app-server.test}"
