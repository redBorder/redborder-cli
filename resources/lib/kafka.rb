require "#{File.dirname(__FILE__)}/utils.rb" # same path as rbcli.rb, not the real one: loaded once

class KafkaCmd < CmdParse::Command
  def initialize
    super('kafka')
    short_desc('Kafka of the managers')
    add_command(KafkaStatusCmd.new, default: true)
  end
end

# rbcli kafka status: brokers, topics, partitions without leader or under replicated, and with -l
# the lag of the consumer groups
class KafkaStatusCmd < CmdParse::Command
  BOOTSTRAP = 'kafka.service:9092'.freeze
  TOOL_TIMEOUT = 60

  def initialize
    $parser.data[:lag] = false
    $parser.data[:no_color] = false
    super('status', takes_commands: false)
    short_desc('Brokers, partitions without leader or under replicated and consumer lag of kafka')
    options.on('-l', '--lag', 'Also the lag of the consumer groups') { $parser.data[:lag] = true }
    options.on('-n', '--no-color', 'Print without colors') { $parser.data[:no_color] = true }
  end

  def execute
    utils = Utils.instance
    utils.require_manager!('rbcli kafka status')
    problems = []

    brokers = run_tool('kafka-broker-api-versions').scan(/^(\S+):\d+ \(id: (\d+)/).map { |h, id| [id, h.sub(/\.node$/, '')] }.to_h
    if brokers.empty?
      RbcliTable.status_line(:error, "no answer from kafka in #{BOOTSTRAP}")
      exit 1
    end
    expected = kafka_managers
    puts RbcliTable.paint('Brokers', :bold)
    rows = brokers.sort_by { |id, _h| id.to_i }.map { |id, h| [id, h, ['up', :green]] }
    (expected - brokers.values).each do |h|
      rows << ['-', h, ['down', :red]]
      problems << "#{h} has kafka but its broker is not in the cluster"
    end
    RbcliTable.print_table(%w[Id Manager State], rows)

    partitions = parse_partitions(run_tool('kafka-topics', '--describe'))
    topics = partitions.map { |p| p[:topic] }.uniq
    unavailable = partitions.select { |p| p[:leader] == 'none' }
    under = partitions.reject { |p| p[:leader] == 'none' }.select { |p| p[:isr].size < p[:replicas].size }
    puts
    puts "#{topics.size} topics, #{partitions.size} partitions"

    unless unavailable.empty?
      gone = unavailable.flat_map { |p| p[:replicas] }.uniq - brokers.keys
      problems << "#{unavailable.size} partitions without leader (no data can be written or read in them)" \
                  "#{gone.empty? ? '' : ": their replicas are in brokers that are not in the cluster (#{gone.join(', ')})"}"
      print_partitions('Partitions without leader', unavailable, brokers)
    end
    unless under.empty?
      problems << "#{under.size} partitions under replicated"
      print_partitions('Under replicated partitions', under, brokers)
    end
    single = topics.select { |t| partitions.select { |p| p[:topic] == t }.all? { |p| p[:replicas].size == 1 } }
    if brokers.size > 1 && !single.empty?
      puts "#{single.size} topics with one replica: a partition is lost if its broker goes away"
    end

    print_lag(problems) if $parser.data[:lag]

    puts
    if problems.empty?
      RbcliTable.status_line(:ok, 'no problems found')
    else
      problems.each { |pr| RbcliTable.status_line(:error, pr) }
      exit 1
    end
  end

  private

  def run_tool(tool, *args)
    `timeout #{TOOL_TIMEOUT} /usr/bin/#{tool} --bootstrap-server #{BOOTSTRAP} #{args.join(' ')} 2>/dev/null`
  end

  # Managers with the kafka service (managers_per_services of this node)
  def kafka_managers
    node = Utils.instance.get_node(Utils.instance.local_node_name)
    Array(node && node['redborder'] && node['redborder']['managers_per_services'] &&
          node['redborder']['managers_per_services']['kafka']).sort
  end

  def parse_partitions(output)
    output.lines.map do |line|
      next unless line =~ /^\s+Topic: (\S+)\s+Partition: (\d+)\s+Leader: (\S+)\s+Replicas: (\S*)\s+Isr: (\S*)/

      { topic: $1, partition: $2.to_i, leader: $3, replicas: $4.split(','), isr: $5.split(',') }
    end.compact
  end

  # One row per topic: its partitions and the brokers of their replicas
  def print_partitions(title, partitions, brokers)
    puts
    puts RbcliTable.paint(title, :bold)
    name = ->(id) { brokers[id] ? "#{id} (#{brokers[id]})" : "#{id} (not in the cluster)" }
    rows = partitions.group_by { |p| p[:topic] }.sort.map do |topic, parts|
      ids = parts.map { |p| p[:partition] }.sort
      list = ids.size > 8 ? "#{ids.first(8).join(',')}... (#{ids.size})" : ids.join(',')
      [topic, list, parts.flat_map { |p| p[:replicas] }.uniq.sort.map { |id| name.call(id) }.join(', ')]
    end
    RbcliTable.print_table(%w[Topic Partitions Replicas], rows)
    gone = partitions.flat_map { |p| p[:replicas] }.uniq - brokers.keys
    return if gone.empty?

    puts "Their replicas are in brokers that left the cluster (#{gone.join(', ')}): move them to the brokers " \
         "of the cluster with kafka-reassign-partitions (the data that was only in them is lost)"
  end

  def print_lag(problems)
    puts
    puts RbcliTable.paint('Consumer groups', :bold)
    out = run_tool('kafka-consumer-groups', '--describe', '--all-groups')
    if out.strip.empty? || out.lines.any? { |l| l.start_with?('Error') }
      problems << 'the lag of the consumer groups could not be read (partitions without leader?)'
      return
    end
    groups = Hash.new { |h, k| h[k] = { lag: 0, partitions: 0, consumers: [] } }
    out.lines.each do |line|
      f = line.split
      next if f.size < 6 || f[0] == 'GROUP' || f[5] !~ /\A(\d+|-)\z/

      g = groups[f[0]]
      g[:partitions] += 1
      g[:lag] += f[5].to_i
      g[:consumers] << f[6] unless f[6].nil? || f[6] == '-'
    end
    rows = groups.sort.map do |name, g|
      [name, g[:partitions].to_s, g[:consumers].uniq.size.to_s, [g[:lag].to_s, g[:lag] > 100_000 ? :yellow : nil]]
    end
    RbcliTable.print_table(%w[Group Partitions Consumers Lag], rows)
  end
end

$parser.add_command(KafkaCmd.new)
