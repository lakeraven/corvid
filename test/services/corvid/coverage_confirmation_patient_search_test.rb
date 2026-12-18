# frozen_string_literal: true

require "test_helper"

# corvid#963: the patient path searches the adapter once per word of the
# name. Any search that does not answer with an Array, or raises, is a
# failed lookup, never a match.
class Corvid::CoverageConfirmationPatientSearchTest < ActiveSupport::TestCase
  TENANT = "tnt_963_search"
  DOB = Date.new(1980, 3, 14)

  # Answers the first word's search and fails the second.
  class SecondSearchFails
    def initialize(failure) = (@failure = failure)

    def search_patients(word)
      return [ { identifier: "pat_963_s", display_name: "Testy Quill", dob: DOB } ] if word == "Testy"
      raise "adapter down" if @failure == :raise

      nil
    end
  end

  # Records every query it is asked.
  class RecordingAdapter
    attr_reader :queries

    def initialize = (@queries = [])

    def search_patients(word)
      @queries << word
      []
    end
  end

  def confirm(adapter, name)
    Corvid::CoverageConfirmationService.new(tenant: TENANT, adapter: adapter).confirm(
      requested_by: "usr_963_clerk", requesting_organization: "org_963_facility",
      service_code: "SVC963", service_date: Date.new(2026, 7, 15),
      patient_name: name, date_of_birth: DOB
    )
  end

  [ :nil, :raise ].each do |failure|
    test "a later word's search answering #{failure} is lookup_failed" do
      result = confirm(SecondSearchFails.new(failure), "Testy Quill")

      assert_equal [ :could_not_determine, :lookup_failed ], [ result.answer, result.reason ]
    end
  end

  test "each distinct word is searched once and the full name is never sent" do
    adapter = RecordingAdapter.new

    result = confirm(adapter, "  Testy \t Quill  testy ")

    assert_equal %w[Testy Quill], adapter.queries
    assert_equal [ :could_not_determine, :no_record ], [ result.answer, result.reason ]
  end
end
