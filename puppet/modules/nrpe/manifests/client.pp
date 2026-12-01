# ==============================================================================
# Class: nrpe::client
# Purpose: Installs the check_nrpe plugin for Nagios check execution.
# ==============================================================================
class nrpe::client (
  String[1] $plugin_package  = 'nagios-nrpe-plugin',
  String[1] $check_nrpe_path = '/usr/lib/nagios/plugins/check_nrpe',
) {
  package { $plugin_package:
    ensure => present,
  }

  # Local memory check executed directly by Nagios Core on app-server (AGENTS.md section 10).
  # Same script as the NRPE 'check_mem' command on puppet-server / cicd-server.
  file { '/usr/lib/nagios/plugins/check_mem_available.sh':
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0755',
    source  => 'puppet:///modules/nrpe/check_mem_available.sh',
    require => Package[$plugin_package],
  }
}
