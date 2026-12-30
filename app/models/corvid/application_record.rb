# frozen_string_literal: true

module Corvid
  # Abstract parent of every Corvid model, so a host app can point Corvid's
  # records at a separate database (e.g. with connects_to) without touching
  # its own ::ApplicationRecord.
  class ApplicationRecord < ::ActiveRecord::Base
    self.abstract_class = true
  end
end
