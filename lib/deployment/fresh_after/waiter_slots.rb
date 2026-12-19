module Deployment
  module FreshAfter
    # A host-wide cap on reads waiting for their replica at once.
    #
    # Puma runs one thread per worker process here (config/puma.rb), so a per-process cap would be one, which
    # caps nothing: during a lag spell every worker could sit in a wait. Each slot is a file, held by an exclusive
    # non-blocking flock, so the cap spans the host's workers without a coordinator, and a worker that dies
    # releases its slot with its file descriptors. Files are opened per process, after Puma forks: a descriptor
    # shared across a fork would share its lock too.
    module WaiterSlots
      # A quarter of the host's workers, as config/puma.rb counts them.
      mattr_accessor :count, default: Integer(ENV.fetch("FRESH_AFTER_WAITERS") {
        [ (Integer(ENV.fetch("WEB_CONCURRENCY") { Concurrent.physical_processor_count }) / 4.0).ceil, 1 ].max
      })

      mattr_accessor :directory, default: Pathname.new(Dir.tmpdir).join("fizzy-fresh-after-waiters")

      class << self
        # Yields whether a slot was free, holding it for the block.
        def claim
          slot = slots.find { it.flock(File::LOCK_EX | File::LOCK_NB) }
          yield slot.present?
        ensure
          slot&.flock(File::LOCK_UN)
        end

        def reset
          @slots&.each(&:close)
          @slots = @pid = nil
        end

        private
          def slots
            if @pid != Process.pid
              FileUtils.mkdir_p(directory)
              @pid, @slots = Process.pid, count.times.map { File.open(directory.join("slot-#{it}"), File::RDWR | File::CREAT, 0o600) }
            end

            @slots
          end
      end
    end
  end
end
