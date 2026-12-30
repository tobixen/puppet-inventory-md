require 'spec_helper'

describe 'inventory_md' do
  # Default tests use Ubuntu (pip-based installation)
  context 'on Ubuntu with default parameters' do
    let(:facts) do
      {
        os: {
          'name' => 'Ubuntu',
          'family' => 'Debian',
          'release' => { 'major' => '22', 'full' => '22.04' },
        },
      }
    end

    it { is_expected.to compile.with_all_deps }

    it {
      is_expected.to contain_package('inventory-md').with(
        ensure: 'latest',
        name: 'inventory-md',
        provider: 'pip3',
      )
    }

    # The pip provider compares the resource name with `pip freeze`, which
    # never lists extras, so a name like 'inventory-md[chat]' is never found
    # and gets reinstalled on every agent run.  The check must not need
    # `pip install --dry-run`, which pip < 22.2 (Ubuntu 22.04) lacks.
    it {
      is_expected.to contain_exec('inventory-md-extras').with(
        command: "pip3 install 'inventory-md[chat]'",
        unless: "pip3 install --no-index --quiet 'inventory-md[chat]'",
        path: ['/usr/local/bin', '/usr/bin', '/bin'],
        require: 'Package[inventory-md]',
      )
    }

    it { is_expected.to contain_file('/etc/inventory-system').with_ensure('directory') }

    it {
      is_expected.to contain_file('/etc/systemd/system/inventory-api@.service').with(
        ensure: 'file',
        mode: '0644',
      )
    }

    it {
      is_expected.to contain_file('/etc/systemd/system/inventory-web@.service').with(
        ensure: 'file',
        mode: '0644',
      )
    }

    it { is_expected.to contain_exec('systemd-daemon-reload').with_refreshonly(true) }
  end

  context 'on RedHat with default parameters' do
    let(:facts) do
      {
        os: {
          'name' => 'RedHat',
          'family' => 'RedHat',
          'release' => { 'major' => '9', 'full' => '9.0' },
        },
      }
    end

    it { is_expected.to compile.with_all_deps }

    it {
      is_expected.to contain_package('inventory-md').with(
        provider: 'pip3',
      )
    }
  end

  context 'on Archlinux without aur module' do
    let(:facts) do
      {
        os: {
          'name' => 'Archlinux',
          'family' => 'Archlinux',
        },
      }
    end

    # Without the aur module available, should fall back to pip
    it { is_expected.to compile.with_all_deps }

    it {
      is_expected.to contain_package('inventory-md').with(
        provider: 'pip3',
      )
    }
  end

  context 'with custom pip_extras' do
    let(:params) { { pip_extras: ['chat', 'barcode'] } }

    it { is_expected.to compile.with_all_deps }

    it {
      is_expected.to contain_package('inventory-md').with(
        name: 'inventory-md',
      )
    }

    it {
      is_expected.to contain_exec('inventory-md-extras').with_command(
        "pip3 install 'inventory-md[chat,barcode]'",
      )
    }
  end

  context 'with package_ensure absent' do
    let(:params) { { package_ensure: 'absent' } }

    it { is_expected.to compile.with_all_deps }
    it { is_expected.to contain_package('inventory-md').with_ensure('absent') }
    it { is_expected.not_to contain_exec('inventory-md-extras') }
  end

  context 'with a pip extra that is not a plain name' do
    let(:params) { { pip_extras: ["chat'; touch /tmp/x; '"] } }

    it { is_expected.to compile.and_raise_error(%r{pip_extras}) }
  end

  context 'with empty pip_extras' do
    let(:params) { { pip_extras: [] } }

    it { is_expected.to compile.with_all_deps }

    it {
      is_expected.to contain_package('inventory-md').with(
        name: 'inventory-md',
      )
    }

    it { is_expected.not_to contain_exec('inventory-md-extras') }
  end

  context 'with an instance' do
    let(:params) do
      {
        instances: {
          'test' => {
            'datadir'  => '/var/www/inventory/test',
            'api_port' => 8800,
          },
        },
      }
    end

    it { is_expected.to compile.with_all_deps }
    it { is_expected.to contain_inventory_md__instance('test') }

    # The API needs the extras (chat) to be in place, and restarted when
    # they arrive
    it { is_expected.to contain_exec('inventory-md-extras').that_notifies('Service[inventory-api@test]') }
  end

  context 'with anthropic_api_key' do
    let(:params) do
      {
        anthropic_api_key: 'sk-ant-test123',
        instances: {
          'myinv' => {
            'datadir' => '/data/myinv',
          },
        },
      }
    end

    it { is_expected.to compile.with_all_deps }

    it {
      is_expected.to contain_inventory_md__instance('myinv').with(
        anthropic_api_key: 'sk-ant-test123',
      )
    }
  end

  describe 'the restart policy' do
    units = ['inventory-api@.service', 'inventory-web@.service']
    dropins = units.map { |u| "/etc/systemd/system/#{u}.d/inventory_md-restart.conf" }

    # Left to the units, and nothing else in their drop-in directories touched
    context 'by default' do
      it 'has no drop-in' do
        dropins.each do |d|
          is_expected.to contain_file(d).with_ensure('absent')
          is_expected.not_to contain_file(File.dirname(d))
        end
      end
    end

    context 'with a pause, a number of tries and an interval' do
      let(:params) do
        { restart_sec: 30, restart_tries: 4, restart_interval_sec: 600,
          instances: { 'test' => { 'datadir' => '/var/www/inventory/test' } } }
      end

      it { is_expected.to compile.with_all_deps }

      it 'sets them for both units, and reloads systemd' do
        dropins.each do |d|
          is_expected.to contain_file(File.dirname(d)).with_ensure('directory')
          is_expected.to contain_file(d)
            .with_ensure('file')
            .with_content("# Managed by Puppet\n[Unit]\nStartLimitIntervalSec=600\nStartLimitBurst=4\n\n[Service]\nRestartSec=30\n")
            .that_notifies('Exec[systemd-daemon-reload]')
        end
      end

      # A daemon-reload is enough for these settings
      it 'does not restart the service' do
        is_expected.not_to contain_exec('systemd-daemon-reload').that_notifies('Service[inventory-api@test]')
      end
    end

    context 'with a pause only' do
      let(:params) { { restart_sec: 60 } }

      it {
        is_expected.to contain_file(dropins[0]).with_content("# Managed by Puppet\n[Service]\nRestartSec=60\n")
      }
    end

    context 'with a number of tries only' do
      let(:params) { { restart_tries: 5 } }

      it {
        is_expected.to contain_file(dropins[0])
          .with_content("# Managed by Puppet\n[Unit]\nStartLimitIntervalSec=900\nStartLimitBurst=5\n")
      }
    end

    # The units come from the package there, the drop-ins do not
    context 'on Archlinux with the aur module' do
      let(:facts) { { os: { 'name' => 'Archlinux', 'family' => 'Archlinux' } } }
      let(:pre_condition) { 'define aur($ensure) {}' }
      let(:params) { { restart_sec: 30, instances: { 'test' => { 'datadir' => '/srv/test' } } } }

      it { is_expected.to compile.with_all_deps }

      it 'has the drop-ins and no unit files' do
        units.each { |u| is_expected.not_to contain_file("/etc/systemd/system/#{u}") }
        dropins.each { |d| is_expected.to contain_file(d).with_content(%r{^RestartSec=30$}) }
      end
    end

    # systemd counts the starts within the interval
    context 'with an interval that ends before the last try' do
      let(:params) { { restart_sec: 30, restart_tries: 5, restart_interval_sec: 150 } }

      it { is_expected.to compile.and_raise_error(%r{never give up}) }
    end
  end

  describe 'service_ensure' do
    let(:params) do
      { service_ensure: 'unmanaged',
        instances: {
          'a' => { 'datadir' => '/srv/a' },
          'b' => { 'datadir' => '/srv/b', 'api_port' => 8766, 'service_ensure' => 'running' },
        } }
    end

    it { is_expected.to compile.with_all_deps }
    it { is_expected.to contain_service('inventory-api@a').with_enable(true).without_ensure }

    it 'can be overridden for one instance' do
      is_expected.to contain_service('inventory-api@b').with_ensure('running')
    end
  end
end
