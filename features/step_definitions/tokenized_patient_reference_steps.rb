# frozen_string_literal: true

TOKENIZED_PRC_EXPORT_DATE = "20010317"
TOKENIZED_PRC_SKIPPED_COLUMNS = %w[
  id created_at updated_at imported_at received_at generated_at recorded_at
  synced_at submitted_at processed_at completed_at deleted_at locked_at
  published_at expires_at effective_at resolved_at closed_at opened_at
].freeze

Before("@tokenized_patient_reference") do
  @tokenized_prc_adapter = Corvid::Adapters::MockAdapter.new
  Corvid.configure { |c| c.adapter = @tokenized_prc_adapter }
end

Given(/^tokenized PRC tenant "([^"]+)"$/) do |tenant|
  @tokenized_prc_tenant = tenant
  Corvid::TenantContext.with_tenant(tenant) { nil }
end

Given(/^the vault resolves RPMS patient number "([^"]+)" for facility "([^"]+)"$/) do |dfn, facility|
  @tokenized_prc_facility = facility
  @tokenized_prc_resolvable_dfn = dfn
  adapter = @tokenized_prc_adapter || Corvid.adapter
  Corvid::TenantContext.with_tenant(@tokenized_prc_tenant) do
    @tokenized_prc_expected_token = adapter.resolve_patient(facility: facility, local_id: dfn)
  end
end

Given(/^the vault cannot resolve RPMS patient number "([^"]+)"$/) do |dfn|
  adapter = @tokenized_prc_adapter || Corvid.adapter
  adapter.mark_unresolvable(dfn)
  @tokenized_prc_unresolvable_dfn = dfn
end

Given(/^Corvid has no vault adapter configured for tokenized PRC import$/) do
  Corvid.configure { |c| c.adapter = nil }
  @tokenized_prc_adapter = nil
end

When(/^I import a tokenized-patient PRC export for obligation "([^"]+)" with patient number "([^"]+)"$/) do |obligation_id, patient_number|
  @tokenized_prc_last_obligation_id = obligation_id
  export = <<~PRC
    H^PRC_EXPORT^#{@tokenized_prc_facility || "SEA"}^#{TOKENIZED_PRC_EXPORT_DATE}^1
    O^#{obligation_id}^#{patient_number}^VEND-FEAT-01^OFFICE_VISIT_EST^#{TOKENIZED_PRC_EXPORT_DATE}^A^200.00^180.00^20.00^0.00^2001
    T^1^1^0^180.00^0.00
  PRC

  Corvid::TenantContext.with_tenant(@tokenized_prc_tenant) do
    @tokenized_prc_import_result = Corvid::PrcImporter.import(
      export,
      source_file: "tokenized_feat.prc",
      adapter: @tokenized_prc_adapter || Corvid.adapter
    )
  end
end

When(/^I attempt a tokenized-patient PRC import for obligation "([^"]+)" with patient number "([^"]+)"$/) do |obligation_id, patient_number|
  @tokenized_prc_last_obligation_id = obligation_id
  export = <<~PRC
    H^PRC_EXPORT^SEA^#{TOKENIZED_PRC_EXPORT_DATE}^1
    O^#{obligation_id}^#{patient_number}^VEND-FEAT-01^OFFICE_VISIT_EST^#{TOKENIZED_PRC_EXPORT_DATE}^A^200.00^180.00^20.00^0.00^2001
    T^1^1^0^180.00^0.00
  PRC

  @tokenized_prc_import_error = nil
  Corvid::TenantContext.with_tenant(@tokenized_prc_tenant) do
    @tokenized_prc_import_result = Corvid::PrcImporter.import(
      export,
      source_file: "tokenized_feat_no_vault.prc",
      adapter: @tokenized_prc_adapter
    )
  rescue StandardError => e
    @tokenized_prc_import_error = e
  end
end

Then(/^stored PRC obligation "([^"]+)" has patient_identifier starting with "pt_"$/) do |obligation_id|
  Corvid::TenantContext.with_tenant(@tokenized_prc_tenant) do
    obligation = Corvid::PrcObligation.find_by!(obligation_id: obligation_id)
    assert obligation.patient_identifier.to_s.start_with?("pt_"),
           "expected pt_ token, got #{obligation.patient_identifier.inspect}"
  end
end

Then(/^stored PRC obligation "([^"]+)" has a blank patient_identifier$/) do |obligation_id|
  Corvid::TenantContext.with_tenant(@tokenized_prc_tenant) do
    obligation = Corvid::PrcObligation.find_by!(obligation_id: obligation_id)
    assert_predicate obligation.patient_identifier.to_s.strip, :blank?
  end
end

Then(/^no corvid database table contains the literal patient number "([^"]+)"$/) do |literal|
  conn = ActiveRecord::Base.connection
  conn.tables.grep(/\Acorvid_/).sort.each do |table|
    ActiveRecord::Base.connection.columns(table).each do |column|
      name = column.name
      next if TOKENIZED_PRC_SKIPPED_COLUMNS.include?(name)
      next if name.end_with?("_at")
      next if name.end_with?("_id") && column.type == :integer

      conn.select_rows("SELECT #{conn.quote_column_name(name)} FROM #{conn.quote_table_name(table)}").each do |(value)|
        next if value.nil?

        str = value.to_s
        refute_includes str, literal,
                        "expected no #{literal.inspect} in #{table}.#{name}, got #{str.inspect}"
      end
    end
  end
end

Then(/^the tokenized PRC import report counts (\d+) unresolved patient$/) do |count|
  assert_equal count.to_i, @tokenized_prc_import_result.fetch(:unresolved_patients)
end

Then(/^the tokenized PRC import is refused with reason containing "([^"]+)"$/) do |fragment|
  assert_instance_of Corvid::PrcImporter::NoVaultError, @tokenized_prc_import_error
  assert_includes @tokenized_prc_import_error.message, fragment
end

Then(/^no PRC obligations were persisted for tokenized PRC import$/) do
  assert_equal 0, Corvid::PrcObligation.unscoped.count
end
