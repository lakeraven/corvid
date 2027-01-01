# frozen_string_literal: true

require "test_helper"
require "concurrent"

# corvid#334 (first slice): claim!/release! hold under real concurrency, each
# thread on its own database connection with its own tenant context. Outcomes
# are decided by the database row, so the totals are exact regardless of
# interleaving.
#
# The test pool is small (test/dummy/config/database.yml uses the default pool),
# so the worker count is capped at pool - 1 and the pinned number of attempts
# is spread across those workers. Every worker holds its own connection and is
# released together through a latch.
class Corvid::ResourceConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  TENANT = "tnt_334_conc"
  FACILITY = "fac_334_conc"
  JOIN_TIMEOUT = 30
  BARRIER_TIMEOUT = 15

  setup do
    Corvid::ResourceTypeRegistry.reset!
    @created_ids = []
  end

  teardown do
    Corvid::ResourceTypeRegistry.reset!
    Corvid::Resource.unscoped.where(id: @created_ids).delete_all if @created_ids.present?
  end

  test "ten simultaneous single claims against capacity 3: exactly 3 succeed and 7 are refused" do
    resource = create_resource!(capacity: 3, occupied: 0)

    results = run_concurrently(resource.id, attempts: 10) do |copy|
      copy.claim!
    rescue Corvid::Resource::CapacityExhausted
      :exhausted
    end

    assert_equal 3, results.count(true), "results: #{results.inspect}"
    assert_equal 7, results.count(:exhausted), "results: #{results.inspect}"
    assert_equal 10, results.size
    assert_equal 3, db_row(resource.id)[:occupied]
  end

  test "six simultaneous single releases against occupied 2: exactly 2 succeed and 4 are refused" do
    resource = create_resource!(capacity: 5, occupied: 2)

    results = run_concurrently(resource.id, attempts: 6) do |copy|
      copy.release!
    rescue Corvid::Resource::ReleaseExceedsOccupancy
      :exceeds
    end

    assert_equal 2, results.count(true), "results: #{results.inspect}"
    assert_equal 4, results.count(:exceeds), "results: #{results.inspect}"
    assert_equal 6, results.size
    assert_equal 0, db_row(resource.id)[:occupied]
  end

  test "claims racing a capacity reduction never leave occupied above capacity" do
    resource = create_resource!(capacity: 4, occupied: 0)
    claimers = worker_count - 1
    claim_attempts = 8
    shares = split(claim_attempts, claimers)
    assert shares.size >= 2, "need at least two claiming threads; pool too small"

    # split drops zero shares, so a large pool starts fewer claiming threads
    # than `claimers`; the latch counts the threads actually started plus the
    # shrinker.
    ready = Concurrent::CountDownLatch.new(shares.size + 1)
    go = Concurrent::CountDownLatch.new(1)
    claim_results = Concurrent::Array.new
    shrink_results = Concurrent::Array.new

    threads = shares.map do |share|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Corvid::TenantContext.with_tenant(TENANT) do
            copy = Corvid::Resource.find(resource.id)
            ready.count_down
            go.wait(BARRIER_TIMEOUT)
            share.times do
              claim_results << begin
                copy.claim!
              rescue Corvid::Resource::CapacityExhausted
                :exhausted
              end
            end
          end
        end
      end
    end

    threads << Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Corvid::TenantContext.with_tenant(TENANT) do
          ready.count_down
          go.wait(BARRIER_TIMEOUT)
          20.times do
            shrink_results << begin
              Corvid::Resource.find(resource.id).update(capacity: 1)
            rescue ActiveRecord::ActiveRecordError => e
              e.class
            end
            Thread.pass
          end
        end
      end
    end

    release_barrier!(ready, go, threads)

    row = db_row(resource.id)
    assert_operator row[:occupied], :>=, 0
    assert_operator row[:occupied], :<=, row[:capacity], "row: #{row.inspect}"
    assert_equal claim_results.count(true), row[:occupied],
                 "claims: #{claim_results.to_a.inspect} shrinks: #{shrink_results.to_a.inspect}"
    assert_equal claim_attempts, claim_results.size
    assert_equal claim_attempts, claim_results.count(true) + claim_results.count(:exhausted),
                 "unexpected claim outcomes: #{claim_results.to_a.inspect}"
  end

  private

  def create_resource!(capacity:, occupied:)
    resource = Corvid::TenantContext.with_tenant(TENANT) do
      Corvid::Resource.create!(
        facility_identifier: FACILITY,
        resource_identifier: "res_334_conc_#{SecureRandom.hex(4)}",
        resource_type: "treatment_bed",
        capacity: capacity,
        occupied: occupied
      )
    end
    @created_ids << resource.id
    resource
  end

  def db_row(id)
    capacity, occupied = Corvid::Resource.unscoped.where(id: id).pick(:capacity, :occupied)
    { capacity: capacity, occupied: occupied }
  end

  # The main thread may hold one connection; leave it free.
  def worker_count
    [ ActiveRecord::Base.connection_pool.size - 1, 1 ].max
  end

  # Distributes `total` attempts across `parts` threads as evenly as possible.
  def split(total, parts)
    Array.new(parts) { |i| total / parts + (i < total % parts ? 1 : 0) }.reject(&:zero?)
  end

  # Each worker checks out its own connection, sets its own tenant, loads its
  # own copy of the row, waits at the barrier, then makes its share of the
  # attempts. Returns every attempt's result.
  def run_concurrently(resource_id, attempts:, &attempt)
    shares = split(attempts, worker_count)
    assert shares.size >= 2, "need at least two worker threads; pool too small"
    ready = Concurrent::CountDownLatch.new(shares.size)
    go = Concurrent::CountDownLatch.new(1)
    results = Concurrent::Array.new

    threads = shares.map do |share|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Corvid::TenantContext.with_tenant(TENANT) do
            copy = Corvid::Resource.find(resource_id)
            ready.count_down
            go.wait(BARRIER_TIMEOUT)
            share.times { results << attempt.call(copy) }
          end
        end
      end
    end

    release_barrier!(ready, go, threads)
    results.to_a
  end

  # Releases every worker at once. If a worker never reached the barrier, the
  # others are still released and joined so the worker's own error surfaces.
  def release_barrier!(ready, go, threads)
    reached = ready.wait(BARRIER_TIMEOUT)
    go.count_down
    join_all!(threads)
    assert reached, "threads did not reach the barrier"
  end

  def join_all!(threads)
    unfinished = threads.reject { |t| t.join(JOIN_TIMEOUT) }
    unless unfinished.empty?
      unfinished.each(&:kill)
      flunk "#{unfinished.size} thread(s) did not finish within #{JOIN_TIMEOUT}s"
    end
    threads.each(&:value) # re-raises any error a thread hit
  end
end
