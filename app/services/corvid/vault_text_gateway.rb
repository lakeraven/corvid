# frozen_string_literal: true

module Corvid
  # Free-text vault boundary. A failed store raises StoreError instead of
  # returning a token a model could persist. The error names the operation
  # and, at most, the kind and the adapter exception's class name when
  # that name is present — never the text, the token, or the adapter's
  # message (ADR 0003). Nothing here is logged.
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

      failed, result, detail = invoke { yield adapter }
      raise_gateway_error(operation, kind, detail) if failed

      result
    end

    # Rescue only to record an explicit failure. The gateway error is
    # raised by the caller, outside this rescue, so it does not chain the
    # adapter exception (whose message may contain the text). The failed
    # flag is the signal: an anonymous class has a nil name, and that nil
    # must not look like success. Fetch may legitimately return nil.
    # The message includes the class name only when it is non-nil.
    # NotImplementedError is a ScriptError, not a StandardError; the base
    # and FHIR adapters raise it for an unimplemented vault.
    def invoke
      [ false, yield, nil ]
    rescue NotImplementedError, StandardError => error
      [ true, nil, error.class.name.presence || "anonymous error" ]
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
