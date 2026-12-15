# frozen_string_literal: true

require "etc"
require_relative "../minitest"
require_relative "parallel"

unless ::Ractor.respond_to?(:shareable_proc) && defined?(::Ractor::Port)
  raise LoadError, "minitest/ractor requires ruby 4.0+"
end

module Minitest
  ##
  # Runs parallelized tests (see Minitest::Test.parallelize_me!) in a
  # pool of Ractors instead of a pool of threads.
  #
  #   require "minitest/ractor"
  #
  # Replaces Minitest.parallel_executor with a Minitest::Ractor::Executor.
  #
  # Test code must itself be Ractor-safe. Tests that are known not to
  # be (eg. specs whose blocks capture unshareable local variables), or
  # that fail with a Ractor isolation error, are run in the main Ractor
  # instead.
  module Ractor
    ##
    # The engine used to run multiple tests in parallel Ractors.

    class Executor

      ##
      # The size of the pool of workers.

      attr_reader :size

      ##
      # Create a ractor test executor with +size+ workers.

      def initialize size
        @size       = size
        @queue      = Thread::Queue.new         # jobs waiting for a worker
        @main       = Parallel::Executor.new size # jobs run in the main Ractor
        @warned     = {} # unsafe classes already warned about
        @pool       = @ctrl = @dispatcher = nil
      end

      ##
      # Start the executor

      def start
        Ractor.prepare_main!

        @main.start

        @ctrl = ::Ractor::Port.new
        @pool = Array.new(size) { |i|
          ::Ractor.new @ctrl, i, name: "minitest-#{i}" do |ctrl, idx|
            Minitest::Ractor.work ctrl, idx
          end
        }

        @dispatcher = Thread.new { dispatch }
        @dispatcher.abort_on_exception = true
      end

      ##
      # Add a job to the queue.

      def << work
        klass, = work

        if klass.ractor_safe? then
          @queue << work
          @ctrl << [:job]
        else
          warn_unsafe klass
          @main << work
        end
      end

      ##
      # Shuts down the pool of workers by signalling them to quit and
      # waiting for them all to finish what they're currently working
      # on, then does the same for tests running in the main Ractor.

      def shutdown
        @ctrl << [:shutdown]

        @dispatcher.join
        @pool.each { |r| r.join rescue nil }

        leftovers.each { |job| @main << job } # if workers died
        @main.shutdown
      end

      ##
      # Wraps the reporter of a test rerun in the main Ractor, which was
      # already prerecorded when it was sent to a worker.

      Rerun = Struct.new :reporter do # :nodoc:
        def prerecord(*) = nil
        def record(result) = reporter.record(result)
        def synchronize(&) = reporter.synchronize(&)
      end

      private

      ##
      # Hands queued jobs to idle workers and records their results.

      def dispatch # :nodoc:
        current  = {} # worker idx => job it's running
        idle     = [] # idle worker idxs
        live     = size
        stopping = false

        while live > 0
          case @ctrl.receive
          in [:job] then
            send_job idle.shift, current unless idle.empty? || @queue.empty?
            next
          in [:shutdown] then
            stopping = true
            idle.each { |i| @pool[i] << nil }
            live -= idle.size
            idle.clear
            next
          in [:ready, idx] then
            # first job for this worker
          in [:result, idx, result] then
            _, _, reporter = current.delete idx
            reporter.synchronize { reporter.record result }
          in [:fallback, idx, reason] then
            klass, method_name, reporter = current.delete idx
            warn "Minitest::Ractor: #{klass}##{method_name} failed to run " \
                 "in a worker Ractor, rerunning it in the main Ractor (#{reason})"
            @main << [klass, method_name, Rerun.new(reporter)]
          in [:died, idx, error] then
            if job = current.delete(idx) then
              klass, method_name, reporter = job
              result = Ractor.error_result klass, method_name, error
              reporter.synchronize { reporter.record result }
            end
            live -= 1
            next
          end

          # worker idx is free
          if !@queue.empty? then
            send_job idx, current
          elsif stopping then
            @pool[idx] << nil
            live -= 1
          else
            idle << idx
          end
        end
      end

      def send_job idx, current # :nodoc:
        klass, method_name, reporter = current[idx] = @queue.pop
        reporter.synchronize { reporter.prerecord klass, method_name }
        @pool[idx] << [klass, method_name]
      end

      def warn_unsafe klass # :nodoc:
        return if @warned[klass]
        @warned[klass] = true

        owner  = klass.ractor_unsafe_owner
        reason = owner.ractor_unsafe_reason
        reason = "inherited from #{owner}: #{reason}" unless owner == klass

        warn "Minitest::Ractor: #{klass} is not ractor-safe, running its " \
             "tests in the main Ractor (#{reason})"
      end

      def leftovers # :nodoc:
        jobs = []
        jobs << @queue.pop(true) until @queue.empty?
        jobs.compact
      end
    end

    ISOLATION_ERRORS = [::Ractor::IsolationError,
                        (::Ractor::UnsafeError if defined? ::Ractor::UnsafeError),
                       ].compact.freeze # :nodoc:

    ##
    # Worker loop, run inside each worker Ractor: announce readiness,
    # then run each job received on our default port (sent with
    # Ractor#<< by the dispatcher) until told to stop (nil).

    def self.work ctrl, idx # :nodoc:
      ctrl << [:ready, idx]

      while job = ::Ractor.receive
        klass, method_name = job
        msg = run_job klass, method_name, idx

        begin
          ctrl << msg
        rescue => e
          ctrl << [:result, idx, scrub(msg.last, e)]
        end
      end
    rescue Exception => e
      ctrl << [:died, idx, "#{e.class}: #{e.message}"] rescue nil
      raise
    end

    def self.run_job klass, method_name, idx # :nodoc:
      result = klass.new(method_name).run

      if failure = result.failures.find { |f| isolation_error? f }
        return [:fallback, idx, fallback_reason(klass, method_name, failure)]
      end

      [:result, idx, portable(result)]
    rescue *Minitest::Test::PASSTHROUGH_EXCEPTIONS
      raise
    rescue Exception => e
      if isolation_error? e
        return [:fallback, idx, fallback_reason(klass, method_name, e)]
      end

      [:result, idx, error_result(klass, method_name, e)]
    end

    ##
    # A one line description of why a test couldn't run in a worker.

    def self.fallback_reason klass, method_name, e # :nodoc:
      e = e.error if Minitest::UnexpectedError === e

      loc = e.backtrace&.find { |l| !l.match? Minitest::BacktraceFilter::MT_RE }
      loc = loc&.sub(/:in .*/, "")
      loc ||= begin
                klass.instance_method(method_name).source_location.first(2).join ":"
              rescue NameError
                nil
              end

      [loc, "#{e.class}: #{e.message}"].compact.join ": "
    end

    ##
    # Exceptions copied between Ractors (eg. through a Ractor::Port)
    # lose backtraces that are still in their internal form. Setting
    # them back as plain arrays makes them survive the copy.
    #
    # See: https://bugs.ruby-lang.org/issues/22772

    def self.portable result # :nodoc:
      result.failures.each do |f|
        [f, (f.error if Minitest::UnexpectedError === f)].compact.each do |e|
          bt = e.backtrace
          e.set_backtrace bt if bt
        end
      end

      result
    end

    def self.isolation_error? e # :nodoc:
      e = e.error if Minitest::UnexpectedError === e

      case e
      when *ISOLATION_ERRORS
        true
      when RuntimeError
        # calling a method defined by a non-shareable proc
        e.message.include? "un-shareable Proc"
      else
        false
      end
    end

    def self.error_result klass, method_name, error # :nodoc:
      error = RuntimeError.new error unless Exception === error

      r = Minitest::Result.new method_name
      r.klass = klass.name
      r.failures = [Minitest::UnexpectedError.new(error)]
      r.source_location = klass.instance_method(method_name).source_location rescue ["unknown", -1]
      r
    end

    ##
    # Replaces failures with copies holding only strings, for when a
    # result can't be copied over to the main Ractor.

    def self.scrub result, error # :nodoc:
      result.failures = result.failures.map { |f|
        case f
        when Minitest::UnexpectedError then
          ex = RuntimeError.new "#{f.error.class}: #{f.error.message}"
          ex.set_backtrace f.error.backtrace
          Minitest::UnexpectedError.new ex
        else
          ex = f.class.new f.message
          ex.set_backtrace f.backtrace
          ex
        end
      }

      result
    rescue
      error_result Object.const_get(result.klass), result.name, error
    end

    ##
    # Tracks whether a test class can run in a worker Ractor. Extended
    # onto Minitest::Runnable, so it's available on every test class.
    # Being unsafe is inherited, eg. by nested describes.

    module ClassMethods
      ##
      # Why this class itself was marked as not ractor-safe, or nil.

      attr_reader :ractor_unsafe_reason

      ##
      # Mark this class as not safe to run in a worker Ractor, because
      # of +reason+. Only the first reason is kept.

      def ractor_unsafe! reason = "marked unsafe"
        @ractor_unsafe_reason ||= reason
      end

      ##
      # The class (self or a superclass) that was marked as not
      # ractor-safe, or nil if tests in this class can run in a worker.

      def ractor_unsafe_owner
        return self if ractor_unsafe_reason

        superclass.ractor_unsafe_owner if superclass.respond_to? :ractor_unsafe_owner
      end

      ##
      # Whether tests in this class can run in a worker Ractor.

      def ractor_safe?
        !ractor_unsafe_owner
      end
    end

    ##
    # Make shared state that tests read while running shareable, before
    # any worker starts.

    def self.prepare_main! # :nodoc:
      Minitest::Assertions.diff = Minitest::Assertions.diff

      begin
        ::Ractor.make_shareable Minitest.backtrace_filter
      rescue ::Ractor::Error, FrozenError, TypeError
        # custom filter, workers fall back to unfiltered backtraces
      end

      if defined?(Minitest::Spec) && !Minitest::Spec::DSL.include?(Ractor::DSL) then
        Minitest::Spec.ractor_unsafe! "minitest/spec was loaded after " \
          "minitest/ractor, require it first to run specs in worker Ractors"
      end
    end

    ##
    # Lets workers use Minitest::Assertions.diff. The diff command is
    # found once in the main Ractor and stored frozen. Workers can't
    # assign to module instance variables, so their own values are kept
    # in Ractor-local storage.

    module Diff
      def diff # :nodoc:
        return super if ::Ractor.main?

        local = ::Ractor.current[:minitest_diff]
        return local.first if local

        return @diff if defined? @diff

        self.diff = find_diff
      end

      def diff= o # :nodoc:
        o = ::Ractor.make_shareable o

        if ::Ractor.main? then
          super o
        else
          ::Ractor.current[:minitest_diff] = [o]
          o
        end
      end

      def find_diff # :nodoc:
        if RUBY_PLATFORM =~ /mswin|mingw/ and system "diff.exe", __FILE__, __FILE__ then
          "diff.exe -u"
        elsif system "gdiff", __FILE__, __FILE__ then
          "gdiff -u"
        elsif system "diff", __FILE__, __FILE__ then
          "diff -u"
        end
      end
    end

    ##
    # Lets workers filter backtraces when Minitest.backtrace_filter is
    # shareable, and returns them unfiltered otherwise.

    module BacktraceFilter
      def filter_backtrace bt # :nodoc:
        super
      rescue ::Ractor::IsolationError
        bt.dup
      end
    end

    ##
    # In worker Ractors $stdout and $stderr are Ractor-local, so
    # capturing IO doesn't need the (main Ractor only) io_lock.

    module Synchronize
      def _synchronize # :nodoc:
        return yield unless ::Ractor.main?
        super
      end
    end

    ##
    # Makes the blocks given to the spec DSL shareable, so the methods
    # they define can be called from worker Ractors.
    #
    # When a block can't be made shareable, the original behaviour is kept
    # and the spec class is marked as not ractor-safe.

    module DSL
      NO_TESTS = ::Ractor.shareable_proc { skip "(no tests defined)" } # :nodoc:

      def it desc = "anonymous", &block
        block = block ? ractor_shareable(block) : NO_TESTS
        super(desc, &block)
      end

      def let name, &block
        blk = ractor_shareable block
        name = super

        return name unless ::Ractor.shareable? blk

        key = -name.to_s
        define_method key, &::Ractor.shareable_proc {
          @_memoized ||= {}
          @_memoized.fetch(key) { |k| @_memoized[k] = instance_eval(&blk) }
        }
      end

      def before _type = nil, &block
        blk = ractor_shareable block
        return super unless ::Ractor.shareable? blk

        define_method :setup, &::Ractor.shareable_proc {
          super()
          instance_eval(&blk)
        }
      end

      def after _type = nil, &block
        blk = ractor_shareable block
        return super unless ::Ractor.shareable? blk

        define_method :teardown, &::Ractor.shareable_proc {
          instance_eval(&blk)
          super()
        }
      end

      def create name, desc # :nodoc:
        cls = super
        cls.instance_variable_set :@name, -name
        cls.instance_variable_set :@desc, -desc if String === desc
        cls
      end

      private

      def ractor_shareable block # :nodoc:
        return block unless block

        ::Ractor.shareable_proc(&block)
      rescue ::Ractor::IsolationError, ArgumentError => e
        file, line = block.source_location
        ractor_unsafe! "#{file}:#{line}: #{e.message}"
        block
      end
    end
  end

  Runnable.extend Ractor::ClassMethods
  Assertions.singleton_class.prepend Ractor::Diff
  singleton_class.prepend Ractor::BacktraceFilter
  Parallel::Test.prepend Ractor::Synchronize

  # only apply if user opts into DSL mode.
  Spec::DSL.prepend Ractor::DSL if defined?(Spec::DSL)

  n_ractors = (ENV["MT_CPU"] || Etc.nprocessors).to_i

  # Like Parallel::Executor, only installed when there is more than one
  # CPU to run on. Otherwise parallelize_me! is a no-op and tests run
  # serially in the main Ractor.
  self.parallel_executor = Ractor::Executor.new n_ractors if n_ractors > 1
end
