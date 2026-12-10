# frozen_string_literal: true

module Corvid
  # Free-text vault boundary. A failed store raises StoreError instead of
  # returning a token a model could persist. The error names the operation
  # and, at most, the kind and the adapter exception's class — never the
  # text, the token, or the adapter's message (ADR 0003). Nothing here is
  # logged.
  class VaultTextGateway
    class Error < StandardError; end
    class StoreError < Error; end
    class FetchError < Error; end

    OPERATIONS = {
      store: "store",
      fetch: "fetch",
      dereference: "dereference"
    }.freeze

    def initialize(adapter: nil)
      @adapter = adapter
    end

    def store(case_token:, kind:, text:)
      token = call_adapter(:store, kind) do |adapter|
        adapter.store_text(case_token: case_token, kind: kind, text: text)
      end
      return token if token.is_a?(String) && token.present?

      raise_gateway_error(:store, kind, "adapter returned an unusable token")
    end

    def fetch(token)
      return if token.blank?

      call_adapter(:fetch) { |adapter| adapter.fetch_text(token) }
    end

    def dereference(token)
      return if token.blank?

      call_adapter(:dereference) { |adapter| adapter.dereference(token) }
    end

    private

    # @adapter nil means resolve Corvid.adapter on every call, so a gateway
    # built before configure, or the default from Corvid.vault_text_gateway,
    # follows adapter swaps and reset_configuration!.
    def current_adapter
      @adapter || Corvid.adapter
    end

    def call_adapter(operation, kind = nil)
      adapter = current_adapter
      raise_gateway_error(operation, kind, "no adapter configured") if adapter.nil?

      result, error_class = invoke { yield adapter }
      raise_gateway_error(operation, kind, error_class) if error_class

      result
    end

    # Rescue only to capture the class name. The gateway error is raised by
    # the caller, outside this rescue, so it does not chain the adapter
    # exception (whose message may contain the text).
    def invoke
      [ yield, nil ]
    rescue StandardError => error
      [ nil, error.class.name ]
    end

    def raise_gateway_error(operation, kind, detail)
      error_class = operation == :store ? StoreError : FetchError
      raise error_class, failure_message(operation, kind, detail), cause: nil
    end

    def failure_message(operation, kind, detail)
      message = "Vault text #{OPERATIONS.fetch(operation)} failed"
      message = "#{message} for kind #{kind}" unless kind.nil?
      "#{message}: #{detail}"
    end
  end
end
