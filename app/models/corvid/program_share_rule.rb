# frozen_string_literal: true

module Corvid
  # A configured, dated split of a program's paid amounts between the state
  # and the local share (#183). Shares are basis points (10000 = 100%), each
  # 0..10000, and the pair sums to exactly 10000. The window
  # [effective_on, effective_until] is inclusive at both ends.
  #
  # The absence of a rule is never a split: a report that finds no rule, or
  # cannot pick exactly one, reports the shares as could-not-determine. The
  # database enforces the same constraints (see the migration).
  class ProgramShareRule < ::ActiveRecord::Base
    self.table_name = "corvid_program_share_rules"

    include TenantScoped

    TOTAL_BASIS_POINTS = 10_000

    validates :tenant_identifier, presence: true
    validates :program_identifier, presence: true
    validates :state_share_basis_points, :local_share_basis_points,
              presence: true,
              numericality: { only_integer: true, greater_than_or_equal_to: 0,
                              less_than_or_equal_to: TOTAL_BASIS_POINTS }
    validates :effective_on, presence: true
    validates :effective_until, presence: true
    validate :basis_points_sum_to_total
    validate :window_does_not_run_backwards

    # True when the window spans all of [from, to], both inclusive.
    def covers?(from, to)
      effective_on <= from && effective_until >= to
    end

    private

    def basis_points_sum_to_total
      state = state_share_basis_points
      local = local_share_basis_points
      return unless state.is_a?(Integer) && local.is_a?(Integer)
      return if state + local == TOTAL_BASIS_POINTS

      errors.add(:base, "state and local basis points must sum to #{TOTAL_BASIS_POINTS}")
    end

    def window_does_not_run_backwards
      return unless effective_on && effective_until
      return if effective_until >= effective_on

      errors.add(:effective_until, "must be on or after effective_on")
    end
  end
end
