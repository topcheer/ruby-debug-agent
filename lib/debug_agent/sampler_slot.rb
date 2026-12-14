module DebugAgent
  # One sampler at a time (M8 step 3). The CPU profile, the allocation window
  # and the GVL sampling each take this slot for as long as they measure; a tool
  # that finds it taken does not start and answers with a message naming the
  # holder, never an error. The slot is released by the owner that took it.
  module SamplerSlot
    OWNER_LABELS = {
      cpu_profile: 'the CPU profile',
      allocations: 'the allocation window',
      gvl_sampling: 'the GVL sampling'
    }.freeze

    @lock = Mutex.new
    @holder = nil

    class << self
      # => true when +owner+ now holds the slot, false when another sampler does.
      def try_acquire(owner)
        @lock.synchronize do
          return false if @holder

          @holder = owner
          true
        end
      end

      def release(owner)
        @lock.synchronize { @holder = nil if @holder == owner }
      end

      # The sampler holding the slot (a Symbol) or nil.
      def holder
        @lock.synchronize { @holder }
      end

      def holder_label
        OWNER_LABELS[holder] || holder.to_s
      end

      def taken?
        !holder.nil?
      end
    end
  end

  class << self
    # True while the GVL sampling of get_gvl_stats runs.
    def gvl_sampler_running?
      SamplerSlot.holder == :gvl_sampling
    end
  end
end
