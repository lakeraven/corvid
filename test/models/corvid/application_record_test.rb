# frozen_string_literal: true

require "test_helper"

class Corvid::ApplicationRecordTest < ActiveSupport::TestCase
  MODELS_ROOT = Corvid::Engine.root.join("app/models/corvid")

  test "Corvid::ApplicationRecord is abstract and inherits ActiveRecord::Base directly" do
    base = Corvid.const_get(:ApplicationRecord) if Corvid.const_defined?(:ApplicationRecord, false)
    assert_equal "Corvid::ApplicationRecord", base&.name, "Corvid::ApplicationRecord must exist"
    return unless base

    assert_predicate base, :abstract_class?
    assert_equal ActiveRecord::Base, base.superclass
  end

  test "every Corvid ActiveRecord model inherits Corvid::ApplicationRecord" do
    model_files = Dir.glob(MODELS_ROOT.join("**", "*.rb"))
    assert_predicate model_files, :any?, "expected model files under #{MODELS_ROOT}"

    loaded_roots = model_files.map { |path| constant_name_for(path).constantize }

    expected_from_files = loaded_roots.flat_map { |root| ar_models_in_tree(root) }.uniq
    assert_predicate expected_from_files, :any?,
                     "expected ActiveRecord models under #{MODELS_ROOT}"

    examined = gather_corvid_ar_models(loaded_roots)
    missing = expected_from_files - examined
    assert_empty missing.map(&:name).sort,
                 "examined set must include every Corvid ActiveRecord model from model files; missing: #{missing.map(&:name).sort.join(', ')}"

    assert_empty offender_names(examined),
                 "each Corvid model must inherit Corvid::ApplicationRecord, not ActiveRecord::Base directly"
  end

  test "offender detection names a Corvid model that inherits ActiveRecord::Base directly" do
    stub = Class.new(ActiveRecord::Base)
    synthetic_name = "Corvid::SyntheticDirectBaseOffender"
    begin
      stub.define_singleton_method(:name) { synthetic_name }
      assert_equal [ synthetic_name ], offender_names([ stub ])
    ensure
      stub.singleton_class.remove_method(:name)
    end
  end

  private

  def constant_name_for(path)
    rel = Pathname.new(path).relative_path_from(MODELS_ROOT).to_s.delete_suffix(".rb")
    "Corvid::#{rel.camelize}"
  end

  def gather_corvid_ar_models(loaded_roots)
    classes = loaded_roots.flat_map { |root| ar_models_in_tree(root) }
    ActiveRecord::Base.descendants.each do |klass|
      classes << klass if klass.name&.start_with?("Corvid::") && corvid_ar_model?(klass)
    end
    classes.uniq
  end

  def offender_names(classes)
    classes.select { |klass| corvid_ar_model?(klass) && !inherits_application_record?(klass) }
           .map(&:name).sort
  end

  def ar_models_in_tree(constant)
    return [] unless constant.is_a?(Module)

    found = []
    found << constant if corvid_ar_model?(constant)

    constant.constants(false).each do |sym|
      found.concat(ar_models_in_tree(constant.const_get(sym)))
    end

    found.uniq
  end

  def corvid_ar_model?(klass)
    klass.is_a?(Class) && klass < ActiveRecord::Base && !klass.abstract_class?
  end

  def inherits_application_record?(klass)
    Corvid.const_defined?(:ApplicationRecord, false) && klass <= Corvid::ApplicationRecord
  end
end
