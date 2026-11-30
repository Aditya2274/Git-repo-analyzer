# ==============================================================================
# Class: application::identity
# Purpose: Creates the dedicated Git Repository Analyzer backend system
#          group and service account before release preparation.
# Target: app-server exclusively.
# ==============================================================================
class application::identity (
  Boolean $manage_users  = true,
  String[1] $backend_user  = 'gitrepo',
  String[1] $backend_group = 'gitrepo',
) {
  if $manage_users {
    group { $backend_group:
      ensure => present,
      system => true,
    }

    user { $backend_user:
      ensure     => present,
      gid        => $backend_group,
      system     => true,
      home       => '/nonexistent',
      managehome => false,
      shell      => '/usr/sbin/nologin',
      comment    => 'Git Repository Analyzer Backend Service',
      require    => Group[$backend_group],
    }
  }
}
