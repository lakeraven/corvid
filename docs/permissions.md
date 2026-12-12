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
capability and is not permission. An unknown capability is recorded as
`capability: nil`. A known capability is recorded as that symbol. Corvid
ships no roles and no security-key names. The host decides which of its own
roles or keys grant each capability.

## Interface

A host user implements `corvid_can?(capability)` and returns:

- `true` — granted
- `false` — not granted
- `nil` — the host could not answer

`Corvid::Permissions.decide(user, capability)` returns a
`Corvid::Permissions::Decision` with `capability`, `outcome`, and `reason`.
The decision does not hold the user. `capability` is the symbol that was
checked, or nil when the capability is unknown.

`Corvid::Permissions.permitted?(user, capability)` is
`decide(user, capability).permitted?`. `Decision#permitted?` is true only
when the outcome is the symbol `:permitted` (`:permitted.equal?(outcome)`).

`true` and `false` match those literals with `equal?`. A value that only
claims to be equal to `true` is not a grant. Checks run in order: unknown
capability, no user, the interface probe, then the host answer. Only the
probe and the answer touch the user.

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

- `:unknown_capability` — the argument is not one of `CAPABILITIES`. The decision's `capability` is nil
- `:no_user` — the user is `nil`
- `:interface_not_implemented` — `respond_to?(:corvid_can?)` returned false
- `:check_failed` — `respond_to?(:corvid_can?)` or `corvid_can?` raised
  `StandardError` or `ScriptError` (including `NotImplementedError`,
  `LoadError`, and `SyntaxError`). `decide` catches that exception and
  discards it and its message. `Interrupt`, `SignalException`,
  `NoMemoryError`, `SystemExit`, `SystemStackError`, `SecurityError`,
  and a bare `Exception` propagate unchanged, with their message. A host
  should not raise those from `corvid_can?`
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

- Each mapped key name must be nil or a plain String (class exactly
  `String`). Any other value raises `ArgumentError` when the adapter is
  built, and the message names only the real class. An unknown capability
  key also raises `ArgumentError`. The message names the key when its real
  class is exactly `Symbol` (for example,
  `unknown capability :typo_capability`), and otherwise names only the
  key's class (for example, `unknown capability key of class Foo`).
- A capability is granted only when the argument is one of `CAPABILITIES`
  and the map gives it a non-blank key name. Any other argument, a missing
  entry, or a nil or blank key name is not granted (`false`). The wrapped
  user is not called.
- A nil user, or a user that does not respond to `duz` and `has_key?`,
  does not answer (`nil`).
- A DUZ is present only when it is a plain Integer greater than 0, or a
  plain String of digits that does not start with 0 (`/\A[1-9]\d*\z/`).
  A subclass does not count. Other types are not coerced with `to_s`, and
  strings are not stripped. `5001` and `"5001"` count; `0`, `"0"`,
  `" 5001"`, `1.5`, and `true` do not. Anything else does not answer
  (`nil`), and `has_key?` is not called.
- `has_key?` must return exactly `true` or `false`. Any other value is `nil`.
- `decide` catches `StandardError` and `ScriptError` raised by `duz` or
  `has_key?`, records `:check_failed`, and drops the exception message.
  The caught exception does not leave `decide`. Any other exception
  propagates unchanged, with its message.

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
