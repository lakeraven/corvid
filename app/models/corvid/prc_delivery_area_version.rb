# frozen_string_literal: true

module Corvid
  # A program's PRC delivery area, versioned by the counties in force on a
  # date of service (42 CFR 136.22). A stored version is immutable except
  # that an open-ended range may be closed once by setting expires_on, and
  # destroy is refused. Nil expires_on means the range has no end date.
  #
  # No other version for the same tenant and program may have an inclusive
  # range that intersects this one. A nil expires_on means unbounded. Two
  # ranges [a1, b1] and [a2, b2] intersect when a1 <= (b2 || ∞) and
  # a2 <= (b1 || ∞). That one check runs on create and on update. Another
  # tenant or another program is a different area.
  class PrcDeliveryAreaVersion < ::ActiveRecord::Base
    self.table_name = "corvid_prc_delivery_area_versions"

    include TenantScoped

    BASIS_KINDS = %w[cfr_136_22 federal_register_redesignation statutory_expansion].freeze
    FIPS = /\A\d{5}\z/
    MUTABLE_ON_UPDATE = %w[expires_on updated_at].freeze

    validates :program_identifier, :basis_citation, :recorded_by_identifier, presence: true
    validates :basis_kind, inclusion: { in: BASIS_KINDS }
    validates :effective_on, :county_fips_codes, presence: true
    validate :county_fips_codes_are_unique_fips
    validate :expires_on_on_or_after_effective_on
    validate :no_overlapping_version
    validate :only_expires_on_may_change, on: :update

    scope :effective_on_date, lambda { |date|
      where(effective_on: ..date).where("expires_on IS NULL OR expires_on >= ?", date)
    }

    before_destroy :reject_destroy

    private

    def county_fips_codes_are_unique_fips
      codes = raw_county_fips_codes
      return if codes.nil? || (codes.is_a?(Array) && codes.empty?)
      return if codes.is_a?(Array) && unique_fips_codes?(codes)

      errors.add(:county_fips_codes, "must be unique five-digit county FIPS codes")
    end

    # The assigned array, not the cast one, so a non-String element is
    # invalid instead of being stored as its string form. A row loaded
    # back from PostgreSQL may present the list as text; that list was
    # already checked and is read through the cast value.
    def raw_county_fips_codes
      raw = county_fips_codes_before_type_cast
      return raw if raw.is_a?(Array)
      return county_fips_codes if persisted? && changed.exclude?("county_fips_codes")

      raw
    end

    def unique_fips_codes?(codes)
      codes.all? { |code| code.is_a?(String) && FIPS.match?(code) } && codes.uniq.size == codes.size
    end

    def expires_on_on_or_after_effective_on
      return if expires_on.nil? || effective_on.nil? || expires_on >= effective_on

      errors.add(:expires_on, "must be on or after effective_on")
    end

    def no_overlapping_version
      return if program_identifier.blank? || effective_on.blank?
      return unless overlapping_sibling?

      errors.add(:base, "overlaps another version for this program")
    end

    # This range is [a1, b1] and the sibling is [a2, b2]. They intersect
    # when a1 <= (b2 || ∞) and a2 <= (b1 || ∞). A nil end skips that side's
    # comparison because the end is unbounded.
    def overlapping_sibling?
      scope = other_versions.where("expires_on IS NULL OR expires_on >= ?", effective_on)
      scope = scope.where(effective_on: ..expires_on) if expires_on
      scope.exists?
    end

    def other_versions
      scope = self.class.where(program_identifier: program_identifier)
      persisted? ? scope.where.not(id: id) : scope
    end

    def only_expires_on_may_change
      (changed - MUTABLE_ON_UPDATE).each do |attribute|
        errors.add(attribute, "cannot be changed")
      end
      return unless changed.include?("expires_on")
      return if expires_on_in_database.nil?

      errors.add(:expires_on, "can only be set once")
    end

    def reject_destroy
      errors.add(:base, "cannot be destroyed")
      throw :abort
    end
  end
end
