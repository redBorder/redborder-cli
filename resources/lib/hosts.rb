require "#{File.dirname(__FILE__)}/utils.rb" # same path as rbcli.rb, not the real one: loaded once

class HostsCmd < CmdParse::Command
  def initialize
    super('hosts')
    short_desc('/etc/hosts of the managers')
    add_command(HostsCheckCmd.new, default: true)
  end
end

# rbcli hosts check [<node>|all]: in every manager, if /etc/hosts is up to date with
# cluster_hosts.json (rb_update_hosts.sh --check) and the address that <manager>.node resolves
# to for every manager, compared with its sync address (cluster_members)
class HostsCheckCmd < CmdParse::Command
  def initialize
    $parser.data[:no_color] = false
    super('check', takes_commands: false)
    short_desc('Check /etc/hosts: of this node, of a manager (<node>) or of every manager (all)')
    options.on('-n', '--no-color', 'Print without colors') { $parser.data[:no_color] = true }
  end

  def execute(node = nil)
    utils = Utils.instance
    utils.require_manager!('rbcli hosts check')
    nodes = utils.nodes_arg(node)
    members = utils.cluster_member_items
    managers = (utils.get_cluster_members | members.keys).sort
    p = Utils::LINE_PREFIX
    script = <<~BASH
      if [ -x /usr/lib/redborder/bin/rb_update_hosts.sh ]; then
        /usr/lib/redborder/bin/rb_update_hosts.sh --check >/dev/null 2>&1; echo "#{p}check|$?"
      else
        echo "#{p}check|none"
      fi
      for m in #{managers.join(' ')}; do echo "#{p}resolve|$m|$(getent ahostsv4 $m.node 2>/dev/null | awk 'NR==1 {print $1}')"; done
    BASH
    remote = utils.run_on_managers(nodes, script)

    problems = []
    rows = []
    remote.each do |host, (lines, error)|
      if error
        rows << [host, ['unreachable', :red]] + managers.map { '-' }
        problems << "#{host} could not be checked: #{error}"
        next
      end
      rc = (lines.find { |l| l[0] == 'check' } || [])[1]
      state = case rc
              when '0' then ['up to date', :green]
              when '1' then ['outdated', :red]
              when 'none' then 'no rb_update_hosts.sh'
              else ["error #{rc}", :red]
              end
      problems << "#{host}: /etc/hosts is not up to date with cluster_hosts.json (run rb_update_hosts.sh there)" if rc == '1'
      problems << "#{host}: rb_update_hosts.sh --check failed (rc #{rc})" unless %w[0 1 none].include?(rc)
      resolved = lines.select { |l| l[0] == 'resolve' }.map { |_k, m, ip| [m, ip] }.to_h
      cells = managers.map do |m|
        ip = resolved[m].to_s
        expected = members.dig(m, 'ipaddress_sync')
        if ip.empty?
          problems << "#{host}: #{m}.node does not resolve"
          ['-', :red]
        elsif expected && ip != expected
          problems << "#{host}: #{m}.node resolves to #{ip}, but the sync address of #{m} is #{expected}"
          [ip, :red]
        else
          ip
        end
      end
      rows << [host, state] + cells
    end

    RbcliTable.print_table(['Manager', '/etc/hosts'] + managers.map { |m| "#{m}.node" }, rows)
    if problems.empty?
      RbcliTable.status_line(:ok, 'no problems found')
    else
      problems.each { |pr| RbcliTable.status_line(:error, pr) }
      exit 1
    end
  end
end

$parser.add_command(HostsCmd.new)
