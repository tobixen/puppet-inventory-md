# @summary Manages installation and configuration of inventory-system instances
#
# This class installs the inventory-system application and manages multiple
# instances for tracking home inventories.
#
# @param instances
#   Hash of inventory instances to create. Each key is the instance name,
#   and the value is a hash of parameters for inventory_md::instance.
#
# @param anthropic_api_key
#   Optional Anthropic API key for Claude chat functionality.
#
# @param package_ensure
#   Version or 'present'/'latest' for the pip package. Default: 'latest'
#
# @param pip_extras
#   Pip extras to install, e.g., ['chat', 'barcode']. Default: ['chat']
#   Only used when installing from PyPI (non-Arch systems).
#
# @param service_ensure
#   Whether Puppet starts the API services when they are down: 'running' or
#   'unmanaged', see inventory_md::instance, where it can be set for one
#   instance.  Default: 'running'
#
# @param restart_sec
#   Pause in seconds before systemd restarts a service that failed.
#   Default: undef, what the units say (5)
#
# @param restart_tries
#   Number of starts within restart_interval_sec after which systemd gives up
#   and leaves the service failed.  Starts by hand count too.  Default: undef,
#   systemd's own limit of 5 starts in 10 s, which only a restart_sec of 1
#   reaches; with a longer pause it tries forever
#
# @param restart_interval_sec
#   The interval in seconds for restart_tries, and only used with it.  It has
#   to be longer than the tries take.  Default: 900
#
# @example Basic usage
#   class { 'inventory_md':
#     anthropic_api_key => 'sk-ant-...',
#     instances         => {
#       'home' => {
#         datadir  => '/var/www/inventory/home',
#         api_port => 8765,
#       },
#     },
#   }
#
# @example Leave a service that was stopped, or that keeps failing, down
#   class { 'inventory_md':
#     service_ensure => 'unmanaged',
#     restart_sec    => 30,
#     restart_tries  => 5,
#   }
#
class inventory_md (
  Hash $instances                    = {},
  Optional[String] $anthropic_api_key = undef,
  String $package_ensure             = 'latest',
  Array[Pattern[/\A[A-Za-z0-9._-]+\z/]] $pip_extras = ['chat'],
  Enum['running', 'unmanaged'] $service_ensure = 'running',
  Optional[Integer[1]] $restart_sec = undef,
  Optional[Integer[1]] $restart_tries = undef,
  Integer[1] $restart_interval_sec = 900,
) {
  # Start number restart_tries + 1 is the one systemd refuses, and only if it
  # is within the interval
  if $restart_tries {
    $_tries_take = $restart_tries * pick($restart_sec, 5)
    if $restart_interval_sec <= $_tries_take {
      fail("inventory_md: ${restart_tries} tries take ${_tries_take} s, so with a restart_interval_sec of ${restart_interval_sec} systemd would never give up")
    }
  }

  # Determine installation method based on OS and available modules
  # On Arch Linux with puppet-aur module available, use AUR package
  # Otherwise, install from PyPI using pip
  $os_name = $facts.dig('os', 'name')
  $use_aur = ($os_name == 'Archlinux') and defined('aur')

  if $use_aur {
    # Install from AUR - includes systemd services
    aur { 'inventory-md':
      ensure => $package_ensure,
    }
  } else {
    # Build package name with extras for pip
    $extras_str = $pip_extras.empty ? {
      true  => '',
      false => "[${pip_extras.join(',')}]",
    }
    $package_name = "inventory-md${extras_str}"

    # Install inventory-md from PyPI.  The extras go in an exec of their
    # own: the pip provider looks the resource name up in `pip freeze`,
    # which never lists extras, so 'inventory-md[chat]' was reinstalled
    # on every run.  The extras' own dependencies are not upgraded by
    # package_ensure => latest.  An offline install is the check rather
    # than `--dry-run`, which pip < 22.2 (Ubuntu 22.04) lacks: it exits 0
    # only when everything is already installed.
    package { 'inventory-md':
      ensure   => $package_ensure,
      name     => 'inventory-md',
      provider => pip3,
    }

    unless $pip_extras.empty or $package_ensure == 'absent' {
      exec { 'inventory-md-extras':
        command => "pip3 install '${package_name}'",
        unless  => "pip3 install --no-index --quiet '${package_name}'",
        path    => ['/usr/local/bin', '/usr/bin', '/bin'],
        require => Package['inventory-md'],
      }
      # The API needs the extras, and a restart once they are installed
      Exec['inventory-md-extras'] ~> Service <| tag == 'inventory_md::instance' |>
    }
  }

  # Create configuration directory
  file { '/etc/inventory-system':
    ensure => 'directory',
    mode   => '0755',
  }

  # Create parent directory for SKOS cache
  file { '/var/cache/inventory-md':
    ensure => 'directory',
    owner  => 'root',
    group  => 'root',
    mode   => '0755',
  }

  # For pip installations, we need to manage systemd template services
  # AUR package includes its own systemd files
  if !$use_aur {
    file {
      default:
        require => Package['inventory-md'],
        notify  => Exec['systemd-daemon-reload'];
      '/etc/systemd/system/inventory-api@.service':
        ensure  => 'file',
        mode    => '0644',
        content => epp('inventory_md/inventory-api@.service.epp');
      '/etc/systemd/system/inventory-web@.service':
        ensure  => 'file',
        mode    => '0644',
        content => epp('inventory_md/inventory-web@.service.epp');
    }
  }

  # The restart policy goes in drop-ins, which work for the units of the AUR
  # package as well.  It takes effect with a daemon-reload, without a restart.
  $_restart_dropin = $restart_sec or $restart_tries
  ['api', 'web'].each |String $unit| {
    $_dropin_dir = "/etc/systemd/system/inventory-${unit}@.service.d"
    if $_restart_dropin {
      file { $_dropin_dir:
        ensure => 'directory',
        mode   => '0755',
      }
    }
    file { "${_dropin_dir}/inventory_md-restart.conf":
      ensure  => stdlib::ensure($_restart_dropin, 'file'),
      mode    => '0644',
      content => epp('inventory_md/restart.conf.epp', {
        'restart_sec'          => $restart_sec,
        'restart_tries'        => $restart_tries,
        'restart_interval_sec' => $restart_interval_sec,
      }),
      notify  => Exec['systemd-daemon-reload'],
    }
  }

  # Reload systemd when unit files change
  exec { 'systemd-daemon-reload':
    command     => '/usr/bin/systemctl daemon-reload',
    refreshonly => true,
  }

  # Create instances from parameters
  $instances.each |String $name, Hash $params| {
    inventory_md::instance { $name:
      anthropic_api_key => $anthropic_api_key,
      use_aur           => $use_aur,
      *                 => { 'service_ensure' => $service_ensure } + $params,
    }
  }
}
