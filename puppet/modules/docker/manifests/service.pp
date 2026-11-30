# ==============================================================================
# Class: docker::service
# Purpose: Ensures the Docker daemon is enabled and running.
# ==============================================================================

class docker::service (
  Boolean $manage_service = true,
  Boolean $manage_packages = true,
  String[1] $engine_package = 'docker-ce',
  String[1] $service_name = 'docker',
) {
  if $manage_service {
    $service_requirements = $manage_packages ? {
      true    => Package[$engine_package],
      default => undef,
    }

    service { $service_name:
      ensure  => running,
      enable  => true,
      require => $service_requirements,
    }
  }
}
