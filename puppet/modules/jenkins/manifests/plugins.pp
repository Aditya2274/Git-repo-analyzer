# ==============================================================================
# Class: jenkins::plugins
# Purpose: Resolve pinned Jenkins plugins and mandatory dependencies in an
#          isolated staging directory, then synchronize changed plugin files.
# Target: cicd-server (EC2 3) exclusively.
#
# Safety:
#   - Never downloads directly into JENKINS_HOME/plugins.
#   - Never removes unrelated installed plugins.
#   - Does not declare or manage the Jenkins service.
#   - Plugin changes notify the existing service only when manage_service=true.
#   - No Jenkins credentials or API tokens are required.
# ==============================================================================
class jenkins::plugins (
  Boolean   $manage_plugins  = true,
  Boolean   $manage_ownership = true,
  Boolean   $manage_service  = true,
  Boolean   $manage_packages = true,
  String[1] $jenkins_user    = 'jenkins',
  String[1] $jenkins_group   = 'jenkins',
  String[1] $jenkins_home    = '/var/lib/jenkins',
  String[1] $service_name    = 'jenkins',
  String[1] $jenkins_version = '2.580.3',
  String[1] $package_name    = 'jenkins',
  String[1] $java_package    = 'openjdk-21-jre-headless',
) {
  if $manage_plugins {
    $manager_version = '2.16.0'
    $manager_dir     = '/usr/local/lib/jenkins-plugin-manager'
    $manager_jar     = "${manager_dir}/jenkins-plugin-manager-${manager_version}.jar"
    $manifest_dir    = '/etc/jenkins'
    $manifest_file   = "${manifest_dir}/plugins.txt"
    $cache_dir       = '/var/cache/jenkins-plugin-manager'
    $staging_dir     = "${cache_dir}/staging"
    $inputs_file     = "${cache_dir}/inputs.sha256"
    $staging_manifest = "${cache_dir}/staging.sha256"
    $live_dir        = "${jenkins_home}/plugins"
    $jenkins_war     = '/usr/share/java/jenkins.war'
    $update_center   = "https://updates.jenkins.io/update-center.actual.json?version=${jenkins_version}"
    $manager_url     = "https://github.com/jenkinsci/plugin-installation-manager-tool/releases/download/${manager_version}/jenkins-plugin-manager-${manager_version}.jar"

    file { $manager_dir:
      ensure => directory,
      owner  => 'root',
      group  => 'root',
      mode   => '0755',
    }

    file { $manifest_dir:
      ensure => directory,
      owner  => 'root',
      group  => 'root',
      mode   => '0755',
    }

    file { $manifest_file:
      ensure  => file,
      source  => 'puppet:///modules/jenkins/plugins.txt',
      owner   => 'root',
      group   => 'root',
      mode    => '0644',
      require => File[$manifest_dir],
    }

    file { $cache_dir:
      ensure => directory,
      owner  => 'root',
      group  => 'root',
      mode   => '0755',
    }

    file { $staging_dir:
      ensure  => directory,
      owner   => 'root',
      group   => 'root',
      mode    => '0755',
      require => File[$cache_dir],
    }

    if $manage_ownership {
      file { $live_dir:
        ensure  => directory,
        owner   => $jenkins_user,
        group   => $jenkins_group,
        mode    => '0750',
        require => File[$jenkins_home],
      }
    } else {
      file { $live_dir:
        ensure  => directory,
        require => File[$jenkins_home],
      }
    }

    if $manage_packages {
      package { ['rsync', 'util-linux']:
        ensure => present,
      }
    }

    $manager_download_requires = $manage_packages ? {
      true    => [Package['curl']],
      default => [],
    }

    $plugin_sync_requires = $manage_packages ? {
      true    => [
        Package['rsync'],
        Package['util-linux'],
      ],
      default => [],
    }

    $manager_sha256 = 'b3e9704f8259ec3d0479703039e2ad5a0a15abb97808ad70d5a59ba2fdd73197'

    exec { 'jenkins_plugin_manager_download':
      command => "/bin/bash -o pipefail -c '/usr/bin/curl --fail --location --silent --show-error --retry 2 --output \"${manager_jar}.tmp\" \"${manager_url}\" && /usr/bin/printf \"%s  %s\\n\" \"${manager_sha256}\" \"${manager_jar}.tmp\" | /usr/bin/sha256sum --check --status && /bin/chmod 0644 \"${manager_jar}.tmp\" && /bin/mv -f \"${manager_jar}.tmp\" \"${manager_jar}\"'",
      unless  => "/bin/bash -c '/usr/bin/printf \"%s  %s\\n\" \"${manager_sha256}\" \"${manager_jar}\" | /usr/bin/sha256sum --check --status'",
      path    => ['/usr/bin', '/bin'],
      require => [File[$manager_dir]] + $manager_download_requires,
    }

    $plugin_package_requires = $manage_packages ? {
      true    => [
        Package[$package_name],
        Package[$java_package],
      ],
      default => [],
    }

    exec { 'jenkins_plugins_resolve':
      command => "/bin/bash -c '/usr/bin/java -jar \"${manager_jar}\" --plugin-file \"${manifest_file}\" --plugin-download-directory \"${staging_dir}\" --clean-download-directory --latest false --jenkins-update-center \"${update_center}\" --war \"${jenkins_war}\" && /usr/bin/find \"${staging_dir}\" -type f \\( -name \"*.jpi\" -o -name \"*.hpi\" \\) -print -quit | /bin/grep -q . && (cd \"${staging_dir}\" && /usr/bin/find . -type f \\( -name \"*.jpi\" -o -name \"*.hpi\" \\) -print0 | /usr/bin/sort -z | /usr/bin/xargs -0 /usr/bin/sha256sum > \"${staging_manifest}\") && /usr/bin/sha256sum \"${manifest_file}\" \"${manager_jar}\" \"${jenkins_war}\" > \"${inputs_file}\"'",
      unless  => "/bin/bash -c '/usr/bin/sha256sum --status --check \"${inputs_file}\" && (cd \"${staging_dir}\" && /usr/bin/sha256sum --status --check \"${staging_manifest}\")'",
      path    => ['/usr/bin', '/bin'],
      require => [
        Exec['jenkins_plugin_manager_download'],
        File[$manifest_file],
        File[$staging_dir],
      ] + $plugin_package_requires,
    }

    $rsync_base = "/usr/bin/rsync --archive --checksum --include='*.jpi' --include='*.hpi' --exclude='*'"

    $sync_command = $manage_ownership ? {
      true    => "${rsync_base} --chown=${jenkins_user}:${jenkins_group} '${staging_dir}/' '${live_dir}/'",
      default => "/usr/sbin/runuser -u '${jenkins_user}' -- /usr/bin/rsync --archive --no-owner --no-group --checksum --include='*.jpi' --include='*.hpi' --exclude='*' '${staging_dir}/' '${live_dir}/'",
    }

    $sync_check = $manage_ownership ? {
      true    => "/bin/bash -o pipefail -c \"/usr/bin/rsync --dry-run --itemize-changes --archive --checksum --include='*.jpi' --include='*.hpi' --exclude='*' --chown=${jenkins_user}:${jenkins_group} '${staging_dir}/' '${live_dir}/' | /usr/bin/awk 'BEGIN { changed = 0 } /^>/ { changed = 1 } END { exit changed ? 1 : 0 }'\"",
      default => "/bin/bash -o pipefail -c \"/usr/sbin/runuser -u '${jenkins_user}' -- /usr/bin/rsync --dry-run --itemize-changes --archive --no-owner --no-group --checksum --include='*.jpi' --include='*.hpi' --exclude='*' '${staging_dir}/' '${live_dir}/' | /usr/bin/awk 'BEGIN { changed = 0 } /^>/ { changed = 1 } END { exit changed ? 1 : 0 }'\"",
    }

    if $manage_service {
      exec { 'jenkins_plugins_sync':
        command => $sync_command,
        unless  => $sync_check,
        path    => ['/usr/bin', '/usr/sbin', '/bin'],
        require => [
          Exec['jenkins_plugins_resolve'],
          File[$live_dir],
        ] + $plugin_sync_requires,
        notify  => Service[$service_name],
      }
    } else {
      exec { 'jenkins_plugins_sync':
        command => $sync_command,
        unless  => $sync_check,
        path    => ['/usr/bin', '/usr/sbin', '/bin'],
        require => [
          Exec['jenkins_plugins_resolve'],
          File[$live_dir],
        ] + $plugin_sync_requires,
      }
    }
  }
}
