require 'chef'

class ServiceCmd < CmdParse::Command
  def initialize
    super('service')
    short_desc('Manage service actions and values')
    add_command(ServiceListCmd.new, default: true)
    add_command(ServiceEnableCmd.new, default: false)
    add_command(ServiceDisableCmd.new, default: false)
    add_command(ServiceStartCmd.new, default: false)
    add_command(ServiceStopCmd.new, default: false)
  end
end

# rbcli service list all: the services of every manager alive in serf, one column per manager.
# Uses the options of service list (-q: no runtime, -n: no colors)
class ServiceListAll
  RESET, GREEN, YELLOW, BLUE, RED, BLINK =
    "\e[0m", "\e[32m", "\e[33m", "\e[34m", "\e[31m", "\e[5m"

  # Prefix of the lines of the remote script: any other output (warnings of systemctl, motd...) is
  # ignored
  LINE_PREFIX = 'RBSVC|'.freeze
  # States that are not an end state: the service is starting, stopping or reloading
  TRANSITIONS = { 'activating' => 'starting', 'deactivating' => 'stopping', 'reloading' => 'reloading' }.freeze
  SSH_TIMEOUT = 5
  HOST_TIMEOUT = 60
  SERVICE_WIDTH = 30
  STATUS_WIDTH = 14
  RUNTIME_WIDTH = 20
  # Between the columns of two managers
  HOST_SEPARATOR = '  |  '.freeze

  def execute
    require 'net/ssh'
    require 'shellwords'
    require 'timeout'
    if $parser.data[:no_color]
      red = green = yellow = blue = reset = blink = ''
    else
      red, green, yellow, blue, reset, blink = RED, GREEN, YELLOW, BLUE, RESET, BLINK
    end

    utils = Utils.instance
    node = utils.get_node(Socket.gethostname.split('.').first)
    @cached_cluster     = node['redborder']['managers_per_services']
    @cached_translation = node['redborder']['systemdservices']

    services = @cached_cluster.keys.sort.flat_map { |k| @cached_translation.fetch(k, []) }.uniq
    external_services = JSON.parse(File.read('/var/chef/data/data_bag/rBglobal/external_services.json')) rescue {}
    hosts = `serf members`.lines.map { |l| l.split.first if l.split[2] == 'alive' }.compact.sort
    return warn('No live managers found') if hosts.empty?

    running = stopped = external = errors = changing = 0

    host_data, unreachable = collect_host_data(hosts, remote_script(services))

    # Each manager: status and runtime (not with -q). The status column fits the manager name
    show_rt      = $parser.data[:show_runtime]
    status_width = [STATUS_WIDTH, hosts.map(&:size).max + 1].max
    host_width   = status_width + (show_rt ? RUNTIME_WIDTH + 1 : 0)
    width        = SERVICE_WIDTH + host_width * hosts.size + HOST_SEPARATOR.size * (hosts.size - 1)
    puts '-' * width
    print 'Service'.ljust(SERVICE_WIDTH)
    puts(hosts.map { |h| show_rt ? h.ljust(status_width) + 'Runtime'.rjust(RUNTIME_WIDTH + 1) : h.ljust(host_width) }.join(HOST_SEPARATOR))
    puts '-' * width

    host_totals = Array.new(hosts.size, 0)

    services.each do |svc|
      print "#{svc}:".ljust(SERVICE_WIDTH)
      columns = hosts.each_with_index.map do |host, idx|
        if host_data[host].nil?
          raw_st, raw_en, rt = ['unreachable', 'unknown', 'N/A']
        else
          raw_st, raw_en, rt = host_data[host][svc] || ['unknown', 'unknown', 'N/A']
        end

        st = service_state(raw_st, raw_en)

        if (external_services.include?(svc) && external_services[svc] == 'external') ||
           (svc.start_with?('seaweedfs-') && external_services['s3'] == 'external')
          st = 'external'
        end

        # Services whose state is known in this manager
        host_totals[idx] += 1 unless %w[unknown unreachable].include?(st)

        case st
        when 'running'       then running += 1
        when 'not running'   then stopped += 1
        when 'external'      then external += 1
        when 'not running!!' then errors += 1
        when *TRANSITIONS.values then changing += 1
        end

        rt_str = rt.to_s.strip
        rt_str = "N/A" if rt_str.empty?

        status_str = st.ljust(status_width)
        runtime_str = ' ' + rt_str.rjust(RUNTIME_WIDTH)

        color = case st
                when 'running'           then green
                when 'not running'       then yellow
                when *TRANSITIONS.values then yellow
                when 'external'          then blue
                else                          red
                end

        # No color for the runtime (as in service list): it only blinks if the service has just started
        runtime_str = "#{blink}#{runtime_str}#{reset}" if show_rt && rt =~ /^\d+\s*s/
        status_str = "#{color}#{status_str}#{reset}"

        show_rt ? status_str + runtime_str : status_str
      end
      puts columns.join(HOST_SEPARATOR)
    end

    puts '-' * width
    print 'Total:'.ljust(SERVICE_WIDTH)
    puts(host_totals.map { |count| count.to_s.ljust(host_width) }.join(HOST_SEPARATOR).rstrip)
    puts '-' * width
    printf("Running: %d  /  Stopped: %d  /  External: %d  /  Errors: %d", running, stopped, external, errors)
    printf("  /  Changing: %d", changing) if changing > 0
    puts
    unreachable.each { |host, error| puts "#{red}#{host} could not be checked: #{error}#{reset}" }
  end

  private

  # One line per service: <prefix><service>|<active state>|<enabled state>|<runtime>. stderr goes
  # to /dev/null: it would be mixed with the output (systemctl status warnings)
  def remote_script(services)
    services_esc = services.map { |s| Shellwords.escape(s) }.join(' ')
    show_rt      = $parser.data[:show_runtime] ? '1' : '0'
    <<~BASH
      services=(#{services_esc})
      for s in "${services[@]}"; do
        st=$(systemctl is-active "$s" 2>/dev/null | head -n 1)
        [ -z "$st" ] && st=unknown
        en=$(systemctl is-enabled "$s" 2>/dev/null | head -n 1)
        [ -z "$en" ] && en=disabled
        rt="N/A"
        if [ "$st" = "active" ] && [ "#{show_rt}" = "1" ]; then
          rt=$(systemctl status "$s" 2>/dev/null | grep -m 1 'Active:' | awk '{for(i=9;i<=NF;i++) printf $i " "; print ""}')
        fi
        printf "#{LINE_PREFIX}%s|%s|%s|%s\\n" "$s" "$st" "$en" "$rt"
      done
    BASH
  end

  # { host => { service => [active state, enabled state, runtime] } } of every manager, in
  # parallel, and { host => error } of the ones that could not be checked (their data is nil)
  def collect_host_data(hosts, script)
    results = {}
    threads = hosts.map do |host|
      Thread.new do
        results[host] = begin
          Timeout.timeout(HOST_TIMEOUT) { [host_services(host, script), nil] }
        rescue Timeout::Error
          [nil, "no answer in #{HOST_TIMEOUT}s"]
        rescue StandardError => e
          [nil, "#{e.class}: #{e.message}"]
        end
      end
    end
    threads.each(&:join)
    host_data = hosts.to_h { |h| [h, results[h][0]] }
    unreachable = hosts.map { |h| [h, results[h][1]] }.reject { |_h, e| e.nil? }.to_h
    [host_data, unreachable]
  end

  # Only stdout of the remote script, and only its own lines
  def host_services(host, script)
    out = +''
    Net::SSH.start(host, 'root',
                   keys: ['/root/.ssh/rsa'],
                   non_interactive: true,
                   timeout: SSH_TIMEOUT,
                   verify_host_key: :never) do |ssh|
      ssh.exec!(script) { |_channel, stream, data| out << data if stream == :stdout }
    end
    out.lines.each_with_object({}) do |l, h|
      next unless l.start_with?(LINE_PREFIX)

      svc, st, en, rt = l.chomp.delete_prefix(LINE_PREFIX).split('|', 4)
      h[svc] = [st, en, rt]
    end
  end

  # running, not running (stopped and not enabled: static, disabled...), not running!! (stopped
  # and enabled), starting/stopping/reloading, unreachable or unknown
  def service_state(raw_st, raw_en)
    return 'unreachable' if raw_st == 'unreachable'
    return 'running' if raw_st == 'active'
    return TRANSITIONS[raw_st] if TRANSITIONS.key?(raw_st)
    return 'unknown' unless %w[inactive failed].include?(raw_st)

    raw_en.to_s.start_with?('enabled') ? 'not running!!' : 'not running'
  end
end

class ServiceListCmd < CmdParse::Command
  RESET = "\033[0m"
  RED = "\033[31m"
  GREEN = "\033[32m"
  BLUE = "\033[34m"
  YELLOW = "\033[33m"
  BLINK = "\033[5m"

  def initialize
    $parser.data[:show_runtime] = true
    $parser.data[:show_memory] = true
    $parser.data[:no_color] = false
    super('list', takes_commands: false)
    short_desc('List services: of this node, of another manager (<node>) or of every manager (all)')
    options.on('-q', '--quiet', 'Show list without runtime or memory') {
      $parser.data[:show_runtime] = false
      $parser.data[:show_memory] = false
    }
    options.on('-n', '--no-color', 'Print without colors') { $parser.data[:no_color] = true }
  end

  # rbcli service list [<node>|all]
  def execute(node = nil)
    return ServiceListAll.new.execute if node && node.downcase == 'all'
    return list_remote(node) if node && node != Socket.gethostname.split('.').first

    list_local
  end

  # service list of another manager: run there, with the same options
  def list_remote(node)
    require 'net/ssh'
    utils = Utils.instance
    if utils.check_nodes(node).empty?
      warn "#{node} is not a manager of the cluster (#{utils.get_cluster_members.sort.join(', ')} or all)"
      exit 1
    end

    opts = []
    opts << '-q' unless $parser.data[:show_runtime]
    opts << '-n' if $parser.data[:no_color]
    Net::SSH.start(node, 'root',
                   keys: ['/root/.ssh/rsa'],
                   non_interactive: true,
                   timeout: ServiceListAll::SSH_TIMEOUT,
                   verify_host_key: :never) do |ssh|
      ssh.exec!("/usr/lib/redborder/bin/rbcli service list #{opts.join(' ')}".strip) do |_channel, stream, data|
        stream == :stdout ? $stdout.print(data) : $stderr.print(data)
      end
    end
  rescue StandardError => e
    warn "#{node} could not be checked: #{e.class}: #{e.message}"
    exit 1
  end

  def list_local
    utils = Utils.instance
    node_name = Socket.gethostname.split(".").first

    # Set colors
    if $parser.data[:no_color]
      red, green, yellow, blue, reset, blink = ''
    else
      red, green, yellow, blue, reset, blink = RED, GREEN, YELLOW, BLUE, RESET, BLINK
    end

    unless File.exist?('/etc/redborder/services.json')
      puts 'ERROR: Services list not found'
      return
    end

    services = JSON.parse(File.read('/etc/redborder/services.json'))
    external_services = JSON.parse(File.read('/var/chef/data/data_bag/rBglobal/external_services.json')) rescue {}

    # Counters
    running = 0
    stopped = 0
    external = 0
    errors = 0
    total_memory = 0

    # Paint service list
    if $parser.data[:show_runtime] && $parser.data[:show_memory]
      printf("====================================================== Services ===========================================================================\n")
      printf("%-33s %-33s %-23s %-25s %-33s\n", "Service", "Status(#{node_name})", "Runtime", "Cgroup", "Memory")
      printf("-------------------------------------------------------------------------------------------------------------------------------------------\n")
    elsif $parser.data[:show_runtime]
      printf("================================= Services =========================================\n")
      printf("%-33s %-33s %-10s %-33s\n", "Service", "Status(#{node_name})", "Runtime", "Cgroup")
      printf("------------------------------------------------------------------------------------\n")
    elsif $parser.data[:show_memory]
      printf("================================= Services ========================================\n")
      printf("%-33s %-33s %-10s %-33s\n", "Service", "Status(#{node_name})", "Memory", "Cgroup")
      printf("-----------------------------------------------------------------------------------\n")
    else
      printf("=========================== Services ============================\n")
      printf("%-33s %-10s\n", "Service", "Status(#{node_name})")
      printf("-----------------------------------------------------------------\n")
    end

    services.uniq.sort.each do |systemd_service, enabled|
      cgroup = get_cgroup(systemd_service) || "N/A"

      if systemd_service == 'snort3' # Special check for intrusion sensor
        status_output = `service snort3 status 2>/dev/null`
        if $?.success?
          ret = "running"
          running += 1

          snort_processes = `ps aux | grep snort | grep -v grep`
          runtimes = []
          total_rss_kb = 0

          snort_processes.each_line do |line|
            parts = line.split
            next unless parts.size >= 6

            rss_kb = parts[5].to_i
            total_rss_kb += rss_kb

            pid = parts[1]
            etime = `ps -p #{pid} -o etime=`.strip
            if etime =~ /^(\d+)-(\d+):(\d+):/
              days, hours, mins = $1.to_i, $2.to_i, $3.to_i
              runtimes << "#{days * 24 + hours}h #{mins}min ago"
            elsif etime =~ /^(\d+):(\d+):/
              hours, mins = $1.to_i, $2.to_i
              runtimes << "#{hours}h #{mins}min ago"
            elsif etime =~ /^(\d+):(\d+)$/
              mins = $1.to_i
              runtimes << "#{mins}min ago"
            elsif etime =~ /^(\d+)$/
              secs = $1.to_i
              runtimes << "#{secs}s ago"
            else
              runtimes << etime
            end
          end

          memory_used =
            if total_rss_kb > 0
              kb = total_rss_kb
              if kb > 1_048_576
                "#{(kb / 1024.0 / 1024.0).round(2)}G"
              elsif kb > 1024
                "#{(kb / 1024.0).round(2)}M"
              else
                "#{kb}K"
              end
            else
              "0B"
            end

          runtime = runtimes.min || "N/A"
          total_memory += total_rss_kb * 1024 # bytes

          if $parser.data[:show_runtime] && $parser.data[:show_memory]
            if runtime.match?(/^\d+\s*s/)
              printf("%-33s #{green}%-33s#{reset} #{blink}%-23s#{reset} %-25s %-25s\n",
                    "#{systemd_service}:", ret, runtime, cgroup, memory_used)
            else
              printf("%-33s #{green}%-33s#{reset} %-23s %-25s %-25s\n",
                    "#{systemd_service}:", ret, runtime, cgroup, memory_used)
            end
          elsif $parser.data[:show_runtime]
            if runtime.match?(/^\d+\s*s/)
              printf("%-33s #{green}%-33s#{reset} #{blink}%-23s#{reset} %-25s\n",
                    "#{systemd_service}:", ret, runtime, cgroup)
            else
              printf("%-33s #{green}%-33s#{reset} %-23s %-25s\n",
                    "#{systemd_service}:", ret, runtime, cgroup)
            end
          elsif $parser.data[:show_memory]
            printf("%-33s #{green}%-33s#{reset} %-25s %-25s\n",
                  "#{systemd_service}:", ret, cgroup, memory_used)
          else
            printf("%-33s #{green}%-33s#{reset} %-25s\n",
                  "#{systemd_service}:", ret, cgroup)
          end
        else
          ret = "not running!!"
          errors += 1
          runtime = "N/A"
          memory_used = "0B"

          if $parser.data[:show_runtime] && $parser.data[:show_memory]
            printf("%-33s #{red}%-33s#{reset} %-23s %-25s %-25s\n",
                  "#{systemd_service}:", ret, runtime, cgroup, memory_used)
          elsif $parser.data[:show_runtime]
            printf("%-33s #{red}%-33s#{reset} %-23s %-25s\n",
                  "#{systemd_service}:", ret, runtime, cgroup)
          elsif $parser.data[:show_memory]
            printf("%-33s #{red}%-33s#{reset} %-25s %-25s\n",
                  "#{systemd_service}:", ret, cgroup, memory_used)
          else
            printf("%-33s #{red}%-33s#{reset} %-25s\n",
                  "#{systemd_service}:", ret, cgroup)
          end
        end

      elsif systemd_service == 'rb-exporter' || systemd_service == 'redborder-flow-agent'

        # rb-exporter / redborder-flow-agent instances unit template (one instance per interface)
        if system("systemctl list-unit-files '#{systemd_service}@.service' --no-legend 2>/dev/null | grep -q #{systemd_service}@.service") 
        
          instances = `systemctl list-units '#{systemd_service}@*.service' --all --no-legend`

          instance_lines = instances.lines
          # instance_number = instance_lines.count
          # instance_name = instance_lines.first.split.first

          running_lines = instance_lines.select { |l| l.split[3] == 'running' }
          running_number = running_lines.count

          config_number = if systemd_service == 'redborder-flow-agent'
            # the rb-flow-agent cookbook enables one instance per interface that should run (enabled = symlink in a .wants dir)
            Dir.glob("/etc/systemd/system/*.wants/#{systemd_service}@*.service").map { |f| File.basename(f) }.uniq.count
          else
            Dir.glob('/etc/rb-exporter/*')
              .select { |f| File.directory?(f) }
              .select { |f| File.exist?(File.join(f, 'rb-exporter.conf')) }
              .count
          end

          if config_number == 0
            ret = "not running"
            stopped += 1

          elsif config_number == running_number
            ret = "running"
            running += 1

          else
            ret = "not running!!"
            errors += 1
          end 

          runtimes = []
          total_rss_kb = 0

          running_lines.each do |line|
            instance_name = line.split.first

            pid = `systemctl show -p MainPID --value #{instance_name}`.strip
            next if pid.empty?
            
            etime = `ps -p #{pid} -o etime=`.strip

            if etime =~ /^(\d+)-(\d+):(\d+):/
              days, hours, mins = $1.to_i, $2.to_i, $3.to_i
              if days > 0
                runtimes << "#{days} days ago"
              elsif hours > 0
                runtimes << "#{hours}h #{mins}min ago"
              else
                runtimes << "#{mins}min ago"
              end
            elsif etime =~ /^(\d+):(\d+):/
              hours, mins = $1.to_i, $2.to_i
              runtimes << "#{hours}h #{mins}min ago"
            elsif etime =~ /^(\d+):(\d+)$/
              mins = $1.to_i
              runtimes << "#{mins}min ago"
            elsif etime =~ /^(\d+)$/
              secs = $1.to_i
              runtimes << "#{secs}s ago"
            else
              runtimes << etime
            end

            rss_kb = `ps -p #{pid} -o rss=`.to_i
            total_rss_kb += rss_kb
          end

          runtime = runtimes.min || "N/A"
          runtime = "#{runtime} (#{running_number}/#{config_number} inst)"

          memory_used =
            if total_rss_kb > 0
              kb = total_rss_kb
              if kb > 1_048_576
                "#{(kb / 1024.0 / 1024.0).round(2)}G"
              elsif kb > 1024
                "#{(kb / 1024.0).round(2)}M"
              else
                "#{kb}K"
              end
            else
              "0B"
            end

        else
          # rb-exporter classic
          if system("systemctl status #{systemd_service} &>/dev/null")
            ret = "running"
            running += 1

            runtime = `systemctl status #{systemd_service} | grep 'Active:' | awk '{for(i=9;i<=NF;i++) printf $i " "; print ""}'`.strip
            memory_used = `systemctl status #{systemd_service} | grep 'Memory:' | sed 's/.*Memory:[[:space:]]*//'`.strip
            memory_used = '0B' if memory_used.empty?
          else
            ret = "not running!!"
            errors += 1
            runtime = "N/A"
            memory_used = "0B"
          end
        end

        if $parser.data[:show_runtime] && $parser.data[:show_memory]
          printf("%-33s #{ret == 'running' ? green : (ret == 'not running' ? yellow : red)}%-33s#{reset} %-23s %-25s %-33s\n",
                "#{systemd_service}:", ret, runtime, cgroup, memory_used)
        elsif $parser.data[:show_runtime]
          printf("%-33s #{ret == 'running' ? green : (ret == 'not running' ? yellow : red)}%-33s#{reset} %-23s %-25s\n",
                "#{systemd_service}:", ret, runtime, cgroup)
        elsif $parser.data[:show_memory]
          printf("%-33s #{ret == 'running' ? green : (ret == 'not running' ? yellow : red)}%-33s#{reset} %-25s %-33s\n",
                "#{systemd_service}:", ret, cgroup, memory_used)
        else
          printf("%-33s #{ret == 'running' ? green : (ret == 'not running' ? yellow : red)}%-33s#{reset} %-25s\n",
                "#{systemd_service}:", ret, cgroup)
        end

        next
      elsif system("systemctl status #{systemd_service} &>/dev/null")
        ret = "running"
        running += 1

        runtime = `systemctl status #{systemd_service} | grep 'Active:' | awk '{for(i=9;i<=NF;i++) printf $i " "; print ""}'`.strip
        memory_used = `systemctl status #{systemd_service} | grep 'Memory:' | sed 's/.*Memory:[[:space:]]*//'`.strip
        memory_used = memory_used = '0B' if memory_used.to_s.empty?
        total_memory += parse_memory_to_bytes(memory_used)

        if $parser.data[:show_runtime] && $parser.data[:show_memory]
          if runtime.match?(/^\d+\s*s/)
            printf("%-33s #{green}%-33s#{reset} #{blink}%-23s#{reset} %-25s %-25s\n",
                  "#{systemd_service}:", ret, runtime, cgroup, memory_used)
          else
            printf("%-33s #{green}%-33s#{reset} %-23s %-25s %-25s\n",
                  "#{systemd_service}:", ret, runtime, cgroup, memory_used)
          end
        elsif $parser.data[:show_runtime]
          if runtime.match?(/^\d+\s*s/)
            printf("%-33s #{green}%-33s#{reset} #{blink}%-23s#{reset} %-25s\n",
                  "#{systemd_service}:", ret, runtime, cgroup)
          else
            printf("%-33s #{green}%-33s#{reset} %-23s %-25s\n",
                  "#{systemd_service}:", ret, runtime, cgroup)
          end
        elsif $parser.data[:show_memory]
          printf("%-33s #{green}%-33s#{reset} %-25s %-25s\n",
                "#{systemd_service}:", ret, cgroup, memory_used)
        else
          printf("%-33s #{green}%-33s#{reset} %-25s\n",
                "#{systemd_service}:", ret, cgroup)
        end

      elsif !enabled
        ret = "not running"
        stopped += 1
        runtime = "N/A"
        memory_used = "0B"

        if $parser.data[:show_runtime] && $parser.data[:show_memory]
          printf("%-33s #{yellow}%-33s#{reset} %-23s %-25s %-25s\n",
                "#{systemd_service}:", ret, runtime, cgroup, memory_used)
        elsif $parser.data[:show_runtime]
          printf("%-33s #{yellow}%-33s#{reset} %-23s %-25s\n",
                "#{systemd_service}:", ret, runtime, cgroup)
        elsif $parser.data[:show_memory]
          printf("%-33s #{yellow}%-33s#{reset} %-25s %-25s\n",
                "#{systemd_service}:", ret, cgroup, memory_used)
        else
          printf("%-33s #{yellow}%-33s#{reset} %-25s\n",
                "#{systemd_service}:", ret, cgroup)
        end

      elsif (external_services.include?(systemd_service) && external_services[systemd_service] == "external") ||
            (systemd_service.start_with?('seaweedfs-') && external_services.include?('s3') && external_services['s3'] == 'external')
        ret = "external"
        external += 1
        runtime = "N/A"
        memory_used = "0B"

        if $parser.data[:show_runtime] && $parser.data[:show_memory]
          printf("%-33s #{blue}%-33s#{reset} %-23s %-25s %-25s\n",
                "#{systemd_service}:", ret, runtime, cgroup, memory_used)
        elsif $parser.data[:show_runtime]
          printf("%-33s #{blue}%-33s#{reset} %-23s %-25s\n",
                "#{systemd_service}:", ret, runtime, cgroup)
        elsif $parser.data[:show_memory]
          printf("%-33s #{blue}%-33s#{reset} %-25s %-25s\n",
                "#{systemd_service}:", ret, cgroup, memory_used)
        else
          printf("%-33s #{blue}%-33s#{reset} %-25s\n",
                "#{systemd_service}:", ret, cgroup)
        end

      else
        ret = "not running!!"
        errors += 1
        runtime = "N/A"
        memory_used = "0B"

        if $parser.data[:show_runtime] && $parser.data[:show_memory]
          printf("%-33s #{red}%-33s#{reset} %-23s %-25s %-25s\n",
                "#{systemd_service}:", ret, runtime, cgroup, memory_used)
        elsif $parser.data[:show_runtime]
          printf("%-33s #{red}%-33s#{reset} %-23s %-25s\n",
                "#{systemd_service}:", ret, runtime, cgroup)
        elsif $parser.data[:show_memory]
          printf("%-33s #{red}%-33s#{reset} %-25s %-25s\n",
                "#{systemd_service}:", ret, cgroup, memory_used)
        else
          printf("%-33s #{red}%-33s#{reset} %-25s\n",
                "#{systemd_service}:", ret, cgroup)
        end
      end
    end

    if $parser.data[:show_runtime] && $parser.data[:show_memory]
      printf("-------------------------------------------------------------------------------------------------------------------------------------------\n")
    elsif $parser.data[:show_runtime] || $parser.data[:show_memory]
      printf("------------------------------------------------------------------------------------\n")
    else
      printf("-----------------------------------------------------------------\n")
    end

    units = ['B', 'K', 'M', 'G', 'T', 'P']
    if total_memory.zero?
      total_memory_formatted = '0B'
    else
      total_memory = total_memory.to_f
      unit = 0
      while total_memory > 1024 && unit < units.size - 1
        total_memory /= 1024
        unit += 1
      end
      total_memory_formatted = Kernel.format('%.2f%s', total_memory, units[unit])
    end

    if $parser.data[:show_memory] && $parser.data[:show_runtime]
      printf("%-33s %-10s %-23s %-25s %s\n","Total:", services.count, "", "", total_memory_formatted)
    elsif $parser.data[:show_memory]
      printf("%-33s %-10s %28s\n","Total:", services.count, total_memory_formatted)
    else
      printf("%-33s %-10s\n","Total:", services.count)
    end

    if $parser.data[:show_runtime] && $parser.data[:show_memory]
      printf("-------------------------------------------------------------------------------------------------------------------------------------------\n")
    elsif $parser.data[:show_runtime] || $parser.data[:show_memory]
      printf("------------------------------------------------------------------------------------\n")
    else
      printf("-----------------------------------------------------------------\n")
    end 
    printf("Running: #{running}  /  Stopped: #{stopped}  /  External: #{external}  /  Errors: #{errors}\n\n")
    manager_node = utils.get_node(node_name)
    if manager_node
      printf("#{node_name} runtime: #{manager_node['uptime']}\n")
      printf("#{node_name} start time: #{Time.now - manager_node['uptime_seconds']}\n\n")
    else
      printf("Error getting manager node\n\n")
    end
  end

  def parse_memory_to_bytes(memory_str)
    return 0 if memory_str.nil? || memory_str.strip.empty?

    if memory_str =~ /([\d.]+)\s*([BKMGTP]?)/i
      value = $1.to_f
      unit  = $2.upcase

      multiplier = case unit
                   when '', 'B' then 1
                   when 'K' then 1024
                   when 'M' then 1024**2
                   when 'G' then 1024**3
                   when 'T' then 1024**4
                   when 'P' then 1024**5
                   else 1
                   end

      (value * multiplier).to_i
    else
      0
    end
  end

  # Return cgroup path for a systemd unit, or nil if unknown
  def get_cgroup(unit)
    # Normalize unit name
    unit = unit.include?('.') ? unit : "#{unit}.service"

    if unit == "snort3.service"
      pid = `pgrep -o snort`.strip
      return "N/A" if pid.empty?

      path = "/proc/#{pid}/cgroup"
      return "N/A" unless File.exist?(path)

      # Read cgroup file and find the slice
      cg_lines = File.read(path).split("\n")
      slices = cg_lines.map { |l| l.split(":").last.split("/") }.flatten.select { |p| p.end_with?(".slice") }
      slice = slices.last
      return slice || "N/A"
    end

    cg = `systemctl show #{unit} -p ControlGroup --value 2>/dev/null`.strip
    return "N/A" if cg.empty?

    parts = cg.split('/')
    slice = parts.find { |p| p.end_with?('.slice') }
    slice || cg || "N/A"
  end
end

class ServiceEnableCmd < CmdParse::Command
  def initialize
    $parser.data[:all_services] = false
    super('enable', takes_commands: false)
    short_desc('Enable service from node')
  end

  def execute(node=nil, service)
    nodes = []
    utils = Utils.instance
    saved = false

    begin
      nodes = utils.check_nodes(node || Socket.gethostname.split(".").first)
      if nodes.count == 0
        services.insert(0, node)
        nodes << Socket.gethostname.split(".").first
      end
    rescue Errno::ECONNREFUSED # If the node is ips/proxy, is not reachable
      if node == Socket.gethostname.split(".").first
        nodes << node
      else
        services = node
        nodes << Socket.gethostname.split(".").first
      end
    end

    nodes.each do |n|
      node = utils.get_node(n)
      unless node
        puts "ERROR: Node not found!"
        next
      end
      services = node.attributes['redborder']['services'] || []
      systemd_services = node.attributes['redborder']['systemdservices']
      if node.role?('manager')
        group_of_the_service = systemd_services[service]
        services_with_same_group = systemd_services.select{|service,group| group == group_of_the_service }.keys || []

        role = Chef::Role.load(n)
        role.override_attributes["redborder"]["services"] = {} if !role.override_attributes["redborder"].include? "services" # Initialize services in case do not exists
        # webui's overwrite has the highest precedence in cookbook-rb-manager's manager_services
        role.override_attributes["redborder"]["manager"] ||= {}
        role.override_attributes["redborder"]["manager"]["services"] ||= {}
        role.override_attributes["redborder"]["manager"]["services"]["overwrite"] ||= {}

        # save info at the node too
        node.override!["redborder"]["services"] = {} if node["redborder"]["services"].nil?
        node.override!["redborder"]["services"]["overwrite"] = {} if node["redborder"]["services"]["overwrite"].nil?

        services_with_same_group.each do |s|
          role.override_attributes["redborder"]["services"][s] = true
          role.override_attributes["redborder"]["manager"]["services"]["overwrite"][s] = true
          node.override!["redborder"]["services"]["overwrite"][s] = true
          puts "#{s} enabled on #{n}"
        end
        puts "ERROR: Service not found" if services_with_same_group.nil? || services_with_same_group.empty?
        role.save
      else
        enabled_services = {}
        systemd_services.each do |service_name, systemd_name|
          enabled_services[systemd_name.first] = services[service_name]
        end
        enabled_services[service] = true if enabled_services.include?(service)

        systemd_services.each do |service_name, systemd_name|
          if systemd_name.join(',') == service
            node.override['redborder']['services'][service_name] = true
            saved = true
          end
        end
        if saved
          puts "#{service} enabled on #{node.name}"
          puts 'Saving services enablement into /etc/redborder/services.json'
          File.write('/etc/redborder/services.json', JSON.pretty_generate(enabled_services))
          node.save
        else
          puts "ERROR: Service not found"
        end
      end
    end
  end
end

class ServiceDisableCmd < CmdParse::Command
  def initialize
    $parser.data[:all_services] = false
    super('disable', takes_commands: false)
    short_desc('Disable service from node')
  end

  def execute(node=nil, service)
    nodes = []
    utils = Utils.instance
    saved = false
    protected_services = ['s3', 'redis', 'postgresql'] # Mandatory services that cannot be disabled if only one node is running

    if service == 'postgresql' && !Dir.exist?('/var/lib/pgsql/data')
      puts 'PostgreSQL already disabled.'
      return
    elsif service == 'postgresql' && utils.postgres_master?
      puts 'ERROR: Cannot disable PostgreSQL on this node because it is the master.'
      return
    end

    begin
      nodes = utils.check_nodes(node || Socket.gethostname.split(".").first)
      if nodes.count == 0
        services.insert(0, node)
        nodes << Socket.gethostname.split(".").first
      end
    rescue Errno::ECONNREFUSED # If the node is ips/proxy, is not reachable
      if node == Socket.gethostname.split(".").first
        nodes << node
      else
        services = node
        nodes << Socket.gethostname.split(".").first
      end
    end

    if protected_services.include?(service)
      total_enabled_nodes = 0
      utils.check_nodes("all").each do |n|
        n_node = utils.get_node(n)
        next unless n_node
        role = Chef::Role.load(n)
        
        service_role = if role.override_attributes.dig('redborder','services',service).nil?
                        n_node['redborder']['services'][service]
                      else
                        role.override_attributes["redborder"]["services"][service]
                      end
        
        total_enabled_nodes += 1 if service_role
      end

      if total_enabled_nodes <= 1
        puts "ERROR: Service '#{service}' is enabled on only one node. Cannot disable it."
        return
      end
    end

    nodes.each do |n|
      node = utils.get_node(n)
      unless node
        puts "ERROR: Node not found!"
        next
      end
      services = node.attributes['redborder']['services'] || []
      systemd_services = node.attributes['redborder']['systemdservices'] || []
      if node.role?('manager')
        group_of_the_service = systemd_services[service]
        services_with_same_group = systemd_services.select { |s, group| group == group_of_the_service }.keys || []

        role = Chef::Role.load(n)
        role.override_attributes["redborder"]["services"] = {} unless role.override_attributes["redborder"].include?("services")
        # webui's overwrite has the highest precedence in cookbook-rb-manager's manager_services
        role.override_attributes["redborder"]["manager"] ||= {}
        role.override_attributes["redborder"]["manager"]["services"] ||= {}
        role.override_attributes["redborder"]["manager"]["services"]["overwrite"] ||= {}

        # Save info at the node too
        node.override!["redborder"]["services"] = {} if node["redborder"]["services"].nil?
        node.override!["redborder"]["services"]["overwrite"] = {} if node["redborder"]["services"]["overwrite"].nil?

        services_with_same_group.each do |s|
          role.override_attributes["redborder"]["services"][s] = false
          role.override_attributes["redborder"]["manager"]["services"]["overwrite"][s] = false
          node.override!["redborder"]["services"]["overwrite"][s] = false
          puts "#{s} disabled on #{n}"
        end
        puts "ERROR: Service not found" if services_with_same_group.nil? || services_with_same_group.empty?
        role.save
      else
        enabled_services = {}
        systemd_services.each do |service_name, systemd_name|
          enabled_services[systemd_name.first] = services[service_name]
        end
        enabled_services[service] = false if enabled_services.include?(service)

        systemd_services.each do |service_name, systemd_name|
          if systemd_name.join(',') == service
            node.override['redborder']['services'][service_name] = false
            saved = true
          end
        end
        if saved
          puts "#{service} disabled on #{node.name}"
          puts 'Saving services disablement into /etc/redborder/services.json'
          File.write('/etc/redborder/services.json', JSON.pretty_generate(enabled_services))
          node.save
        else
          puts "ERROR: Service not found"
        end
      end
    end
  end
end

class ServiceStartCmd < CmdParse::Command
  def initialize
    $parser.data[:all_services] = false
    super('start', takes_commands: false)
    short_desc('Start services from node')
  end

  def execute(node, *services)
    nodes = []
    utils = Utils.instance

    begin
      nodes = utils.check_nodes(node)
      if nodes.count == 0
        services.insert(0, node)
        nodes << Socket.gethostname.split(".").first
      end
    rescue Errno::ECONNREFUSED # If the node is ips/proxy, is not reachable
      if node == Socket.gethostname.split(".").first
        nodes << node
      else
        services.insert(0, node)
        nodes << Socket.gethostname.split(".").first
      end
    end

    nodes.each do |n|
      node = utils.get_node(n)

      unless node
        puts "ERROR: Node not found!"
        next
      end

      systemd_services = node.attributes['redborder']['systemdservices']
      if node.role?('manager')
        services.each do |service|
          found = false
          systemd_services.each_value do |v|
            if v.include?(service)
              ret = utils.remote_cmd(n, "systemctl start #{service} &>/dev/null") ? 'started' : 'failed to start'
              puts "#{service} #{ret} on #{n}"
              found = true
            end
          end
          puts "#{service} is not found on #{n}" unless found
        end
      else
        services.each do |service|
          found = false
          systemd_services.each_value do |v|
            if v.include?(service)
              `systemctl start #{service} &>/dev/null`
              ret = $?.success? ? 'started' : 'failed to start'
              puts "#{service} #{ret} on #{n}"
              found = true
            end
          end
          puts "#{service} is not found on #{n}" unless found
        end
      end
    end
  end
end

class ServiceStopCmd < CmdParse::Command
  def initialize
    $parser.data[:all_services] = false
    super('stop', takes_commands: false)
    short_desc('Stop services from node')
  end

  def execute(node, *services)
    nodes = []
    utils = Utils.instance

    begin
      nodes = utils.check_nodes(node)
      if nodes.count == 0
        services.insert(0, node)
        nodes << Socket.gethostname.split(".").first
      end
    rescue Errno::ECONNREFUSED # If the node is ips/proxy, is not reachable
      if node == Socket.gethostname.split(".").first
        nodes << node
      else
        services.insert(0, node)
        nodes << Socket.gethostname.split(".").first
      end
    end

    if services.include?('postgresql') && !Dir.exist?('/var/lib/pgsql/data')
      puts 'PostgreSQL already disabled.'
      return
    elsif services.include?('postgresql') && utils.postgres_master?
      puts 'ERROR: Cannot stop PostgreSQL on this node because it is the master.'
      return
    end

    nodes.each do |n|
      node = utils.get_node(n)

      unless node
        puts "ERROR: Node not found!"
        next
      end

      systemd_services = node.attributes['redborder']['systemdservices']
      if node.role?('manager')
        services.each do |service|
          found = false
          systemd_services.each_value do |v|
            if v.include?(service)
              puts "Trying to stop service #{service} on #{n}.."
              ret = utils.remote_cmd(n, "systemctl stop #{service} &>/dev/null") ? 'stopped' : 'failed to stop'
              puts "#{service} #{ret} on #{n}"
              found = true
            end
          end
          puts "#{service} is not found on #{n}" unless found
        end
      else
        services.each do |service|
          found = false
          systemd_services.each_value do |v|
            if v.include?(service)
              puts "Trying to stop service #{service} on #{n}.."
              `systemctl stop #{service} &>/dev/null`
              ret = $?.success? ? 'stopped' : 'failed to stop'
              puts "#{service} #{ret} on #{n}"
              found = true
            end
          end
          puts "#{service} is not found on #{n}" unless found
        end
      end
    end
  end
end

$parser.add_command(ServiceCmd.new)
