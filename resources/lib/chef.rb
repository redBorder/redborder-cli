require "#{File.dirname(__FILE__)}/cluster.rb"

class ChefCmd < CmdParse::Command
  def initialize
    super('chef')
    short_desc('chef-client of the managers: last runs, start a run')
    add_command(ChefStatusCmd.new, default: true)
    add_command(ChefRunCmd.new, default: false)
  end
end

# rbcli chef status [<node>|all]: last chef-client runs of the managers, and if one is running now
class ChefStatusCmd < CmdParse::Command
  def initialize
    $parser.data[:runs] = 5
    $parser.data[:no_color] = false
    super('status', takes_commands: false)
    short_desc('Last chef-client runs of this node, of a manager (<node>) or of every manager (all)')
    options.on('-r', '--runs N', Integer, 'Number of runs to show (default 5)') { |n| $parser.data[:runs] = n }
    options.on('-n', '--no-color', 'Print without colors') { $parser.data[:no_color] = true }
  end

  def execute(node = nil)
    utils = Utils.instance
    utils.require_manager!('rbcli chef status')
    nodes = utils.nodes_arg(node)
    remote = utils.run_on_managers(nodes, RbcliRemote.chef($parser.data[:runs]))
    failed = false
    remote.each do |host, (lines, error)|
      puts RbcliTable.paint(host, :bold)
      if error
        RbcliTable.status_line(:error, "could not be checked: #{error}")
        failed = true
        puts
        next
      end
      chef = RbcliChefRuns.new(lines)
      if chef.runs.empty?
        puts 'no runs of the chef-client daemon in the journal'
      else
        rows = chef.runs.map do |r|
          result = r[:result] == 'ok' ? ['ok', :green] : ['failed', :red]
          [r[:start] ? r[:start].localtime.strftime('%F %T') : '?', r[:duration].to_s, r[:updated].to_s, result,
           RbcliChefRuns.ago(r[:end])]
        end
        RbcliTable.print_table(['Start', 'Duration', 'Updated', 'Result', 'Finished'], rows)
      end
      puts RbcliTable.paint('a chef-client run is in progress', :yellow) if chef.running
      if chef.failed?
        failed = true
        f = chef.last_failure
        detail = f ? " (#{f[:time] ? f[:time].localtime.strftime('%F %T') : '?'}): #{f[:error]}" : ''
        RbcliTable.status_line(:error, "the last run failed#{detail}")
        puts '        see /var/chef/cache/cinc-stacktrace.out and journalctl -u chef-client'
      end
      puts
    end
    exit 1 if failed
  end
end

# rbcli chef run [<node>|all]: wakes up the chef-client daemon (USR1) of the managers, as
# rb_wakeup_chef.sh. With -w waits for the run and shows its result
class ChefRunCmd < CmdParse::Command
  WAIT_TIMEOUT = 1800

  def initialize
    $parser.data[:wait] = false
    $parser.data[:no_color] = false
    super('run', takes_commands: false)
    short_desc('Start a chef-client run in this node, in a manager (<node>) or in every manager (all)')
    options.on('-w', '--wait', 'Wait for the runs and show their result') { $parser.data[:wait] = true }
    options.on('-n', '--no-color', 'Print without colors') { $parser.data[:no_color] = true }
  end

  def execute(node = nil)
    utils = Utils.instance
    utils.require_manager!('rbcli chef run')
    nodes = utils.nodes_arg(node)
    p = Utils::LINE_PREFIX
    script = <<~BASH
      if ! systemctl is-active --quiet chef-client; then echo "#{p}error|the chef-client service is not running"; exit 0; fi
      pid=$(cat /var/chef/cache/cinc-client-running.pid 2>/dev/null)
      if [ -n "$pid" ] && ps -p "$pid" -o args= 2>/dev/null | grep -q cinc-client; then echo "#{p}running|$pid"; exit 0; fi
      if systemctl kill -s USR1 chef-client; then echo "#{p}started|$(date -u +%Y-%m-%dT%H:%M:%S%z)"; else echo "#{p}error|systemctl kill failed"; fi
    BASH
    remote = utils.run_on_managers(nodes, script)
    started = {}
    errors = false
    remote.each do |host, (lines, error)|
      kind, value = (lines || []).first
      if error || kind.nil?
        RbcliTable.status_line(:error, "#{host}: could not be checked: #{error || 'no answer'}")
        errors = true
      elsif kind == 'error'
        RbcliTable.status_line(:error, "#{host}: #{value}")
        errors = true
      elsif kind == 'running'
        RbcliTable.status_line(:warning, "#{host}: a chef-client run is already in progress (pid #{value})")
        started[host] = nil
      else
        RbcliTable.status_line(:ok, "#{host}: chef-client run started")
        started[host] = Time.parse(value) - 5
      end
    end
    errors = wait_runs(started) || errors if $parser.data[:wait] && !started.empty?
    exit 1 if errors
  end

  private

  # Waits until every manager has a run that finished after it was started. Returns true if any
  # failed
  def wait_runs(started)
    utils = Utils.instance
    pending = started.dup
    failed = false
    deadline = Time.now + WAIT_TIMEOUT
    puts "waiting for the runs of #{pending.keys.join(', ')}..."
    until pending.empty? || Time.now > deadline
      sleep 10
      utils.run_on_managers(pending.keys, RbcliRemote.chef(1)).each do |host, (lines, _e)|
        next if lines.nil?

        chef = RbcliChefRuns.new(lines)
        last = chef.last
        next if chef.running || last.nil? || last[:end].nil?
        next if pending[host] && last[:end] < pending[host]

        if last[:result] == 'ok'
          RbcliTable.status_line(:ok, "#{host}: run finished in #{last[:duration]}, #{last[:updated]} resources updated")
        else
          failed = true
          err = chef.last_failure ? ": #{chef.last_failure[:error]}" : ''
          RbcliTable.status_line(:error, "#{host}: run failed in #{last[:duration]}#{err}")
        end
        pending.delete(host)
      end
    end
    pending.each_key { |h| RbcliTable.status_line(:error, "#{h}: the run did not finish in #{WAIT_TIMEOUT / 60} minutes") }
    failed || !pending.empty?
  end
end

$parser.add_command(ChefCmd.new)
