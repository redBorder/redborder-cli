require "#{File.dirname(__FILE__)}/utils.rb" # same path as rbcli.rb, not the real one: loaded once

class VipCmd < CmdParse::Command
  def initialize
    super('vip')
    short_desc('Virtual IPs (keepalived) of the managers')
    add_command(VipListCmd.new, default: true)
  end
end

# rbcli vip list: for every virtual IP, the manager that has it, the keepalived priority of each
# manager and the real servers of the balanced ones (LVS, /proc/net/ip_vs of the manager that has
# the IP)
class VipListCmd < CmdParse::Command
  def initialize
    $parser.data[:no_color] = false
    super('list', takes_commands: false)
    short_desc('Virtual IPs: manager that has each one, keepalived priorities and real servers')
    options.on('-n', '--no-color', 'Print without colors') { $parser.data[:no_color] = true }
  end

  def execute
    utils = Utils.instance
    utils.require_manager!('rbcli vip list')
    hosts = utils.cluster_members_status.select { |_n, st| st == 'alive' }.keys.sort
    p = Utils::LINE_PREFIX
    script = <<~BASH
      echo "#{p}keepalived|$(systemctl is-active keepalived 2>/dev/null)"
      conf=/etc/keepalived/keepalived.conf
      [ -f $conf ] && gawk -v p="#{p}" '
        /^[[:space:]]*vrrp_instance/ { name = $2; inst = 1; next }
        inst && /^[[:space:]]*priority/ { prio = $2 }
        inst && /^[[:space:]]*virtual_ipaddress/ { vips = 1; next }
        vips && /}/ { vips = 0; next }
        vips && NF { split($1, a, "/"); print p "vrrp|" name "|" a[1] "|" prio }
        /^[[:space:]]*virtual_server/ { inst = 0 }' $conf
      # Not lo: with LVS direct routing every real server has the virtual IPs in lo (rb_create_lo.sh)
      ip -o -4 addr show 2>/dev/null | gawk -v p="#{p}" '$2 != "lo" { split($4, a, "/"); print p "addr|" a[1] }'
      [ -r /proc/net/ip_vs ] && sed "s/^/#{p}ipvs|/" /proc/net/ip_vs
    BASH
    remote = utils.run_on_managers(hosts, script)

    vips = Hash.new { |h, k| h[k] = { priorities: {}, holders: [] } }
    real_servers = Hash.new { |h, k| h[k] = [] } # "vip:port" => real servers
    addresses = {}
    problems = []
    remote.each do |host, (lines, error)|
      if error
        problems << "#{host} could not be checked: #{error}"
        next
      end
      active = (lines.find { |l| l[0] == 'keepalived' } || [])[1]
      addrs = lines.select { |l| l[0] == 'addr' }.map { |l| l[1] }
      vrrp = lines.select { |l| l[0] == 'vrrp' }
      vrrp.each { |_k, _name, ip, prio| vips[ip][:priorities][host] = prio }
      problems << "#{host}: keepalived is #{active}" if !vrrp.empty? && active != 'active'
      addresses[host] = addrs
      # The LVS table that counts is the one of the manager that has the virtual IP
      parse_ipvs(lines.select { |l| l[0] == 'ipvs' }.map { |l| l[1] }).each do |service, real|
        real_servers[service] |= real if addrs.include?(service.split(':').first)
      end
    end
    vips.each { |ip, v| v[:holders] = addresses.select { |_h, a| a.include?(ip) }.keys }

    vip_ips = vips.keys.sort_by { |ip| ip.split('.').map(&:to_i) }
    if vip_ips.empty?
      puts 'no virtual IPs configured'
      problems.each { |pr| RbcliTable.status_line(:error, pr) }
      exit(problems.empty? ? 0 : 1)
    end

    rows = vip_ips.map do |ip|
      v = vips[ip]
      holder = case v[:holders].size
               when 0 then ['nobody', :red]
               when 1 then [v[:holders].first, :green]
               else [v[:holders].join(', '), :red]
               end
      problems << "#{ip} is not in any manager" if v[:holders].empty?
      problems << "#{ip} is in #{v[:holders].size} managers at the same time" if v[:holders].size > 1
      real = real_servers.select { |k, _v| k.start_with?("#{ip}:") }.map { |k, rv| "#{k.split(':').last}: #{rv.sort.join(' ')}" }
      [ip, holder, v[:priorities].sort_by { |_h, pr| -pr.to_i }.map { |h, pr| "#{h}=#{pr}" }.join(' '),
       real.empty? ? '-' : real.join(' / ')]
    end
    RbcliTable.print_table(['Virtual IP', 'Manager', 'Priorities (keepalived)', 'Real servers (port: servers)'], rows)
    if problems.empty?
      RbcliTable.status_line(:ok, "#{vip_ips.size} virtual IPs, no problems found")
    else
      problems.each { |pr| RbcliTable.status_line(:error, pr) }
      exit 1
    end
  end

  private

  # { "vip:port" => ["real ip", ...] } of /proc/net/ip_vs (addresses in hexadecimal)
  def parse_ipvs(lines)
    services = Hash.new { |h, k| h[k] = [] }
    current = nil
    lines.each do |line|
      if line =~ /^(TCP|UDP)\s+([0-9A-F]{8}):([0-9A-F]{4})/
        current = "#{hex_ip($2)}:#{$3.to_i(16)}"
        services[current]
      elsif current && line =~ /^\s+->\s+([0-9A-F]{8}):([0-9A-F]{4})/
        services[current] << hex_ip($1)
      end
    end
    services
  end

  def hex_ip(hex)
    hex.scan(/../).map { |b| b.to_i(16) }.join('.')
  end
end

$parser.add_command(VipCmd.new)
