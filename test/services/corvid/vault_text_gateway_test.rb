# frozen_string_literal: true

require "test_helper"

class Corvid::VaultTextGatewayTest < ActiveSupport::TestCase
  SYNTHETIC_SECRET_IN_ADAPTER_ERROR = "LEAK_MARKER_VAULT_ERR_7f3a"
  SYNTHETIC_STORED_TEXT = "SYNTHETIC_CLINICAL_NOTE_Z9"

  class RecordingAdapter
    attr_reader :calls

    def initialize(store_token: "nt_test_001", fetch_result: "fetched-text", dereference_result: { "id" => "pt_test" })
      @calls = []
      @store_token = store_token
      @fetch_result = fetch_result
      @dereference_result = dereference_result
    end

    def store_text(case_token:, kind:, text:)
      @calls << [ :store_text, case_token, kind, text ]
      @store_token
    end

    def fetch_text(token)
      @calls << [ :fetch_text, token ]
      @fetch_result
    end

    def dereference(token)
      @calls << [ :dereference, token ]
      @dereference_result
    end
  end

  class RaisingAdapter
    def store_text(**)
      raise StandardError, "adapter exploded #{SYNTHETIC_SECRET_IN_ADAPTER_ERROR}"
    end

    def fetch_text(_token)
      raise StandardError, "adapter exploded #{SYNTHETIC_SECRET_IN_ADAPTER_ERROR}"
    end

    def dereference(_token)
      raise StandardError, "adapter exploded #{SYNTHETIC_SECRET_IN_ADAPTER_ERROR}"
    end
  end

  class AnonymousRaisingAdapter
    def initialize(error_class)
      @error_class = error_class
    end

    def store_text(**)
      raise @error_class, "adapter exploded #{SYNTHETIC_SECRET_IN_ADAPTER_ERROR}"
    end

    def fetch_text(_token)
      raise @error_class, "adapter exploded #{SYNTHETIC_SECRET_IN_ADAPTER_ERROR}"
    end

    def dereference(_token)
      raise @error_class, "adapter exploded #{SYNTHETIC_SECRET_IN_ADAPTER_ERROR}"
    end
  end

  class NotImplementedRaisingAdapter
    def store_text(**)
      raise NotImplementedError, "adapter vault not implemented #{SYNTHETIC_SECRET_IN_ADAPTER_ERROR}"
    end

    def fetch_text(_token)
      raise NotImplementedError, "adapter vault not implemented #{SYNTHETIC_SECRET_IN_ADAPTER_ERROR}"
    end

    def dereference(_token)
      raise NotImplementedError, "adapter vault not implemented #{SYNTHETIC_SECRET_IN_ADAPTER_ERROR}"
    end
  end

  class NilTokenStoreAdapter
    def store_text(**)
      nil
    end
  end

  setup do
    @original_adapter = Corvid.adapter
  end

  teardown do
    Corvid.reset_configuration!
    Corvid.configure { |c| c.adapter = @original_adapter }
  end

  # -- construction and delegation -------------------------------------------

  test "new with adapter delegates store to that adapter" do
    adapter = RecordingAdapter.new(store_token: "nt_delegate")
    gateway = Corvid::VaultTextGateway.new(adapter: adapter)

    token = gateway.store(case_token: "ct_1", kind: :note, text: "synthetic note")

    assert_equal "nt_delegate", token
    assert_equal [ [ :store_text, "ct_1", :note, "synthetic note" ] ], adapter.calls
  end

  test "new without adapter resolves Corvid.adapter on each call" do
    gateway = Corvid::VaultTextGateway.new
    first = RecordingAdapter.new(store_token: "nt_first")
    second = RecordingAdapter.new(store_token: "nt_second")

    Corvid.configure { |c| c.adapter = first }
    assert_equal "nt_first", gateway.store(case_token: "ct_a", kind: :reason, text: "a")

    Corvid.configure { |c| c.adapter = second }
    assert_equal "nt_second", gateway.store(case_token: "ct_b", kind: :reason, text: "b")

    assert_equal 1, first.calls.size
    assert_equal 1, second.calls.size
  end

  test "fetch delegates to adapter and returns its result" do
    adapter = RecordingAdapter.new(fetch_result: "round-trip")
    gateway = Corvid::VaultTextGateway.new(adapter: adapter)

    assert_equal "round-trip", gateway.fetch("nt_known")
    assert_equal [ [ :fetch_text, "nt_known" ] ], adapter.calls
  end

  test "fetch returns nil for nil or blank token without calling adapter" do
    adapter = RecordingAdapter.new
    gateway = Corvid::VaultTextGateway.new(adapter: adapter)

    assert_nil gateway.fetch(nil)
    assert_nil gateway.fetch("")
    assert_nil gateway.fetch("   ")
    assert_empty adapter.calls
  end

  test "fetch returns nil when adapter returns nil" do
    adapter = RecordingAdapter.new(fetch_result: nil)
    gateway = Corvid::VaultTextGateway.new(adapter: adapter)

    assert_nil gateway.fetch("nt_missing")
  end

  test "dereference delegates to adapter" do
    adapter = RecordingAdapter.new(dereference_result: { "token" => "pt_x" })
    gateway = Corvid::VaultTextGateway.new(adapter: adapter)

    assert_equal({ "token" => "pt_x" }, gateway.dereference("pt_x"))
    assert_equal [ [ :dereference, "pt_x" ] ], adapter.calls
  end

  test "dereference returns nil for nil or blank token without calling adapter" do
    adapter = RecordingAdapter.new
    gateway = Corvid::VaultTextGateway.new(adapter: adapter)

    assert_nil gateway.dereference(nil)
    assert_nil gateway.dereference("")
    assert_empty adapter.calls
  end

  # -- error taxonomy --------------------------------------------------------

  test "error classes exist with correct hierarchy" do
    assert Corvid::VaultTextGateway::Error < StandardError
    assert Corvid::VaultTextGateway::StoreError < Corvid::VaultTextGateway::Error
    assert Corvid::VaultTextGateway::FetchError < Corvid::VaultTextGateway::Error
  end

  # -- fail closed: store ----------------------------------------------------

  test "store raises StoreError when Corvid.adapter is nil" do
    Corvid.reset_configuration!
    gateway = Corvid::VaultTextGateway.new

    error = assert_raises(Corvid::VaultTextGateway::StoreError) do
      gateway.store(case_token: "ct_nil", kind: :note, text: SYNTHETIC_STORED_TEXT)
    end
    refute_includes error.message, SYNTHETIC_STORED_TEXT
    assert_nil error.cause
  end

  test "store raises StoreError when adapter raises and does not chain cause" do
    gateway = Corvid::VaultTextGateway.new(adapter: RaisingAdapter.new)

    error = assert_raises(Corvid::VaultTextGateway::StoreError) do
      gateway.store(case_token: "ct_err", kind: :note, text: SYNTHETIC_STORED_TEXT)
    end
    refute_includes error.message, SYNTHETIC_STORED_TEXT
    refute_includes error.message, SYNTHETIC_SECRET_IN_ADAPTER_ERROR
    assert_nil error.cause
  end

  test "store raises StoreError when adapter raises anonymous StandardError subclass without chaining cause" do
    anonymous_klass = Class.new(StandardError)
    assert_nil anonymous_klass.name
    gateway = Corvid::VaultTextGateway.new(adapter: AnonymousRaisingAdapter.new(anonymous_klass))

    error = assert_raises(Corvid::VaultTextGateway::StoreError) do
      gateway.store(case_token: "ct_err", kind: :note, text: SYNTHETIC_STORED_TEXT)
    end
    refute_includes error.message, SYNTHETIC_SECRET_IN_ADAPTER_ERROR
    assert_nil error.cause
  end

  test "store raises StoreError when adapter raises NotImplementedError without chaining cause" do
    gateway = Corvid::VaultTextGateway.new(adapter: NotImplementedRaisingAdapter.new)

    error = assert_raises(Corvid::VaultTextGateway::StoreError) do
      gateway.store(case_token: "ct_err", kind: :note, text: SYNTHETIC_STORED_TEXT)
    end
    refute_includes error.message, SYNTHETIC_SECRET_IN_ADAPTER_ERROR
    assert_nil error.cause
  end

  test "store raises StoreError when adapter returns nil blank or non-String token" do
    gateway = Corvid::VaultTextGateway.new(adapter: NilTokenStoreAdapter.new)
    assert_raises(Corvid::VaultTextGateway::StoreError) do
      gateway.store(case_token: "ct_bad", kind: :note, text: "x")
    end

    blank_adapter = Object.new
    blank_adapter.define_singleton_method(:store_text) { |**| "" }
    gateway = Corvid::VaultTextGateway.new(adapter: blank_adapter)
    assert_raises(Corvid::VaultTextGateway::StoreError) do
      gateway.store(case_token: "ct_bad", kind: :note, text: "x")
    end

    integer_adapter = Object.new
    integer_adapter.define_singleton_method(:store_text) { |**| 42 }
    gateway = Corvid::VaultTextGateway.new(adapter: integer_adapter)
    assert_raises(Corvid::VaultTextGateway::StoreError) do
      gateway.store(case_token: "ct_bad", kind: :note, text: "x")
    end
  end

  test "failing store does not log the text being stored" do
    log_io = StringIO.new
    original_logger = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(log_io)
    gateway = Corvid::VaultTextGateway.new(adapter: RaisingAdapter.new)

    assert_raises(Corvid::VaultTextGateway::StoreError) do
      gateway.store(case_token: "ct_log", kind: :note, text: SYNTHETIC_STORED_TEXT)
    end
    refute_includes log_io.string, SYNTHETIC_STORED_TEXT
  ensure
    Rails.logger = original_logger
  end

  # -- fail closed: fetch / dereference --------------------------------------

  test "fetch raises FetchError when Corvid.adapter is nil" do
    Corvid.reset_configuration!
    gateway = Corvid::VaultTextGateway.new

    error = assert_raises(Corvid::VaultTextGateway::FetchError) do
      gateway.fetch("nt_x")
    end
    refute_includes error.message, SYNTHETIC_SECRET_IN_ADAPTER_ERROR
    assert_nil error.cause
  end

  test "fetch raises FetchError when adapter raises without chaining cause" do
    gateway = Corvid::VaultTextGateway.new(adapter: RaisingAdapter.new)

    error = assert_raises(Corvid::VaultTextGateway::FetchError) do
      gateway.fetch("nt_x")
    end
    refute_includes error.message, SYNTHETIC_SECRET_IN_ADAPTER_ERROR
    assert_nil error.cause
  end

  test "fetch raises FetchError for nt_1 when adapter raises anonymous StandardError subclass" do
    gateway = Corvid::VaultTextGateway.new(adapter: AnonymousRaisingAdapter.new(Class.new(StandardError)))

    error = assert_raises(Corvid::VaultTextGateway::FetchError) do
      gateway.fetch("nt_1")
    end
    refute_includes error.message, SYNTHETIC_SECRET_IN_ADAPTER_ERROR
    assert_nil error.cause
  end

  test "fetch raises FetchError when adapter raises NotImplementedError without chaining cause" do
    gateway = Corvid::VaultTextGateway.new(adapter: NotImplementedRaisingAdapter.new)

    error = assert_raises(Corvid::VaultTextGateway::FetchError) do
      gateway.fetch("nt_1")
    end
    refute_includes error.message, SYNTHETIC_SECRET_IN_ADAPTER_ERROR
    assert_nil error.cause
  end

  test "dereference raises FetchError when adapter raises without chaining cause" do
    gateway = Corvid::VaultTextGateway.new(adapter: RaisingAdapter.new)

    error = assert_raises(Corvid::VaultTextGateway::FetchError) do
      gateway.dereference("pt_x")
    end
    refute_includes error.message, SYNTHETIC_SECRET_IN_ADAPTER_ERROR
    assert_nil error.cause
  end

  test "dereference raises FetchError when adapter raises anonymous StandardError subclass" do
    gateway = Corvid::VaultTextGateway.new(adapter: AnonymousRaisingAdapter.new(Class.new(StandardError)))

    error = assert_raises(Corvid::VaultTextGateway::FetchError) do
      gateway.dereference("pt_x")
    end
    refute_includes error.message, SYNTHETIC_SECRET_IN_ADAPTER_ERROR
    assert_nil error.cause
  end

  test "dereference raises FetchError when adapter raises NotImplementedError without chaining cause" do
    gateway = Corvid::VaultTextGateway.new(adapter: NotImplementedRaisingAdapter.new)

    error = assert_raises(Corvid::VaultTextGateway::FetchError) do
      gateway.dereference("pt_x")
    end
    refute_includes error.message, SYNTHETIC_SECRET_IN_ADAPTER_ERROR
    assert_nil error.cause
  end

  # -- Corvid.vault_text_gateway injection -----------------------------------

  test "vault_text_gateway returns configured instance when set" do
    fake = Object.new
    Corvid.configure { |c| c.vault_text_gateway = fake }

    assert_same fake, Corvid.vault_text_gateway
  end

  test "vault_text_gateway defaults to VaultTextGateway bound lazily to Corvid.adapter" do
    Corvid.reset_configuration!
    first = RecordingAdapter.new(store_token: "nt_lazy_1")
    second = RecordingAdapter.new(store_token: "nt_lazy_2")
    Corvid.configure { |c| c.adapter = first }

    gateway = Corvid.vault_text_gateway
    assert_instance_of Corvid::VaultTextGateway, gateway
    assert_equal "nt_lazy_1", gateway.store(case_token: "ct_1", kind: :note, text: "one")

    Corvid.configure { |c| c.adapter = second }
    assert_equal "nt_lazy_2", gateway.store(case_token: "ct_2", kind: :note, text: "two")
  end

  test "reset_configuration! clears vault_text_gateway" do
    fake = Object.new
    Corvid.configure { |c| c.vault_text_gateway = fake }
    Corvid.reset_configuration!

    refute_same fake, Corvid.vault_text_gateway
    assert_instance_of Corvid::VaultTextGateway, Corvid.vault_text_gateway
  end
end
