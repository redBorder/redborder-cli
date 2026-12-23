require "#{File.dirname(__FILE__)}/utils.rb" # same path as rbcli.rb, not the real one: loaded once
require 'yaml'
require 'fileutils'

class S3Cmd < CmdParse::Command
  def initialize
    super('s3')
    short_desc('S3 (SeaweedFS) of the managers')
    add_command(S3StatusCmd.new, default: true)
  end
end

# rbcli s3 status: rb_seaweedfs_status.sh (masters, volume servers, replication, connectivity,
# buckets) and a write test: an object is written, read and deleted in the bucket of the
# managers, through s3.service (as the services that use S3)
class S3StatusCmd < CmdParse::Command
  STATUS_SCRIPT = '/usr/lib/redborder/bin/rb_seaweedfs_status.sh'.freeze
  S3CFG = '/root/.s3cfg_initial'.freeze
  S3_CONF = '/etc/redborder/s3_init_conf.yml'.freeze
  OP_TIMEOUT = 30

  def initialize
    $parser.data[:verbose_s3] = false
    $parser.data[:no_write] = false
    $parser.data[:no_color] = false
    super('status', takes_commands: false)
    short_desc('Status of S3: SeaweedFS cluster and a write test')
    options.on('-v', '--verbose', 'Also the raw output of the weed shell commands') { $parser.data[:verbose_s3] = true }
    options.on('-W', '--no-write', 'Do not run the write test') { $parser.data[:no_write] = true }
    options.on('-n', '--no-color', 'Print without colors') { $parser.data[:no_color] = true }
  end

  def execute
    Utils.instance.require_manager!('rbcli s3 status')
    rc = 0
    if File.executable?(STATUS_SCRIPT)
      args = $parser.data[:verbose_s3] ? ['-v'] : []
      system(STATUS_SCRIPT, *args)
      rc = $?.exitstatus || 2
    else
      RbcliTable.status_line(:warning, "#{STATUS_SCRIPT} not found")
      rc = 1
    end
    write_ok = $parser.data[:no_write] || write_test
    exit(write_ok ? rc : 2)
  end

  private

  # s3cmd configuration and bucket: the ones of the services (passwords/s3 data bag), or the ones
  # of the installation (only in the manager that configured S3)
  def s3_access
    secrets = Utils.instance.data_bag_item('passwords', 's3')
    if secrets['s3_access_key_id'] && secrets['s3_secret_key_id'] && secrets['s3_host']
      require 'tmpdir'
      dir = Dir.mktmpdir('rbcli-s3cfg') # 0700
      cfg = File.join(dir, 's3cfg')
      File.write(cfg, <<~CFG, perm: 0o600)
        [default]
        access_key = #{secrets['s3_access_key_id']}
        secret_key = #{secrets['s3_secret_key_id']}
        host_base = #{secrets['s3_host']}
        host_bucket = #{secrets['s3_host']}
        use_https = True
        check_ssl_certificate = False
        check_ssl_hostname = False
        signature_v2 = False
      CFG
      return [cfg, secrets['s3_bucket'] || 'bucket', dir]
    end
    bucket = YAML.safe_load(File.read(S3_CONF))['s3']['bucket']
    File.exist?(S3CFG) && bucket ? [S3CFG, bucket, nil] : nil
  rescue StandardError
    nil
  end

  def write_test
    puts
    puts RbcliTable.paint('Write test', :bold)
    s3cfg, bucket, tmp_dir = s3_access
    unless s3cfg
      RbcliTable.status_line(:warning, "not run: no S3 credentials (passwords/s3 data bag or #{S3CFG})")
      return true
    end

    require 'tempfile'
    key = "s3://#{bucket}/rbcli-write-test/#{Utils.instance.local_node_name}-#{Time.now.to_i}-#{rand(10_000)}"
    content = "rbcli s3 status write test #{Time.now.utc}\n"
    src = Tempfile.new('rbcli-s3')
    dst = Tempfile.new('rbcli-s3')
    src.write(content)
    src.close
    ok = true
    written = false
    steps = [['put', ['put', src.path, key]], ['get', ['get', '--force', key, dst.path]], ['delete', ['del', key]]]
    steps.each do |name, args|
      started = Time.now
      out = `timeout #{OP_TIMEOUT} s3cmd -c #{s3cfg} #{args.join(' ')} 2>&1`
      elapsed = Kernel.format('%.2fs', Time.now - started)
      if $?.success?
        written = true if name == 'put'
        written = false if name == 'delete'
        if name == 'get' && File.read(dst.path) != content
          RbcliTable.status_line(:error, 'get: the object read is not the one written')
          ok = false
        else
          RbcliTable.status_line(:ok, "#{name.ljust(7)}#{elapsed}")
        end
      else
        error = $?.exitstatus == 124 ? "no answer in #{OP_TIMEOUT}s" : out.lines.grep(/ERROR|WARNING/).last.to_s.strip
        RbcliTable.status_line(:error, "#{name.ljust(7)}failed: #{error}")
        ok = false
        break unless name == 'get'
      end
    end
    ok
  ensure
    # Never leave the test object in the bucket, also if the test was interrupted
    system('timeout', OP_TIMEOUT.to_s, 's3cmd', '-c', s3cfg, 'del', key, %i[out err] => File::NULL) if written
    src&.unlink
    dst&.unlink
    FileUtils.rm_rf(tmp_dir) if tmp_dir
  end
end

$parser.add_command(S3Cmd.new)
