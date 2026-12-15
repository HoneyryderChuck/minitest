# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"

# minitest/ractor replaces the parallel executor and patches the spec
# DSL for the whole process, so each case runs a suite in a subprocess.

class TestMinitestRactor < Minitest::Test
  LIB = File.expand_path "../../lib", __dir__

  def setup
    skip "minitest/ractor requires ruby 4.0+" unless
      Ractor.respond_to?(:shareable_proc) && defined?(Ractor::Port)
  end

  PRELUDE = <<~RUBY
    require "minitest/autorun"
    require "minitest/ractor"
  RUBY

  def run_suite src, cpus: 3, prelude: PRELUDE, env: {}
    Dir.mktmpdir do |dir|
      path = File.join dir, "ractor_test.rb"
      File.write path, prelude + src

      env = { "MT_CPU" => cpus.to_s, "MT_RACTOR" => nil }.merge env
      cmd = [RbConfig.ruby, "-W:no-experimental", "-I", LIB, "ractor_test.rb", "--seed", "42"]
      out, status = Open3.capture2e env, *cmd, chdir: dir

      [out, status]
    end
  end

  def assert_summary exp, out
    assert_includes out, exp, out
  end

  def test_test_runs_in_workers
    out, status = run_suite <<~RUBY
      class PlainTest < Minitest::Test
        parallelize_me!

        10.times do |i|
          eval "def test_\#{i}; refute Ractor.main?; end"
        end

        def test_output
          assert_output("hi\\n", "err\\n") { puts "hi"; warn "err" }
        end
      end
    RUBY

    assert status.success?, out
    assert_summary "11 runs, 12 assertions, 0 failures, 0 errors, 0 skips", out
  end

  def test_failures_errors_and_skips
    out, status = run_suite <<~RUBY
      class FailingTest < Minitest::Test
        parallelize_me!

        def test_diff
          assert_equal "a\\nb\\nc\\n" * 3, "a\\nX\\nc\\n" * 3
        end

        def test_error
          raise ArgumentError, "boom"
        end

        def test_raises
          assert_raises(ArgumentError) { raise TypeError, "nope" }
        end

        def test_skip
          skip "later"
        end
      end
    RUBY

    refute status.success?
    assert_summary "4 runs, 2 assertions, 2 failures, 1 errors, 1 skips", out

    assert_includes out, "FailingTest#test_diff [ractor_test.rb:7]"
    assert_includes out, "--- expected\n+++ actual\n"
    assert_includes out, "+X\n"

    assert_includes out, "ArgumentError: boom\n    ractor_test.rb:11:in"
    assert_includes out, "FailingTest#test_raises [ractor_test.rb:15]"
    assert_includes out, "Class: <TypeError>"
  end

  def test_spec_dsl_runs_in_workers
    out, status = run_suite <<~RUBY
      describe "Thing" do
        parallelize_me!

        let(:num) { 42 }
        subject { "subject" }

        before { @before = :before }
        after  { raise "teardown failed" unless @before }

        it "runs in a worker" do
          refute Ractor.main?
          _(num).must_equal 42
          _(subject).must_equal "subject"
          _(@before).must_equal :before
        end

        it "has no block"

        describe "nested" do
          let(:other) { num + 1 }

          it "inherits from the parent" do
            refute Ractor.main?
            _(other).must_equal 43
          end
        end
      end
    RUBY

    assert status.success?, out
    assert_summary "3 runs, 6 assertions, 0 failures, 0 errors, 1 skips", out
  end

  def test_unshareable_spec_runs_in_main
    out, status = run_suite <<~RUBY
      describe "Captures" do
        parallelize_me!

        list = [1, 2]

        it "captures an unshareable local" do
          assert Ractor.main?
          _(list).must_equal [1, 2]
        end

        describe "nested" do
          it "is unsafe too" do
            assert Ractor.main?
          end
        end
      end
    RUBY

    assert status.success?, out
    assert_summary "2 runs, 3 assertions, 0 failures, 0 errors, 0 skips", out

    assert_includes out, "Minitest::Ractor: Captures is not ractor-safe, " \
                         "running its tests in the main Ractor " \
                         "(ractor_test.rb:8: cannot make a shareable Proc"
    assert_includes out, "Minitest::Ractor: Captures::nested is not ractor-safe, " \
                         "running its tests in the main Ractor " \
                         "(inherited from Captures: ractor_test.rb:8:"
    assert_equal 2, out.scan("is not ractor-safe").size, "warns once per class"
  end

  def test_isolation_error_falls_back_to_main
    out, status = run_suite <<~RUBY
      class ClosureTest < Minitest::Test
        parallelize_me!

        x = 1

        define_method :test_closure do
          assert Ractor.main?
          assert_equal 1, x
        end

        def test_shareable
          refute Ractor.main?
        end

        def test_constant
          LIST << 1
          assert Ractor.main?
        end
      end

      LIST = []
    RUBY

    assert status.success?, out
    assert_summary "3 runs, 4 assertions, 0 failures, 0 errors, 0 skips", out

    assert_includes out, "Minitest::Ractor: ClosureTest#test_closure failed to run " \
                         "in a worker Ractor, rerunning it in the main Ractor " \
                         "(ractor_test.rb:8: RuntimeError: defined with an " \
                         "un-shareable Proc in a different Ractor)"
    assert_includes out, "Minitest::Ractor: ClosureTest#test_constant failed to run " \
                         "in a worker Ractor, rerunning it in the main Ractor " \
                         "(ractor_test.rb:18: Ractor::IsolationError: can not access " \
                         "non-shareable objects in constant"
    refute_includes out, "test_shareable failed"
  end

  def test_serial_tests_run_in_main
    out, status = run_suite <<~RUBY
      class SerialTest < Minitest::Test
        def test_serial
          assert Ractor.main?
        end
      end

      class ParallelTest < Minitest::Test
        parallelize_me!

        def test_a; refute Ractor.main?; end
        def test_b; refute Ractor.main?; end
      end
    RUBY

    assert status.success?, out
    assert_summary "3 runs, 3 assertions, 0 failures, 0 errors, 0 skips", out
  end

  def test_single_cpu_runs_serially_in_main
    # like Parallel::Executor, no executor is installed for a single CPU
    out, status = run_suite <<~RUBY, cpus: 1
      class ParallelTest < Minitest::Test
        parallelize_me!

        def test_a; assert Ractor.main?; end
        def test_b; assert Ractor.main?; end
        def test_executor; assert_nil Minitest.parallel_executor; end
      end
    RUBY

    assert status.success?, out
    assert_summary "3 runs, 3 assertions, 0 failures, 0 errors, 0 skips", out
  end

  def test_mt_ractor_env_via_autorun
    out, status = run_suite <<~RUBY, prelude: "", env: { "MT_RACTOR" => "1" }
      require "minitest/autorun"

      class ParallelTest < Minitest::Test
        parallelize_me!

        def test_executor
          assert_kind_of Minitest::Ractor::Executor, Minitest.parallel_executor
        end

        def test_in_worker
          refute Ractor.main?
        end
      end

      describe "Spec" do
        parallelize_me!

        it("runs in a worker") { refute Ractor.main? }
      end
    RUBY

    assert status.success?, out
    assert_summary "3 runs, 3 assertions, 0 failures, 0 errors, 0 skips", out
    refute_includes out, "not ractor-safe"
  end

  def test_required_before_minitest
    out, status = run_suite <<~RUBY, prelude: ""
      require "minitest/ractor"
      require "minitest/test"
      Minitest.autorun

      class PlainTest < Minitest::Test
        parallelize_me!

        def test_in_worker
          refute Ractor.main?
        end
      end
    RUBY

    assert status.success?, out
    assert_summary "1 runs, 1 assertions, 0 failures, 0 errors, 0 skips", out
  end

  def test_spec_required_after_ractor_runs_in_main
    out, status = run_suite <<~RUBY, prelude: ""
      require "minitest/ractor"
      require "minitest/autorun" # loads minitest/spec

      describe "Late" do
        parallelize_me!

        it "runs in main" do
          assert Ractor.main?
        end

        describe "nested" do
          it "runs in main too" do
            assert Ractor.main?
          end
        end
      end
    RUBY

    assert status.success?, out
    assert_summary "2 runs, 2 assertions, 0 failures, 0 errors, 0 skips", out

    assert_includes out, "Minitest::Ractor: Late is not ractor-safe, running " \
                         "its tests in the main Ractor (inherited from " \
                         "Minitest::Spec: minitest/spec was loaded after " \
                         "minitest/ractor, require it first"
    refute_includes out, "failed to run in a worker"
  end

  def test_let_without_block
    out, status = run_suite <<~RUBY
      describe "Lazy" do
        parallelize_me!

        let :bar

        it("runs in a worker") { refute Ractor.main? }
      end

      describe "After" do
        it("is not nested under Lazy") { _(self.class.name).must_equal "After" }
      end
    RUBY

    assert status.success?, out
    assert_summary "2 runs, 2 assertions, 0 failures, 0 errors, 0 skips", out
  end

  def test_fallbacks_run_concurrently_in_main
    # each test waits on the other, so they only pass if both fallbacks
    # run at the same time, like they would in Parallel::Executor
    out, status = run_suite <<~RUBY
      class WaitTest < Minitest::Test
        parallelize_me!

        a, b = Thread::Queue.new, Thread::Queue.new

        define_method(:test_a) { a << 1; assert_equal 2, b.pop(timeout: 5) }
        define_method(:test_b) { b << 2; assert_equal 1, a.pop(timeout: 5) }
      end
    RUBY

    assert status.success?, out
    assert_summary "2 runs, 2 assertions, 0 failures, 0 errors, 0 skips", out
    assert_equal 2, out.scan("rerunning it in the main Ractor").size
  end
end
