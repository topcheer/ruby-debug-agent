require 'spec_helper'
require 'tmpdir'
require 'fileutils'

# Resource limits inspector: cgroup (v2 / v1) limits, the open-files rlimit and
# the host's TCP socket states. cgroup files, procfs and netstat output are
# fed from fixtures, so no example depends on the OS it runs on.
RSpec.describe DebugAgent::ResourceLimits do
  let(:root) { Dir.mktmpdir('resource_limits_spec') }

  after { FileUtils.remove_entry(root) }

  V2_FILES = {
    'app/cpu.max' => "150000 100000\n",
    'app/cpu.stat' => "usage_usec 1000\nuser_usec 600\nnr_periods 100\nnr_throttled 10\nthrottled_usec 50000\n",
    'app/cpu.pressure' => "some avg10=1.25 avg60=0.50 avg300=0.10 total=1000000\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n",
    'app/memory.max' => "200000000\n",
    'app/memory.current' => "190000000\n",
    'app/memory.peak' => "195000000\n",
    'app/memory.events' => "low 0\nhigh 0\nmax 1\noom 1\noom_kill 2\n",
    'app/memory.pressure' => "some avg10=0.40 avg60=0.10 avg300=0.02 total=5000\n",
    'app/io.pressure' => "some avg10=0.10 avg60=0.02 avg300=0.00 total=200\n",
    'app/pids.current' => "50\n",
    'app/pids.max' => "100\n"
  }.freeze

  V1_FILES = {
    'cpu,cpuacct/app/cpu.cfs_quota_us' => "-1\n",
    'cpu,cpuacct/app/cpu.cfs_period_us' => "100000\n",
    'cpu,cpuacct/app/cpu.shares' => "512\n",
    'cpu,cpuacct/app/cpu.stat' => "nr_periods 50\nnr_throttled 0\nthrottled_time 0\n",
    'memory/app/memory.limit_in_bytes' => "9223372036854771712\n",
    'memory/app/memory.usage_in_bytes' => "123456\n",
    'memory/app/memory.oom_control' => "oom_kill_disable 0\nunder_oom 0\noom_kill 3\n",
    'pids/app/pids.current' => "10\n",
    'pids/app/pids.max' => "max\n"
  }.freeze

  # Points the inspector at a fake cgroup filesystem for one example.
  def with_cgroup(files, self_cgroup)
    files.each do |rel, content|
      full = File.join(root, rel)
      FileUtils.mkdir_p(File.dirname(full))
      File.write(full, content)
    end
    self_path = File.join(root, 'self', 'cgroup')
    unless self_cgroup.empty?
      FileUtils.mkdir_p(File.dirname(self_path))
      File.write(self_path, self_cgroup)
    end
    stub_const('DebugAgent::ResourceLimits::CGROUP_ROOT', root)
    stub_const('DebugAgent::ResourceLimits::PROC_SELF_CGROUP', self_path)
  end

  # Executes through the registry with JSON string keys, exactly like the engine.
  def tool(name, args = {})
    JSON.parse(JSON.generate(DebugAgent::REGISTRY.execute(name, args)))
  end

  def warning_text(result)
    result['warnings'].join("\n")
  end

  def write_fixture(name, text)
    path = File.join(root, name)
    File.write(path, text)
    path
  end

  describe 'get_resource_limits' do
    it 'reports a cgroup v2 quota, throttling, memory, pids and pressure with headroom warnings' do
      with_cgroup(V2_FILES, "12:cpu,cpuacct:/x\n0::/app\n")
      res = tool('get_resource_limits')

      expect(res['platform']).to eq(RUBY_PLATFORM)
      expect(res['available']).to be(true)
      expect(res['cgroup_version']).to eq('v2')
      expect(res['cgroup_path']).to eq(File.join(root, 'app'))
      expect(res).not_to have_key('reason')

      cpu = res['cpu']
      expect(cpu).to include('quota_us' => 150_000, 'period_us' => 100_000, 'quota_cores' => 1.5)
      expect(cpu).to include('nr_periods' => 100, 'nr_throttled' => 10, 'throttled_ms' => 50.0, 'throttle_ratio' => 0.1)
      expect(cpu['shares']).to be_nil # v1 only

      mem = res['memory']
      expect(mem).to include('limit_bytes' => 200_000_000, 'usage_bytes' => 190_000_000, 'max_usage_bytes' => 195_000_000)
      expect(mem).to include('usage_percent' => 95.0, 'oom_kills' => 2)

      expect(res['pids']).to eq('current' => 50, 'limit' => 100)
      expect(res['pressure']).to include('cpu_some_avg10' => 1.25, 'memory_some_avg10' => 0.4, 'io_some_avg10' => 0.1)

      %w[open_files_soft open_files_hard].each do |key|
        expect(res['rlimits'][key]).to be_an(Integer), "#{key} not reported"
      end

      expect(warning_text(res)).to include('CPU throttled in 10% of periods (50 ms stalled so far)')
      expect(warning_text(res)).to include('Memory at 95% of the cgroup limit (190000000 of 200000000 bytes)')
      expect(warning_text(res)).to include('2 OOM kill(s) recorded for this cgroup')
    end

    it 'warns when 90% or more of the pid budget is in use' do
      with_cgroup({ 'app/pids.current' => "95\n", 'app/pids.max' => "100\n" }, "0::/app\n")
      expect(warning_text(tool('get_resource_limits'))).to eq('95 of 100 allowed processes/threads in use')
    end

    it 'treats v1 sentinels ("-1", "max", huge byte limits) as unlimited' do
      with_cgroup(V1_FILES, "3:cpu,cpuacct:/app\n4:blkio:/app\n5:memory:/app\n6:pids:/app\n")
      res = tool('get_resource_limits')

      expect(res['cgroup_version']).to eq('v1')
      expect(res['cgroup_path']).to eq(File.join(root, 'cpu,cpuacct', 'app'))

      cpu = res['cpu']
      expect(cpu['quota_us']).to be_nil
      expect(cpu['quota_cores']).to be_nil
      expect(cpu).to include('period_us' => 100_000, 'shares' => 512, 'throttle_ratio' => 0.0)

      mem = res['memory']
      expect(mem).to include('usage_bytes' => 123_456, 'oom_kills' => 3)
      expect(mem['limit_bytes']).to be_nil
      expect(mem['usage_percent']).to be_nil

      expect(res['pids']).to eq('current' => 10, 'limit' => nil)
      expect(res['warnings']).to eq(['3 OOM kill(s) recorded for this cgroup'])
    end

    it 'falls back to the plain "cpu" mount name when "cpu,cpuacct" is absent' do
      files = {
        'cpu/app/cpu.cfs_quota_us' => "50000\n",
        'cpu/app/cpu.cfs_period_us' => "100000\n",
        'memory/app/memory.limit_in_bytes' => "1000\n",
        'memory/app/memory.usage_in_bytes' => "100\n"
      }
      with_cgroup(files, "3:cpu,cpuacct:/app\n5:memory:/app\n")
      res = tool('get_resource_limits')

      expect(res['cgroup_version']).to eq('v1')
      expect(res['cgroup_path']).to eq(File.join(root, 'cpu', 'app'))
      expect(res['cpu']).to include('quota_us' => 50_000, 'quota_cores' => 0.5)
      expect(res['memory']).to include('limit_bytes' => 1000, 'usage_percent' => 10.0)
      expect(res['warnings']).to be_empty
    end

    it 'uses the v2 root when /proc/self/cgroup is unreadable but controllers exist' do
      with_cgroup({ 'cgroup.controllers' => "cpu memory pids\n" }, '')
      res = tool('get_resource_limits')

      expect(res).to include('available' => true, 'cgroup_version' => 'v2', 'cgroup_path' => root)
      expect(res['warnings']).to be_empty
    end

    it 'reports unavailable with a reason and all-null sections when there is no cgroup' do
      with_cgroup({}, '')
      res = tool('get_resource_limits')

      expect(res['available']).to be(false)
      expect(res['reason']).to eq(described_class::NO_CGROUP_REASON)
      expect(res['cgroup_version']).to be_nil
      expect(res['cgroup_path']).to be_nil
      %w[cpu memory pids pressure].each do |section|
        res[section].each { |key, value| expect(value).to be_nil, "#{section}.#{key}" }
      end
      expect(res['warnings']).to be_empty
    end

    it 'tolerates a cgroup directory whose files are missing (no raise, no warnings)' do
      with_cgroup({ 'app/note' => 'nothing useful' }, "0::/app\n")
      res = tool('get_resource_limits')

      expect(res['available']).to be(true)
      expect(res['warnings']).to be_empty
      expect(res['cpu'].values).to all(be_nil)
      expect(res['memory'].values).to all(be_nil)
    end

    it 'reads "max" limits and a missing memory.peak as unlimited / null on v2' do
      files = {
        'app/cpu.max' => "max 100000\n",
        'app/cpu.stat' => "nr_periods 100\nnr_throttled 1\nthrottled_usec 1000\n",
        'app/memory.max' => "max\n",
        'app/memory.current' => "1000\n",
        'app/pids.max' => "max\n"
      }
      with_cgroup(files, "0::/app\n")
      res = tool('get_resource_limits')

      expect(res['cpu']).to include('quota_us' => nil, 'quota_cores' => nil, 'period_us' => 100_000, 'throttle_ratio' => 0.01)
      expect(res['memory']).to include('limit_bytes' => nil, 'usage_percent' => nil, 'usage_bytes' => 1000, 'max_usage_bytes' => nil)
      expect(res['pids']).to eq('current' => nil, 'limit' => nil)
      expect(res['pressure'].values).to all(be_nil)
      # 1% throttling is right at the threshold
      expect(warning_text(res)).to include('CPU throttled in 1% of periods (1 ms stalled so far)')
    end

    it 'rounds the throttle ratio to 2 decimals before comparing with the 1% threshold' do
      files = {
        'app/cpu.max' => "100000 100000\n",
        'app/cpu.stat' => "nr_periods 1000\nnr_throttled 5\nthrottled_usec 1000\n"
      }
      with_cgroup(files, "0::/app\n")
      res = tool('get_resource_limits')

      expect(res['cpu']).to include('quota_cores' => 1.0, 'throttle_ratio' => 0.01, 'nr_throttled' => 5)
      expect(warning_text(res)).to include('CPU throttled in 1% of periods (1 ms stalled so far)')
    end

    it 'stays silent when throttling is well below the threshold' do
      files = {
        'app/cpu.max' => "100000 100000\n",
        'app/cpu.stat' => "nr_periods 1000\nnr_throttled 1\nthrottled_usec 1000\n"
      }
      with_cgroup(files, "0::/app\n")
      res = tool('get_resource_limits')

      expect(res['cpu']).to include('throttle_ratio' => 0.0)
      expect(res['warnings']).to be_empty
    end
  end

  describe 'cgroup file helpers' do
    it 'parses integers strictly and reports "max" / garbage as nil' do
      path = write_fixture('kv', "max\n")
      expect(described_class.read_int_file(path)).to be_nil
      expect(described_class.read_int_file(File.join(root, 'missing'))).to be_nil
      expect(described_class.parse_int('08')).to eq(8)
      expect(described_class.parse_int('-1')).to eq(-1)
      expect(described_class.parse_int('1.5')).to be_nil
    end

    it 'parses flat key/value files and skips lines that do not parse' do
      path = write_fixture('stat', "nr_periods 10\nusage_usec abc\nnr_throttled  2  extra\nthrottled_usec 0\n")
      expect(described_class.read_kv_file(path)).to eq('nr_periods' => 10, 'throttled_usec' => 0)
      expect(described_class.read_kv_file(File.join(root, 'missing'))).to be_nil
    end

    it 'extracts avg10 of the "some" line of a pressure file' do
      path = write_fixture('pressure', "some avg10=1.25 avg60=0.50 total=1000000\nfull avg10=9.99 avg60=0.00 total=0\n")
      expect(described_class.read_psi_avg10(path)).to eq(1.25)
      expect(described_class.read_psi_avg10(File.join(root, 'missing'))).to be_nil
    end
  end

  describe 'TCP sources' do
    it 'maps platforms to OS names and fixed netstat commands' do
      expect(described_class.os_for('x86_64-linux-gnu')).to eq('linux')
      expect(described_class.os_for('arm64-darwin27')).to eq('darwin')
      expect(described_class.os_for('x64-mingw-ntdll')).to eq('windows')
      expect(described_class.os_for('x64-mswin64')).to eq('windows')
      expect(described_class.os_for('sparc-openbsd')).to be_nil

      expect(described_class.netstat_command_for('darwin')).to eq(['/usr/sbin/netstat', '-an', '-p', 'tcp'])
      expect(described_class.netstat_command_for('windows')).to eq(['netstat', '-an', '-p', 'TCP'])
      expect(described_class.netstat_command_for('linux')).to be_nil
    end
  end

  describe 'parse_proc_addr' do
    it 'decodes little-endian hex words for IPv4, any-address, IPv6 and IPv4-mapped IPv6' do
      expect(described_class.parse_proc_addr('0100007F:0BB8')).to eq(['127.0.0.1', '3000'])
      expect(described_class.parse_proc_addr('00000000:0000')).to eq(['0.0.0.0', '0'])
      expect(described_class.parse_proc_addr('00000000000000000000000001000000:1F90')).to eq(['::1', '8080'])
      expect(described_class.parse_proc_addr('0000000000000000FFFF00000100007F:0035')).to eq(['127.0.0.1', '53'])
    end

    it 'rejects malformed addresses' do
      ['zz:1', '', '0100007F', '0100007F:', '0100007F:zz', '0100007F0:1F'].each do |input|
        expect(described_class.parse_proc_addr(input)).to be_nil, input.inspect
      end
    end
  end

  describe 'parse_proc_net_tcp' do
    it 'parses /proc/net/tcp rows and skips the header and garbage lines' do
      body = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n" \
             "   0: 0100007F:0BB8 0A0A0A0A:1538 01 00000000:00000000 00:00000000 00000000 1000        0 12345 1\n" \
             "   1: 0100007F:0BB8 0A0A0A0A:1538 08 00000000:00000000 00:00000000 00000000 1000        0 12346 1\n" \
             "   2: 0100007F:C350 0A0A0A0A:1538 06 00000000:00000000 00:00000000 00000000 1000        0 12347 1\n" \
             "   3: 00000000:0BB8 00000000:0000 0A 00000000:00000000 00:00000000 00000000 1000        0 12348 1\n" \
             "garbage line\n"
      conns = described_class.parse_proc_net_tcp(body)

      expect(conns).to eq([
        described_class::Connection.new('127.0.0.1:3000', '10.10.10.10:5432', 'ESTABLISHED'),
        described_class::Connection.new('127.0.0.1:3000', '10.10.10.10:5432', 'CLOSE_WAIT'),
        described_class::Connection.new('127.0.0.1:50000', '10.10.10.10:5432', 'TIME_WAIT'),
        described_class::Connection.new('0.0.0.0:3000', '0.0.0.0:0', 'LISTEN')
      ])
    end

    it 'brackets IPv6 addresses' do
      body = "header\n4: 00000000000000000000000001000000:1F90 0000000000000000FFFF00000100007F:0035 01 0\n"
      expect(described_class.parse_proc_net_tcp(body).first.local).to eq('[::1]:8080')
    end
  end

  describe 'parse_netstat' do
    NETSTAT_OUTPUT = "Active Internet connections\nProto Recv-Q Send-Q  Local Address          Foreign Address        (state)\n" \
          "tcp4       0      0  127.0.0.1.5432         10.0.0.5.52341         ESTABLISHED\n" \
          "tcp6       0      0  ::1.5432              ::1.52341              CLOSE_WAIT\n" \
          "tcp4      0      0  *.3000                *.*                   LISTEN\n" \
          "udp4       0      0  *.*                   *.*\n"
    WINDOWS = "\nActive Connections\n\n  Proto  Local Address          Foreign Address        State\n" \
              "  TCP    127.0.0.1:5432         10.0.0.5:52341          ESTABLISHED\n" \
              "  TCP    [::1]:3000             [::1]:52341              established\n" \
              "  UDP    0.0.0.0:5353            *:*\n"

    it 'parses the macOS layout (tcp4/tcp6, recv-q, send-q) and ignores non-TCP rows' do
      expect(described_class.parse_netstat(NETSTAT_OUTPUT)).to eq([
        described_class::Connection.new('127.0.0.1:5432', '10.0.0.5:52341', 'ESTABLISHED'),
        described_class::Connection.new('::1:5432', '::1:52341', 'CLOSE_WAIT'),
        described_class::Connection.new('', '', 'LISTEN')
      ])
    end

    it 'parses the Windows layout (TCP, local, remote, state)' do
      conns = described_class.parse_netstat(WINDOWS)

      expect(conns.size).to eq(2)
      expect(conns[0].remote).to eq('10.0.0.5:52341')
      expect(conns[1].local).to eq('[::1]:3000')
      expect(conns[1].state).to eq('ESTABLISHED')
    end

    it 'normalizes netstat addresses' do
      expect(described_class.normalize_netstat_addr('127.0.0.1.5432')).to eq('127.0.0.1:5432')
      expect(described_class.normalize_netstat_addr('::1.5432')).to eq('::1:5432')
      expect(described_class.normalize_netstat_addr('[::1]:3000')).to eq('[::1]:3000')
      expect(described_class.normalize_netstat_addr('127.0.0.1:5432')).to eq('127.0.0.1:5432')
      expect(described_class.normalize_netstat_addr('*.*')).to eq('')
      expect(described_class.normalize_netstat_addr('*.3000')).to eq('')
      expect(described_class.normalize_netstat_addr('')).to eq('')
    end
  end

  describe 'summarize_tcp' do
    it 'counts states, ranks remote endpoints and warns about CLOSE_WAIT build-up' do
      conns = Array.new(60) { described_class::Connection.new('10.0.0.2:40000', '10.0.0.9:5432', 'CLOSE_WAIT') }
      conns += Array.new(3) { described_class::Connection.new('10.0.0.2:40001', '10.0.0.9:6379', 'ESTABLISHED') }
      conns << described_class::Connection.new('0.0.0.0:3000', '0.0.0.0:0', 'LISTEN')

      res = described_class.summarize_tcp(conns, 1)
      expect(res).to include(total: 64)
      expect(res[:by_state]).to eq('CLOSE_WAIT' => 60, 'ESTABLISHED' => 3, 'LISTEN' => 1)
      expect(res[:top_remote_endpoints]).to eq([{ remote_address: '10.0.0.9:5432', count: 60 }])
      expect(res[:warnings].join("\n")).to include('60 sockets in CLOSE_WAIT')

      # Listening sockets never appear as remote endpoints.
      expect(described_class.summarize_tcp(conns, 10)[:top_remote_endpoints].size).to eq(2)
    end

    it 'sorts endpoints by count desc then address asc and truncates to limit' do
      conns = [
        described_class::Connection.new('a', '10.0.0.3:1', 'ESTABLISHED'),
        described_class::Connection.new('b', '10.0.0.1:1', 'ESTABLISHED'),
        described_class::Connection.new('c', '10.0.0.1:1', 'ESTABLISHED'),
        described_class::Connection.new('d', '10.0.0.2:1', 'ESTABLISHED'),
        described_class::Connection.new('e', '10.0.0.3:1', 'ESTABLISHED'),
        described_class::Connection.new('f', '10.0.0.2:1', 'ESTABLISHED')
      ]
      top = described_class.summarize_tcp(conns, 2)[:top_remote_endpoints]
      expect(top).to eq([
        { remote_address: '10.0.0.1:1', count: 2 },
        { remote_address: '10.0.0.2:1', count: 2 }
      ])
    end

    it 'warns about TIME_WAIT churn and about a single very busy remote' do
      churn = Array.new(1000) { described_class::Connection.new('a', '10.0.0.3:1', 'TIME_WAIT') }
      expect(described_class.summarize_tcp(churn, 10)[:warnings]).to eq([
        '1000 sockets in TIME_WAIT: high churn of short-lived connections may exhaust ephemeral ports',
        '1000 connections to 10.0.0.3:1'
      ])

      busy = Array.new(200) { described_class::Connection.new('a', '10.0.0.4:1', 'ESTABLISHED') }
      expect(described_class.summarize_tcp(busy, 10)[:warnings]).to eq(['200 connections to 10.0.0.4:1'])
    end

    it 'returns an empty summary for no sockets' do
      expect(described_class.summarize_tcp([], 10)).to eq(total: 0, by_state: {}, top_remote_endpoints: [], warnings: [])
    end
  end

  describe 'get_tcp_connection_states' do
    NETSTAT_MAC = "tcp4       0      0  127.0.0.1.5432         10.0.0.5.52341         ESTABLISHED\n" \
          "tcp6       0      0  ::1.5432              ::1.52341              CLOSE_WAIT\n" \
          "tcp4       0      0  127.0.0.1.5432         10.0.0.5.52341         ESTABLISHED\n" \
          "tcp4      0      0  *.3000                *.*                   LISTEN\n"
    PROCFS = "  sl  local_address rem_address   st\n" \
             "   0: 0100007F:0BB8 0A0A0A0A:1538 01 0\n" \
             "   1: 0100007F:0BB8 0A0A0A0A:1538 08 0\n" \
             "   2: 00000000:0BB8 00000000:0000 0A 0\n"

    it 'reads procfs on Linux (tcp + tcp6), listening sockets excluded from endpoints' do
      tcp = write_fixture('tcp', PROCFS)
      tcp6 = write_fixture('tcp6', "header\n5: 00000000000000000000000001000000:1F90 0000000000000000FFFF00000100007F:0035 01 0\n")
      res = described_class.tcp_states(os: 'linux', paths: [tcp, tcp6, File.join(root, 'missing')], limit: 10)

      expect(res).to include(platform: RUBY_PLATFORM, available: true, source: 'procfs', reason: nil, total: 4)
      expect(res[:by_state]).to eq('CLOSE_WAIT' => 1, 'ESTABLISHED' => 2, 'LISTEN' => 1)
      expect(res[:top_remote_endpoints]).to eq([
        { remote_address: '10.10.10.10:5432', count: 2 },
        { remote_address: '127.0.0.1:53', count: 1 }
      ])
      expect(res[:warnings]).to be_empty
    end

    it 'reports honestly when procfs has no TCP sockets' do
      res = described_class.tcp_states(os: 'linux', paths: [File.join(root, 'missing')])
      expect(res).to include(available: false, source: 'procfs', total: 0)
      expect(res[:reason]).to eq('no TCP sockets found in procfs')
      expect(res[:by_state]).to eq({})
    end

    it 'parses netstat output on macOS and truncates the endpoints to limit' do
      fixture = write_fixture('netstat.txt', NETSTAT_MAC)
      res = described_class.tcp_states(os: 'darwin', command: ['cat', fixture], limit: 1)

      expect(res).to include(available: true, source: 'netstat', total: 4)
      expect(res[:by_state]).to eq('CLOSE_WAIT' => 1, 'ESTABLISHED' => 2, 'LISTEN' => 1)
      expect(res[:top_remote_endpoints]).to eq([{ remote_address: '10.0.0.5:52341', count: 2 }])
    end

    it 'reports netstat failures instead of "0 connections"' do
      empty = write_fixture('empty.txt', "Active Internet connections\nProto ...\n")
      res = described_class.tcp_states(os: 'darwin', command: ['cat', empty])
      expect(res).to include(available: false, source: 'netstat', total: 0)
      expect(res[:reason]).to eq('netstat returned no TCP sockets (the TCP table may be hidden by a sandbox or OS policy)')

      res = described_class.tcp_states(os: 'windows', command: ['false'])
      expect(res[:available]).to be(false)
      expect(res[:reason]).to start_with('netstat failed: exit status 1')

      res = described_class.tcp_states(os: 'darwin', command: [File.join(root, 'no-such-netstat')])
      expect(res[:reason]).to start_with('netstat failed:')

      res = described_class.tcp_states(os: 'windows', command: ['sh', '-c', 'echo boom >&2; exit 3'])
      expect(res[:reason]).to eq('netstat failed: exit status 3: boom')
    end

    it 'kills netstat after the timeout budget (default 2 s)' do
      res = described_class.tcp_states(os: 'darwin', command: ['sleep', '30'], timeout: 0.2)
      expect(res[:reason]).to eq('netstat failed: timed out after 0.2 s')
      expect(res).to include(available: false, source: 'netstat')

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      res = described_class.tcp_states(os: 'darwin', command: ['sleep', '30'])
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      expect(res[:reason]).to eq('netstat failed: timed out after 2 s')
      expect(elapsed).to be_between(2.0, 4.0)
    end

    it 'explains when the OS has no TCP source' do
      res = described_class.tcp_states(os: nil, command: nil)
      expect(res).to include(available: false, source: '', total: 0)
      expect(res[:reason]).to eq('TCP connection states are only available on Linux, macOS and Windows')
    end

    it 'runs on this platform through the registry with a limit' do
      res = tool('get_tcp_connection_states', 'limit' => 3)

      expect(res['platform']).to eq(RUBY_PLATFORM)
      expect(res).to have_key('available')
      if res['available']
        expect(res['reason']).to be_nil
        expect(res['by_state']).to be_a(Hash)
        expect(res['top_remote_endpoints'].size).to be <= 3
        expect(res['total']).to eq(res['by_state'].values.sum)
      else
        expect(res['reason']).to be_a(String), 'unavailable without a reason'
        expect(res['by_state']).to eq({})
        expect(res['top_remote_endpoints']).to eq([])
      end
    end

    it 'accepts the limit as a number or numeric string and falls back to the default' do
      allow(described_class).to receive(:tcp_states).and_return({})

      DebugAgent::REGISTRY.execute('get_tcp_connection_states', 'limit' => 7.0)
      DebugAgent::REGISTRY.execute('get_tcp_connection_states', limit: '7')
      expect(described_class).to have_received(:tcp_states).with(limit: 7).twice

      DebugAgent::REGISTRY.execute('get_tcp_connection_states', 'limit' => 0)
      DebugAgent::REGISTRY.execute('get_tcp_connection_states', {})
      expect(described_class).to have_received(:tcp_states).with(limit: 10).twice
    end
  end

  describe 'registration' do
    NEW_TOOLS = %w[get_resource_limits get_tcp_connection_states get_active_requests get_slow_requests].freeze

    it 'registers the new tools as read-only with optional parameters' do
      NEW_TOOLS.each do |name|
        expect(DebugAgent::REGISTRY.get(name)).not_to be_nil, name
        expect(DebugAgent::REGISTRY.mutating?(name)).to be(false), name
        expect(DebugAgent::REGISTRY.names).to include(name)
      end
      expect(DebugAgent::REGISTRY.get('get_resource_limits').params).to eq({})
      expect(DebugAgent::REGISTRY.get('get_tcp_connection_states').params).to eq(
        limit: { type: 'integer', description: 'Max remote endpoints to return (default 10)', required: false }
      )
      expect(DebugAgent::REGISTRY.get('get_slow_requests').params.keys).to eq([:threshold_ms])
      expect(DebugAgent::REGISTRY.get('get_active_requests').params.keys).to eq(%i[limit min_duration_ms])
      schema = DebugAgent::REGISTRY.get('get_active_requests').to_schema
      expect(schema['function']['parameters']['required']).to eq([])
    end

    it 'groups the new tools under sensible prompt categories' do
      builder = DebugAgent::SystemPromptBuilder.new
      expect(builder.send(:extract_category, 'get_resource_limits')).to eq('System Info')
      expect(builder.send(:extract_category, 'get_tcp_connection_states')).to eq('Network')
      expect(builder.send(:extract_category, 'get_active_requests')).to eq('HTTP Requests')
      expect(builder.send(:extract_category, 'get_slow_requests')).to eq('HTTP Requests')
    end
  end
end
