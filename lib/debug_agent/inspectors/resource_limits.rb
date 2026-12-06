require 'ipaddr'
require 'open3'

# Resource limits inspector: answers "is this process starved?" without shell
# access. Reads the cgroup (v2 and v1) CPU / memory / pids limits and counters,
# pressure stall information, the open-files rlimit, and the host's TCP socket
# states. Everything here is read-only.
module DebugAgent
  module ResourceLimits
    # Filesystem and command locations. Overridable in tests (stub_const).
    CGROUP_ROOT = '/sys/fs/cgroup'
    PROC_SELF_CGROUP = '/proc/self/cgroup'
    PROC_NET_TCP_PATHS = ['/proc/net/tcp', '/proc/net/tcp6'].freeze
    NETSTAT_TIMEOUT_SECONDS = 2
    # cgroup v1 reports "no limit" as a huge sentinel.
    UNLIMITED_BYTES = 1 << 60

    # One TCP socket row, as parsed from procfs or netstat output.
    Connection = Struct.new(:local, :remote, :state)

    TCP_STATE_NAMES = {
      '01' => 'ESTABLISHED', '02' => 'SYN_SENT', '03' => 'SYN_RECV', '04' => 'FIN_WAIT1',
      '05' => 'FIN_WAIT2', '06' => 'TIME_WAIT', '07' => 'CLOSE', '08' => 'CLOSE_WAIT',
      '09' => 'LAST_ACK', '0A' => 'LISTEN', '0B' => 'CLOSING'
    }.freeze

    NO_CGROUP_REASON = 'no cgroup found: container limits are only visible inside Linux cgroups (v1 or v2)'

    # Normalizes RUBY_PLATFORM ("x86_64-linux-gnu", "arm64-darwin27",
    # "x64-mingw-ntdll") to the OS name used for branching, or nil when unknown.
    def self.os_for(platform)
      name = platform.to_s.downcase
      return 'linux' if name.include?('linux')
      return 'darwin' if name.include?('darwin')
      return 'windows' if name.match?(/mswin|mingw|windows/)

      nil
    end

    # The fixed netstat invocation per OS. Nothing from a tool parameter ever
    # reaches this command line.
    def self.netstat_command_for(os)
      case os
      when 'darwin' then ['/usr/sbin/netstat', '-an', '-p', 'tcp'].freeze
      when 'windows' then ['netstat', '-an', '-p', 'TCP'].freeze
      end
    end

    NETSTAT_COMMAND = netstat_command_for(os_for(RUBY_PLATFORM))

    class << self
      # ---------- get_resource_limits ----------

      # CPU / memory / pids limits of this process's cgroup plus the open-files
      # rlimit. Never raises: a missing file leaves its field nil.
      def resource_limits(root: CGROUP_ROOT, self_cgroup: PROC_SELF_CGROUP, platform: RUBY_PLATFORM)
        paths = detect_cgroup(root: root, self_cgroup: self_cgroup)
        warnings = []
        cpu = {
          quota_cores: nil, quota_us: nil, period_us: nil, shares: nil,
          nr_periods: nil, nr_throttled: nil, throttled_ms: nil, throttle_ratio: nil
        }
        mem = { limit_bytes: nil, usage_bytes: nil, max_usage_bytes: nil, usage_percent: nil, oom_kills: nil }
        pids = { current: nil, limit: nil }
        pressure = { cpu_some_avg10: nil, memory_some_avg10: nil, io_some_avg10: nil }
        rlimits = open_file_rlimits

        result = {
          platform: platform,
          available: !paths[:version].empty?,
          cgroup_version: nil,
          cgroup_path: nil,
          cpu: cpu,
          memory: mem,
          pids: pids,
          pressure: pressure,
          rlimits: rlimits,
          warnings: warnings
        }
        if paths[:version].empty?
          result[:reason] = NO_CGROUP_REASON
          return result
        end
        result[:cgroup_version] = paths[:version]
        result[:cgroup_path] = paths[:cpu_dir]
        v2 = paths[:version] == 'v2'

        # ---- CPU ----
        unless paths[:cpu_dir].empty?
          dir = paths[:cpu_dir]
          if v2
            s = read_trim(File.join(dir, 'cpu.max'))
            fields = s ? s.split : []
            if fields.size == 2
              cpu[:quota_us] = parse_int(fields[0]) if fields[0] != 'max'
              period = parse_int(fields[1])
              cpu[:period_us] = period if period && period.positive?
            end
            kv = read_kv_file(File.join(dir, 'cpu.stat'))
            if kv
              cpu[:nr_periods] = kv['nr_periods']
              cpu[:nr_throttled] = kv['nr_throttled']
              cpu[:throttled_ms] = round2(kv['throttled_usec'] / 1000.0) if kv.key?('throttled_usec')
            end
          else
            quota = read_int_file(File.join(dir, 'cpu.cfs_quota_us'))
            cpu[:quota_us] = quota if quota && quota.positive?
            period = read_int_file(File.join(dir, 'cpu.cfs_period_us'))
            cpu[:period_us] = period if period && period.positive?
            cpu[:shares] = read_int_file(File.join(dir, 'cpu.shares'))
            kv = read_kv_file(File.join(dir, 'cpu.stat'))
            if kv
              cpu[:nr_periods] = kv['nr_periods']
              cpu[:nr_throttled] = kv['nr_throttled']
              cpu[:throttled_ms] = round2(kv['throttled_time'] / 1_000_000.0) if kv.key?('throttled_time')
            end
          end
          if cpu[:quota_us] && cpu[:period_us] && cpu[:period_us].positive?
            cpu[:quota_cores] = round2(cpu[:quota_us].to_f / cpu[:period_us])
          end
          if cpu[:nr_periods]&.positive? && cpu[:nr_throttled]
            ratio = round2(cpu[:nr_throttled].to_f / cpu[:nr_periods])
            cpu[:throttle_ratio] = ratio
            if ratio >= 0.01
              warnings << format(
                'CPU throttled in %.0f%% of periods (%g ms stalled so far): the CPU quota is saturated, expect latency spikes',
                ratio * 100, cpu[:throttled_ms]
              )
            end
          end
        end

        # ---- Memory ----
        unless paths[:mem_dir].empty?
          dir = paths[:mem_dir]
          limit = nil
          if v2
            s = read_trim(File.join(dir, 'memory.max'))
            if s && s != 'max'
              value = parse_int(s)
              limit = value if value && value < UNLIMITED_BYTES
            end
            usage = read_int_file(File.join(dir, 'memory.current'))
            # memory.peak does not exist on older kernels: fall back to nil.
            peak = read_int_file(File.join(dir, 'memory.peak'))
            kv = read_kv_file(File.join(dir, 'memory.events'))
            mem[:oom_kills] = kv['oom_kill'] if kv
          else
            value = read_int_file(File.join(dir, 'memory.limit_in_bytes'))
            limit = value if value && value < UNLIMITED_BYTES
            usage = read_int_file(File.join(dir, 'memory.usage_in_bytes'))
            peak = read_int_file(File.join(dir, 'memory.max_usage_in_bytes'))
            kv = read_kv_file(File.join(dir, 'memory.oom_control'))
            mem[:oom_kills] = kv['oom_kill'] if kv
          end
          if limit
            mem[:limit_bytes] = limit
            if limit.positive? && usage
              pct = round2(usage.to_f / limit * 100)
              mem[:usage_percent] = pct
              if pct >= 90
                warnings << format('Memory at %.0f%% of the cgroup limit (%d of %d bytes)', pct, usage, limit)
              end
            end
          end
          mem[:usage_bytes] = usage
          mem[:max_usage_bytes] = peak
          warnings << "#{mem[:oom_kills]} OOM kill(s) recorded for this cgroup" if mem[:oom_kills]&.positive?
        end

        # ---- PIDs ----
        unless paths[:pids_dir].empty?
          current = read_int_file(File.join(paths[:pids_dir], 'pids.current'))
          max = read_int_file(File.join(paths[:pids_dir], 'pids.max')) # "max" = unlimited -> nil
          pids[:current] = current if current
          pids[:limit] = max if max
          if current && max && max.positive? && current.to_f / max >= 0.9
            warnings << "#{current} of #{max} allowed processes/threads in use"
          end
        end

        # ---- Pressure stall information (v2 only) ----
        if v2
          unless paths[:cpu_dir].empty?
            pressure[:cpu_some_avg10] = read_psi_avg10(File.join(paths[:cpu_dir], 'cpu.pressure'))
          end
          unless paths[:mem_dir].empty?
            pressure[:memory_some_avg10] = read_psi_avg10(File.join(paths[:mem_dir], 'memory.pressure'))
            pressure[:io_some_avg10] = read_psi_avg10(File.join(paths[:mem_dir], 'io.pressure'))
          end
        end
        result
      end

      # Locates this process's cgroup directories from /proc/self/cgroup.
      # Returns { version: ("v2" | "v1" | ""), cpu_dir:, mem_dir:, pids_dir: }
      # where an empty directory means "not available".
      def detect_cgroup(root: CGROUP_ROOT, self_cgroup: PROC_SELF_CGROUP)
        empty = { version: '', cpu_dir: '', mem_dir: '', pids_dir: '' }
        data = read_file(self_cgroup)
        if data.nil?
          # Without procfs only a v2 root with controllers is usable.
          if File.readable?(File.join(root, 'cgroup.controllers'))
            return { version: 'v2', cpu_dir: root, mem_dir: root, pids_dir: root }
          end
          return empty
        end

        paths = empty.dup
        cpu_mount = ''
        cpu_rel = ''
        mem_rel = ''
        pids_rel = ''
        data.each_line do |line|
          parts = line.chomp.split(':', 3)
          next if parts.size != 3

          if parts[0] == '0' # unified hierarchy
            dir = cgroup_dir(parts[2], root: root)
            return { version: 'v2', cpu_dir: dir, mem_dir: dir, pids_dir: dir } unless dir.empty?
            next
          end
          parts[1].split(',').each do |controller|
            case controller
            when 'cpu', 'cpuacct'
              if cpu_mount.empty?
                cpu_mount = parts[1]
                cpu_rel = parts[2]
              end
            when 'memory' then mem_rel = parts[2]
            when 'pids' then pids_rel = parts[2]
            end
          end
        end
        paths[:cpu_dir] = cgroup_v1_dir(cpu_mount.split(','), cpu_rel, root: root) unless cpu_mount.empty?
        paths[:mem_dir] = cgroup_v1_dir(['memory'], mem_rel, root: root)
        paths[:pids_dir] = cgroup_v1_dir(['pids'], pids_rel, root: root)
        paths[:version] = 'v1' if !paths[:cpu_dir].empty? || !paths[:mem_dir].empty?
        paths
      end

      # Maps a unified-hierarchy path to a directory under root.
      def cgroup_dir(rel, root: CGROUP_ROOT)
        return '' if rel.empty?

        dir = File.join(root, rel)
        File.directory?(dir) ? dir : ''
      end

      # Finds the v1 mount directory for a controller, trying the combined
      # mount name first (e.g. "cpu,cpuacct") and then the first controller alone.
      def cgroup_v1_dir(controllers, rel, root: CGROUP_ROOT)
        return '' if controllers.empty? || rel.empty?

        [controllers.join(','), controllers[0]].each do |name|
          dir = File.join(root, name, rel)
          return dir if File.directory?(dir)
        end
        ''
      end

      # Open-files rlimit of this process: { open_files_soft:, open_files_hard: },
      # both nil where the platform has no API.
      def open_file_rlimits
        soft, hard = Process.getrlimit(:NOFILE)
        { open_files_soft: soft, open_files_hard: hard }
      rescue StandardError
        { open_files_soft: nil, open_files_hard: nil }
      end

      # ---------- get_tcp_connection_states ----------

      # TCP sockets of the host by state and busiest remote endpoints.
      def tcp_states(limit: 10, platform: RUBY_PLATFORM, os: os_for(platform),
                     paths: PROC_NET_TCP_PATHS, command: NETSTAT_COMMAND, timeout: NETSTAT_TIMEOUT_SECONDS)
        conns, source, reason = read_tcp_connections(os: os, paths: paths, command: command, timeout: timeout)
        result = {
          platform: platform,
          available: reason.empty?,
          source: source,
          reason: reason.empty? ? nil : reason,
          total: 0,
          by_state: {},
          top_remote_endpoints: [],
          warnings: []
        }
        result.merge!(summarize_tcp(conns, limit)) if reason.empty?
        result
      end

      # Lists the host's TCP sockets: procfs on Linux, netstat on macOS and
      # Windows. Returns [connections, source, reason]; reason is non-empty
      # when no source could be read.
      def read_tcp_connections(os: os_for(RUBY_PLATFORM), paths: PROC_NET_TCP_PATHS,
                               command: NETSTAT_COMMAND, timeout: NETSTAT_TIMEOUT_SECONDS)
        if os == 'linux'
          conns = []
          paths.each do |path|
            text = read_file(path)
            conns.concat(parse_proc_net_tcp(text)) if text
          end
          return [conns, 'procfs', ''] unless conns.empty?

          return [nil, 'procfs', 'no TCP sockets found in procfs']
        end
        if command.nil?
          return [nil, '', 'TCP connection states are only available on Linux, macOS and Windows']
        end

        out, error = run_netstat(command, timeout: timeout)
        return [nil, 'netstat', error] if error

        conns = parse_netstat(out)
        if conns.empty?
          # Honest "unknown" rather than a misleading "no connections": sandboxes
          # and some macOS setups hide the TCP table from netstat.
          return [nil, 'netstat', 'netstat returned no TCP sockets (the TCP table may be hidden by a sandbox or OS policy)']
        end
        [conns, 'netstat', '']
      end

      # Runs the fixed netstat command and returns [stdout, nil] on success or
      # [nil, error_message]. A watchdog kills the process after +timeout+
      # seconds: Open3.capture2's cleanup joins the child, so a plain
      # Timeout.timeout around it would still wait for netstat to exit.
      def run_netstat(command, timeout: NETSTAT_TIMEOUT_SECONDS)
        Open3.popen3(*command) do |stdin, stdout, stderr, wait_thr|
          stdin.close
          out = drain(stdout)
          err = drain(stderr)
          unless wait_thr.join(timeout)
            Process.kill('KILL', wait_thr.pid) rescue nil
            wait_thr.join
            next [nil, "netstat failed: timed out after #{timeout} s"]
          end
          status = wait_thr.value
          next [out.value, nil] if status.success?

          detail = status.exitstatus ? "exit status #{status.exitstatus}" : status.to_s
          stderr_text = err.value.to_s.strip
          detail += ": #{stderr_text.lines.first.strip}" unless stderr_text.empty?
          [nil, "netstat failed: #{detail}"]
        end
      rescue StandardError => e
        [nil, "netstat failed: #{e.message}"]
      end

      # Aggregates sockets by state and by remote endpoint (listening sockets
      # excluded) and derives leak / churn warnings.
      def summarize_tcp(conns, limit)
        by_state = Hash.new(0)
        remotes = Hash.new(0)
        conns.each do |conn|
          by_state[conn.state] += 1
          remotes[conn.remote] += 1 if conn.state != 'LISTEN' && !conn.remote.empty?
        end
        # Sorted by count desc then address asc, truncated to limit.
        keys = remotes.keys.sort_by { |k| [-remotes[k], k] }
        top = keys.first(limit).map { |k| { remote_address: k, count: remotes[k] } }

        warnings = []
        close_wait = by_state['CLOSE_WAIT']
        if close_wait >= 50
          warnings << "#{close_wait} sockets in CLOSE_WAIT: the application is not closing connections (possible leak)"
        end
        time_wait = by_state['TIME_WAIT']
        if time_wait >= 1000
          warnings << "#{time_wait} sockets in TIME_WAIT: high churn of short-lived connections may exhaust ephemeral ports"
        end
        busy = top.find { |t| t[:count] >= 200 }
        warnings << "#{busy[:count]} connections to #{busy[:remote_address]}" if busy
        {
          total: conns.size,
          by_state: by_state.sort.to_h,
          top_remote_endpoints: top,
          warnings: warnings
        }
      end

      # Parses /proc/net/tcp (and tcp6) text: hex little-endian addresses and
      # two-digit hex state codes. The header line is skipped.
      def parse_proc_net_tcp(text)
        text.lines.drop(1).filter_map do |line|
          fields = line.split
          next if fields.size < 4

          local = parse_proc_addr(fields[1])
          remote = parse_proc_addr(fields[2])
          next unless local && remote

          Connection.new(join_host_port(*local), join_host_port(*remote), TCP_STATE_NAMES[fields[3].upcase].to_s)
        end
      end

      # Decodes "0100007F:0BB8" (IPv4) or 32 hex chars (IPv6) into [ip, port],
      # or nil when malformed. procfs stores each 32-bit word in little-endian
      # order ("0100007F:0BB8" = 127.0.0.1:3000).
      def parse_proc_addr(str)
        sep = str.rindex(':')
        return nil if sep.nil?

        hex = str[0...sep]
        return nil unless hex.bytesize == 8 || hex.bytesize == 32
        return nil unless hex.match?(/\A[0-9A-Fa-f]+\z/)

        port_hex = str[(sep + 1)..]
        return nil unless port_hex.to_s.match?(/\A[0-9A-Fa-f]+\z/)

        raw = [hex].pack('H*').bytes.each_slice(4).flat_map(&:reverse)
        ip = IPAddr.new_ntoh(raw.pack('C*'))
        ip = ip.native if ip.ipv4_mapped? # "::ffff:127.0.0.1" prints as "127.0.0.1"
        [ip.to_s, port_hex.to_i(16).to_s]
      end

      # Parses `netstat -an -p tcp` output:
      #
      #   macOS:   "tcp4  0  0  127.0.0.1.5432  127.0.0.1.52341  ESTABLISHED"
      #   Windows: "TCP  127.0.0.1:5432  127.0.0.1:52341  ESTABLISHED"
      def parse_netstat(text)
        text.lines.filter_map do |line|
          fields = line.split
          next if fields.size < 4

          proto = fields[0]
          is_tcp = proto.casecmp?('tcp') ||
                   (fields.size >= 6 && proto.gsub(/[46]+\z/, '').casecmp?('tcp'))
          next unless is_tcp

          if fields.size >= 6 # macOS layout: proto, recv-q, send-q, local, remote, state
            local, remote, state = fields[3], fields[4], fields[5]
          else # Windows layout: proto, local, remote, state
            local, remote, state = fields[1], fields[2], fields[3]
          end
          Connection.new(normalize_netstat_addr(local), normalize_netstat_addr(remote), state.upcase)
        end
      end

      # Turns "127.0.0.1.5432" / "::1.5432" into "ip:port" and wildcard
      # endpoints ("*.*", "*.3000") into "".
      def normalize_netstat_addr(str)
        return '' if str.empty? || str.start_with?('*')

        colon = str.rindex(':')
        if colon && colon.positive?
          host = str[0...colon]
          return str if host.end_with?(']') # Windows "[::1]:port"
          return str if !host.include?(':') && str[(colon + 1)..].to_s.match?(/\A\d+\z/) # Windows "127.0.0.1:port"
        end
        dot = str.rindex('.')
        return "#{str[0...dot]}:#{str[(dot + 1)..]}" if dot && dot.positive?

        str
      end

      # ---------- cgroup file helpers ----------

      def read_file(path)
        File.read(path)
      rescue SystemCallError, IOError
        nil
      end

      # Trimmed file content, or nil when unreadable.
      def read_trim(path)
        read_file(path)&.strip
      end

      def parse_int(str)
        Integer(str.to_s.strip, 10)
      rescue ArgumentError, TypeError
        nil
      end

      # Integer in a cgroup file; "max" and parse failures are reported as nil
      # so callers can render them as unlimited / missing.
      def read_int_file(path)
        content = read_trim(path)
        content && parse_int(content)
      end

      # Parses flat cgroup files such as cpu.stat ("nr_periods 100") into a
      # Hash of integers; lines that do not parse are skipped.
      def read_kv_file(path)
        content = read_trim(path)
        return nil unless content

        content.split("\n").each_with_object({}) do |line, out|
          fields = line.split
          next if fields.size != 2

          number = parse_int(fields[1])
          out[fields[0]] = number if number
        end
      end

      # avg10 of the "some" line of a pressure file
      # ("some avg10=1.25 avg60=... total=..."), or nil when the file is absent.
      def read_psi_avg10(path)
        content = read_trim(path)
        return nil unless content

        content.split("\n").each do |line|
          next unless line.start_with?('some ')

          line.split.drop(1).each do |token|
            next unless token.start_with?('avg10=')

            value = begin
              Float(token.delete_prefix('avg10='))
            rescue ArgumentError
              nil
            end
            return value if value
          end
        end
        nil
      end

      def round2(value)
        (value * 100 + 0.5).to_i / 100.0
      end

      def join_host_port(ip, port)
        ip.include?(':') ? "[#{ip}]:#{port}" : "#{ip}:#{port}"
      end

      # Reads a numeric tool argument that may arrive under a String or a
      # Symbol key (the engine passes JSON string keys) and as a number or a
      # numeric string. Returns nil when absent or not numeric.
      def number_arg(args, key)
        value = args[key] || args[key.to_s]
        case value
        when Numeric then value
        when String then value.strip.match?(/\A-?\d+(\.\d+)?\z/) ? value.to_f : nil
        end
      end

      private

      # Reads +io+ to EOF in the background so a chatty child cannot block on a
      # full pipe; exceptions are never reported (the pipe is closed on timeout).
      def drain(io)
        Thread.new { io.read }.tap { |thread| thread.report_on_exception = false }
      end
    end
  end

  register_tool('get_resource_limits',
                "CPU/memory/pids limits of this process's cgroup (container quota), CPU throttling, " \
                'OOM kills, pressure stall info and the open-files rlimit, with headroom warnings') do
    ResourceLimits.resource_limits
  end

  register_tool('get_tcp_connection_states',
                'TCP sockets of the host by state (ESTABLISHED, CLOSE_WAIT, TIME_WAIT, ...) and the busiest ' \
                'remote endpoints; CLOSE_WAIT growth signals a connection leak',
                limit: { type: 'integer', description: 'Max remote endpoints to return (default 10)', required: false }) do |**args|
    limit = (ResourceLimits.number_arg(args, :limit) || 10).to_i
    limit = 10 if limit <= 0
    ResourceLimits.tcp_states(limit: limit)
  end
end
