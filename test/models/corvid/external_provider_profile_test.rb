# frozen_string_literal: true

require "test_helper"

# corvid#921 (slice 1 of #153): an external provider (outside specialist) has its
# own profile, a principal class distinct from staff and patients, mapped from a
# federated OIDC identity (issuer + subject). No names or other free text (ADR 0003).
# Resolution fails closed and says whether it could not determine or determined no.
class Corvid::ExternalProviderProfileTest < ActiveSupport::TestCase
  TENANT = "tnt_921"
  OTHER_TENANT = "tnt_921_other"
  ISSUER = "https://idp.example.test/realm-a"
  OTHER_ISSUER = "https://idp.example.test/realm-b"
  SUBJECT = "sub-921-a7f3c2"
  OTHER_SUBJECT = "sub-921-b9e104"

  def build_profile(**attrs)
    Corvid::ExternalProviderProfile.new({ identity_issuer: ISSUER, identity_subject: SUBJECT }.merge(attrs))
  end

  def create_profile(tenant: TENANT, **attrs)
    with_tenant(tenant) { build_profile(**attrs).tap(&:save!) }
  end

  def resolve(tenant_identifier: TENANT, issuer: ISSUER, subject: SUBJECT)
    Corvid::ExternalProviderProfile.resolve(tenant_identifier: tenant_identifier, issuer: issuer, subject: subject)
  end

  def valid_with?(**attrs)
    with_tenant(TENANT) { build_profile(**attrs).valid? }
  end

  # Counts application SQL (not schema introspection or cached reads) run in the block.
  def count_queries
    count = 0
    callback = lambda do |*, payload|
      next if payload[:name] == "SCHEMA" || payload[:cached]

      count += 1
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    count
  end

  def assert_could_not_determine(resolution, reason)
    assert_instance_of Corvid::ExternalProviderProfile::Resolution, resolution
    assert_equal :could_not_determine, resolution.outcome
    assert_equal reason, resolution.reason
    assert_nil resolution.profile
    assert_equal false, resolution.found?
  end

  def assert_no_profile(resolution)
    assert_instance_of Corvid::ExternalProviderProfile::Resolution, resolution
    assert_equal :no_profile, resolution.outcome
    assert_equal :no_matching_profile, resolution.reason
    assert_nil resolution.profile
    assert_equal false, resolution.found?
  end

  MALFORMED_ISSUERS = {
    "nil" => nil,
    "empty" => "",
    "whitespace only" => "   ",
    "leading space" => " #{ISSUER}",
    "trailing space" => "#{ISSUER} ",
    "trailing newline" => "#{ISSUER}\n",
    "Integer" => 921,
    "Symbol" => :"https://idp.example.test/realm-a",
    "Array" => [ ISSUER ],
    "http scheme" => "http://idp.example.test/realm-a",
    "no scheme" => "idp.example.test/realm-a",
    "scheme only" => "https://",
    "upper-case scheme" => "HTTPS://idp.example.test/realm-a",
    "query" => "#{ISSUER}?tenant=a",
    "fragment" => "#{ISSUER}#frag",
    "inner whitespace" => "https://idp.example.test/realm a",
    "over 255 characters" => "https://#{"a" * 248}",
    "NUL inside" => "https://idp.example.test/\u0000x",
    "ESC inside" => "https://idp.example.test/\ex",
    "DEL inside" => "https://idp.example.test/\u007Fx",
    "invalid UTF-8" => "https://idp.example.test/\xFF".dup.force_encoding(Encoding::UTF_8),
    "non-ASCII host" => "https://idp.ex\u00E4mple.test/realm-a",
    "no-break space inside" => "https://idp.example.test/realm\u00A0a",
    "no host" => "https:///realm-a",
    "empty host with port" => "https://:8443/realm-a",
    "non-numeric port" => "https://idp.example.test:abc/realm-a",
    "port zero" => "https://idp.example.test:0/realm-a",
    "port above 65535" => "https://idp.example.test:65536/realm-a",
    "empty port" => "https://idp.example.test:/realm-a",
    "unparseable host" => "https://idp[example.test/realm-a",
    "userinfo" => "https://user@idp.example.test/realm-a"
  }.freeze

  MALFORMED_SUBJECTS = {
    "nil" => nil,
    "empty" => "",
    "whitespace only" => "   ",
    "leading space" => " #{SUBJECT}",
    "trailing space" => "#{SUBJECT} ",
    "newline inside" => "sub-921\nx",
    "NUL inside" => "sub-921\u0000x",
    "tab inside" => "sub-921\tx",
    "Integer" => 921,
    "Symbol" => :"sub-921-a7f3c2",
    "Array" => [ SUBJECT ],
    "over 255 characters" => "s" * 256,
    "invalid UTF-8" => "sub-921-\xFF".dup.force_encoding(Encoding::UTF_8),
    "no-break space only" => "\u00A0",
    "zero-width space inside" => "sub-921\u200Bx",
    "non-ASCII letter" => "sub-921-\u00E9",
    "binary-encoded invalid bytes" => "sub-921-\xFF".b
  }.freeze

  # -- schema -----------------------------------------------------------------

  test "table is corvid_external_provider_profiles with only identity columns" do
    assert_equal "corvid_external_provider_profiles", Corvid::ExternalProviderProfile.table_name
    expected = %w[id tenant_identifier identity_issuer identity_subject created_at updated_at]
    assert_equal expected.sort, Corvid::ExternalProviderProfile.column_names.sort
  end

  test "schema has the three identity columns and no name-like or identifier-token columns" do
    names = Corvid::ExternalProviderProfile.column_names
    %w[tenant_identifier identity_issuer identity_subject].each do |c|
      assert_includes names, c
    end
    %w[
      name provider_name organization_name email npi tax_id specialty
      patient_identifier practitioner_identifier
    ].each do |c|
      refute_includes names, c
    end
  end

  test "identity columns are NOT NULL" do
    cols = Corvid::ExternalProviderProfile.columns_hash
    %w[tenant_identifier identity_issuer identity_subject].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
  end

  test "unique index on tenant, issuer and subject" do
    indexes = ActiveRecord::Base.connection.indexes("corvid_external_provider_profiles")
    unique = indexes.select(&:unique).map(&:columns)
    assert_includes unique, %w[tenant_identifier identity_issuer identity_subject]
  end

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::ExternalProviderProfile.first
    end
  end

  # -- creating ---------------------------------------------------------------

  test "creates a profile with tenant taken from context" do
    profile = create_profile
    with_tenant(TENANT) do
      profile.reload
      assert_equal TENANT, profile.tenant_identifier
      assert_equal ISSUER, profile.identity_issuer
      assert_equal SUBJECT, profile.identity_subject
    end
  end

  # ADR 0002: every TenantScoped model fails loudly when no tenant context is set.
  test "building a profile without tenant context raises" do
    assert_raises(Corvid::MissingTenantContextError) { build_profile }
  end

  test "a profile with a blank tenant is invalid" do
    with_tenant(TENANT) do
      [ "", "   ", " #{TENANT} " ].each do |value|
        profile = build_profile(tenant_identifier: value)
        refute profile.valid?, "tenant_identifier #{value.inspect} should be invalid"
        assert profile.errors.key?(:tenant_identifier), "no tenant_identifier error for #{value.inspect}"
      end
    end
  end

  test "a profile with a control-character or non-String tenant is invalid and does not raise" do
    with_tenant(TENANT) do
      [ "tnt\u0000x", "tnt\nx", 921, :tnt_921,
        "tnt_921\xFF".dup.force_encoding(Encoding::UTF_8), "tnt_921\u00E9" ].each do |value|
        profile = build_profile(tenant_identifier: value)
        valid = begin
          profile.valid?
        rescue StandardError => e
          flunk "validating tenant_identifier #{value.inspect} raised #{e.class}: #{e.message}"
        end
        refute valid, "tenant_identifier #{value.inspect} should be invalid"
        assert profile.errors.key?(:tenant_identifier), "no tenant_identifier error for #{value.inspect}"
      end
    end
  end

  test "well-formed issuer with an explicit valid port is valid and resolves to exactly that issuer" do
    issuer = "https://idp.example.test:8443/realm-a"
    assert valid_with?(identity_issuer: issuer)
    profile = create_profile(identity_issuer: issuer)
    resolution = resolve(issuer: issuer)
    assert resolution.found?
    assert_equal profile.id, resolution.profile.id
    assert_equal issuer, resolution.profile.identity_issuer
  end

  test "well-formed issuer and subject at the length limits are valid" do
    assert valid_with?(identity_issuer: "https://#{"a" * 247}")
    assert valid_with?(identity_subject: "s" * 255)
    assert valid_with?(identity_subject: "s")
  end

  MALFORMED_ISSUERS.each do |label, value|
    test "issuer that is #{label} is invalid" do
      with_tenant(TENANT) do
        profile = build_profile(identity_issuer: value)
        refute profile.valid?
        assert profile.errors.key?(:identity_issuer)
      end
    end
  end

  MALFORMED_SUBJECTS.each do |label, value|
    test "subject that is #{label} is invalid" do
      with_tenant(TENANT) do
        profile = build_profile(identity_subject: value)
        refute profile.valid?
        assert profile.errors.key?(:identity_subject)
      end
    end
  end

  test "subject with an inner ASCII space and punctuation is valid and resolves" do
    subject = "sub 921|x~y"
    assert valid_with?(identity_subject: subject)
    profile = create_profile(identity_subject: subject)
    resolution = resolve(subject: subject)
    assert resolution.found?
    assert_equal profile.id, resolution.profile.id
  end

  test "same issuer and subject twice in one tenant is invalid" do
    create_profile
    with_tenant(TENANT) do
      refute build_profile.valid?
    end
  end

  test "database index rejects a duplicate saved without validation" do
    create_profile
    with_tenant(TENANT) do
      assert_raises(ActiveRecord::RecordNotUnique) do
        ActiveRecord::Base.transaction(requires_new: true) { build_profile.save(validate: false) }
      end
    end
  end

  test "database index rejects a duplicate bulk insert" do
    create_profile
    now = Time.current
    assert_raises(ActiveRecord::RecordNotUnique) do
      ActiveRecord::Base.transaction(requires_new: true) do
        Corvid::ExternalProviderProfile.unscoped.insert_all!([
          { tenant_identifier: TENANT, identity_issuer: ISSUER, identity_subject: SUBJECT,
            created_at: now, updated_at: now }
        ])
      end
    end
  end

  test "same issuer and subject in another tenant is allowed" do
    create_profile
    other = create_profile(tenant: OTHER_TENANT)
    assert other.persisted?
  end

  test "same subject under a different issuer in one tenant is allowed" do
    create_profile
    other = create_profile(identity_issuer: OTHER_ISSUER)
    assert other.persisted?
  end

  # -- resolve: found ---------------------------------------------------------

  test "known identity resolves to its profile" do
    profile = create_profile
    resolution = resolve
    assert_instance_of Corvid::ExternalProviderProfile::Resolution, resolution
    assert_equal :found, resolution.outcome
    assert resolution.found?
    assert_nil resolution.reason
    assert_instance_of Corvid::ExternalProviderProfile, resolution.profile
    assert_equal profile.id, resolution.profile.id
    assert_equal TENANT, resolution.profile.tenant_identifier
  end

  test "resolution is an immutable value" do
    create_profile
    resolution = resolve
    assert resolution.frozen?
    refute_respond_to resolution, :outcome=
    refute_respond_to resolution, :profile=
    refute_respond_to resolution, :reason=
  end

  test "resolves without any tenant context set" do
    create_profile
    assert_nil Corvid::TenantContext.current_tenant_identifier
    assert resolve.found?
  end

  test "explicit tenant wins over a different tenant context" do
    profile = create_profile
    with_tenant(OTHER_TENANT) do
      resolution = resolve(tenant_identifier: TENANT)
      assert resolution.found?
      assert_equal profile.id, resolution.profile.id
    end
  end

  test "resolve leaves an unset tenant context unset" do
    create_profile
    resolve
    resolve(subject: OTHER_SUBJECT)
    resolve(tenant_identifier: nil)
    assert_nil Corvid::TenantContext.current_tenant_identifier
  end

  test "resolve leaves a set tenant context as it found it" do
    create_profile
    with_tenant(OTHER_TENANT) do
      resolve
      resolve(subject: OTHER_SUBJECT)
      resolve(tenant_identifier: nil)
      assert_equal OTHER_TENANT, Corvid::TenantContext.current_tenant_identifier
    end
  end

  # -- resolve: determined no -------------------------------------------------

  test "well-formed identity with no profile is determined no" do
    assert_no_profile(resolve)
  end

  test "same subject from another issuer is determined no" do
    create_profile
    assert_no_profile(resolve(issuer: OTHER_ISSUER))
  end

  test "same issuer with another subject is determined no" do
    create_profile
    assert_no_profile(resolve(subject: OTHER_SUBJECT))
  end

  test "profile in another tenant is not found" do
    create_profile(tenant: OTHER_TENANT)
    assert_no_profile(resolve(tenant_identifier: TENANT))
  end

  test "profile in another tenant is not found even when context is that tenant" do
    create_profile(tenant: OTHER_TENANT)
    with_tenant(OTHER_TENANT) do
      assert_no_profile(resolve(tenant_identifier: TENANT))
    end
  end

  test "case variant of the subject does not match" do
    create_profile
    assert_no_profile(resolve(subject: SUBJECT.upcase))
  end

  test "case variant of the issuer host does not match" do
    create_profile
    assert_no_profile(resolve(issuer: "https://IDP.example.test/realm-a"))
  end

  test "issuer with a trailing slash does not match" do
    create_profile
    assert_no_profile(resolve(issuer: "#{ISSUER}/"))
  end

  test "issuer with an explicit default port does not match the issuer without one" do
    create_profile
    assert_no_profile(resolve(issuer: "https://idp.example.test:443/realm-a"))
  end

  # -- resolve: could not determine -------------------------------------------

  { "nil" => nil, "empty" => "", "whitespace only" => "  ", "padded" => " #{TENANT} ",
    "Symbol" => :tnt_921, "Integer" => 921,
    "NUL inside" => "tnt\u0000x", "newline inside" => "tnt\nx", "ESC inside" => "tnt\ex",
    "invalid UTF-8" => "tnt_921\xFF".dup.force_encoding(Encoding::UTF_8), "non-ASCII" => "tnt_921\u00E9",
    "zero-width space inside" => "tnt\u200B921" }.each do |label, value|
    test "tenant that is #{label} could not be determined and does not raise" do
      create_profile
      assert_could_not_determine(resolve(tenant_identifier: value), :missing_tenant)
    end
  end

  test "missing tenant does not fall back to the tenant context" do
    create_profile
    with_tenant(TENANT) do
      assert_could_not_determine(resolve(tenant_identifier: nil), :missing_tenant)
    end
  end

  MALFORMED_ISSUERS.each do |label, value|
    test "resolve with issuer that is #{label} could not be determined" do
      create_profile
      assert_could_not_determine(resolve(issuer: value), :invalid_issuer)
    end
  end

  MALFORMED_SUBJECTS.each do |label, value|
    test "resolve with subject that is #{label} could not be determined" do
      create_profile
      assert_could_not_determine(resolve(subject: value), :invalid_subject)
    end
  end

  test "issuer is checked before subject" do
    assert_could_not_determine(resolve(issuer: "http://idp.example.test", subject: ""), :invalid_issuer)
  end

  test "malformed input is refused without querying" do
    create_profile
    assert_equal 0, count_queries { resolve(issuer: "") }
    assert_equal 0, count_queries { resolve(subject: "") }
    assert_equal 0, count_queries { resolve(tenant_identifier: "") }
    assert_equal 0, count_queries { resolve(tenant_identifier: "tnt\u0000x") }
  end

  test "a row with a malformed issuer written without validation is never found" do
    issuer = "https:///realm-a"
    now = Time.current
    Corvid::ExternalProviderProfile.unscoped.insert_all!([
      { tenant_identifier: TENANT, identity_issuer: issuer, identity_subject: SUBJECT,
        created_at: now, updated_at: now }
    ])
    resolution = nil
    assert_equal 0, count_queries { resolution = resolve(issuer: issuer) }
    assert_could_not_determine(resolution, :invalid_issuer)
  end

  # -- no access and no staff/patient exposure --------------------------------

  test "a profile exposes no referral, patient, staff or access methods" do
    profile = create_profile
    %i[referrals prc_referrals patient_identifier practitioner_identifier staff? patient? can_access?].each do |m|
      refute_respond_to profile, m
    end
  end

  test "there is no lookup by subject alone" do
    refute_respond_to Corvid::ExternalProviderProfile, :resolve_subject
  end

  test "staff and patient lookups return nothing derived from a profile" do
    profile = create_profile
    [ ISSUER, SUBJECT, profile.id, profile.id.to_s ].each do |key|
      assert_nil Corvid.adapter.find_patient(key), "find_patient(#{key.inspect}) returned a record"
      assert_nil Corvid.adapter.find_practitioner(key), "find_practitioner(#{key.inspect}) returned a record"
    end
  end

  test "resolve returns only an ExternalProviderProfile or nil as its profile" do
    create_profile
    found = resolve.profile
    assert_kind_of Corvid::ExternalProviderProfile, found
    refute_kind_of Corvid::PatientReference, found
    refute_kind_of Corvid::PractitionerReference, found
    assert_nil resolve(subject: OTHER_SUBJECT).profile
  end
end
