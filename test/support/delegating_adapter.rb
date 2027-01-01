# frozen_string_literal: true

# Base class for test adapter wrappers. Forwards the eligibility adapter
# surface to the wrapped adapter (@inner); subclasses override only the
# methods whose behaviour they change and may call super for the rest.
class DelegatingAdapter
  def initialize(inner)
    @inner = inner
  end

  def verify_eligibility(patient_identifier, resource_type)
    @inner.verify_eligibility(patient_identifier, resource_type)
  end

  def add_coverage(patient_identifier, attrs = {}, **extra)
    @inner.add_coverage(patient_identifier, attrs, **extra)
  end

  def add_patient(patient_identifier, **attrs)
    @inner.add_patient(patient_identifier, **attrs)
  end

  def find_patient(patient_identifier)
    @inner.find_patient(patient_identifier)
  end

  def get_coverages(patient_identifier)
    @inner.get_coverages(patient_identifier)
  end

  def respond_to_missing?(method, include_private = false)
    @inner.respond_to?(method, include_private) || super
  end

  def method_missing(method, *args, **kwargs, &block)
    @inner.public_send(method, *args, **kwargs, &block)
  end
end
