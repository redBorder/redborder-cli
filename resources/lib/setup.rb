RBSCRIPTS = "#{ENV['RBDIR'] || '/usr/lib/redborder'}/scripts" unless defined?(RBSCRIPTS)

class SetupCmd < CmdParse::Command
  def initialize
    super('setup')
    short_desc('Manage configuration')
    add_command(SetupWizardCmd.new, default: true)
    add_command(SetupNetworkCmd.new)
    add_command(SetupDnsCmd.new)
    add_command(SetupSegmentsCmd.new)
  end
end

# Base class for setup subcommands that launch a node script.
# The script is only present on the node types that support the action
# (i.e. rb_change_segments only exists on IPS/intrusion sensors).
class SetupScriptCmd < CmdParse::Command
  def initialize(name, desc, script, script_args = [])
    super(name, takes_commands: false)
    short_desc(desc)
    @script = script
    @script_args = script_args
    options.on('-f', '--force', 'Force execution in non local tty') do
      @force = true
    end
  end

  def execute
    unless File.exist?("#{RBSCRIPTS}/#{@script}.rb")
      puts "This option is not available on this node type"
      exit 1
    end
    args = @script_args.dup
    args << '-f' if @force
    ret = system(@script, *args)
    if ret.nil?
      puts "Error: #{@script} could not be executed (is #{ENV['RBBIN'] || '/usr/lib/redborder/bin'}/#{@script} missing? try 'rb_rubywrapper.sh -c')"
    end
    exit(1) unless ret
  end
end

class SetupWizardCmd < SetupScriptCmd
  def initialize
    super('wizard', 'Start setup wizard', 'rb_setup_wizard')
  end
end

class SetupNetworkCmd < SetupScriptCmd
  def initialize
    super('network', 'Change network configuration (IP, management interface, DNS)', 'rb_change_network')
  end
end

class SetupDnsCmd < SetupScriptCmd
  def initialize
    super('dns', 'Change DNS servers', 'rb_change_network', ['-d'])
  end
end

class SetupSegmentsCmd < SetupScriptCmd
  def initialize
    super('segments', 'Change network segments (bridges)', 'rb_change_segments')
  end
end

$parser.add_command(SetupCmd.new)
