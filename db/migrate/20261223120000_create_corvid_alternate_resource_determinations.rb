# frozen_string_literal: true

# corvid#1230: a payer determination recorded by staff when electronic
# eligibility verification returns no answer. Append-only history; the
# check row carries the current answer. Only a negative answer can be
# recorded, and only with a stated contact channel and a recorder.
class CreateCorvidAlternateResourceDeterminations < ActiveRecord::Migration[8.1]
  STATUSES = %w[not_enrolled denied].freeze
  SOURCES = %w[payer_phone_call written_denial payer_portal].freeze

  def change
    create_table :corvid_alternate_resource_determinations do |t|
      t.references :alternate_resource_check, null: false,
                    foreign_key: { to_table: :corvid_alternate_resource_checks },
                    index: { name: "idx_corvid_ar_determinations_check" }
      t.string :status, null: false
      t.string :source, null: false
      t.string :recorded_by_identifier, null: false
      t.datetime :recorded_at, null: false

      t.timestamps
    end

    add_check_constraint :corvid_alternate_resource_determinations,
      in_list("status", STATUSES),
      name: "corvid_ar_determinations_status_check"
    add_check_constraint :corvid_alternate_resource_determinations,
      in_list("source", SOURCES),
      name: "corvid_ar_determinations_source_check"
    add_check_constraint :corvid_alternate_resource_determinations,
      "btrim(recorded_by_identifier) <> ''",
      name: "corvid_ar_determinations_recorder_check"
  end

  private

  def in_list(column, values)
    quoted = values.map { |value| connection.quote(value) }.join(",")
    "#{column} IN (#{quoted})"
  end
end
