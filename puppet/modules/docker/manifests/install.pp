# ==============================================================================
# Class: docker::install
# Purpose: Installs Docker Engine, CLI, containerd and official CLI plugins.
# ==============================================================================

class docker::install (
  Boolean $manage_packages = true,
  String[1] $engine_package = 'docker-ce',
  String[1] $cli_package = 'docker-ce-cli',
  String[1] $containerd_package = 'containerd.io',
  String[1] $buildx_package = 'docker-buildx-plugin',
  String[1] $compose_package = 'docker-compose-plugin',
  String[1] $docker_group = 'docker',
) {
  if $manage_packages {
    package { [
      $containerd_package,
      $cli_package,
      $buildx_package,
      $compose_package,
      $engine_package,
    ]:
      ensure  => present,
      require => Class['docker::repo'],
    }
  }

  group { $docker_group:
    ensure => present,
  }
}
