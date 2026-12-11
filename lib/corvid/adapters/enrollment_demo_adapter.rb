# frozen_string_literal: true

require "corvid/adapters/mock_adapter"

module Corvid
  module Adapters
    # Demo adapter with synthetic enrollment data for PRC eligibility
    # verification demos. Proves the adapter contract works end-to-end.
    #
    # Production deployments wire a real enrollment adapter (e.g., a
    # tribal enrollment system) via the SaaS shell configuration.
    # List reads follow MockAdapter: a blank patient identifier is
    # unknown (nil) on list_referrals, list_claims, and get_care_team.
    class EnrollmentDemoAdapter < MockAdapter
      private

      def seed!
        # Enrolled member — on reservation
        add_patient("pt-demo-enrolled",
          display_name: "DEMO,ENROLLED MEMBER",
          dob: Date.new(1985, 6, 15),
          sex: "F",
          ssn_last4: "4321",
          birthplace: "Test City, WA"
        )
        add_enrollment("pt-demo-enrolled",
          enrolled: true,
          membership_number: "TEST-10042",
          tribe_name: "Test Tribe",
          blood_quantum: "1/4",
          member_status: "enrolled",
          confidence: :verified
        )
        add_residency("pt-demo-enrolled",
          on_reservation: true,
          address: "123 Main St, Test City, WA 99999",
          service_area: "test_service_area"
        )
        # Directory payer from MockAdapter::SEEDED_PAYERS. The 271 is the
        # synthetic active-with-benefits fixture (service type 98).
        add_eligibility_scenario("pt-demo-enrolled", "MOCK_PAYER", :active_with_benefits)

        # Non-enrolled person
        add_patient("pt-demo-nonenrolled",
          display_name: "DEMO,NON ENROLLED",
          dob: Date.new(1990, 3, 1),
          sex: "M",
          ssn_last4: nil
        )
        # No confidence key: MockAdapter reports :unavailable.
        add_enrollment("pt-demo-nonenrolled",
          enrolled: false,
          membership_number: nil,
          tribe_name: nil,
          member_status: "denied"
        )
        add_residency("pt-demo-nonenrolled",
          on_reservation: false,
          address: "450 First Ave, Other City, WA 98101",
          service_area: "other"
        )

        # Enrolled member — off reservation
        add_patient("pt-demo-off-reservation",
          display_name: "DEMO,OFF RESERVATION",
          dob: Date.new(1978, 9, 22),
          sex: "F",
          ssn_last4: "8765",
          birthplace: "Test City, WA"
        )
        add_enrollment("pt-demo-off-reservation",
          enrolled: true,
          membership_number: "TEST-10098",
          tribe_name: "Test Tribe",
          blood_quantum: "1/8",
          member_status: "enrolled",
          confidence: :verified
        )
        add_residency("pt-demo-off-reservation",
          on_reservation: false,
          address: "2200 NE Broadway, Portland, OR 97232",
          service_area: "portland"
        )

        # Seed practitioners for demo
        add_practitioner("pr-demo-001",
          display_name: "DEMO,PRC MANAGER",
          npi: "0000000001",
          specialty: "PRC Manager"
        )
        add_practitioner("pr-demo-002",
          display_name: "DEMO,HEALTH OFFICER",
          npi: "0000000002",
          specialty: "Health Officer"
        )
      end
    end
  end
end
