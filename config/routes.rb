# frozen_string_literal: true

Corvid::Engine.routes.draw do
  namespace :api do
    namespace :v1 do
      post "eligibility/check", to: "eligibility#check"
      post "ValueSet/$expand", to: "value_sets#expand"
      resources :decisions, only: [ :index, :show ]
      get "fhir/ConceptMap/$translate", to: "concept_map_translate#translate"
      post "fhir/ConceptMap/$translate", to: "concept_map_translate#translate"
    end
  end
end
