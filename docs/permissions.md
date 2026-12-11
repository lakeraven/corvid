# Permissions

Corvid asks the host whether the current user may perform a capability.
The host owns that answer. This slice defines and tests the interface.
Corvid's controllers do not enforce it yet (follow-up on #138).

## Capabilities

`Corvid::Permissions::CAPABILITIES` is the closed list:

| Capability | What it gates |
| --- | --- |
| `approve_referral` | Authorizing a PRC referral. |
| `check_eligibility` | Running an eligibility check via `POST /corvid/api/v1/eligibility/check`. |
| `read_eligibility_decisions` | Reading `GET /corvid/api/v1/decisions` and `GET /corvid/api/v1/decisions/:id`. |

Pass these as symbols. A string, `nil`, or any other value is an unknown
capability and is not permission. Corvid ships no roles and no security-key
names. The host decides which of its own roles or keys grant each capability.

## Interface

A host user implements `corvid_can?(capability)` and returns:

- `true` — granted
- `false` — not granted
- `nil` — the host could not answer

`Corvid::Permissions.decide(user, capability)` returns a
`Corvid::Permissions::Decision` with `capability`, `outcome`, and `reason`.
The decision does not hold the user.

`Corvid::Permissions.permitted?(user, capability)` is
`decide(user, capability).permitted?`.

`true` and `false` match those literals with `equal?`. A value that only
claims to be equal to `true` is not a grant.

## Outcomes

Only `:permitted` allows the action. Anything else is not permission
(deny by default). `:denied` means the host determined the user is not
granted the capability. `:undetermined` means the check could not be
completed.

| Outcome | When | Reason | Allows the action? |
| --- | --- | --- | --- |
| `:permitted` | `corvid_can?` returned exactly `true` | `:granted` | yes |
| `:denied` | `corvid_can?` returned exactly `false` | `:not_granted` | no |
| `:undetermined` | The check did not produce a boolean | see below | no |

`:undetermined` reasons:

- `:unknown_capability` — the argument is not one of `CAPABILITIES`
- `:no_user` — the user is `nil`
- `:interface_not_implemented` — the user does not respond to `corvid_can?`
- `:check_failed` — `corvid_can?` raised. The exception and its message are discarded
- `:no_answer` — `corvid_can?` returned `nil`
- `:non_boolean_answer` — `corvid_can?` returned something other than `true`, `false`, or `nil`

## VistA-backed mode

When the host session is a VistA user, wrap it in
`Corvid::Permissions::VistaUser` and pass the host's own map of capability
to security-key name. Corvid does not ship key names. The strings below are
placeholders for the host to replace.

```ruby
adapter = Corvid::Permissions::VistaUser.new(
  vista_user,
  security_keys: {
    approve_referral: "host security key for referrals",
    check_eligibility: "host security key for eligibility",
    read_eligibility_decisions: "host security key for decisions"
  }
)

Corvid::Permissions.permitted?(adapter, :approve_referral)
```

The wrapped user answers `duz` and `has_key?(key_name)`:

- A capability left out of the map, or mapped to a nil or blank key name, is not granted (`false`). The wrapped user is not called.
- A nil user, or a user that does not respond to `duz` and `has_key?`, does not answer (`nil`).
- A `duz` that is nil, blank, or `"0"` / `0` does not answer (`nil`). The key check is not called.
- `has_key?` must return exactly `true` or `false`. Any other value is `nil`.
- An exception from `duz` or `has_key?` propagates to `decide`, which records `:check_failed` and drops the exception message.

`inspect` shows the class and the capability names in the map. It does not show the wrapped user or the key names.

## Standalone mode

A host that signs users in with Devise implements `corvid_can?` on its user
model from the host's own roles. Corvid does not depend on Devise and does
not load it. The mapping below is an illustration, not a corvid default.
The mapping is the host's to decide; `role_alpha` and `role_beta` are
placeholders.

```ruby
class HostUser < ApplicationRecord
  def corvid_can?(capability)
    allowed = {
      approve_referral: [ "role_alpha", "role_beta" ],
      check_eligibility: [ "role_beta" ],
      read_eligibility_decisions: [ "role_alpha" ]
    }.fetch(capability, [])

    (roles & allowed).any?
  end
end
```

A user with none of the host's roles is not granted any capability.

## This slice

This slice defines and tests the interface. Corvid's controllers do not
enforce it yet (follow-up on #138).
