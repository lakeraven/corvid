# frozen_string_literal: true

module Corvid
  # A payer determination recorded by staff when electronic eligibility
  # verification is silent (corvid#1230). Only a negative answer can be
  # recorded, always with the contact channel and the recorder. Rows are
  # append-only: the check carries the current answer, and a later
  # electronic verification supersedes it without removing this history.
  class AlternateResourceDetermination < ::ActiveRecord::Base
    self.table_name = "corvid_alternate_resource_determinations"

    # Same sets the Postgres CHECKs allow.
    STATUSES = %w[not_enrolled denied].freeze
    SOURCES = %w[payer_phone_call written_denial payer_portal].freeze

    belongs_to :alternate_resource_check, class_name: "Corvid::AlternateResourceCheck"

    validates :status, inclusion: { in: STATUSES }
    validates :source, inclusion: { in: SOURCES }
    validates :recorded_by_identifier, presence: true
    validates :recorded_at, presence: true

    def readonly?
      persisted? || super
    end
  end
end
