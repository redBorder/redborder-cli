require "#{File.dirname(__FILE__)}/utils.rb" # same path as rbcli.rb, not the real one: loaded once


class ZookeeperCmd < CmdParse::Command
  def initialize
    super('zookeeper')
    short_desc('Zookeeper actions and values')
    add_command(ZookeeperStatusCmd.new, default: true)
    add_command(ZookeeperCleanCmd.new, default: false)
  end
end

# rbcli zookeeper status [<node>|all]: without node, zkServer.sh status of this node (as before).
# With <node>|all, a table with the mode, myid, zxid and servers of zoo.cfg of every manager, and
# the problems of the ensemble (no leader, several leaders, different zoo.cfg...)
class ZookeeperStatusCmd < CmdParse::Command
  def initialize
    $parser.data[:no_color] = false
    super('status', takes_commands: false)
    short_desc('Status of zookeeper: of this node, of a manager (<node>) or of the ensemble (all)')
    options.on('-n', '--no-color', 'Print without colors') { $parser.data[:no_color] = true }
  end

  def execute(node = nil)
    return system('/usr/bin/zkServer.sh status') if node.nil?

    utils = Utils.instance
    utils.require_manager!('rbcli zookeeper status')
    nodes = utils.nodes_arg(node)
    p = Utils::LINE_PREFIX
    script = <<~BASH
      cfg=/etc/zookeeper/zoo.cfg
      if [ ! -f $cfg ]; then echo "#{p}none"; exit 0; fi
      dir=$(grep -E '^dataDir=' $cfg | cut -d= -f2)
      port=$(grep -E '^clientPort=' $cfg | cut -d= -f2)
      echo "#{p}myid|$(cat $dir/myid 2>/dev/null)"
      echo "#{p}servers|$(grep -E '^server\.[0-9]+=' $cfg | sed -E 's/:[0-9]+:[0-9]+.*$//' | sort -t. -k2 -n | paste -sd, -)"
      echo "#{p}active|$(systemctl is-active zookeeper 2>/dev/null)"
      echo srvr | timeout 5 nc -w 3 127.0.0.1 ${port:-2181} 2>/dev/null | while IFS=: read -r k v; do
        case "$k" in Mode|Zxid|Connections|Outstanding|Latency*) echo "#{p}srvr|$k|$(echo $v | xargs)";; esac
      done
    BASH
    remote = utils.run_on_managers(nodes, script)

    problems = []
    rows = []
    data = {}
    remote.each do |host, (lines, error)|
      if error
        rows << [host, ['unreachable', :red], '-', '-', '-', '-', '-']
        problems << "#{host} could not be checked: #{error}"
        next
      end
      if lines.any? { |l| l[0] == 'none' }
        rows << [host, 'not installed', '-', '-', '-', '-', '-']
        next
      end
      h = { myid: '', servers: '', active: '', srvr: {} }
      lines.each do |l|
        case l[0]
        when 'myid' then h[:myid] = l[1]
        when 'servers' then h[:servers] = l[1]
        when 'active' then h[:active] = l[1]
        when 'srvr' then h[:srvr][l[1]] = l[2]
        end
      end
      data[host] = h
      mode = h[:srvr]['Mode']
      mode_cell = case mode
                  when 'leader' then ['leader', :green]
                  when 'follower', 'standalone' then mode
                  when nil then [h[:active] == 'active' ? 'not answering' : h[:active].to_s, :red]
                  else [mode, :yellow]
                  end
      problems << "#{host}: zookeeper #{mode_cell[0]}" if mode.nil?
      expected = h[:servers].split(',').find { |s| s.end_with?("=#{host}.node") }
      if expected && expected[/server\.(\d+)=/, 1] != h[:myid]
        problems << "#{host}: myid #{h[:myid]} but zoo.cfg has #{expected}"
      end
      rows << [host, mode_cell, h[:myid], h[:srvr]['Zxid'] || '-', h[:srvr]['Connections'] || '-',
               h[:srvr]['Outstanding'] || '-', h[:servers].gsub('.node', '').gsub(',', ' ')]
    end

    RbcliTable.print_table(['Manager', 'Mode', 'myid', 'Zxid', 'Connections', 'Outstanding', 'Servers (zoo.cfg)'], rows)

    if node.downcase == 'all'
      modes = data.values.map { |h| h[:srvr]['Mode'] }
      leaders = modes.count('leader')
      problems << 'no leader in the ensemble' if leaders.zero? && !modes.include?('standalone')
      problems << "#{leaders} leaders in the ensemble" if leaders > 1
      configs = data.values.map { |h| h[:servers] }.uniq
      problems << 'the managers have different servers in zoo.cfg' if configs.size > 1
      members = data.values.first && data.values.first[:servers].split(',').size
      if members && members.positive? && data.size >= members && members.even?
        problems << "#{members} servers in the ensemble: it tolerates #{(members - 1) / 2} down, " \
                    "the same as #{members - 1} server#{members - 1 == 1 ? '' : 's'} (an odd number is better)"
      end
    end

    if problems.empty?
      RbcliTable.status_line(:ok, 'no problems found')
    else
      problems.each { |pr| RbcliTable.status_line(pr.start_with?(/\d+ servers in/) ? :warning : :error, pr) }
      exit 1 if problems.any? { |pr| !pr.start_with?(/\d+ servers in/) }
    end
  end
end

class ZookeeperCleanCmd < CmdParse::Command
  def initialize
    super('clean', takes_commands: false)
    short_desc('clean the zookeeper data')
    options.on('-k', '--kafka', 'Clean kafka') { $parser.data[:clean_kafka] = true  }
    options.on('-f', '--force', 'Force clean') { $parser.data[:force_clean] = true  }
    options.on('-c', '--consumer', 'Delete Consumer data') { $parser.data[:delete_consumer] = true  }
    options.on('-d', '--druid', 'Delete druid data') { $parser.data[:delete_druid] = true  }
    options.on('-p', '--partitions', 'Reassign partitions') { $parser.data[:reassign_partitions] = true  }
  end

  def execute()
    utils = Utils.instance
    service_stop_cmd = ServiceStopCmd.new
    service_start_cmd = ServiceStartCmd.new
    nodes = []

    if (not $parser.data[:force_clean])
      print "Are you sure you want to clean zookeeper data (y/N)? "
      answer = STDIN.gets.chomp
      if ( answer != "y" and answer != "Y")
        exit
      end
    end

    nodes = utils.check_nodes("all")

    puts "stopping chef-client in all nodes"
    service_stop_cmd.execute("all","chef-client")
    puts "stopping services in all nodes"
    service_stop_cmd.execute("all","druid-realtime","druid-indexer","druid-overlord","druid-coordinator","druid-historical","druid-broker","redborder-monitor","webui", "n2klocd","freeradius","redborder-social","nmspd","snmpd","redborder-vortex","kafka", "http2k", "redborder-netflow2kafka", "redborder-sflow2kafka")
    puts "stopping zookeeper in all nodes"
    service_stop_cmd.execute("all","zookeeper","zookeeper2")
 

    puts "deleting all zookeeper data on disk"
    nodes.each do |n|
        utils.remote_cmd(n, "rm -rf /var/lib/zookeeper/version-2/* &>/dev/null")
        utils.remote_cmd(n, "rm -rf /tmp/zookeeper/version-2/* &>/dev/null")
        utils.remote_cmd(n, "rm -rf /tmp/zookeeper2/version-2/* &>/dev/null")
    end
    
    if $parser.data[:clean_kafka]
        puts "deleting kafka data on disk"
        nodes.each do |n|
            utils.remote_cmd(n, "rm -rf /var/lib/kafka/* /tmp/kafka/* &>/dev/null")
        end
    end

    puts "start zookeeper service"
    service_start_cmd.execute("all", "zookeeper","zookeeper2")
    sleep(10)
    puts "start kafka service"
    service_start_cmd.execute("all", "kafka")
    sleep(10)
    # TODO : create topics via rbcli command
    puts "start kafka service"
    puts "creating kafka topics"
    utils.remote_cmd(Socket.gethostname.split(".").first,"/usr/lib/redborder/bin/rb_create_topics")
    if $parser.data[:reassign_partitions]
      puts "calculating kafka topics partitions and assign them"
      utils.remote_cmd(Socket.gethostname.split(".").first,"/usr/lib/redborder/bin/rb_reassign_partitions -de")
    end

    if $parser.data[:delete_druid]
      puts "delete druid data in zookeeper"
      system("echo \"deleteall /druid\" | /usr/bin/zkCli.sh -server zookeeper.service &>/dev/null")
    end
    if $parser.data[:delete_consumer]
      puts "delete consumer data in zookeeper"
      system("echo \"deleteall /consumers\" | /usr/bin/zkCli.sh -server zookeeper.service &>/dev/null") if $parser.data[:delete_consumer]
    end

    service_start_cmd.execute("all", "chef-client")
  end

end


$parser.add_command(ZookeeperCmd.new)

