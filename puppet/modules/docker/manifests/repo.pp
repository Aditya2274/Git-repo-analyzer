# ==============================================================================
# Class: docker::repo
# Purpose: Configures Docker's official Ubuntu APT repository and verified key.
# Target: Ubuntu Noble on cicd-server.
# ==============================================================================

class docker::repo (
  Boolean   $manage_repo     = true,
  String[1] $keyring_dir     = '/etc/apt/keyrings',
  String[1] $keyring_file    = '/etc/apt/keyrings/docker.asc',
  String[1] $apt_source_file = '/etc/apt/sources.list.d/docker.sources',
  String[1] $gpg_key_url     = 'https://download.docker.com/linux/ubuntu/gpg',
  String[1] $repo_base_url   = 'https://download.docker.com/linux/ubuntu',
) {
  $codename     = $facts['os']['distro']['codename']
  $architecture = $facts['os']['architecture']

  if $repo_base_url !~ /^https:\/\/download\.docker\.com\/linux\/ubuntu\/?$/ {
    fail('Docker repository must use the official HTTPS Docker Ubuntu repository')
  }

  if $gpg_key_url !~ /^https:\/\/download\.docker\.com\/linux\/ubuntu\/gpg$/ {
    fail('Docker signing key must use the official HTTPS Docker Ubuntu GPG URL')
  }

  if $facts['os']['name'] != 'Ubuntu' or $codename != 'noble' {
    fail("Docker module supports Ubuntu Noble only; detected ${facts['os']['name']} ${codename}")
  }

  if $architecture !~ /^(amd64|arm64|armhf|ppc64el|s390x)$/ {
    fail("Unsupported Docker repository architecture: ${architecture}")
  }

  if $manage_repo {
    package { 'gnupg':
      ensure => present,
    }

    file { $keyring_dir:
      ensure  => directory,
      owner   => 'root',
      group   => 'root',
      mode    => '0755',
      require => Package['ca-certificates'],
    }

    file { '/usr/local/sbin/docker-verify-gpg-key':
      ensure  => file,
      source  => 'puppet:///modules/docker/verify-gpg-key.sh',
      owner   => 'root',
      group   => 'root',
      mode    => '0755',
      require => Package['gnupg'],
    }

    exec { 'docker_apt_gpg_key':
      command => "/usr/local/sbin/docker-verify-gpg-key '${gpg_key_url}' '${keyring_file}'",
      unless  => "test -x /usr/local/sbin/docker-verify-gpg-key && /usr/local/sbin/docker-verify-gpg-key --check '${keyring_file}'",
      path    => ['/usr/bin', '/bin', '/usr/sbin', '/sbin'],
      require => [
        File[$keyring_dir],
        File['/usr/local/sbin/docker-verify-gpg-key'],
        Package['curl'],
        Package['gnupg'],
      ],
      notify  => Exec['docker_apt_update'],
    }

    file { $keyring_file:
      ensure  => file,
      owner   => 'root',
      group   => 'root',
      mode    => '0644',
      require => Exec['docker_apt_gpg_key'],
    }

    file { $apt_source_file:
      ensure  => file,
      owner   => 'root',
      group   => 'root',
      mode    => '0644',
      content => "Types: deb\nURIs: ${repo_base_url}\nSuites: ${codename}\nComponents: stable\nArchitectures: ${architecture}\nSigned-By: ${keyring_file}\n",
      require => File[$keyring_file],
      notify  => Exec['docker_apt_update'],
    }

    exec { 'docker_apt_update':
      command     => '/usr/bin/apt-get update',
      refreshonly => true,
      path        => ['/usr/bin', '/bin', '/usr/sbin', '/sbin'],
      require     => [
        File[$keyring_file],
        File[$apt_source_file],
      ],
    }
  }
}
