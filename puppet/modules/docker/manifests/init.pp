# ==============================================================================
# Class: docker
# Purpose: Orchestrates Docker repository, installation, group and service.
# Target: cicd-server exclusively.
# ==============================================================================

class docker (
  Boolean $enforce_node = true,
  Boolean $manage_repo = true,
  Boolean $manage_packages = true,
  Boolean $manage_service = true,
  String[1] $docker_group = 'docker',
  String[1] $engine_package = 'docker-ce',
  String[1] $service_name = 'docker',
) {
  if $enforce_node and $trusted['certname'] != 'cicd-server' {
    fail("Docker is restricted to cicd-server; attempted inclusion on '${trusted['certname']}'")
  }

  class { 'docker::repo':
    manage_repo => $manage_repo,
  }

  class { 'docker::install':
    manage_packages  => $manage_packages,
    engine_package   => $engine_package,
    docker_group     => $docker_group,
  }

  class { 'docker::service':
    manage_service  => $manage_service,
    manage_packages => $manage_packages,
    engine_package  => $engine_package,
    service_name    => $service_name,
  }

  contain docker::repo
  contain docker::install
  contain docker::service

  Class['docker::repo']
  -> Class['docker::install']
  -> Class['docker::service']
}
