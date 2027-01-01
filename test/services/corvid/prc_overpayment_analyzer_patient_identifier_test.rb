# frozen_string_literal: true

require "test_helper"

class Corvid::PrcOverpaymentAnalyzerPatientIdentifierTest < ActiveSupport::TestCase
  RAW_DFN = "12345"
  TOKEN = "pt_analyzer_spec_token"

  test "parsed-only analyze leaves patient_identifier nil even when patient_dfn is present in source" do
    export = <<~PRC
      H^PRC_EXPORT^SEA^20010317^1
      O^OBL-2001-ANLZ-PARSE^#{RAW_DFN}^VEND-ANLZ^OFFICE_VISIT_EST^^A^200.00^180.00^20.00^0.00^2001
      T^1^1^0^180.00^0.00
    PRC
    report = Corvid::PrcReportParser.parse(export)
    obligation = report.obligations.first

    assert_equal RAW_DFN, obligation.patient_dfn
    assert_nil obligation.patient_identifier

    summary = Corvid::PrcOverpaymentAnalyzer.analyze(report)
    result = summary.results.first

    assert result.respond_to?(:patient_identifier)
    refute result.respond_to?(:patient_dfn), "Result should expose patient_identifier, not patient_dfn"
    assert_nil result.patient_identifier
  end

  test "analyze_obligation uses obligation patient_identifier when present on struct" do
    header = Corvid::PrcReportParser::Header.new(
      type: "PRC_EXPORT", facility: "SEA", export_date: Date.new(2001, 3, 17), version: "1"
    )
    obligation = Corvid::PrcReportParser::Obligation.new(
      obligation_id: "OBL-2001-ANLZ-TOK",
      patient_dfn: RAW_DFN,
      patient_identifier: TOKEN,
      vendor_id: "VEND-ANLZ",
      procedure_code: "OFFICE_VISIT_EST",
      service_date: nil,
      status: "A",
      billed_amount: 200.to_d,
      paid_amount: 180.to_d,
      savings: 20.to_d,
      balance: 0.to_d,
      fiscal_year: 2001
    )

    result = Corvid::PrcOverpaymentAnalyzer.analyze_obligation(obligation, header)
    assert_equal TOKEN, result.patient_identifier
    refute_equal RAW_DFN, result.patient_identifier
  end
end
