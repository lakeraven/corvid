# PRC policy parameters

This is the first slice of #93. It makes the emergency notification window
configurable. The engine ships today's value, 72 hours. Which value a state
sets is a policy decision for that state.

## Audit (issue #93)

Hard-coded policy values in the eligibility ruleset, the prior-authorization
service, the committee eligibility policy, and the referral notification
grace period, plus the settings that are already configurable. "Today's
value" is what the code does now.

| Value | Where | Today's value | Configurable after this PR |
| --- | --- | --- | --- |
| `VALID_SERVICE_AREAS` | `app/rulesets/corvid/prc_eligibility_ruleset.rb` | Anchorage, Fairbanks, Juneau, Bethel, Nome, Barrow, Sitka, Ketchikan | no |
| `CLINICAL_KEYWORDS` | `app/rulesets/corvid/prc_eligibility_ruleset.rb` | chest, pain, cardiac, surgery, fracture, injury, urgent, severe, chronic, failed, treatment. `%w` splits on spaces, so each word is its own keyword. | no |
| `VALID_COVERAGE_TYPES` | `app/rulesets/corvid/prc_eligibility_ruleset.rb` | `IHS`, `Medicare/IHS`, `Private Insurance/IHS`, `Medicaid/IHS` | no |
| Enrollment-number format | `PrcEligibilityRuleset#is_tribally_enrolled` in `app/rulesets/corvid/prc_eligibility_ruleset.rb` | `/^[A-Z]+-\d+$/` | no |
| Urgency keyword lists | `PrcEligibilityRuleset#urgency_appropriate` in `app/rulesets/corvid/prc_eligibility_ruleset.rb` | `:emergent` matches when the reason includes `emergent`, `chest pain`, or `severe`. `:urgent` matches when the reason includes `urgent`, `chest pain`, or `cardiac`. `:routine` is accepted when clinical justification already passed, with no keyword list. Any other urgency is refused. | no |
| `COST_THRESHOLD` | `app/services/corvid/prior_authorization_service.rb` | `50_000.00`. Committee review is required when the committee flag is set or the estimated cost is at least this amount. | no |
| `DEFAULT_THRESHOLD` | `app/models/corvid/committee_eligibility_policy.rb` | `BigDecimal("50000")`. Default committee cost threshold. A second committee cost threshold, independent of `PriorAuthorizationService::COST_THRESHOLD`. Not configurable by this PR. | no |
| `HIGH_PRIORITY_MINIMUM` | `app/models/corvid/committee_eligibility_policy.rb` | `3`. `high_priority?` is true when medical priority is present and at least 3. | no |
| `site_threshold` | `app/models/corvid/committee_eligibility_policy.rb` | `adapter.get_site_params&.dig(:committee_threshold)&.to_d \|\| DEFAULT_THRESHOLD`, with default adapter `Corvid.adapter`. Site param `committee_threshold` with a silent fallback to `DEFAULT_THRESHOLD`. A second committee cost threshold, independent of `PriorAuthorizationService::COST_THRESHOLD`. Not configurable by this PR. | no |
| `NOTIFICATION_WINDOW_HOURS` | `app/services/corvid/prior_authorization_service.rb` | `72`, defined by `Corvid::Configuration::DEFAULT_PRC_POLICY_PARAMETERS["notification_window_hours"]`. `PriorAuthorizationService.check` reads `prc_policy_parameters` and uses that window. | yes |
| `notification_grace_period` | `app/models/corvid/prc_referral.rb` | `Corvid.adapter.get_site_params&.dig(:notification_grace_period) \|\| 72`. `PrcReferral#notification_grace_period` (site param with `\|\| 72`) is a separate setting from `notification_window_hours`, so a host that configures one does not change the other. When the site param is missing, this silently falls back to 72. That fallback is unchanged and is follow-up work. | no |
| `alternate_resource_check_max_age` | `lib/corvid/configuration.rb` | `medicaid` is 30 days. The other types are 90 days: `medicare_a`, `medicare_b`, `medicare_d`, `va_benefits`, `private_insurance`, `workers_comp`, `auto_insurance`, `liability_coverage`, `state_program`, `tribal_program`, `charity_care`. | yes |
| `StateMedicaidRules` | `lib/corvid/state_medicaid_rules.rb` | The engine ships no states. A host registers expansion, eligibility groups (renewal months, retroactive coverage months, work requirement), and work-requirement programs. An unregistered state is `NotConfigured` and fails closed. | yes |
| `policy_template_overrides` | `lib/corvid/configuration.rb` | `{}`. The shipped `prc_authorization_expiry` citation block is a placeholder (`status: placeholder`, `text` null, `cfr_sections` empty). A host fills it per tenant. See `docs/prc_policy_templates.md`. | yes |

## Configuring a parameter

In an initializer:

```ruby
Corvid.configure do |c|
  c.prc_policy_parameters = { "notification_window_hours" => 72 }
end
```

From a YAML file:

```ruby
c.prc_policy_parameters = YAML.safe_load_file(Rails.root.join("config/corvid/prc_policy.yml"))
```

`config/corvid/prc_policy.yml`:

```yaml
notification_window_hours: 72
```

`YAML.safe_load_file` raises its own errors (a missing file, a syntax
error) before the setter runs. A host must not rescue those, or the engine
keeps the shipped default. A duplicate key keeps the last value. A
leading-zero number like `0140` is read as octal (96) and accepted, so
write plain decimal integers.

Symbol keys are accepted and stored as strings. The stored hash is frozen.

Validation, in order:

- The value must be a Hash (`Hash === value`). Anything else raises `Corvid::Configuration::InvalidPolicyParameters` and names the class (`got String`, `got NilClass`, `got Array`). The class is taken from `Kernel#class`, not the value's `#class`. If it cannot be named, the message says `object`. Class names are truncated to 40 characters and are not `inspect`-escaped.
- Keys are stringified. A key that appears twice after stringifying is rejected. The message names that key the same way unknown keys are named: truncated to at most 40 characters and passed through `inspect`, so newlines and other control characters are escaped.
- Unknown keys are rejected. The message names at most three keys. Each name is truncated to at most 40 characters and passed through `inspect`, so control characters are escaped. Further keys are reported as `and N more`, and the message stays under 200 characters.
- Every schema key is required. A hash that omits `notification_window_hours` is rejected. The missing key is not filled from the default.
- `notification_window_hours` must be an Integer. `true`, `false`, `nil`, a String, a Float, and `ActiveSupport::Duration` are rejected. The check is `type === value` (`Integer === value`). A duration overrides `instance_of?` and `is_a?` and would otherwise report itself as an Integer (`3.days.instance_of?(Integer)` is true). `Module#===` is not overridable by the value, so that spoof fails. The message names the class of the bad value, truncated to 40 characters and not `inspect`-escaped, and does not echo the value.
- The integer must be in `24..720`, inclusive.
- The integer must be divisible by 24, a whole number of days.

A valid assignment replaces the stored hash and clears any recorded error.
Any failure records the error, then raises. An `InvalidPolicyParameters`
from the checks above keeps its message. If reading that message raises, the
assignment reports and latches the class-only form instead. Any other
`StandardError` during validation is reported as `InvalidPolicyParameters`
naming only the error class, for example `prc_policy_parameters could not be
validated (RuntimeError)`, and does not include the underlying message. Any
call that publishes neither the new hash nor a rejection latches a rejection
in place of the previous value. That includes a non-`StandardError` exception
(such as `NotImplementedError` or a bare `Exception`) and a `throw`. Those
still propagate after the latch. When the abort is not a `StandardError`,
the latched message is `prc_policy_parameters could not be validated`. Every
message that is raised or latched stays under 200 characters. A longer
message is truncated with
`...`. An `InvalidPolicyParameters` raised from inside validation, including
by host code, is re-raised as a new `InvalidPolicyParameters` with that
bounded message and no `cause` when the message was too long. The reader
raises the same `InvalidPolicyParameters` with the same message until a
later valid assignment or `Corvid.reset_configuration!`. It does not fall
back to 72 hours. When nothing has been assigned, the reader returns the
frozen default `{ "notification_window_hours" => 72 }`.

`PriorAuthorizationService.check` reads `prc_policy_parameters` before it
computes a result. An invalid configuration raises for every request,
emergency or not. With 72 hours, the deadline is `requested_on` plus 3
days, a request is inside the window when the number of days since
`requested_on` is at most 3, and the message is `72-hour notification window`.
`NOTIFICATION_WINDOW_HOURS` stays the public shipped default. It is not the
live window.

The parameters are omitted from `inspect`, `as_json`, `to_json`, and `to_yaml`.

## Policy-change deployment workflow

Changing a parameter this schema already accepts does not require an engine
code change.

1. Edit the host's initializer, or the host's `config/corvid/prc_policy.yml`.
2. Run the host's tests.
3. Deploy and restart so the process loads the new configuration.

Which value a state sets is a policy decision for that state. The engine
ships today's value.

## Not yet configurable

The audit rows marked no are follow-up work. Each one is still a hard-coded
policy value:

- `VALID_SERVICE_AREAS`
- `CLINICAL_KEYWORDS`
- `VALID_COVERAGE_TYPES`
- the enrollment-number format
- the urgency keyword lists in `urgency_appropriate`
- `COST_THRESHOLD`
- `CommitteeEligibilityPolicy::DEFAULT_THRESHOLD` (`BigDecimal("50000")`) and `CommitteeEligibilityPolicy.site_threshold` (site param `committee_threshold` with a silent fallback to `DEFAULT_THRESHOLD`). This is a second committee cost threshold, independent of `PriorAuthorizationService::COST_THRESHOLD`, and this PR does not configure it.
- `CommitteeEligibilityPolicy::HIGH_PRIORITY_MINIMUM` (`3`)
- `PrcReferral#notification_grace_period` (site param with `|| 72`) is a separate setting from `notification_window_hours`, so a host that configures one does not change the other. The silent fallback when the site param is absent is unchanged and is follow-up work.

A later slice can add a parameter by one schema entry, with the same
fail-closed rules. This slice does not change the grace-period fallback or the committee-threshold fallback.
