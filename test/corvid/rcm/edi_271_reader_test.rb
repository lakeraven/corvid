# frozen_string_literal: true

require "minitest/autorun"
require "bigdecimal"
require "date"
require "corvid/rcm"

class Corvid::Rcm::Edi271ReaderTest < Minitest::Test
  SERVICE_TYPE = "98"
  DATE_OF_SERVICE = Date.new(2026, 6, 15)
  SPEC_DATE_OF_SERVICE = Date.new(2026, 6, 1)
  SPEC_SUBSCRIBER = "NM1*IL*1*SYNTH*PAT****MI*MBR0099"
  HEALTH_PLAN_SERVICE_TYPE = "30"

  module Documents
    REQUESTED_SERVICE = SERVICE_TYPE

    module_function

    def wrap(*body_segments)
      transaction = [ "ST*271*0001" ] + body_segments
      count = transaction.size + 1
      (transaction + [ "SE*#{count}*0001" ]).join("~") + "~"
    end

    # Fixed-width ISA (105 characters before the segment terminator), matching
    # lib/corvid/rcm/fixtures/{835,271} envelopes.
    def isa_segment(repetition_separator: "^")
      segment = "ISA*00*          *00*          *ZZ*EXAMPLECLRHOUSE*ZZ*EXAMPLECLINIC  *260901*1200*" \
                "#{repetition_separator}*00501*000000001*0*P*>"
      raise "ISA fixture length drifted" unless segment.length == 105

      segment
    end

    def wrap_envelope(*body_segments, repetition_separator: "^")
      transaction_segments = [ "ST*271*0001" ] + body_segments
      count = transaction_segments.size + 1
      transaction_segments << "SE*#{count}*0001"
      [
        isa_segment(repetition_separator: repetition_separator),
        "GS*HB*EXAMPLECLRHOUSE*EXAMPLECLINIC*20260901*1200*1*X*005010X279A1",
        *transaction_segments,
        "GE*1*1",
        "IEA*1*000000001"
      ].join("~") + "~"
    end

    def active_with_benefits
      wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0001",
        "REF*6P*GRP0001",
        "DTP*291*RD8*20260101-20261231",
        "EB*1*IND*30^#{REQUESTED_SERVICE}*HM*EXAMPLE GOLD PLAN",
        "EB*B*IND*#{REQUESTED_SERVICE}****25*****Y",
        "EB*A*IND*#{REQUESTED_SERVICE}*****0.2****Y",
        "EB*C*IND*#{REQUESTED_SERVICE}****500*****Y",
        "EB*G*IND*#{REQUESTED_SERVICE}****2000*****Y"
      )
    end

    def inactive
      wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0002",
        "DTP*347*D8*20251231",
        "EB*6*IND*#{REQUESTED_SERVICE}"
      )
    end

    def invalid_member_aaa
      wrap("AAA*N**72")
    end

    def payer_unavailable_aaa
      wrap("AAA*N**42")
    end

    def subscriber_not_found_aaa
      wrap("AAA*N**75")
    end

    def request_rejected_aaa
      wrap("AAA*N**99")
    end

    def pending_investigation
      wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0003",
        "EB*5*IND*#{REQUESTED_SERVICE}"
      )
    end

    def conflicting_status
      wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0004",
        "DTP*291*RD8*20260101-20261231",
        "EB*1*IND*#{REQUESTED_SERVICE}",
        "EB*6*IND*#{REQUESTED_SERVICE}"
      )
    end

    def no_status_for_requested_service
      wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0005",
        "DTP*291*RD8*20260101-20261231",
        "EB*1*IND*33",
        "EB*B*IND*#{REQUESTED_SERVICE}****25*****Y"
      )
    end

    def date_of_service_outside_plan
      wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0006",
        "DTP*346*D8*20260101",
        "DTP*347*D8*20260331",
        "EB*1*IND*#{REQUESTED_SERVICE}*HM*EXAMPLE SHORT PLAN"
      )
    end

    def ambiguous_copay
      wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0007",
        "DTP*291*RD8*20260101-20261231",
        "EB*1*IND*#{REQUESTED_SERVICE}",
        "EB*B*IND*#{REQUESTED_SERVICE}****20*****Y",
        "EB*B*IND*#{REQUESTED_SERVICE}****40*****N"
      )
    end

    def dual_eligible
      wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0008",
        "DTP*291*RD8*20260101-20261231",
        "EB*1*IND*#{REQUESTED_SERVICE}*MA*EXAMPLE MEDICARE PLAN",
        "EB*1*IND*#{REQUESTED_SERVICE}*MC*EXAMPLE MEDICAID PLAN"
      )
    end

    def coordination_of_benefits
      wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0009",
        "DTP*291*RD8*20260101-20261231",
        "EB*1*IND*#{REQUESTED_SERVICE}*HM*EXAMPLE GOLD PLAN",
        "EB*R*IND*#{REQUESTED_SERVICE}*HM*PRIMARY PLAN",
        "NM1*PR*2*EXAMPLE OTHER PAYER*****PI*PAYER002"
      )
    end

    def active_status_without_plan_dates
      wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0013",
        "EB*1*IND*#{REQUESTED_SERVICE}*HM*EXAMPLE GOLD PLAN"
      )
    end

    def plan_begin_only
      wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0014",
        "DTP*346*D8*20260101",
        "EB*1*IND*#{REQUESTED_SERVICE}*HM*EXAMPLE BEGIN ONLY PLAN"
      )
    end

    def plan_begin_after_date_of_service
      wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0015",
        "DTP*346*D8*20260701",
        "EB*1*IND*#{REQUESTED_SERVICE}*HM*EXAMPLE FUTURE BEGIN PLAN"
      )
    end

    def invalid_member_with_conflicting_active_status
      wrap(
        "AAA*N**72",
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0016",
        "DTP*291*RD8*20260101-20261231",
        "EB*1*IND*30*HM*EXAMPLE GOLD PLAN"
      )
    end

    def two_subscriber_nm1_il_segments
      wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0020",
        "DTP*291*RD8*20260101-20261231",
        "EB*1*IND*30*HM*EXAMPLE GOLD PLAN",
        "NM1*IL*1*EXAMPLEPATIENT*BETA****MI*MBR0021",
        "DTP*291*RD8*20260101-20261231",
        "EB*1*IND*30*HM*EXAMPLE GOLD PLAN"
      )
    end

    def subscriber_with_dependent_loop
      wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0022",
        "HL*3*2*23*0",
        "NM1*03*1*EXAMPLEDEPENDENT*BETA",
        "DTP*291*RD8*20260101-20261231",
        "EB*1*IND*30*HM*EXAMPLE GOLD PLAN"
      )
    end
  end

  def parse(source, service_type_code: SERVICE_TYPE, date_of_service: DATE_OF_SERVICE)
    Corvid::Rcm::Edi271Reader.new(source).parse(
      service_type_code: service_type_code,
      date_of_service: date_of_service
    )
  end

  def test_active_with_benefits_extracts_member_group_plan_and_amounts
    response = parse(Documents.active_with_benefits)

    assert response.active?
    assert_equal :determined, response.determination
    assert_nil response.reason
    assert_equal "MBR0001", response.member_identifier
    assert_equal "GRP0001", response.group_number
    assert_equal "EXAMPLE GOLD PLAN", response.plan_name
    assert_equal Date.new(2026, 1, 1), response.coverage_start
    assert_equal Date.new(2026, 12, 31), response.coverage_end
    assert_equal BigDecimal("25"), response.copay
    assert_equal BigDecimal("500"), response.deductible
    assert_equal BigDecimal("0.2"), response.coinsurance
    assert_equal BigDecimal("2000"), response.oop_max
    assert_includes response.insurance_types, "HM"

    detail = response.service_type_details[SERVICE_TYPE]
    assert_equal BigDecimal("25"), detail[:copay]
    assert_equal BigDecimal("0.2"), detail[:coinsurance]

    refute_empty response.benefits
    copay_rows = response.benefits.select { |row| row[:info_code] == "B" }
    assert_equal 1, copay_rows.size
    assert_equal BigDecimal("25"), copay_rows.first[:amount]
    assert_nil copay_rows.first[:percent]
    assert_equal "Y", copay_rows.first[:in_network]

    coinsurance_rows = response.benefits.select { |row| row[:info_code] == "A" }
    assert_equal 1, coinsurance_rows.size
    assert_nil coinsurance_rows.first[:amount]
    assert_equal BigDecimal("0.2"), coinsurance_rows.first[:percent]
    assert_equal "Y", coinsurance_rows.first[:in_network]
  end

  def test_inactive_coverage_is_explicitly_false
    response = parse(Documents.inactive)

    refute response.active?
    assert_equal false, response.active
    assert_equal :determined, response.determination
    assert_nil response.copay
  end

  def test_inactive_status_without_plan_dates_is_undetermined_no_plan_dates
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0002",
      "EB*6*IND*#{SERVICE_TYPE}"
    )
    response = parse(body)

    refute response.active?
    assert_nil response.active
    assert_equal :could_not_determine, response.determination
    assert_equal :no_plan_dates, response.reason
    assert_nil response.missing_service_type
  end

  def test_active_status_without_plan_dates_is_undetermined
    response = parse(Documents.active_status_without_plan_dates)

    refute response.active?
    assert_nil response.active
    assert_equal :no_plan_dates, response.reason
    assert_nil response.copay
  end

  def test_plan_with_only_begin_date_is_undetermined_open_ended_coverage
    response = parse(Documents.plan_begin_only)

    refute response.active?
    assert_nil response.active
    assert_equal :could_not_determine, response.determination
    assert_equal :open_ended_coverage, response.reason
    assert_equal Date.new(2026, 1, 1), response.coverage_start
    assert_nil response.coverage_end
    assert_nil response.missing_service_type
  end

  def test_plan_with_only_begin_date_is_undetermined_when_date_of_service_before_begin
    response = parse(Documents.plan_begin_after_date_of_service)

    refute response.active?
    assert_equal :date_of_service_outside_plan_dates, response.reason
    assert_nil response.copay
  end

  def test_aaa_rejection_never_reads_as_active_even_with_active_status_eb
    response = parse(Documents.invalid_member_with_conflicting_active_status)

    refute response.active?
    refute_equal true, response.active
    assert_equal :invalid_member_id, response.reason
  end

  def test_aaa_invalid_member_id
    response = parse(Documents.invalid_member_aaa)

    refute response.active?
    assert_equal :invalid_member_id, response.reason
    assert_nil response.member_identifier
  end

  def test_aaa_payer_unavailable
    response = parse(Documents.payer_unavailable_aaa)
    assert_equal :payer_unavailable, response.reason
  end

  def test_aaa_subscriber_not_found
    response = parse(Documents.subscriber_not_found_aaa)
    assert_equal :subscriber_not_found, response.reason
  end

  def test_aaa_other_reject_reason
    response = parse(Documents.request_rejected_aaa)
    assert_equal :request_rejected, response.reason
  end

  def test_pending_codes_are_undetermined
    %w[5 7 8].each do |code|
      body = Documents.wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0010",
        "EB*#{code}*IND*#{Documents::REQUESTED_SERVICE}"
      )
      response = parse(body)
      refute response.active?
      assert_equal :pending_investigation, response.reason
      assert_nil response.copay
    end
  end

  def test_conflicting_active_and_inactive_is_undetermined
    response = parse(Documents.conflicting_status)

    refute response.active?
    assert_equal :conflicting_status, response.reason
    assert_nil response.copay
  end

  def test_no_status_eb_for_requested_service_type_is_undetermined
    response = parse(Documents.no_status_for_requested_service)

    refute response.active?
    assert_equal :no_status, response.reason
  end

  def test_date_of_service_outside_plan_dates_is_undetermined
    response = parse(Documents.date_of_service_outside_plan)

    refute response.active?
    assert_equal :date_of_service_outside_plan_dates, response.reason
    assert_nil response.copay
  end

  def test_ambiguous_benefit_amounts_surface_as_nil_at_top_level
    response = parse(Documents.ambiguous_copay)

    assert response.active?
    assert_nil response.copay
    assert_equal 2, response.benefits.count { |row| row[:info_code] == "B" }
  end

  def test_eb03_repetition_separator_applies_both_service_types
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0011",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30^#{Documents::REQUESTED_SERVICE}*HM*EXAMPLE GOLD PLAN"
    )
    response = parse(body, service_type_code: SERVICE_TYPE)
    assert response.active?
  end

  def test_plan_level_status_does_not_apply_when_requested_service_type_not_listed
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0012",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30*HM*EXAMPLE GOLD PLAN"
    )
    response = parse(body, service_type_code: SERVICE_TYPE)

    refute response.active?
    assert_nil response.active
    assert_equal :could_not_determine, response.determination
    assert_equal :service_type_not_listed, response.reason
    assert_equal SERVICE_TYPE, response.missing_service_type
    assert_nil response.copay
  end

  def test_dual_eligible_when_medicare_and_medicaid_types_present
    response = parse(Documents.dual_eligible)

    assert response.active?
    assert response.dual_eligible?
    assert_includes response.insurance_types, "MA"
    assert_includes response.insurance_types, "MC"
  end

  def test_coordination_of_benefits_from_eb_r_and_following_nm1_pr
    response = parse(Documents.coordination_of_benefits)

    assert response.coordination_of_benefits?
    assert_equal 1, response.other_payers.size
    assert_equal "HM", response.other_payers.first[:insurance_type]
    assert_equal "EXAMPLE OTHER PAYER", response.other_payers.first[:name]
  end

  def test_read_parses_from_a_file_path
    path = File.join(Dir.mktmpdir, "eligibility.271")
    File.write(path, Documents.active_with_benefits)
    response = Corvid::Rcm::Edi271Reader.read(
      path,
      service_type_code: SERVICE_TYPE,
      date_of_service: DATE_OF_SERVICE
    )
    assert response.active?
  ensure
    File.delete(path) if defined?(path) && path && File.exist?(path)
  end

  def test_member_identifier_is_kept_and_subscriber_names_never_appear
    response = parse(Documents.active_with_benefits)
    inspected = response.inspect

    assert_equal "MBR0001", response.member_identifier
    refute_includes inspected, "EXAMPLEPATIENT"
    refute_includes inspected, "ALPHA"
  end

  def test_two_subscriber_nm1_il_segments_is_undetermined_ambiguous_subscriber
    response = parse(Documents.two_subscriber_nm1_il_segments)

    refute response.active?
    assert_equal :could_not_determine, response.determination
    assert_equal :ambiguous_subscriber, response.reason
    assert_nil response.copay
  end

  def test_subscriber_with_dependent_loop_is_undetermined_ambiguous_subscriber
    response = parse(Documents.subscriber_with_dependent_loop)
    inspected = response.inspect

    refute response.active?
    assert_equal :could_not_determine, response.determination
    assert_equal :ambiguous_subscriber, response.reason
    assert_nil response.copay
    refute_includes inspected, "EXAMPLEDEPENDENT"
    refute_includes inspected, "BETA"
  end

  def test_inactive_answer_with_benefit_rows_omits_service_type_details_and_benefits
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0023",
      "DTP*347*D8*20251231",
      "EB*6*IND*#{SERVICE_TYPE}",
      "EB*B*IND*#{SERVICE_TYPE}****25*****Y",
      "EB*C*IND*#{SERVICE_TYPE}****500*****Y"
    )
    response = parse(body)

    refute response.active?
    assert_equal false, response.active
    assert_equal :determined, response.determination
    assert_empty_benefit_surface(response)
  end

  def test_aaa_rejected_answer_with_benefit_row_omits_service_type_details_and_benefits
    body = Documents.wrap(
      "AAA*N**72",
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0024",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30*HM*EXAMPLE GOLD PLAN",
      "EB*B*IND*#{SERVICE_TYPE}****25*****Y"
    )
    response = parse(body)

    refute response.active?
    assert_equal :invalid_member_id, response.reason
    assert_empty_benefit_surface(response)
  end

  def test_ambiguous_subscriber_with_benefit_row_omits_service_type_details_and_benefits
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0025",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30*HM*EXAMPLE GOLD PLAN",
      "EB*B*IND*#{SERVICE_TYPE}****25*****Y",
      "NM1*IL*1*EXAMPLEPATIENT*BETA****MI*MBR0026",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30*HM*EXAMPLE GOLD PLAN"
    )
    response = parse(body)

    refute response.active?
    assert_equal :ambiguous_subscriber, response.reason
    assert_empty_benefit_surface(response)
  end

  def test_missing_nm1_il_is_undetermined_no_subscriber
    body = Documents.wrap(
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30*HM*EXAMPLE GOLD PLAN"
    )
    response = parse(body)

    refute response.active?
    assert_equal :could_not_determine, response.determination
    assert_equal :no_subscriber, response.reason
  end

  def test_blank_subscriber_member_id_is_undetermined_no_subscriber
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30*HM*EXAMPLE GOLD PLAN"
    )
    response = parse(body)

    refute response.active?
    assert_equal :no_subscriber, response.reason
  end

  def test_plan_begin_and_end_outside_date_of_service_with_health_plan_status
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0027",
      "DTP*346*D8*20260101",
      "DTP*357*D8*20260331",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE SHORT PLAN"
    )
    response = parse(body)

    refute response.active?
    assert_equal :date_of_service_outside_plan_dates, response.reason
  end

  def test_eligibility_benefit_range_outside_date_of_service
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0028",
      "DTP*307*RD8*20250101-20251231",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE PLAN"
    )
    response = parse(body)

    refute response.active?
    assert_equal :date_of_service_outside_plan_dates, response.reason
  end

  def test_policy_expiration_before_date_of_service
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0029",
      "DTP*540*D8*20260201",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE PLAN"
    )
    response = parse(body)

    refute response.active?
    assert_equal :date_of_service_outside_plan_dates, response.reason
  end

  def test_eligibility_end_after_date_of_service_keeps_active_coverage
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0030",
      "DTP*346*D8*20260101",
      "DTP*357*D8*20261231",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE PLAN"
    )
    response = parse(body)

    assert response.active?
    assert_equal :determined, response.determination
  end

  def test_unrecognized_dtp_qualifier_is_undetermined
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0031",
      "DTP*442*D8*20260201",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE PLAN"
    )
    response = parse(body)

    refute response.active?
    assert_equal :unrecognized_date, response.reason
  end

  def test_last_update_dtp_does_not_block_active_coverage
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0032",
      "DTP*291*RD8*20260101-20261231",
      "DTP*636*D8*20260601",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE PLAN"
    )
    response = parse(body)

    assert response.active?
    assert_nil response.reason
  end

  def test_rd8_on_plan_begin_single_date_qualifier_raises
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0033",
      "DTP*346*RD8*20260101-20261231",
      "EB*1*IND*30"
    )
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(body) }
  end

  def test_rd8_on_plan_end_single_date_qualifier_raises
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0034",
      "DTP*347*RD8*20260101-20261231",
      "EB*1*IND*30"
    )
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(body) }
  end

  def test_rejects_d8_values_that_are_not_eight_digits
    [
      [ "346", "2026010199" ],
      [ "346", "2026061" ],
      [ "346", "20260615T" ]
    ].each do |qualifier, raw_date|
      body = Documents.wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0035",
        "DTP*#{qualifier}*D8*#{raw_date}",
        "EB*1*IND*30"
      )
      assert_raises(Corvid::Rcm::Edi271Reader::ParseError,
                    "expected ParseError for DTP*#{qualifier}*D8*#{raw_date}") { parse(body) }
    end
  end

  def test_rejects_rd8_range_that_is_not_two_eight_digit_dates
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0036",
      "DTP*291*RD8*20260101-20261231-20270101",
      "EB*1*IND*30"
    )
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(body) }
  end

  def test_dtp_after_other_payer_nm1_does_not_confirm_plan_dates
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0037",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE GOLD PLAN",
      "EB*R*IND*#{SERVICE_TYPE}*MC",
      "DTP*291*RD8*20260101-20261231",
      "NM1*PR*2*EXAMPLE OTHER PAYER*****PI*PAYER002"
    )
    response = parse(body)

    refute response.active?
    assert_equal :no_plan_dates, response.reason
  end

  def test_dtp_after_non_requested_status_eb_does_not_confirm_plan_dates
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0038",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE GOLD PLAN",
      "EB*1*IND*88*HM*EXAMPLE OTHER SERVICE",
      "DTP*291*RD8*20260101-20261231"
    )
    response = parse(body)

    refute response.active?
    assert_equal :no_plan_dates, response.reason
  end

  def test_dtp_directly_after_applicable_status_eb_confirms_active
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0039",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE GOLD PLAN",
      "DTP*291*RD8*20260101-20261231"
    )
    response = parse(body)

    assert response.active?
    assert_nil response.reason
  end

  %w[I V U E].each do |info_code|
    define_method(:"test_eb_#{info_code}_on_requested_service_type_blocks_active") do
      body = Documents.wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0040",
        "DTP*291*RD8*20260101-20261231",
        "EB*1*IND*30*HM*EXAMPLE GOLD PLAN",
        "EB*#{info_code}*IND*#{SERVICE_TYPE}"
      )
      response = parse(body)

      refute response.active?
      assert_equal :service_type_not_confirmed, response.reason
    end

    define_method(:"test_eb_#{info_code}_on_other_service_type_does_not_block_requested") do
      body = Documents.wrap(
        "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0041",
        "DTP*291*RD8*20260101-20261231",
        "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE GOLD PLAN",
        "EB*#{info_code}*IND*88"
      )
      response = parse(body)

      assert response.active?
      assert_nil response.reason
    end
  end

  def test_insurance_types_come_from_active_status_rows_only
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0042",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}*MA*EXAMPLE MEDICARE PLAN",
      "EB*R*IND*#{SERVICE_TYPE}*MC*EXAMPLE MEDICAID PLAN"
    )
    response = parse(body)

    assert response.active?
    refute response.dual_eligible?
    assert_equal [ "MA" ], response.insurance_types
  end

  def test_non_covered_other_insurance_type_blocks_without_dual_eligible
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0043",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}*MA*EXAMPLE MEDICARE PLAN",
      "EB*I*IND*#{SERVICE_TYPE}*MC"
    )
    response = parse(body)

    refute response.active?
    assert_equal :service_type_not_confirmed, response.reason
    refute response.dual_eligible?
  end

  # -- parse errors (mirror 835 envelope guards) ------------------------------

  def test_raises_when_there_are_no_segments
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) do
      parse("")
    end
  end

  def test_raises_when_there_is_no_st_header
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) do
      parse("EB*1*IND*30~")
    end
  end

  def test_raises_when_st01_is_not_271
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) do
      parse("ST*835*0001~SE*1*0001~")
    end
  end

  def test_raises_on_more_than_one_st_transaction
    source = Documents.active_with_benefits.sub("SE*", "ST*271*0002~SE*")
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) do
      parse(source)
    end
  end

  def test_raises_when_se01_segment_count_is_wrong
    source = Documents.active_with_benefits.sub(/SE\*\d+\*/, "SE*99*")
    error = assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(source) }
    assert_match(/SE01/, error.message)
  end

  def test_raises_when_a_transaction_segment_appears_outside_st_se
    source = "EB*1*IND*30~#{Documents.active_with_benefits}"
    error = assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(source) }
    assert_match(/outside the ST\/SE transaction/, error.message)
  end

  def test_raises_when_se_trailer_is_missing
    source = Documents.active_with_benefits.sub(/SE\*.*~/, "")
    error = assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(source) }
    assert_match(/SE/, error.message)
  end

  def test_raises_when_se02_does_not_match_st02
    source = Documents.active_with_benefits.sub(/SE\*(\d+)\*0001/, 'SE*\1*9999')
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(source) }
  end

  def test_raises_on_invalid_utf8_bytes_not_argument_error
    invalid_name = +"EXAMPLEPATIENT"
    invalid_name.setbyte(7, 0xFF)
    body = Documents.wrap(
      "NM1*IL*1*#{invalid_name}*ALPHA****MI*MBR0044",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30"
    )
    error = assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(body.dup.force_encoding("ASCII-8BIT")) }
    assert_instance_of Corvid::Rcm::Edi271Reader::ParseError, error
  end

  # -- spec seat amendment 4 (gate round 2) ------------------------------------

  def active_requested_service_plan_base(*extra_eb_rows)
    Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0001",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE PLAN",
      *extra_eb_rows
    )
  end

  %w[I V U E].each do |info_code|
    define_method(:"test_restricting_eb_#{info_code}_blank_eb03_blocks_active_requested_service") do
      body = active_requested_service_plan_base("EB*#{info_code}*IND**MC")
      response = parse(body)

      refute response.active?
      assert_equal :service_type_not_confirmed, response.reason
    end

    define_method(:"test_restricting_eb_#{info_code}_health_plan_30_blocks_active_requested_service") do
      body = active_requested_service_plan_base("EB*#{info_code}*IND*30")
      response = parse(body)

      refute response.active?
      assert_equal :service_type_not_confirmed, response.reason
    end
  end

  def test_isa11_must_be_caret_when_isa_present_wrong_repetition_separator_raises
    body = Documents.wrap_envelope(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0001",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE PLAN",
      "EB*6*IND*#{SERVICE_TYPE}|35",
      repetition_separator: "|"
    )
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(body) }
  end

  def test_valid_isa_envelope_with_active_document_stays_active
    body = Documents.wrap_envelope(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0001",
      "REF*6P*GRP0001",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30^#{SERVICE_TYPE}*HM*EXAMPLE GOLD PLAN",
      "EB*B*IND*#{SERVICE_TYPE}****25*****Y"
    )
    response = parse(body)

    assert response.active?
    assert_nil response.reason
  end

  def test_inactive_status_with_plan_end_covering_date_of_service_is_conflicting_status
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0045",
      "EB*6*IND*#{SERVICE_TYPE}",
      "DTP*347*D8*20260630"
    )
    response = parse(body)

    refute response.active?
    assert_equal :conflicting_status, response.reason
  end

  def test_inactive_status_for_requested_service_with_subscriber_plan_dates_is_conflicting_status
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0046",
      "DTP*291*RD8*20260101-20261231",
      "EB*6*IND*#{SERVICE_TYPE}"
    )
    response = parse(body)

    refute response.active?
    assert_equal :conflicting_status, response.reason
  end

  def test_inactive_status_with_plan_dates_excluding_date_of_service_stays_inactive
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0047",
      "DTP*291*RD8*20250101-20251231",
      "EB*6*IND*#{SERVICE_TYPE}"
    )
    response = parse(body)

    refute response.active?
    assert_equal false, response.active
    assert_equal :determined, response.determination
    assert_nil response.reason
  end

  def test_second_se_trailer_raises_parse_error
    transaction = Documents.active_with_benefits.chomp("~").split("~")
    first_se_index = transaction.index { |segment| segment.start_with?("SE*") }
    through_first_se = transaction[0..first_se_index]
    second_se_count = through_first_se.size + 2
    source = (through_first_se + [ "MSG*X", "SE*#{second_se_count}*0001" ]).join("~") + "~"
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(source) }
  end

  def test_lowercase_aaa_segment_id_raises_parse_error
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0048",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE PLAN",
      "aaa*N**72"
    )
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(body) }
  end

  def test_lowercase_eb_segment_id_raises_parse_error
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0049",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE PLAN",
      "eb*6*IND*#{SERVICE_TYPE}"
    )
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(body) }
  end

  def test_eb_segment_id_with_trailing_space_raises_parse_error
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0050",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE PLAN",
      "EB *6*IND*#{SERVICE_TYPE}"
    )
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(body) }
  end

  def test_ins_not_subscriber_indicator_makes_ambiguous_subscriber
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0051",
      "INS*N*19",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE PLAN"
    )
    response = parse(body)

    refute response.active?
    assert_equal :ambiguous_subscriber, response.reason
  end

  def test_ins_non_self_relationship_makes_ambiguous_subscriber
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0052",
      "INS*Y*19",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE PLAN"
    )
    response = parse(body)

    refute response.active?
    assert_equal :ambiguous_subscriber, response.reason
  end

  def test_ins_self_subscriber_relationship_keeps_active_coverage
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0053",
      "INS*Y*18",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}*HM*EXAMPLE PLAN"
    )
    response = parse(body)

    assert response.active?
    assert_nil response.reason
  end

  # -- spec seat amendment 5 (gate round 3) ------------------------------------

  UTF8_BOM = "\uFEFF".freeze
  PARSE_ERROR_ECHO_FORBIDDEN = %w[EXAMPLEPATIENT ALPHA MBR0001].freeze

  def pipe_isa_envelope_with_health_plan_and_inactive_pipe_suffix
    Documents.wrap_envelope(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0001",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30*HM",
      "EB*6*IND*#{SERVICE_TYPE}|35",
      repetition_separator: "|"
    )
  end

  def test_utf8_bom_before_pipe_isa_envelope_raises_parse_error
    source = UTF8_BOM + pipe_isa_envelope_with_health_plan_and_inactive_pipe_suffix
    error = assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(source) }
    assert_match(/ISA11/, error.message)
  end

  {
    "form feed" => "\f",
    "vertical tab" => "\v",
    "no-break space" => "\u00A0",
    "nul byte" => "\0"
  }.each do |label, prefix|
    define_method(:"test_#{label.tr(' ', '_')}_before_envelope_raises_parse_error") do
      source = prefix + pipe_isa_envelope_with_health_plan_and_inactive_pipe_suffix
      assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(source) }
    end
  end

  def test_utf8_bom_before_valid_caret_isa_active_envelope_stays_active
    body = Documents.wrap_envelope(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0001",
      "REF*6P*GRP0001",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30^#{SERVICE_TYPE}*HM*EXAMPLE GOLD PLAN",
      "EB*B*IND*#{SERVICE_TYPE}****25*****Y"
    )
    response = parse(UTF8_BOM + body)

    assert response.active?
    assert_nil response.reason
  end

  def lowercase_al_requested_service_type_body
    Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0001",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30*HM",
      "EB*6*IND*AL"
    )
  end

  def test_lowercase_al_requested_service_type_raises_parse_error
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) do
      parse(lowercase_al_requested_service_type_body, service_type_code: "al")
    end
  end

  def test_three_digit_requested_service_type_raises_parse_error
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0001",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30*HM",
      "EB*6*IND*98"
    )
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) do
      parse(body, service_type_code: "098")
    end
  end

  def test_spaced_requested_service_type_raises_parse_error
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0001",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30*HM",
      "EB*6*IND*98"
    )
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) do
      parse(body, service_type_code: "9 8")
    end
  end

  def test_unknown_segment_parse_error_does_not_echo_271_content
    body = Documents.wrap(
      "MSG*SEE NOTE",
      "EXAMPLEPATIENT ALPHA MBR0001 DOB 19700101",
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0001",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}"
    )
    assert_parse_error_message_never_echoes_271_content(body)
  end

  def test_bad_benefit_amount_parse_error_does_not_echo_271_content
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0001",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}",
      "EB*B*IND*#{SERVICE_TYPE}****MBR0001X"
    )
    assert_parse_error_message_never_echoes_271_content(body)
  end

  def test_bad_dtp_range_parse_error_does_not_echo_271_content
    body = Documents.wrap(
      "NM1*IL*1*EXAMPLEPATIENT*ALPHA****MI*MBR0001",
      "DTP*291*RD8*MBR00010-20261231",
      "EB*1*IND*#{SERVICE_TYPE}"
    )
    assert_parse_error_message_never_echoes_271_content(body)
  end

  # -- spec seat continue round (eligibility #137) ----------------------------

  def test_late_subscriber_nm1_il_after_first_eb_is_ambiguous_subscriber
    body = Documents.wrap(
      "EB*1*IND*98",
      SPEC_SUBSCRIBER,
      "DTP*291*RD8*20260101-20261231"
    )
    response = parse_spec(body)

    assert_could_not_determine(response, :ambiguous_subscriber)
    assert_nil response.missing_service_type
  end

  def test_invalid_utf8_request_service_type_requested_service_type_predicate_is_false
    invalid = "\xFF".dup.force_encoding("UTF-8")
    refute Corvid::Rcm::Edi271Reader.requested_service_type?(invalid)
  end

  def test_utf16le_request_service_type_requested_service_type_predicate_is_false
    refute Corvid::Rcm::Edi271Reader.requested_service_type?("98".encode("UTF-16LE"))
  end

  def test_parse_with_invalid_utf8_service_type_raises_parse_error_not_argument_error
    invalid_code = "\xFF".dup.force_encoding("UTF-8")
    body = Documents.wrap(SPEC_SUBSCRIBER, "DTP*291*RD8*20260101-20261231", "EB*1*IND*98")
    error = assert_raises(Corvid::Rcm::Edi271Reader::ParseError) do
      parse_spec(body, service_type_code: invalid_code)
    end
    refute_instance_of ArgumentError, error
    refute_instance_of Encoding::CompatibilityError, error
  end

  def test_parse_with_utf16le_service_type_raises_parse_error
    body = Documents.wrap(SPEC_SUBSCRIBER, "DTP*291*RD8*20260101-20261231", "EB*1*IND*98")
    assert_raises(Corvid::Rcm::Edi271Reader::ParseError) do
      parse_spec(body, service_type_code: "98".encode("UTF-16LE"))
    end
  end

  def test_capitated_and_inactive_applicable_rows_yield_conflicting_status_for_health_plan
    body = Documents.wrap(
      SPEC_SUBSCRIBER,
      "EB*4*IND*30*HM",
      "DTP*291*RD8*20260101-20261231",
      "EB*6*IND*30",
      "DTP*291*RD8*20250101-20251231"
    )
    response = parse_spec(body, service_type_code: HEALTH_PLAN_SERVICE_TYPE)

    assert_could_not_determine(response, :conflicting_status)
    assert_nil response.missing_service_type
  end

  def test_active_and_capitated_rows_for_requested_service_yield_conflicting_status
    body = Documents.wrap(
      SPEC_SUBSCRIBER,
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*98",
      "EB*4*IND*98"
    )
    response = parse_spec(body)

    assert_could_not_determine(response, :conflicting_status)
  end

  def test_benefit_row_date_window_excludes_amounts_but_leaves_coverage_active
    body = Documents.wrap(
      SPEC_SUBSCRIBER,
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*98",
      "EB*C*IND*98****1500",
      "DTP*291*RD8*20250101-20251231"
    )
    response = parse_spec(body)

    assert response.active?
    assert_equal BigDecimal("1500"), response.benefits.find { |r| r[:info_code] == "C" }[:amount]
    assert_nil response.deductible
    assert_nil response.service_type_details[SERVICE_TYPE]&.[](:deductible)
    assert_equal Date.new(2026, 1, 1), response.coverage_start
    assert_equal Date.new(2026, 12, 31), response.coverage_end
  end

  def test_benefit_row_date_window_covering_date_of_service_reports_amount
    body = Documents.wrap(
      SPEC_SUBSCRIBER,
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*98",
      "EB*C*IND*98****1500",
      "DTP*291*RD8*20260101-20261231"
    )
    response = parse_spec(body)

    assert response.active?
    assert_equal BigDecimal("1500"), response.deductible
    assert_equal BigDecimal("1500"), response.service_type_details[SERVICE_TYPE][:deductible]
  end

  def test_blank_eb03_plan_level_active_is_service_type_not_listed_for_unlisted_request
    body = Documents.wrap(
      SPEC_SUBSCRIBER,
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND"
    )
    response = parse_spec(body)

    assert_could_not_determine(response, :service_type_not_listed)
    assert_equal SERVICE_TYPE, response.missing_service_type
  end

  def test_plan_level_inactive_is_service_type_not_listed_not_determined_inactive
    body = Documents.wrap(
      SPEC_SUBSCRIBER,
      "DTP*291*RD8*20250101-20251231",
      "EB*6*IND*30"
    )
    response = parse_spec(body)

    assert_could_not_determine(response, :service_type_not_listed)
    assert_equal SERVICE_TYPE, response.missing_service_type
    refute_equal false, response.active
  end

  def test_health_plan_request_with_listed_plan_level_status_is_active
    body = Documents.wrap(
      SPEC_SUBSCRIBER,
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30*HM*EXAMPLE PLAN"
    )
    response = parse_spec(body, service_type_code: HEALTH_PLAN_SERVICE_TYPE)

    assert response.active?
    assert_nil response.reason
    assert_nil response.missing_service_type
  end

  def test_open_ended_coverage_when_only_begin_date_stated
    body = Documents.wrap(
      SPEC_SUBSCRIBER,
      "DTP*346*D8*20260101",
      "EB*1*IND*98"
    )
    response = parse_spec(body)

    assert_could_not_determine(response, :open_ended_coverage)
    assert_nil response.missing_service_type
  end

  def test_inactive_without_dates_is_no_plan_dates
    body = Documents.wrap(SPEC_SUBSCRIBER, "EB*6*IND*98")
    response = parse_spec(body)

    assert_could_not_determine(response, :no_plan_dates)
  end

  def test_inactive_with_end_before_date_of_service_is_determined_inactive
    body = Documents.wrap(
      SPEC_SUBSCRIBER,
      "DTP*347*D8*20251231",
      "EB*6*IND*98"
    )
    response = parse_spec(body)

    refute response.active?
    assert_equal false, response.active
    assert_equal :determined, response.determination
    assert_nil response.reason
    assert_nil response.missing_service_type
  end

  def test_family_coverage_level_only_is_coverage_level_not_individual
    body = Documents.wrap(
      SPEC_SUBSCRIBER,
      "DTP*291*RD8*20260101-20261231",
      "EB*1*FAM*98"
    )
    response = parse_spec(body)

    assert_could_not_determine(response, :coverage_level_not_individual)
    assert_nil response.missing_service_type
  end

  def test_individual_active_and_family_inactive_is_conflicting_status
    body = Documents.wrap(
      SPEC_SUBSCRIBER,
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*98",
      "EB*6*FAM*98"
    )
    response = parse_spec(body)

    assert_could_not_determine(response, :conflicting_status)
  end

  def test_provider_restricted_alongside_active_coverage
    body = Documents.wrap(
      SPEC_SUBSCRIBER,
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*98",
      "EB*N*IND*98"
    )
    response = parse_spec(body)

    assert_could_not_determine(response, :provider_restricted)
    assert_nil response.copay
    assert_empty_benefit_surface(response)
  end

  def test_spend_down_alongside_active_coverage
    body = Documents.wrap(
      SPEC_SUBSCRIBER,
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*98",
      "EB*Y*IND*98"
    )
    response = parse_spec(body)

    assert_could_not_determine(response, :spend_down)
    assert_nil response.copay
    assert_empty_benefit_surface(response)
  end

  def test_plan_level_insurance_types_do_not_apply_to_unlisted_requested_service
    body = Documents.wrap(
      SPEC_SUBSCRIBER,
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*30*HM*EXAMPLE GOLD PLAN"
    )
    response = parse_spec(body)

    assert_could_not_determine(response, :service_type_not_listed)
    assert_empty response.insurance_types
    refute response.dual_eligible?
  end

  # -- spec seat gate round 5 (#137 / 271 reader) ----------------------------

  GATE5_SUBSCRIBER = "NM1*IL*1*SYNTH*ALPHA****MI*MBR0001"
  GATE5_ECHO_FORBIDDEN = %w[SYNTH ALPHA MBR0001 SYNTHNAME].freeze

  def gate5_body(*segments_after_subscriber)
    Documents.wrap(GATE5_SUBSCRIBER, *segments_after_subscriber)
  end

  def parse_gate5(source, **kwargs)
    parse(source, date_of_service: DATE_OF_SERVICE, **kwargs)
  end

  def test_gate5_fam_status_dates_do_not_confirm_ind_active_row
    body = gate5_body(
      "EB*1*FAM*#{SERVICE_TYPE}",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}"
    )
    response = parse_gate5(body)

    assert_could_not_determine(response, :no_plan_dates)
  end

  def test_gate5_fam_plan_dates_and_ind_begin_only_is_open_ended_coverage
    body = gate5_body(
      "EB*1*FAM*#{HEALTH_PLAN_SERVICE_TYPE}",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}",
      "DTP*346*D8*20260101"
    )
    response = parse_gate5(body)

    assert_could_not_determine(response, :open_ended_coverage)
  end

  def test_gate5_ind_health_plan_dates_do_not_confirm_requested_service_begin_only
    body = gate5_body(
      "EB*1*IND*#{HEALTH_PLAN_SERVICE_TYPE}",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}",
      "DTP*356*D8*20260301"
    )
    response = parse_gate5(body)

    assert_could_not_determine(response, :open_ended_coverage)
  end

  def test_gate5_fam_inactive_end_does_not_confirm_ind_inactive_row
    body = gate5_body(
      "EB*6*FAM*#{SERVICE_TYPE}",
      "DTP*347*D8*20251231",
      "EB*6*IND*#{SERVICE_TYPE}"
    )
    response = parse_gate5(body)

    assert_could_not_determine(response, :no_plan_dates)
  end

  def test_gate5_health_plan_inactive_end_does_not_confirm_requested_service_inactive
    body = gate5_body(
      "EB*6*IND*#{HEALTH_PLAN_SERVICE_TYPE}",
      "DTP*347*D8*20251231",
      "EB*6*IND*#{SERVICE_TYPE}"
    )
    response = parse_gate5(body)

    assert_could_not_determine(response, :no_plan_dates)
  end

  def test_gate5_subscriber_level_dates_still_confirm_active_ind_status
    body = gate5_body(
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}"
    )
    response = parse_gate5(body)

    assert response.active?
    assert_nil response.reason
  end

  def test_gate5_deciding_row_own_dates_still_confirm_active_ind_status
    body = gate5_body(
      "EB*1*IND*#{SERVICE_TYPE}",
      "DTP*291*RD8*20260101-20261231"
    )
    response = parse_gate5(body)

    assert response.active?
    assert_nil response.reason
  end

  def test_gate5_subscriber_level_end_before_dos_still_determined_inactive
    body = gate5_body(
      "DTP*347*D8*20251231",
      "EB*6*IND*#{SERVICE_TYPE}"
    )
    response = parse_gate5(body)

    refute response.active?
    assert_equal false, response.active
    assert_equal :determined, response.determination
    assert_nil response.reason
  end

  def test_gate5_deciding_row_own_end_before_dos_still_determined_inactive
    body = gate5_body(
      "EB*6*IND*#{SERVICE_TYPE}",
      "DTP*347*D8*20251231"
    )
    response = parse_gate5(body)

    refute response.active?
    assert_equal false, response.active
    assert_equal :determined, response.determination
    assert_nil response.reason
  end

  def test_gate5_other_status_row_dates_still_narrow_active_decision
    body = gate5_body(
      "DTP*291*RD8*20260101-20261231",
      "EB*1*FAM*#{SERVICE_TYPE}",
      "DTP*347*D8*20260301",
      "EB*1*IND*#{SERVICE_TYPE}"
    )
    response = parse_gate5(body)

    assert_could_not_determine(response, :date_of_service_outside_plan_dates)
  end

  def test_gate5_insurance_types_from_deciding_rows_only
    body = gate5_body(
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}*MA",
      "EB*1*FAM*#{SERVICE_TYPE}*MC"
    )
    response = parse_gate5(body)

    assert response.active?
    assert_equal [ "MA" ], response.insurance_types
    refute response.dual_eligible?
  end

  def test_gate5_late_subscriber_has_no_coverage_window
    body = Documents.wrap(
      "EB*1*IND*#{SERVICE_TYPE}",
      GATE5_SUBSCRIBER,
      "DTP*291*RD8*20260101-20261231"
    )
    response = parse_gate5(body)

    assert_could_not_determine(response, :ambiguous_subscriber)
    assert_nil response.coverage_start
    assert_nil response.coverage_end
  end

  def test_gate5_two_subscriber_document_has_no_coverage_window
    body = Documents.wrap(
      GATE5_SUBSCRIBER,
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{HEALTH_PLAN_SERVICE_TYPE}",
      "NM1*IL*1*SYNTH*BETA****MI*MBR0002",
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{HEALTH_PLAN_SERVICE_TYPE}"
    )
    response = parse_gate5(body)

    assert_could_not_determine(response, :ambiguous_subscriber)
    assert_nil response.coverage_start
    assert_nil response.coverage_end
  end

  def test_gate5_no_subscriber_document_has_no_coverage_window
    body = Documents.wrap(
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{HEALTH_PLAN_SERVICE_TYPE}"
    )
    response = parse_gate5(body)

    assert_could_not_determine(response, :no_subscriber)
    assert_nil response.coverage_start
    assert_nil response.coverage_end
  end

  def test_gate5_bad_eb_amount_token_parse_error_never_echoes_input
    body = gate5_body(
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}",
      "EB*B*IND*#{SERVICE_TYPE}****SYNTHNAME"
    )
    error = assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse_gate5(body) }
    assert_parse_error_never_echoes_forbidden_values(error, "SYNTHNAME")
  end

  def test_gate5_bad_eb08_percent_parse_error_never_echoes_input
    body = gate5_body(
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}",
      "EB*A*IND*#{SERVICE_TYPE}*****SYNTHNAME"
    )
    error = assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse_gate5(body) }
    assert_parse_error_never_echoes_forbidden_values(error, "SYNTHNAME")
  end

  def test_gate5_bad_d8_date_parse_error_never_echoes_input
    body = gate5_body(
      "DTP*347*D8*2026AB01",
      "EB*1*IND*#{SERVICE_TYPE}"
    )
    error = assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse_gate5(body) }
    assert_parse_error_never_echoes_forbidden_values(error, "2026AB01")
  end

  def test_gate5_reader_inspect_never_echoes_subscriber_or_raw_271
    body = gate5_body(
      "DTP*291*RD8*20260101-20261231",
      "EB*1*IND*#{SERVICE_TYPE}"
    )
    inspected = Corvid::Rcm::Edi271Reader.new(body).inspect

    GATE5_ECHO_FORBIDDEN.each do |fragment|
      refute_includes inspected, fragment
    end
    refute_includes inspected, body
  end

  private

  def parse_spec(source, service_type_code: SERVICE_TYPE, date_of_service: SPEC_DATE_OF_SERVICE)
    parse(source, service_type_code: service_type_code, date_of_service: date_of_service)
  end

  def assert_could_not_determine(response, reason)
    refute response.active?
    assert_nil response.active
    assert_equal :could_not_determine, response.determination
    assert_equal reason, response.reason
  end

  def assert_parse_error_message_never_echoes_271_content(source)
    error = assert_raises(Corvid::Rcm::Edi271Reader::ParseError) { parse(source) }
    PARSE_ERROR_ECHO_FORBIDDEN.each do |fragment|
      refute_includes error.message, fragment, error.message
    end
  end

  def assert_parse_error_never_echoes_forbidden_values(error, *forbidden)
    messages = []
    current = error
    while current
      messages << current.message
      current = current.cause
    end
    forbidden.each do |fragment|
      messages.each do |message|
        refute_includes message, fragment, message
      end
      refute_includes error.full_message, fragment, error.full_message
    end
  end

  def assert_empty_benefit_surface(response)
    assert_equal({}, response.service_type_details)
    assert_equal([], response.benefits)
  end
end
