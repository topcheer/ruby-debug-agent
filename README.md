# Ruby Debug Agent

[![Gem Version](https://img.shields.io/badge/gem-debug--agent-red)](https://github.com/topcheer/ruby-debug-agent)
![Tools](https://img.shields.io/badge/tools-105-blue)
![Inspectors](https://img.shields.io/badge/inspectors-40-green)
![Ruby](https://img.shields.io/badge/Ruby-2.7%2B-CC342D)
![Gem](https://img.shields.io/badge/gem-debug--agent-red)

An AI-powered runtime debugging agent that embeds directly into your Ruby application. Add one gem, configure an LLM key, and chat with your live app at `/agent` to inspect GC, ObjectSpace, threads, routes, Redis, Rails models/routes, Sidekiq queues, Puma stats, fibers/signals, process info, HTTP requests, resource limits, and more — **105 diagnostic tools across 40 inspectors**.

## Version Support

| Ruby Version | Status |
|--------------|--------|
| 2.6          | Not supported |
| 2.7          | Minimum supported |
| 3.0          | Supported (Fiber.list available) |
| 3.1          | Supported |
| 3.2          | Supported |
| 3.3          | Supported |
| 3.4          | Tested |

> Requires Ruby 2.7+ for pattern matching guards. Framework inspectors (Rails, Sidekiq, Puma) are optional and auto-detected via `defined?`.

## Add it with an AI coding agent

Paste the prompt below into your coding agent (Claude Code, Codex, Cursor, ggcode, Copilot, ...).
It is self-contained: the agent detects your framework, mounts the debug agent, keeps secrets in the
environment, verifies the build and reports back.

```text
Integrate the Ruby debug agent (gem debug-agent) into this repository. Full docs: https://github.com/topcheer/ruby-debug-agent#quick-start

Steps:
1. Detect the framework: Rails, Sinatra, Hanami, Rack, or other.
2. Add the latest release from RubyGems to the Gemfile: gem 'debug-agent' (then bundle install).
3. Mount the agent at /agent with the Rack middleware DebugAgent::RackMiddleware: Rails config.middleware.use DebugAgent::RackMiddleware in config/application.rb; Sinatra either use DebugAgent::RackMiddleware or register DebugAgent::Middleware; any Rack app use DebugAgent::RackMiddleware.
4. Recommended: wrap request handling with finish = DebugAgent.begin_request(request.request_method, request.path, client_ip) and call finish(status) when the response finishes so in-flight and slow requests are visible.
5. Document the environment variables without values: LLM_API_KEY (required), LLM_BASE_URL and LLM_MODEL (optional), DEBUG_AGENT_METRICS_INTERVAL_SECONDS (optional, flight-recorder sampling cadence, 0 disables it), DEBUG_AGENT_API_KEY for reachable environments, DEBUG_AGENT_RUNTIME_TOGGLE and DEBUG_AGENT_ENABLED_FILE (optional, the runtime on/off switch - only if I ask for it).
Constraints:
- Configuration comes from environment variables only. Never hard-code keys and never commit secrets.
- Do not change application behaviour, existing routes or middleware order beyond mounting the agent.
- The agent has no authentication by default; that is only acceptable on localhost. Document DEBUG_AGENT_API_KEY (required on the UI and every /agent/api/* route) and DEBUG_AGENT_ENABLED=false for any reachable environment and do not weaken either.
- Leave DEBUG_AGENT_ALLOW_MUTATING_TOOLS off: troubleshooting stays read-only unless I opt in.
- Leave the runtime switch alone unless I ask for it: DEBUG_AGENT_RUNTIME_TOGGLE opts into the switch (DebugAgent.set_enabled(false) from the application, or a switch file at DEBUG_AGENT_ENABLED_FILE). The switch has no HTTP endpoint - do not add one.
Finish by running the project's build and tests, then report: the files you changed, the environment variables I must set (names only), and the chat UI URL.
```

## Quick Start

### 1. Install

```ruby
# Gemfile
gem 'debug-agent'
```

Or install directly:

```bash
gem install debug-agent
```

The gem has no web-framework dependency: Sinatra (`sinatra`), Rack (`rackup`, `puma`)
or Rails must already be in your Gemfile.

### 2. Integrate (Sinatra)

```ruby
require 'sinatra/base'
require 'debug_agent'

class MyApp < Sinatra::Base
  # One line to integrate
  register DebugAgent::Middleware

  get '/hello' do
    'hello'
  end
end

# Sinatra::Base does not start by itself
MyApp.run! if __FILE__ == $PROGRAM_NAME
```

Save as `app.rb` and run `ruby app.rb` (Sinatra listens on `localhost:4567` by default).

Or with Rails / any Rack app:

```ruby
# config/application.rb (Rails)
config.middleware.use DebugAgent::RackMiddleware
```

With `gem 'debug-agent'` in the Gemfile Rails loads the gem automatically; start with
`bin/rails server` and open `http://localhost:3000/agent`.

`DebugAgent::RackMiddleware` is plain Rack middleware: `use DebugAgent::RackMiddleware` in a
Rackup file or `config.middleware.use` in Rails mounts the UI and API at `/agent`:

```ruby
# config.ru
require 'debug_agent'
use DebugAgent::RackMiddleware
run lambda { |_env| [200, { 'content-type' => 'text/plain' }, ['hello']] } # your app
```

`rackup -p 9292 config.ru` then serves the UI at `http://localhost:9292/agent`.

### 3. Configure LLM

```bash
export LLM_API_KEY=your-key
export LLM_BASE_URL=https://open.bigmodel.cn/api/coding/paas/v4  # default
export LLM_MODEL=glm-5.2                                          # default
```

Supports any OpenAI-compatible endpoint.

### 4. Run and open

```
http://localhost:4567/agent     # Sinatra default port (Rails: 3000, rackup: 9292)
```

## Features

- **Streaming AI responses** with real-time tool call badges (pending / success / error; collapses after two rows into `+N`), a 15-second SSE heartbeat, and server-side cancellation when the client disconnects (unexecuted tool calls are recorded as cancelled so history stays paired)
- **Context compression** — automatically summarizes old conversation when token limit is approached
- **Dark-themed chat UI** with full markdown rendering (tables, code blocks with built-in JSON/SQL/shell/log syntax highlighting, lists), stop-generating control (Stop button and `Esc`, keeping partial replies), and a mobile layout (on-screen keyboard scroll, safe areas, 44×44 targets, horizontal-scrolling code blocks)
- **Max tool rounds** (25) with forced final summary when limit is reached
- **105 diagnostic tools** across **40 inspectors** (101 read-only by default; mutating tools need `DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true`)
- Zero external dependencies (no Datadog, no Grafana, no APM)

## Inspectors & Tools (105)

### GC Inspector
| Tool | Description |
|------|-------------|
| `get_gc_stats` | GC statistics: collections by generation, total pause time (ms, Ruby 3.1+), heap size in bytes, slot size, plus the raw `GC.stat` figures (count, heap pages, slots, allocated and freed objects) |
| `get_gc_profiler` | GC::Profiler data if available |
| `force_gc` | Trigger full GC (GC.start full_mark: true) *(mutating: hidden unless `DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true`)* |
| `get_gc_profiler_detail` | Get GC::Profiler raw data with computed stats: total time, count, min/avg/max GC time, total mark and sweep time, per-GC entries |

### ObjectSpace Inspector
| Tool | Description |
|------|-------------|
| `get_object_space_stats` | ObjectSpace.count_objects summary by type |
| `get_memory_size` | Total memory size of all objects (memsize_of_all) |
| `get_object_count_by_class` | Top N classes by instance count |

### Thread Inspector
| Tool | Description |
|------|-------------|
| `get_thread_list` | List all threads with status and backtrace summary |
| `get_thread_count` | Thread count |
| `get_main_thread_info` | Main thread priority, status |

### Route Inspector
| Tool | Description |
|------|-------------|
| `get_routes` | Discover Sinatra/Rails routes |
| `get_middleware_stack` | List Rack middleware |

### Process Inspector
| Tool | Description |
|------|-------------|
| `get_process_info` | PID, ppid, platform, Ruby version, uptime |
| `get_cpu_time` | Process.times() user/sys CPU time |

### Runtime Inspector
| Tool | Description |
|------|-------------|
| `get_memory_summary` | Get process memory usage: RSS, object counts |
| `get_object_allocations` | Object allocation over a window (`window_seconds` 1-30, default 5): objects allocated during it, live count per class and its change, and with `trace_sites` the sites (`function`, `file`, `line`, `bytes`, `count`; bytes are an estimate, allocations x 40-byte slot). Ruby's tool for the shared `get_alloc_profile` contract. The agent's own and the VM's internal allocations are left out; tracing slows allocation down for the window only. **Side effect:** with `trace_sites` the call switches object allocation tracing on for the window and off at its end; tracing the host switched on itself (a memory_profiler-style gem) is left on and `tracer_source` says `host` instead of `tool`, in which case the sites cover every allocation since the host switched it on, not only this window |
| `get_runtime_info` | Get Ruby runtime info: version, platform, PID |
| `get_thread_summary` | Get thread count and list |
| `trigger_gc` | Trigger GC and show before/after comparison *(mutating: hidden unless `DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true`)* |

### HTTP Tracker Inspector
| Tool | Description |
|------|-------------|
| `get_recent_requests` | Recent HTTP requests ring buffer |
| `get_active_requests` | HTTP requests in flight right now, oldest first, with age; only requests wrapped with `DebugAgent.begin_request` are tracked. Long-lived entries point at stuck handlers or slow downstream calls |
| `get_slow_requests` | Slowest requests by duration (optional `threshold_ms`, max 20) |
| `get_error_requests` | Error requests (4xx/5xx) |
| `get_request_stats` | P50/P95/P99 latency, error rate |

The tracker only sees requests your app reports. Wrap handlers with `DebugAgent.begin_request` (tracks the
request while it runs, then records it with its real duration) or call
`DebugAgent::HttpRequestTracker.record(method, path, status, duration_ms, client)` yourself:

```ruby
finish = DebugAgent.begin_request(request.request_method, request.path, client_ip)
# ... handle the request ...
finish.call(status) # status = the response code you are about to write; a second call is a no-op
```

Every recorded request also advances cumulative counters (requests, total duration, 4xx, 5xx) and
every in-flight request is counted; the flight recorder below turns them into `request_rate`,
`request_latency_ms`, `response_4xx_rate`, `response_5xx_rate` and `active_requests`.

### System Inspector
| Tool | Description |
|------|-------------|
| `get_system_info` | Hostname, CPU cores, disk |
| `get_disk_usage` | Disk usage for the working directory |
| `get_environment_variables` | Environment variables (masked secrets) |

### Resource Limits Inspector
Answers "is this process starved?" - the first thing to check for latency in Kubernetes.

| Tool | Description |
|------|-------------|
| `get_resource_limits` | CPU/memory/pids limits of this process's cgroup (container quota), CPU throttling, OOM kills, pressure stall info and the open-files rlimit, with headroom warnings |
| `get_tcp_connection_states` | TCP sockets of the host by state (ESTABLISHED, CLOSE_WAIT, TIME_WAIT, ...) and the busiest remote endpoints; CLOSE_WAIT growth signals a connection leak |

`get_resource_limits` reads cgroup v2 and v1 files on Linux (`/proc/self/cgroup` locates them) and
reports `available: false` with a reason elsewhere; a missing file leaves its field `null`.
`get_tcp_connection_states` reads `/proc/net/tcp{,6}` on Linux and runs the fixed command
`netstat -an -p tcp` (2 s timeout) on macOS/Windows; if the TCP table is hidden it reports
`available: false` instead of "0 connections". Both are read-only.

### Redis Inspector
| Tool | Description |
|------|-------------|
| `get_redis_info` | Redis server info: memory, clients, persistence |
| `get_redis_db_size` | Execute Redis DBSIZE command (number of keys in current db) |
| `get_redis_latency` | Measure Redis PING latency over 10 samples (min/avg/max in ms) |
| `get_redis_pool_stats` | Get Redis connection pool stats: registered clients, pool size, available/in-use connections, host, port, db |

### Rails Inspector
| Tool | Description |
|------|-------------|
| `get_rails_models` | List ActiveRecord models with table names and associations |
| `get_rails_routes` | List Rails routes with helper names and HTTP verbs |
| `get_rails_schema` | Get ActiveRecord schema cache: table names and column definitions (uses ActiveRecord::Base.connection.tables) |

### Sidekiq Inspector
| Tool | Description |
|------|-------------|
| `get_sidekiq_queues` | Queue list with depth, latency, and size |
| `get_sidekiq_workers` | Active Sidekiq workers with job and host info |
| `get_sidekiq_retries` | Get Sidekiq retry set: count and sample jobs (requires sidekiq) |

### Puma Inspector
| Tool | Description |
|------|-------------|
| `get_puma_stats` | Puma cluster stats: workers, threads, running/backlog, boot time |

### Fibers/Signals Inspector
| Tool | Description |
|------|-------------|
| `get_signal_handlers` | List registered signal handlers (Signal.trap) |
| `get_encoding_info` | Get Ruby encoding info: Encoding.list, default external/internal/locale encodings |
| `get_fiber_info` | List alive fibers (Ruby 3.0+ via Fiber.list) with status and backtrace |

### Logging Inspector
| Tool | Description |
|------|-------------|
| `get_log_buffer` | Recent log entries from the built-in ring buffer (last 1000 entries, 2000 characters per message, newest first, 20 entries per call by default): level, source (`DebugAgent.register_logger` name or progname), message, exception; filters `level`, `source`, `contains`, `since_seconds`, `limit` |
| `get_logger_info` | Current log level and configuration for registered loggers |
| `set_log_level` | Dynamically set the log level for a registered logger *(mutating: hidden unless `DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true`)* |

### Cache Inspector
| Tool | Description |
|------|-------------|
| `get_cache_stats` | Stats for registered caches (hit rate, miss count, key count) |
| `get_cache_keys` | List keys from a registered cache with optional prefix filter |
| `clear_cache` | Clear all entries from a registered cache *(mutating: hidden unless `DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true`)* |

### Outbound HTTP Inspector
| Tool | Description |
|------|-------------|
| `get_http_client_config` | Effective defaults of the runtime's default outbound HTTP client (Net::HTTP: open/read/write timeouts, keep-alive, proxy, redirects, TLS) with warnings for missing timeouts; no network I/O |
| `get_http_connections` | HTTP client connection stats (Net::HTTP, connection pool) |
| `get_outbound_summary` | Aggregated outbound HTTP call stats (total, avg latency, error rate) |

### Network Inspector
| Tool | Description |
|------|-------------|
| `get_dns_info` | DNS resolver configuration (nameservers, search domains, ndots) and a timed lookup of a hostname; performs a DNS lookup only, no connection |

### Metrics Inspector
| Tool | Description |
|------|-------------|
| `get_registered_metrics` | List all registered Prometheus metrics |
| `get_metric_value` | Get current value of a specific metric by name |

### Metric History Inspector (flight recorder)

The agent samples its own process every `DEBUG_AGENT_METRICS_INTERVAL_SECONDS`
(default 10 s) and keeps the last 720 samples (2 hours at the default), so the
model can answer "is it growing", "when did it start" and "is it getting worse"
instead of only "how is it right now". Sampling only observes: one Ruby thread
that never keeps the process alive, a fixed-size buffer, and a sample whose
collector raises is dropped. It never spawns a process (`ps`, ...) on a timer;
whatever is not cheaply readable is `null`.

| Tool | Description |
|------|-------------|
| `get_metric_trends` | Trends of every sampled metric over a window (`last_minutes`, default 10): current, min, max, average, change percent and `rising` / `falling` / `flat` (10% threshold), most changed first, plus `unavailable_metrics`. Start here |
| `get_metric_history` | Time series of one metric over a window (`metric`, `last_minutes`, `max_points` up to 300): points oldest first, averaged into buckets when there are more than `max_points`, with a summary and trend |

| Metric | Kind | Unit | Meaning on Ruby |
|--------|------|------|-----------------|
| `rss_bytes` | gauge | bytes | Current resident set size from `/proc/self/statm` (Linux); peak resident set size via getrusage `ru_maxrss` (Fiddle) on macOS; `null` elsewhere (never a `ps` on a timer) |
| `heap_used_bytes` | gauge | bytes | Estimated bytes in use by live Ruby object slots: `GC.stat[:heap_live_slots]` × slot size (40 bytes), read in microseconds without walking the heap (bytes allocated outside the slots are not included). The sampler never calls `ObjectSpace.memsize_of_all`, which visits every object while holding the GVL; `get_memory_size` reports that exact figure on demand |
| `cpu_percent` | per interval | percent of one core | `Process.times` (user+system) delta over the interval; 100 = one full core, can exceed 100 |
| `thread_count` | gauge | count | `Thread.list.size`: Ruby threads, the runtime's equivalent of OS threads |
| `open_fds` | gauge | count | `/proc/self/fd` on Linux, `/dev/fd` on macOS; `null` elsewhere |
| `active_requests` | gauge | count | Requests in flight (only those wrapped with `DebugAgent.begin_request`) |
| `request_rate`, `request_latency_ms` | per interval | 1/s, ms | Requests recorded by the tracker per second, and their average duration (`null` when none completed) |
| `response_4xx_rate`, `response_5xx_rate` | per interval | 1/s | 4xx / 5xx responses recorded by the tracker per second |
| `error_rate` | per interval | 1/s | Errors captured by `DebugAgent.record_error` per second (not 5xx responses) |
| `gc_pause_ms` | per interval | ms | Total GC time in the interval (`GC.stat[:time]`; MRI reports total GC time, not only stop-the-world pauses) |
| `gc_count` | gauge | count | GC cycles completed since the agent was mounted (`GC.count`, cumulative) |
| `heap_live_slots` | gauge | count | Ruby-specific: live slots on the Ruby heap (`GC.stat[:heap_live_slots]`) |
| `runnable_threads` | gauge | count | Ruby-specific: Ruby threads in runnable state (holding or waiting for the GVL) |

Gauges are measured at the sample time; `per interval` values describe the
interval that ended at the sample and are derived from cumulative counters
(requests, duration, 4xx/5xx, captured errors), so rates do not depend on the
ring buffers' capacity. The first sample has no interval value. **Trend rule:**
the mean of the first third of the window is compared with the mean of the last
third; `>= 10%` is `rising`, `<= -10%` is `falling`, otherwise `flat`; a metric
that leaves zero is `rising` with `change_percent: null` ("was zero at the start
of the window"); no value is `unknown`. Both tools add notes when they apply:
`only N sample(s) in the window` (fewer than three), `history covers only N s
since the agent was mounted` (the oldest retained sample is younger than 120 s:
start-up effects dominate), and for `get_metric_history` `no value in the
window: ...`. A metric the platform cannot provide is reported as `null` and
listed under `unavailable_metrics`. `DEBUG_AGENT_METRICS_INTERVAL_SECONDS=0`
turns the recorder off (both tools then answer with a `disabled` message); the
recorder starts when the agent is mounted (first sample immediately, the first
start wins) and lazily with the environment interval when a tool is called
without an engine.

### ActiveRecord Stats Inspector
| Tool | Description |
|------|-------------|
| `get_active_record_query_stats` | ActiveRecord query statistics (queries per model, N+1 detection) |

### Faraday Inspector
| Tool | Description |
|------|-------------|
| `get_faraday_connections` | List Faraday connection objects with host, port, and adapter info |

### Concurrent Inspector
| Tool | Description |
|------|-------------|
| `get_concurrent_state` | Ruby concurrency primitives state (Mutex, ConditionVariable, Queue) |

### Deadlock & Lock Contention Inspector
| Tool | Description |
|------|-------------|
| `get_lock_contention` | Mutex contention stats (wait time, hold time, acquisition count) |
| `detect_deadlock` | Deadlock detection from the real wait graph of registered mutexes (`DebugAgent.register_mutex`): thread -> lock -> holder cycles, hold-and-wait risk, every waiting thread with its lock, owner and wait time; a backtrace scan stays as a hint |
| `get_gvl_stats` | GVL stats: over a window (`duration_seconds` 1-30, default 5) a sampled estimate of the share of time runnable threads waited for the GVL (`gvl_wait_ratio`, every 10 ms, per thread too; it says it is sampled), plus thread counts, VM counters, GC figures and CPU clocks |
| `get_yjit_stats` | YJIT statistics: whether YJIT is enabled in this process and, when it is, every figure of `RubyVM::YJIT.runtime_stats` (code size, allocations, invalidations, ...); with YJIT off it says how to start with `--yjit` |

### Database Migration Inspector
| Tool | Description |
|------|-------------|
| `get_migration_status` | Current schema version, applied count, last migration applied |
| `get_pending_migrations` | Migrations not yet applied (version, description, dependencies) |
| `get_migration_history` | Applied migration history (version, applied_at, duration_ms) |

### Configuration Inspector
| Tool | Description |
|------|-------------|
| `get_config_snapshot` | All registered config values (sensitive values redacted as `[REDACTED]`) |
| `get_config_sources` | Config source hierarchy (env, file, defaults) with effective values |
| `get_env_vars` | Dump environment variables (ENV) with optional prefix filter. Sensitive values are automatically redacted as `[REDACTED]` |

### Feature Flags Inspector
| Tool | Description |
|------|-------------|
| `get_feature_flags` | List all registered feature flags with current state |
| `evaluate_flag` | Evaluate a feature flag for a given context/user. Returns enabled state and variant for the specified flag |

### Endpoint Testing Inspector
| Tool | Description |
|------|-------------|
| `test_endpoint` | Make an HTTP request to own app, return full response (status, headers, body) |
| `batch_test_endpoints` | Test multiple endpoints in one call with aggregated results |
| `get_endpoint_coverage` | Compare registered routes vs tested endpoints (coverage report) |

### Connection Pool Inspector
| Tool | Description |
|------|-------------|
| `get_pool_details` | Detailed DB pool stats (pool size, active, idle, waiting, max) |
| `detect_pool_leaks` | Heuristic leak detection (growing pool, high wait ratio, saturation) |
| `get_pool_wait_stats` | Connection acquire wait stats (avg, P95, max wait, timeout count) |

### CPU Profiler Inspector
| Tool | Description |
|------|-------------|
| `start_cpu_profile` | Start CPU profiling in the background for `duration_seconds` (1-120, default 10) and return at once; stackprof when it is loaded, else a thread sampler over every thread |
| `stop_cpu_profile` | Stop the running profile early (or read the last one): elapsed time, samples, top 20 functions, per-thread sample counts, GC time and CPU time over the profile |
| `get_top_functions` | Top functions from the last profile by self, total, samples or calls (default total) |

### Memory Leak Detector Inspector
| Tool | Description |
|------|-------------|
| `take_heap_snapshot` | Capture an ObjectSpace heap snapshot for leak analysis |
| `compare_heap_snapshots` | Compare two heap snapshots to identify object growth |
| `get_leak_candidates` | Identify objects likely to be memory leaks |

### Deployment/Build Info Inspector
| Tool | Description |
|------|-------------|
| `get_build_info` | Build version, commit hash, and gem metadata |
| `get_deployment_info` | Deployment environment, container, and orchestration metadata |
| `get_runtime_versions` | Get versions of key gems: rails, sinatra, sidekiq, redis, puma if loaded |

### Snapshot & Diff Inspector
| Tool | Description |
|------|-------------|
| `take_snapshot` | Capture a runtime state snapshot |
| `compare_snapshots` | Compare two snapshots to identify state changes |
| `list_snapshots` | List all saved snapshots with timestamps |

### Service Registry Inspector
| Tool | Description |
|------|-------------|
| `get_registered_services` | List all registered application services |
| `get_service_dependencies` | Map service-to-service dependency graph |

### Error Tracking Inspector
| Tool | Description |
|------|-------------|
| `get_error_patterns` | Group captured errors by exception class to identify recurring patterns |
| `get_error_stats` | Get error statistics: total errors, rate per minute, and top error types |
| `get_recent_errors` | Get recent unhandled exceptions captured by the agent (ring buffer, max 50). Each entry: timestamp, class, message, backtrace. Every captured error also advances the cumulative counter behind the flight recorder's `error_rate` |

### Health Inspector
| Tool | Description |
|------|-------------|
| `get_health_detail` | Deep dive into a specific health check component for detailed diagnostics |
| `get_health_status` | Run all registered health checks and report status per component: UP, DOWN, or DEGRADED |

### Scheduler Inspector
| Tool | Description |
|------|-------------|
| `get_job_history` | Get recent execution history for scheduled jobs: run times, duration, success/failure |
| `get_scheduled_jobs` | List scheduled jobs from Sidekiq::Cron, rufus-scheduler, whenever, or custom Thread-based timers. Shows schedule, last run, and status |

### Security Inspector
| Tool | Description |
|------|-------------|
| `get_active_sessions` | List active sessions from registered session stores (Rack::Session, ActiveRecord::Session). Shows hashed session ID prefix (`sha256:<8hex>`), user, creation, and expiry |
| `get_auth_config` | List registered auth configurations (Devise, Warden, OmniAuth, Rack auth). Shows strategy, whether a secret is present, and token expiry |
| `get_cors_config` | Show CORS settings (Rack::Cors config: allowed origins, methods, headers) |

### WebSocket Inspector
| Tool | Description |
|------|-------------|
| `get_ws_channels` | Get WebSocket channels with subscriber counts (ActionCable channels or custom pub/sub) |
| `get_ws_connections` | Get active WebSocket connections (faye-websocket, websocket-driver, ActionCable). Shows connection ID, remote address, connected since, and message counts |
| `get_ws_stats` | Get WebSocket statistics: total connections, total messages, messages per connection, uptime |

## Custom Tools

```ruby
require 'debug_agent'

DebugAgent.register_tool('check_redis', 'Check Redis connection') do
  { connected: true }
end

# Tools with side effects are hidden and refused until
# DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true (see Troubleshooting is read-only by default):
DebugAgent.mutating_tool('purge_tmp', 'Remove temporary files') do
  { purged: true }
end
# or equivalently: DebugAgent.register_tool('purge_tmp', 'Remove temporary files', mutating: true) { ... }
```

## Configuration

| Env Var | Default | Description |
|---------|---------|-------------|
| `LLM_BASE_URL` | `https://open.bigmodel.cn/api/coding/paas/v4` | LLM endpoint |
| `LLM_API_KEY` | (required) | API key |
| `LLM_MODEL` | `glm-5.2` | Model name |
| `LLM_MAX_TOOL_ROUNDS` | `25` | Max tool-calling rounds |
| `LLM_CONTEXT_WINDOW_TOKENS` | `100000` | Context window size |
| `DEBUG_AGENT_ENABLED` | `true` | Set `false` to disable the agent: every `/agent` route is passed through to the app as if not mounted |
| `DEBUG_AGENT_RUNTIME_TOGGLE` | `false` | Opt in to switching the agent on and off while it runs (`DebugAgent.set_enabled`, or a switch file); while switched off every `/agent` route is passed through to the app as if not mounted and the flight recorder pauses |
| `DEBUG_AGENT_ENABLED_FILE` | *(empty)* | With the toggle on: a file polled once a second whose content (`true`/`false`, `1`/`0`, `yes`/`no`, `on`/`off`, `enabled`/`disabled`) is the agent's on/off state |
| `DEBUG_AGENT_BASE_PATH` | `/agent` | Mount path |
| `DEBUG_AGENT_API_KEY` | *(empty = no auth)* | When set, the UI and all `/agent/api/*` require this key |
| `DEBUG_AGENT_CORS_ORIGIN` | `*` | `Access-Control-Allow-Origin`; with an API key set, `*` means same-origin only |
| `DEBUG_AGENT_MAX_SESSIONS` | `200` | In-memory session cap (least-recently-active evicted first) |
| `DEBUG_AGENT_SESSION_TTL_SECONDS` | `3600` | Drop a session's history after this much inactivity |
| `DEBUG_AGENT_MAX_HISTORY` | `100` | Stored messages per session (oldest whole rounds dropped) |
| `DEBUG_AGENT_MAX_BODY_BYTES` | `1048576` | Request body limit for POST endpoints (413 beyond) |
| `DEBUG_AGENT_RATE_LIMIT` | `60` | `POST /agent/api/chat` requests per client IP per minute (429 beyond) |
| `DEBUG_AGENT_TRUSTED_PROXIES` | *(empty)* | Comma-separated IP addresses or CIDRs of reverse proxies whose `X-Forwarded-For` header is trusted (loopback and private networks are trusted by default). When deployed behind a public reverse proxy, add its IP/CIDR here or all clients share one rate-limit bucket |
| `DEBUG_AGENT_TOOL_TIMEOUT_SECONDS` | `30` | Default per-tool execution deadline in seconds (`{"error": "tool '<name>' timed out after <N> seconds"}`); tools may declare their own limits (e.g. `take_heap_snapshot`: 120s) |
| `DEBUG_AGENT_TOOL_RESULT_MAX_CHARS` | `12000` | Maximum size of a tool result in characters, measured after redaction. Within the budget the result is returned exactly as serialized; over it the result is trimmed by shape and marked `"truncated": true` (see *Tool result budget*). Integers are clamped to 1000..100000; the value must be exactly an optional sign followed by ASCII digits (`+500`, `0500`), anything else (unset, empty, surrounding whitespace, `1_000`, floats, non-ASCII digits) means 12000 |
| `DEBUG_AGENT_ALLOW_MUTATING_TOOLS` | `false` | Opt in to tools with side effects: `trigger_gc`, `force_gc`, `set_log_level`, `clear_cache`, and non-GET/HEAD/OPTIONS requests through `test_endpoint` / `batch_test_endpoints` |
| `DEBUG_AGENT_METRICS_INTERVAL_SECONDS` | `10` | Seconds between flight-recorder samples (720 kept = 2 h at the default); `0` disables metric history, any other value outside 1..3600 falls back to `10` |

### Tool timeouts, parameter caps, and concurrency

- **Registry backstop**: every tool invocation runs on a bounded, reusable worker pool (max 16 workers) with a hard deadline (`DEBUG_AGENT_TOOL_TIMEOUT_SECONDS`, default `30`s; `take_heap_snapshot` declares `120`s, `get_object_allocations` `60`s, `get_gvl_stats` `35`s). Exceeding the deadline returns `{"error": "tool '<name>' timed out after <N> seconds"}` without holding up the conversation or growing threads without bound; once all worker slots are occupied by stuck tools, additional calls are cleanly rejected.
- **In-tool timeouts & clamped parameters**:
  - `test_endpoint` / `batch_test_endpoints`: 5s connect, 10s read/write, 15s total per request; batch capped at 20 entries and 25s total budget.
  - `start_cpu_profile`: `duration_seconds` clamped to `1..120` (it returns at once and profiles in the background, so it runs under the default deadline); `get_top_functions`: `limit` clamped to `1..200`.
  - `get_redis_latency`: `samples` clamped to `1..50`; Redis/Sidekiq/ActiveRecord/migration I/O capped at 10s (ping 5s).
  - `get_sidekiq_retries`: `sample_size` clamped to `1..100`.
  - `get_health_status` / `get_health_detail`: each host health-check callback capped at 5s.
  - `get_object_count_by_class`: `top_n` clamped to `1..200`.
  - `get_object_allocations`: `window_seconds` clamped to `1..30`, `top_n` to `1..200`.
  - `get_gvl_stats`: `duration_seconds` clamped to `1..30`.
- **One sampler at a time**: `start_cpu_profile`, `get_object_allocations` and `get_gvl_stats` share one sampler slot. A call that finds another sampler running does not start and answers with a `message` naming it (`status: not_started` for the CPU profile), never an error.
  - `trigger_gc` / `force_gc`: mutating-tool gate plus 10s per-tool cooldown.
  - Subprocess helpers (`ps`, `df`, `netstat`): hard timeout (5s / 2s) with process termination and reaping.
- **Concurrency**: when the model requests multiple tool calls in a single turn, contiguous read-only calls run concurrently (up to 4 in parallel) with results returned in original call order; mutating tool calls always execute strictly serially.

### Tool result budget

Every tool result (after secret redaction) is serialized and measured in characters against `DEBUG_AGENT_TOOL_RESULT_MAX_CHARS` (default `12000`, clamped to `1000..100000`). This replaces the old 12000-character hard cut that could leave the model with half a JSON document.

- **Within the budget**: the serialized result is returned unchanged, character for character, with no keys added.
- **Over the budget**: the original result is trimmed by shape, one round at a time, until a round fits. Each round starts from the original result:
  - an array with more than 50 items keeps its first K items (K = 20, then 10, 5, 2) and the object that contains it gets a sibling key `<field>_truncated` with the number of omitted items; an array with no containing object becomes `{"items": [...], "items_truncated": N}`;
  - a string value longer than 2000 characters keeps its first 2000 characters followed by `… [truncated, total N chars]` (keys are never trimmed);
  - an object or array at depth 7 or deeper is replaced by `[object, depth limit]`.
- **Top-level shapes**: an object gets `"truncated": true`; an array becomes `{"items": [...], "items_truncated": N, "truncated": true}` (`items_truncated` only when items were omitted); a string becomes `{"result": "…", "truncated": true}`. Numbers, booleans and `null` can never exceed the budget.
- **Key collisions**: when trimming, the formatter's `truncated` / `<field>_truncated` values win over keys of the same name in the tool's own result, whatever the key order.
- **Fallback**: if nothing can be trimmed or the last round still does not fit (including when the wrapper of a top-level string does not fit), the result is `{"error": "result too large", "chars": N, "preview": "…"}` (the first 2000 characters, or `budget - 400` when the budget is below 2400; the preview is halved and rebuilt until the object fits if escaping expands it), never a half JSON document.

The budget counts characters, not bytes, so multi-byte text is never split, and non-ASCII characters are sent unescaped. Trimming runs on every engine path that writes a tool result, including the concurrent read-only path.

### Secret redaction (always on)

Every tool result and tool error message passes through a recursive egress sanitizer (`DebugAgent::Sanitizer`) before it is written into the LLM conversation. Sensitive keys, secret value patterns (JWTs, PEM private keys, common provider prefixes, URL/connection-string/query-string credentials, `Bearer`/`Basic` tokens, sensitive headers) are replaced with `[REDACTED]`, while metadata keys (`password_policy`, `token_count`, `has_secret`, etc.) remain readable. Raw session identifiers are replaced with an 8-character SHA-256 prefix (`sha256:<8hex>`). Redaction cannot be disabled via configuration, environment variables, or tool parameters.

### Troubleshooting is read-only by default

Only read-only tools are offered to the model. Mutating tools are hidden from the
tool list (and from `/agent/api/tools`) and refused with a `disabled` error until
`DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true`:

```bash
export DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true
```

| Tool | Side effect |
|------|-------------|
| `trigger_gc`, `force_gc` | Run a garbage collection in the app process |
| `set_log_level` | Changes a registered logger's level |
| `clear_cache` | Removes all entries of a registered cache |
| `test_endpoint`, `batch_test_endpoints` | Non-`GET`/`HEAD`/`OPTIONS` requests to the app (`GET`/`HEAD`/`OPTIONS` always work) |

Endpoint testing only ever targets the app's own `localhost` port: a `path` that
does not start with `/` (or starts with `//`) is rejected, so the request can
never be redirected to another host. Starting without `DEBUG_AGENT_API_KEY`
logs a one-line warning to stderr; it does not change behaviour.

> **Upgrade note (breaking):** before this change the mutating tools above were
available by default. After upgrading they are hidden from the model and refused
with a `disabled` error; calls with `POST`/`PUT`/`PATCH`/`DELETE` through the
endpoint-testing tools are refused in the same way. Set
`DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true` to restore the previous behaviour.

### Switching the agent on and off at runtime

`DEBUG_AGENT_ENABLED` is read once, at start-up. To switch a running process, opt in explicitly:

```bash
export DEBUG_AGENT_RUNTIME_TOGGLE=true
export DEBUG_AGENT_ENABLED_FILE=/etc/myapp/debug-agent.enabled   # optional
```

With the opt-in the agent has a process-wide on/off gate with two sources:

- **Switch file** - polled once a second. Content is `true`/`false` (also `1`/`0`,
  `yes`/`no`, `on`/`off`, `enabled`/`disabled`); a missing or unparsable file keeps the
  last state. The file also decides the initial state, so create it with `false` before
  starting to start switched off. In a container, mount it from a ConfigMap or run
  `kubectl exec <pod> -- sh -c 'echo false > /etc/myapp/debug-agent.enabled'`.
- **From the application** - `DebugAgent.set_enabled(false)` / `DebugAgent.enabled?`.
  `set_enabled` returns whether it had an effect; the result stays until the file content
  changes. Use it to wire the switch to your own admin UI or config centre - authentication
  is then the host's job.

While the agent is switched off every `/agent` route is passed through to your app as
if the agent were not mounted, so the app answers with its own 404 - before CORS, auth and
rate limiting, so nothing of the agent is visible - and the flight recorder pauses (its
history is kept for when the agent is switched back on). A request that already passed the
gate, such as a streaming answer, finishes. Sessions, history and the ring buffers are kept.
This applies to every way of mounting the agent: `DebugAgent::RackMiddleware` (Rails,
Rackup, Sinatra `use`) and `register DebugAgent::Middleware`.

The gate is per process. `DebugAgent.set_enabled` switches the process that calls it,
which on a multi-process server (Puma or Unicorn with several workers) is one worker -
use the switch file to reach all of them: every worker polls it for itself, including
workers forked after the agent was mounted.

`DEBUG_AGENT_ENABLED=false` stays a hard-off: nothing is created and `DebugAgent.set_enabled(true)`
returns `false`. Without `DEBUG_AGENT_RUNTIME_TOGGLE` the switch is inert as well
(`set_enabled` returns `false` and changes nothing). There is deliberately no HTTP endpoint
for the switch: a switched-off agent must offer nothing to probe.

### Security in production

By default the agent has **no authentication** and allows any origin — fine on a
developer laptop, not on a reachable port. Before exposing it:

```bash
export DEBUG_AGENT_API_KEY=$(openssl rand -hex 32)   # required on every agent route
export DEBUG_AGENT_ENABLED=false                     # or switch it off entirely in prod
```

With a key set, present it as `Authorization: Bearer <key>`, `X-API-Key: <key>`,
or open the UI as `/agent?api_key=<key>` (the page then sends it as a Bearer
header). CORS becomes same-origin only unless `DEBUG_AGENT_CORS_ORIGIN` names an
explicit origin. `POST /api/chat` is rate-limited per client IP: forwarding
headers are only trusted when the direct peer is loopback, a private/link-local
address, or listed in `DEBUG_AGENT_TRUSTED_PROXIES` (`X-Forwarded-For` is walked
right-to-left skipping trusted proxies; other forwarding headers are ignored).
When deploying behind a public reverse proxy, you must add the proxy's IP or
CIDR range to `DEBUG_AGENT_TRUSTED_PROXIES` — otherwise every client is counted
as the proxy's own address and shares a single rate-limit budget.

### Running the tests

```bash
bundle exec rspec
```

## Run the Demo

The demo uses **Sinatra** + **redis-rb** + **SQLite** + **Sidekiq**. Start Redis with Docker Compose first:

### Docker Compose

```yaml
# docker-compose.yml
services:
  redis:
    image: redis:7-alpine
    ports:
      - "6379:6379"
    command: redis-server --save 60 1 --loglevel warning
```

```bash
docker compose up -d
```

### Start the app

```bash
export LLM_API_KEY=your-key
cd demo && ruby -I../lib app.rb
# Open http://localhost:4567/agent
```

## RubyGems

[![Gem](https://img.shields.io/badge/rubygems-debug--agent-red)](https://github.com/topcheer/ruby-debug-agent)

## Built With

[![ggcode](https://img.shields.io/badge/built%20with-ggcode-blue)](https://github.com/topcheer/ggcode)

This project was built using [ggcode](https://github.com/topcheer/ggcode) — an AI coding assistant for terminal-based development.

## License

MIT
