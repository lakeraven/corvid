# frozen_string_literal: true

# Shared test doubles for tests that inject an adapter into a service and
# poison the global `Corvid.adapter`, so any call that bypasses the injected
# adapter fails loudly.
module InjectedAdapterStubs
  # Minimal recording fake for budget services — every adapter call lands
  # here so we can assert routing went through the injected adapter.
  class BudgetRecordingAdapter
    attr_reader :calls

    def initialize
      @calls = []
    end

    def get_budget_summary
      @calls << [ :get_budget_summary ]
      { total_budget: 1_000_000.0, obligated: 100_000.0, remaining: 900_000.0 }
    end

    def create_obligation(referral_identifier, amount, params = {})
      @calls << [ :create_obligation, referral_identifier, amount, params ]
      Object.new.tap do |o|
        def o.success?; true; end
        def o.failure?; false; end
        def o.id; "obl_inj"; end
      end
    end
  end

  # Recording fake for eligibility services — every adapter call lands here
  # so we can assert routing went through the injected adapter.
  class EligibilityRecordingAdapter
    attr_reader :calls

    def initialize(coverages: [ { plan: "Test" } ])
      @calls = []
      @coverages = coverages
    end

    def verify_tribal_enrollment(patient_id)
      @calls << [ :verify_tribal_enrollment, patient_id ]
      { enrolled: true, confidence: :verified }
    end

    def verify_identity_documents(patient_id)
      @calls << [ :verify_identity_documents, patient_id ]
      { ssn_present: true, dob_present: true }
    end

    def verify_residency(patient_id)
      @calls << [ :verify_residency, patient_id ]
      { on_reservation: true }
    end

    def get_coverages(patient_id)
      @calls << [ :get_coverages, patient_id ]
      @coverages
    end
  end

  private

  def poison_adapter
    Object.new.tap do |o|
      def o.method_missing(name, *_a, **_kw)
        raise "Corvid.adapter (the global) was used unexpectedly: ##{name}"
      end

      def o.respond_to_missing?(_n, _p = false); true; end
    end
  end
end
