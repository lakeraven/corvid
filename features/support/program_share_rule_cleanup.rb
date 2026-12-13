# frozen_string_literal: true

# corvid_program_share_rules (issue #183) is not in env.rb's
# clean_corvid_tables!, and cucumber scenarios are not wrapped in
# transactions, so a rule left by one scenario would make the next one's rule
# ambiguous. Guarded like the other optional tables in env.rb so features that
# never touch the model are unaffected when it is absent.
def clean_corvid_program_share_rules!
  # const_defined? is true for a constant the autoloader has registered but
  # not yet loaded, and false while the model file does not exist.
  return unless Corvid.const_defined?(:ProgramShareRule, false)

  Corvid::ProgramShareRule.unscoped.delete_all
end

Before do
  clean_corvid_program_share_rules!
end

AfterAll do
  clean_corvid_program_share_rules!
end
