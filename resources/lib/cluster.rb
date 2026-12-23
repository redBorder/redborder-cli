require "#{File.dirname(__FILE__)}/utils.rb" # same path as rbcli.rb, not the real one: loaded once

require 'time'

# Pieces of the scripts run on the managers by the cluster commands. Every line they print starts
# with Utils::LINE_PREFIX
module RbcliRemote
  P = Utils::LINE_PREFIX

  # chef_running|<0/1>, chef_run|<start>|<end>|<ok/failed>|<resources updated>|<duration> of the
  # last <n> runs of the chef-client daemon (journal), chef_fail|<date>|<error> of the last failed
  # run (cinc-stacktrace.out, also of runs by hand)
  def self.chef(runs = 1)
    <<~BASH
      pid=$(cat /var/chef/cache/cinc-client-running.pid 2>/dev/null)
      running=0
      if [ -n "$pid" ] && ps -p "$pid" -o args= 2>/dev/null | grep -q cinc-client; then running=1; fi
      echo "#{P}chef_running|$running"
      journalctl -u chef-client --no-pager -o short-iso -n 50000 2>/dev/null \\
        | grep -E "Starting Cinc Client Run|Infra Phase (complete|failed)" \\
        | gawk -v p="#{P}" '
            /Starting Cinc Client Run/ { start = $1; next }
            /Infra Phase complete/ {
              match($0, /complete, ([0-9]+)\\/[0-9]+ resources updated in (.*)$/, m)
              print p "chef_run|" start "|" $1 "|ok|" m[1] "|" m[2]; start = ""; next }
            /Infra Phase failed/ {
              match($0, /failed\\. ([0-9]+) resources updated in (.*)$/, m)
              print p "chef_run|" start "|" $1 "|failed|" m[1] "|" m[2]; start = "" }' \\
        | tail -n #{runs.to_i}
      st=/var/chef/cache/cinc-stacktrace.out
      if [ -f "$st" ]; then
        echo "#{P}chef_fail|$(date -u -d "@$(stat -c %Y $st)" +%Y-%m-%dT%H:%M:%S%z)|$(sed -n 2p $st | cut -c1-300 | tr '|' '/')"
      fi
    BASH
  end

  # role|primary/secondary/unknown, as chef_server_role (cookbook cinc-server, #27577)
  def self.chef_server_role
    <<~BASH
      if [ -f /etc/redborder/chef-server-primary ] || systemctl is-active --quiet opscode-erchef 2>/dev/null; then
        echo "#{P}role|primary"
      elif systemctl is-enabled --quiet opscode-erchef 2>/dev/null || [ -f /etc/cinc-project/admin.pem ]; then
        echo "#{P}role|unknown"
      else
        echo "#{P}role|secondary"
      fi
    BASH
  end

  # pkg|<name>|<version>-<release> of the redborder packages and cookbooks
  def self.packages
    "rpm -qa --qf '#{P}pkg|%{NAME}|%{VERSION}-%{RELEASE}\\n' 'redborder-*' 'cookbook-*' 2>/dev/null\n"
  end
end

# Last chef-client runs of a manager, from the lines of RbcliRemote.chef
class RbcliChefRuns
  attr_reader :running, :runs, :last_failure

  def initialize(lines)
    lines ||= []
    @running = lines.any? { |l| l[0] == 'chef_running' && l[1] == '1' }
    @runs = lines.select { |l| l[0] == 'chef_run' }.map do |_k, start, finish, result, updated, duration|
      { start: parse_time(start), end: parse_time(finish), result: result, updated: updated, duration: short_duration(duration) }
    end
    fail_line = lines.find { |l| l[0] == 'chef_fail' }
    @last_failure = fail_line && { time: parse_time(fail_line[1]), error: fail_line[2].to_s }
  end

  def last
    @runs.last
  end

  # The last run failed: the last daemon run, or a later run by hand (stacktrace newer than it)
  def failed?
    return true if last && last[:result] == 'failed'

    !@last_failure.nil? && @last_failure[:time] && (last.nil? || last[:end].nil? || @last_failure[:time] > last[:end])
  end

  # [text, color] of the last run
  def summary(stale_after = 1800)
    return ['running', :yellow] if @running && last.nil?

    text = if failed?
             time = [@last_failure && @last_failure[:time], last && last[:end]].compact.max
             ["failed #{RbcliChefRuns.ago(time)}", :red]
           elsif last
             age = Time.now - last[:end]
             ["ok #{RbcliChefRuns.ago(last[:end])} (#{last[:updated]} updated)", age > stale_after ? :yellow : :green]
           else
             ['no runs', :yellow]
           end
    text[0] = "running, #{text[0]}" if @running
    text
  end

  def self.ago(time)
    return '?' if time.nil?

    s = (Time.now - time).to_i
    return "#{s}s ago" if s < 60
    return "#{s / 60}min ago" if s < 3600
    return "#{s / 3600}h #{(s % 3600) / 60}min ago" if s < 86_400

    "#{s / 86_400}d #{(s % 86_400) / 3600}h ago"
  end

  private

  # "01 minutes 23 seconds" -> "1m23s"
  def short_duration(text)
    h = text.to_s[/(\d+) hours?/, 1].to_i
    m = text.to_s[/(\d+) minutes?/, 1].to_i
    sec = text.to_s[/(\d+) seconds?/, 1].to_i
    return text.to_s if h.zero? && m.zero? && sec.zero? && text.to_s !~ /0+ seconds?/

    [h.positive? ? "#{h}h" : nil, h.positive? || m.positive? ? "#{m}m" : nil, "#{sec}s"].compact.join
  end

  def parse_time(text)
    Time.parse(text.to_s)
  rescue StandardError
    nil
  end
end

class ClusterCmd < CmdParse::Command
  def initialize
    super('cluster')
    short_desc('Status of the cluster of managers')
    add_command(ClusterStatusCmd.new, default: true)
    add_command(ClusterVersionsCmd.new, default: false)
    add_command(ClusterMembersCmd.new, default: false)
  end
end

# rbcli cluster status: one row per manager (serf, member id, mode, chef server role, last chef
# run, topology) and the problems found
class ClusterStatusCmd < CmdParse::Command
  MAIN_PACKAGES = %w[redborder-manager cookbook-rb-manager redborder-cli].freeze

  def initialize
    $parser.data[:no_color] = false
    super('status', takes_commands: false)
    short_desc('Status of every manager: serf, member id, chef server, last chef run, topology')
    options.on('-x', '--extended', "Also the versions of #{MAIN_PACKAGES.join(', ')}") { $parser.data[:extended] = true }
    options.on('-n', '--no-color', 'Print without colors') { $parser.data[:no_color] = true }
  end

  def execute
    utils = Utils.instance
    utils.require_manager!('rbcli cluster status')
    serf = utils.cluster_members_status
    tags = utils.cluster_members_tags
    members = utils.cluster_member_items
    # A manager that left serf and is not an active member is a retired one (rbcli cluster members)
    names = (serf.reject { |_n, st| st == 'left' }.keys | members.keys)
    names = names.sort_by { |n| [members.dig(n, 'member_id') || Float::INFINITY, n] }
    alive = names.select { |n| serf[n] == 'alive' }

    script = RbcliRemote.chef_server_role + RbcliRemote.chef(1) + RbcliRemote.packages
    remote = utils.run_on_managers(alive, script)

    problems = []
    rows = names.map do |name|
      lines, error = remote[name]
      chef = RbcliChefRuns.new(lines)
      node = utils.get_node(name)
      info = node && node['redborder'] && node['redborder']['cluster_members']
      member = members[name]

      serf_cell = serf[name] ? [serf[name], serf[name] == 'alive' ? :green : :red] : ['missing', :red]
      problems << "#{name} is #{serf_cell[0]} in serf" unless serf[name] == 'alive'
      member_cell = member ? member['member_id'].to_s : ['none', :red]
      problems << "#{name} is not an active member of the cluster (rbcli cluster members)" unless member

      role = lines && (lines.find { |l| l[0] == 'role' } || [])[1]
      role_cell = case role
                  when 'primary' then ['primary', :green]
                  when 'unknown' then ['unknown', :red]
                  when nil then '-'
                  else role
                  end
      problems << "#{name}: chef server role unknown (see #27577)" if role == 'unknown'

      chef_cell = if lines.nil?
                    ["unreachable", :red]
                  else
                    chef.summary
                  end
      problems << "#{name} could not be checked: #{error}" if error
      problems << "#{name}: the last chef-client run failed: #{chef.last_failure && chef.last_failure[:error]}" if lines && chef.failed?

      topo_cell = if info.nil? then '-'
                  elsif info['degraded'] then ['degraded', :red]
                  else ['complete', :green]
                  end
      problems << "#{name}: topology degraded: #{Array(info['reasons']).join('; ')}" if info && info['degraded']

      row = [name, serf_cell, member_cell, (member && member['ipaddress_sync']) || (node && node['ipaddress_sync']) || '-',
             tags.dig(name, 'mode') || '-', role_cell, chef_cell, topo_cell]
      if $parser.data[:extended]
        pkgs = (lines || []).select { |l| l[0] == 'pkg' }.map { |_k, n, v| [n, v] }.to_h
        row += MAIN_PACKAGES.map { |p| pkgs[p] || '-' }
      end
      [row, (lines || []).select { |l| l[0] == 'pkg' }.map { |_k, n, v| [n, v] }.to_h]
    end

    headers = ['Manager', 'Serf', 'Member', 'Sync IP', 'Mode', 'Chef server', 'Last chef run', 'Topology']
    headers += MAIN_PACKAGES if $parser.data[:extended]
    RbcliTable.print_table(headers, rows.map(&:first))

    versions = rows.map(&:last).reject(&:empty?)
    MAIN_PACKAGES.each do |pkg|
      found = versions.map { |v| v[pkg] }.compact.uniq
      problems << "different versions of #{pkg}: #{found.join(', ')} (rbcli cluster versions)" if found.size > 1
    end

    if problems.empty?
      RbcliTable.status_line(:ok, "#{alive.size} managers, no problems found")
    else
      problems.each { |p| RbcliTable.status_line(p.start_with?('different versions') ? :warning : :error, p) }
      exit 1
    end
  end
end

# rbcli cluster versions: redborder packages and cookbooks of every manager, the ones that differ
# first
class ClusterVersionsCmd < CmdParse::Command
  def initialize
    $parser.data[:no_color] = false
    super('versions', takes_commands: false)
    short_desc('Versions of the redborder packages and cookbooks of every manager')
    options.on('-d', '--differences', 'Only the packages that are not the same in every manager') { $parser.data[:differences] = true }
    options.on('-n', '--no-color', 'Print without colors') { $parser.data[:no_color] = true }
  end

  def execute
    utils = Utils.instance
    utils.require_manager!('rbcli cluster versions')
    hosts = utils.cluster_members_status.select { |_n, st| st == 'alive' }.keys.sort
    remote = utils.run_on_managers(hosts, RbcliRemote.packages)
    pkgs = remote.map { |h, (lines, _e)| [h, (lines || []).map { |_k, n, v| [n, v] }.to_h] }.to_h
    names = pkgs.values.flat_map(&:keys).uniq.sort
    rows = names.map do |name|
      values = hosts.map { |h| remote[h][0] ? pkgs[h][name] || 'not installed' : 'unreachable' }
      same = values.uniq.size == 1
      next nil if same && $parser.data[:differences]

      [same, [name] + values.map { |v| same ? v : [v, :yellow] }]
    end.compact
    rows = rows.sort_by { |same, r| [same ? 1 : 0, r[0]] }.map(&:last)
    RbcliTable.print_table(['Package'] + hosts, rows)
    differences = rows.count { |r| r.drop(1).any? { |c| c.is_a?(Array) } }
    remote.each { |h, (_l, e)| RbcliTable.status_line(:error, "#{h} could not be checked: #{e}") if e }
    if differences.zero?
      RbcliTable.status_line(:ok, "same versions in #{hosts.size} managers")
    else
      RbcliTable.status_line(:warning, "#{differences} packages with different versions")
    end
  end
end

# rbcli cluster members [list|retire <manager> [-y]]: rb_cluster_members.sh (cluster_members data
# bag, #27592)
class ClusterMembersCmd < CmdParse::Command
  SCRIPT = '/usr/lib/redborder/bin/rb_cluster_members.sh'.freeze

  def initialize
    super('members', takes_commands: false)
    short_desc('Members of the cluster: list, retire <manager> for good, or kafka (move the partitions of retired brokers)')
    options.on('-y', '--yes', 'retire: do not ask for confirmation (not for a manager alive in serf)') { $parser.data[:yes] = true }
  end

  def execute(action = 'list', manager = nil)
    Utils.instance.require_manager!('rbcli cluster members')
    unless File.executable?(SCRIPT)
      warn "#{SCRIPT} not found"
      exit 1
    end
    args = [action]
    args << manager if manager
    args << '-y' if $parser.data[:yes]
    system(SCRIPT, *args)
    exit($?.exitstatus || 1)
  end
end

$parser.add_command(ClusterCmd.new)
