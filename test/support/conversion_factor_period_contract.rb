# frozen_string_literal: true

# Shared contract for mid-year conversion-factor periods (#352), run
# against both Corvid::OppsConversionFactor and Corvid::AscConversionFactor.
# The including test class defines `cf_model`, returning the model class.
#
# Payment arithmetic (hard surface). A date of service must resolve to
# exactly one conversion factor row. A gap or an overlap between
# effective periods means "could not price", never a guess and never a
# fallback to NATIONAL or to the year's other value.
#
# All rates here are synthetic (50.0000 / 40.0000 / 45.0000), not CMS figures.
module ConversionFactorPeriodContract
  CY = 2026

  def self.included(base)
    base.class_eval do
      # -- Schema ------------------------------------------------------------

      test "table has nullable effective_date and end_date date columns" do
        %w[effective_date end_date].each do |name|
          column = cf_model.columns_hash[name]
          refute_nil column, "#{cf_model.table_name} must have a #{name} column"
          assert_equal :date, column.type, "#{name} must be a date column"
          assert column.null, "#{name} must be nullable (nil = open-ended within the year)"
        end
      end

      test "unique index is (calendar_year, locality, effective_date) with NULLS NOT DISTINCT" do
        indexes = cf_model.connection.indexes(cf_model.table_name)
        old = indexes.find { |i| i.unique && i.columns == %w[calendar_year locality] }
        assert_nil old, "the old unique index on (calendar_year, locality) must be replaced"

        new_index = indexes.find do |i|
          i.unique && i.columns == %w[calendar_year locality effective_date]
        end
        refute_nil new_index, "expected a unique index on (calendar_year, locality, effective_date)"
        assert new_index.nulls_not_distinct,
               "the index must be NULLS NOT DISTINCT so two whole-year rows still collide"
      end

      # -- DB uniqueness -----------------------------------------------------

      test "database rejects two whole-year rows for the same year and locality via insert_all!" do
        now = Time.current
        row = {
          calendar_year: CY, locality: "NATIONAL", conversion_factor: 50.0,
          wage_index: 1.0, effective_date: nil, end_date: nil,
          created_at: now, updated_at: now
        }
        assert_raises(ActiveRecord::RecordNotUnique) do
          cf_model.insert_all!([ row, row.merge(conversion_factor: 40.0) ])
        end
      end

      test "database rejects a second whole-year row via save(validate: false)" do
        cf_model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 50.0,
                         effective_date: nil, end_date: nil)
        dup = cf_model.new(calendar_year: CY, locality: "NATIONAL", conversion_factor: 40.0,
                           effective_date: nil, end_date: nil)
        assert_raises(ActiveRecord::RecordNotUnique) { dup.save(validate: false) }
      end

      test "database rejects two rows with the same non-nil effective_date" do
        cf_model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 50.0,
                         effective_date: Date.new(CY, 7, 1))
        dup = cf_model.new(calendar_year: CY, locality: "NATIONAL", conversion_factor: 40.0,
                           effective_date: Date.new(CY, 7, 1))
        assert_raises(ActiveRecord::RecordNotUnique) { dup.save(validate: false) }
      end

      test "database accepts two rows for the same year and locality with different effective_date" do
        seed_two_periods!
        assert_equal 2, cf_model.where(calendar_year: CY, locality: "NATIONAL").count
      end

      # -- Validations -------------------------------------------------------

      test "a whole-year row (both dates nil) is valid" do
        assert build_cf(effective_date: nil, end_date: nil).valid?
      end

      test "a period inside the calendar year is valid" do
        assert build_cf(effective_date: Date.new(CY, 1, 1), end_date: Date.new(CY, 6, 30)).valid?
        assert build_cf(effective_date: Date.new(CY, 7, 1), end_date: Date.new(CY, 12, 31)).valid?
        assert build_cf(effective_date: Date.new(CY, 7, 1), end_date: nil).valid?
        assert build_cf(effective_date: nil, end_date: Date.new(CY, 6, 30)).valid?
      end

      test "a single-day period (end_date equal to effective_date) is valid" do
        assert build_cf(effective_date: Date.new(CY, 7, 1), end_date: Date.new(CY, 7, 1)).valid?
      end

      test "effective_date outside calendar_year is invalid" do
        refute build_cf(effective_date: Date.new(CY - 1, 12, 31)).valid?
        refute build_cf(effective_date: Date.new(CY + 1, 1, 1)).valid?
      end

      test "end_date outside calendar_year is invalid" do
        refute build_cf(end_date: Date.new(CY + 1, 1, 1)).valid?
        refute build_cf(end_date: Date.new(CY - 1, 12, 31)).valid?
      end

      test "end_date before effective_date is invalid" do
        refute build_cf(effective_date: Date.new(CY, 7, 1), end_date: Date.new(CY, 6, 30)).valid?
      end

      # -- resolve -----------------------------------------------------------

      test "resolve finds the whole-year row for any date in the year" do
        row = cf_model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 50.0)
        [ Date.new(CY, 1, 1), Date.new(CY, 6, 30), Date.new(CY, 12, 31) ].each do |on|
          res = cf_model.resolve(calendar_year: CY, locality: "NATIONAL", on: on)
          assert_equal :found, res.status, "on=#{on}"
          assert_equal row, res.row, "on=#{on}"
        end
      end

      test "resolve picks the period covering the date at the Jun 30 / Jul 1 boundary" do
        first, second = seed_two_periods!
        res = cf_model.resolve(calendar_year: CY, locality: "NATIONAL", on: Date.new(CY, 6, 30))
        assert_equal :found, res.status
        assert_equal first, res.row

        res = cf_model.resolve(calendar_year: CY, locality: "NATIONAL", on: Date.new(CY, 7, 1))
        assert_equal :found, res.status
        assert_equal second, res.row
      end

      test "resolve treats nil effective_date as Jan 1 and nil end_date as Dec 31" do
        first = cf_model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 50.0,
                                 effective_date: nil, end_date: Date.new(CY, 6, 30))
        second = cf_model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 40.0,
                                  effective_date: Date.new(CY, 7, 1), end_date: nil)
        assert_equal first,
                     cf_model.resolve(calendar_year: CY, locality: "NATIONAL", on: Date.new(CY, 1, 1)).row
        assert_equal second,
                     cf_model.resolve(calendar_year: CY, locality: "NATIONAL", on: Date.new(CY, 12, 31)).row
      end

      test "resolve prefers the requested locality when it has a covering row" do
        cf_model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 50.0)
        local = cf_model.create!(calendar_year: CY, locality: "01", conversion_factor: 45.0)
        res = cf_model.resolve(calendar_year: CY, locality: "01", on: Date.new(CY, 3, 1))
        assert_equal :found, res.status
        assert_equal local, res.row
      end

      test "resolve falls back to NATIONAL when the requested locality has no rows for the year" do
        national = cf_model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 50.0)
        res = cf_model.resolve(calendar_year: CY, locality: "01", on: Date.new(CY, 3, 1))
        assert_equal :found, res.status
        assert_equal national, res.row
      end

      test "resolve returns :not_loaded when neither the locality nor NATIONAL has rows for the year" do
        cf_model.create!(calendar_year: CY - 1, locality: "NATIONAL", conversion_factor: 50.0)
        cf_model.create!(calendar_year: CY, locality: "05", conversion_factor: 45.0)
        res = cf_model.resolve(calendar_year: CY, locality: "01", on: Date.new(CY, 3, 1))
        assert_equal :not_loaded, res.status
        assert_nil res.row
      end

      test "resolve returns :unresolved for a date in a gap between periods" do
        cf_model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 50.0,
                         effective_date: Date.new(CY, 1, 1), end_date: Date.new(CY, 6, 30))
        cf_model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 40.0,
                         effective_date: Date.new(CY, 8, 1), end_date: Date.new(CY, 12, 31))
        res = cf_model.resolve(calendar_year: CY, locality: "NATIONAL", on: Date.new(CY, 7, 15))
        assert_equal :unresolved, res.status, "a gap is 'could not determine', never a guess"
        assert_nil res.row
      end

      test "resolve returns :unresolved for a date after the last period ends" do
        cf_model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 50.0,
                         effective_date: Date.new(CY, 1, 1), end_date: Date.new(CY, 6, 30))
        res = cf_model.resolve(calendar_year: CY, locality: "NATIONAL", on: Date.new(CY, 7, 1))
        assert_equal :unresolved, res.status,
                     "the year's other value must not be borrowed for an uncovered date"
        assert_nil res.row
      end

      test "resolve returns :unresolved when two periods overlap the date" do
        cf_model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 50.0,
                         effective_date: Date.new(CY, 1, 1), end_date: Date.new(CY, 7, 31))
        cf_model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 40.0,
                         effective_date: Date.new(CY, 7, 1), end_date: Date.new(CY, 12, 31))
        res = cf_model.resolve(calendar_year: CY, locality: "NATIONAL", on: Date.new(CY, 7, 15))
        assert_equal :unresolved, res.status, "an overlap is ambiguous, never a pick"
        assert_nil res.row

        # Outside the overlap each period still resolves.
        assert_equal :found,
                     cf_model.resolve(calendar_year: CY, locality: "NATIONAL", on: Date.new(CY, 6, 30)).status
        assert_equal :found,
                     cf_model.resolve(calendar_year: CY, locality: "NATIONAL", on: Date.new(CY, 8, 1)).status
      end

      test "resolve does not fall back to NATIONAL when the locality has rows that miss the date" do
        cf_model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 50.0)
        cf_model.create!(calendar_year: CY, locality: "01", conversion_factor: 45.0,
                         effective_date: Date.new(CY, 1, 1), end_date: Date.new(CY, 6, 30))
        res = cf_model.resolve(calendar_year: CY, locality: "01", on: Date.new(CY, 9, 1))
        assert_equal :unresolved, res.status,
                     "locality has rows for the year; a gap there must not borrow NATIONAL"
        assert_nil res.row
      end

      test "resolve ignores rows from another calendar year" do
        cf_model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 50.0)
        res = cf_model.resolve(calendar_year: CY + 1, locality: "NATIONAL", on: Date.new(CY + 1, 3, 1))
        assert_equal :not_loaded, res.status
        assert_nil res.row
      end

      # -- Round 3: rows whose bounds leave their calendar year ------------
      # Validation stops these rows, but insert_all! bypasses it. A row
      # whose effective_date or end_date lies outside its calendar_year is
      # malformed and covers no date at all; and no row covers a date
      # whose year differs from its calendar_year.

      test "covers? is false for a date outside calendar_year reached only by an out-of-year end_date" do
        row = insert_unvalidated_cf!(effective_date: nil, end_date: Date.new(2032, 1, 5))
        refute row.covers?(Date.new(2032, 1, 3)), "a 2031 row must not cover a 2032 date"
      end

      test "covers? is false for a date outside calendar_year reached only by an out-of-year effective_date" do
        row = insert_unvalidated_cf!(effective_date: Date.new(2030, 5, 5), end_date: nil)
        refute row.covers?(Date.new(2030, 6, 1)), "a 2031 row must not cover a 2030 date"
      end

      test "a row with an effective_date before its calendar_year covers no date at all" do
        row = insert_unvalidated_cf!(effective_date: Date.new(2030, 5, 5), end_date: nil)
        [ Date.new(2031, 1, 3), Date.new(2031, 7, 1), Date.new(2031, 12, 31) ].each do |on|
          refute row.covers?(on), "malformed row must not cover #{on}"
        end
      end

      test "a row with an end_date after its calendar_year covers no date at all" do
        row = insert_unvalidated_cf!(effective_date: nil, end_date: Date.new(2032, 1, 5))
        [ Date.new(2031, 1, 3), Date.new(2031, 7, 1), Date.new(2031, 12, 31) ].each do |on|
          refute row.covers?(on), "malformed row must not cover #{on}"
        end
      end

      test "resolve is :unresolved when the only row has an effective_date before its calendar_year" do
        insert_unvalidated_cf!(effective_date: Date.new(2030, 5, 5), end_date: nil)
        res = cf_model.resolve(calendar_year: 2031, locality: "NATIONAL", on: Date.new(2031, 1, 3))
        assert_equal :unresolved, res.status, "rows exist but none is valid: could not determine"
        assert_nil res.row
      end

      test "resolve is :unresolved when the only row has an end_date after its calendar_year" do
        insert_unvalidated_cf!(effective_date: nil, end_date: Date.new(2032, 1, 5))
        res = cf_model.resolve(calendar_year: 2031, locality: "NATIONAL", on: Date.new(2031, 1, 3))
        assert_equal :unresolved, res.status, "rows exist but none is valid: could not determine"
        assert_nil res.row
      end
    end
  end

  private

  def build_cf(**attrs)
    cf_model.new({ calendar_year: CY, locality: "NATIONAL", conversion_factor: 50.0,
                   wage_index: 1.0 }.merge(attrs))
  end

  def seed_two_periods!(locality: "NATIONAL")
    first = cf_model.create!(calendar_year: CY, locality: locality, conversion_factor: 50.0,
                             effective_date: Date.new(CY, 1, 1), end_date: Date.new(CY, 6, 30))
    second = cf_model.create!(calendar_year: CY, locality: locality, conversion_factor: 40.0,
                              effective_date: Date.new(CY, 7, 1), end_date: Date.new(CY, 12, 31))
    [ first, second ]
  end

  # Inserts a 2031 NATIONAL row without validation, as a bulk load could.
  def insert_unvalidated_cf!(effective_date:, end_date:)
    now = Time.current
    cf_model.insert_all!([ {
      calendar_year: 2031, locality: "NATIONAL", conversion_factor: 50.0, wage_index: 1.0,
      effective_date: effective_date, end_date: end_date, created_at: now, updated_at: now
    } ])
    cf_model.find_by!(calendar_year: 2031, locality: "NATIONAL")
  end
end
