require 'singleton'
require 'net/http'
require 'uri'
require 'json'
require 'chef'
require 'pathname'

class Utils
   include Singleton

  def initialize

  end

  SSH_OPTS = %w[-o ConnectTimeout=5 -o LogLevel=quiet -o UserKnownHostsFile=/dev/null
                -o PasswordAuthentication=no -o StrictHostKeyChecking=no -i /root/.ssh/rsa].freeze

  # Runs cmd on node. ssh is called without a local shell, so the command (globs,
  # redirections, pipes) is interpreted by the shell of the remote node: with
  # system("ssh ... " + cmd), "rm -rf /var/lib/kafka/*" was expanded with the files
  # of the local node and left the other files of the remote one
  def remote_cmd(node, *cmd)
    system('ssh', *SSH_OPTS, "root@#{node}", cmd.join(' '))
  end

  def remote_copy(node, path)
    target = Pathname.new(path).parent.to_s
    ret = system("scp -r -i /root/.ssh/rsa -o StrictHostKeyChecking=no -o PasswordAuthentication=no #{path} root@#{node}:#{target}")
  end

  # Managers of the cluster (serf members, without the ones that left)
  def get_cluster_members
    members = JSON.parse(`serf members -format json 2>/dev/null`)
    members['members'].reject { |member| member['status'] == 'left' }.map { |member| member['name'] }
  rescue StandardError
    []
  end

  # get node information from chef
  # if node not found or error return nil (need to be handle by the call)
  def get_node(node_name)
    begin
      Chef::Config.from_file("/etc/chef/client.rb")
      Chef::Config[:client_key] = "/etc/chef/client.pem"
      Chef::Config[:http_retry_count] = 5    
      Chef::Node.load(node_name)
    rescue
      nil
    end
  end

  # check if the parameter node is in the list of nodes
  def check_nodes(node)
    nodes = []
    all_nodes = get_cluster_members
    if (node.downcase != "all")
      nodes << node if all_nodes.include? node
    else
      nodes = all_nodes
    end
    return nodes
  end


  # redborder-vortex Utils
  def get_vortex_stats
    output = `/usr/bin/redborder-vortex --status 2>/dev/null`
    $?.success? ? (JSON.parse(output) rescue {}) : {}
  end

  def postgres_master?
    pg_data = '/var/lib/pgsql/data'
    standby_file = File.join(pg_data, 'standby.signal')
    pg_conf = File.join(pg_data, 'postgresql.conf')

    return false if File.exist?(standby_file) ||
                    File.read(pg_conf) =~ /primary_conninfo\s*=/ ||
                    File.read(pg_conf) =~ /promote_trigger_file\s*=/

    true
  end

  # ---------------------------------------------------------------------------------------------
  # Cluster commands (cluster, chef, zookeeper, s3, vip, kafka, hosts, service list all)

  # Lines of the scripts run on the managers start with this prefix: any other output (warnings,
  # motd...) is ignored
  LINE_PREFIX = 'RBCLI|'.freeze
  SSH_TIMEOUT = 5
  HOST_TIMEOUT = 60
  SSH_KEY = '/root/.ssh/rsa'.freeze

  # The cluster commands only work in a manager (serf, chef server, zookeeper...)
  def manager?
    File.exist?('/usr/lib/redborder/bin/rb_manager_utils.sh')
  end

  def require_manager!(command)
    return if manager?

    warn "#{command} is only available in the managers"
    exit 1
  end

  def local_node_name
    Socket.gethostname.split('.').first
  end

  # { name => status } of every serf member (alive, left, failed...)
  def cluster_members_status
    JSON.parse(`serf members -format json 2>/dev/null`)['members'].map { |m| [m['name'], m['status']] }.to_h
  rescue StandardError
    {}
  end

  # { name => tags } of every serf member
  def cluster_members_tags
    JSON.parse(`serf members -format json 2>/dev/null`)['members'].map { |m| [m['name'], m['tags'] || {}] }.to_h
  rescue StandardError
    {}
  end

  # Managers of a <node>|all|nil (this node) argument; exits with the list of managers if <node> is
  # not one of them
  def nodes_arg(node)
    return [local_node_name] if node.nil?

    nodes = check_nodes(node).sort
    return nodes unless nodes.empty?

    warn "#{node} is not a manager of the cluster (#{get_cluster_members.sort.join(', ')} or all)"
    exit 1
  end

  # Runs a bash script in every manager, in parallel. Returns { host => [lines, error] }: the lines
  # the script printed with LINE_PREFIX (without it, split by '|'), only from stdout, and the error
  # if the manager could not be checked (lines nil)
  def run_on_managers(hosts, script, timeout: HOST_TIMEOUT)
    require 'net/ssh'
    require 'timeout'
    results = {}
    threads = hosts.map do |host|
      Thread.new do
        results[host] = begin
          Timeout.timeout(timeout) { [run_on_manager(host, script), nil] }
        rescue Timeout::Error
          [nil, "no answer in #{timeout}s"]
        rescue StandardError => e
          [nil, "#{e.class}: #{e.message}"]
        end
      end
    end
    threads.each(&:join)
    hosts.map { |h| [h, results[h]] }.to_h
  end

  def run_on_manager(host, script)
    out = +''
    Net::SSH.start(host, 'root',
                   keys: [SSH_KEY],
                   non_interactive: true,
                   timeout: SSH_TIMEOUT,
                   verify_host_key: :never) do |ssh|
      ssh.exec!(script) { |_channel, stream, data| out << data if stream == :stdout }
    end
    out.lines.select { |l| l.start_with?(LINE_PREFIX) }.map { |l| l.chomp.delete_prefix(LINE_PREFIX).split('|', -1) }
  end

  # Items of a data bag ({} if it can not be read)
  def data_bag_items(bag, prefix = nil)
    get_node(local_node_name) # loads the chef configuration
    ids = Chef::DataBag.load(bag).keys
    ids = ids.select { |id| id.start_with?(prefix) } if prefix
    ids.map { |id| [id, Chef::DataBagItem.load(bag, id).raw_data] }.to_h
  rescue StandardError
    {}
  end

  # An item of a data bag ({} if it can not be read)
  def data_bag_item(bag, id)
    get_node(local_node_name) # loads the chef configuration
    Chef::DataBagItem.load(bag, id).raw_data
  rescue StandardError
    {}
  end

  # { name => member item } of the active members of the cluster_members data bag (#27592)
  def cluster_member_items
    items = data_bag_items('cluster_members', 'member_').values
    items.select { |m| (m['state'] || 'active') == 'active' }.map { |m| [m['name'], m] }.to_h
  end
end

# Tables of the cluster commands. A cell is a string or [string, color]; widths ignore colors
module RbcliTable
  COLORS = { green: "\e[32m", yellow: "\e[33m", red: "\e[31m", blue: "\e[34m", bold: "\e[1m" }.freeze
  RESET = "\e[0m".freeze
  SEPARATOR = '  '.freeze

  module_function

  def colors?
    !$parser.data[:no_color]
  end

  def paint(text, color)
    return text.to_s if color.nil? || !colors?

    "#{COLORS[color]}#{text}#{RESET}"
  end

  def print_table(headers, rows)
    cells = ([headers] + rows).map { |r| r.map { |c| c.is_a?(Array) ? c : [c.to_s, nil] } }
    widths = headers.each_index.map { |i| cells.map { |r| r[i] ? r[i][0].to_s.size : 0 }.max }
    line = '-' * (widths.sum + SEPARATOR.size * (widths.size - 1))
    puts line
    puts format_row(cells.first.map { |t, _c| [t, :bold] }, widths)
    puts line
    cells.drop(1).each { |r| puts format_row(r, widths) }
    puts line
  end

  def format_row(row, widths)
    row.each_with_index.map { |(text, color), i| paint(text.to_s.ljust(widths[i]), color) }.join(SEPARATOR).rstrip
  end

  # ok / warning / error line
  def status_line(level, text)
    color = { ok: :green, warning: :yellow, error: :red }[level]
    label = { ok: 'OK', warning: 'WARNING', error: 'ERROR' }[level]
    puts "#{paint(label.ljust(8), color)}#{text}"
  end
end

