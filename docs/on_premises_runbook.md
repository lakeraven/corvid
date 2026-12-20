# On-premises and connector runbook

For: the engineer onboarding a site whose RPMS broker corvid must reach.
Status: first slice of #392. It covers network prerequisites, the broker reachability
check (`bin/corvid_check_rpms`) and the first sign-on test. The sections listed under
[Not yet written](#not-yet-written) follow in later slices.

Placeholders look like `<SITE: ...>`. Fill them in per site; never commit a filled-in
copy of this runbook, a site's addresses or its credentials to this repository.

## Which mode the site is on

[ADR 0006](adr/0006-rpms-deployment-topology.md) decides the topology:

| Mode | Shape | Status |
|---|---|---|
| 1, single-tenant direct | one corvid host reaches one broker over a private network or a port forward | supported, for pilots and development |
| 2, multi-tenant inbound | hosted corvid reaches into each customer network over VPN | **not built**; do not set it up |
| 3, customer-side connector | a connector inside the customer network dials **out** to corvid over mTLS and talks to the broker on the customer LAN | the production target |

The connector itself lives in the private integrations repository (ADR 0006, decision 7);
its install, enrollment certificate and configuration steps are not in this repository.
From the broker's side the connector is an ordinary Mode 1 client
([rpms-rpc `docs/tls.md`](https://github.com/lakeraven/rpms-rpc/blob/main/docs/tls.md#mode-3-a-customer-side-connector)),
so the broker checks below apply to both modes. In Mode 1 run them from the corvid host;
in Mode 3 run them from the connector host (the check needs Ruby 4.0 or later and a copy of
`bin/corvid_check_rpms`, which uses only the standard library).

## Who controls the firewall

At sites supported by IHS Office of Information Technology (OIT), the network perimeter is
usually managed centrally through Group Policy, not by the site. The authoritative security
specification for the site's network is held by the site's IHS Area Office, not by the
site's own staff. A site contact may agree to a firewall change that they cannot make.

So, before any network change:

1. Ask the site who owns its firewall policy, and record the answer: `<SITE: firewall
   policy owner>`.
2. If it is the Area Office, route every request through the site to that office, in its
   own format and timeline: `<SITE: request process and expected lead time>`.
3. Prefer the asks that office approves most readily. An outbound-only allowance (Mode 3:
   the connector reaching corvid on 443) is a much smaller ask than any inbound opening
   (ADR 0006, Context).

Do not assume what any one Area Office requires; ask each time.

## Network prerequisites

The broker protocols (CIA, XWB, BMX) are **plaintext**, including the access and verify
codes at sign-on, and replies carry PHI. Corvid and rpms-rpc ship no TLS for the broker
hop. Read [rpms-rpc `docs/tls.md`](https://github.com/lakeraven/rpms-rpc/blob/main/docs/tls.md)
before choosing a path; never route broker traffic across an untrusted network unwrapped.

### Mode 1

- [ ] The corvid host and the broker share a private network, or the corvid host reaches
      the broker through a port forward (SSM or SSH, per `docs/tls.md`, "Mode 1").
- [ ] Broker address: `<SITE: broker host or private IP>`.
- [ ] Broker ports and protocols: `<SITE: port>` for `<SITE: cia | xwb | bmx>`.
      Do not infer the protocol from the port: sites remap them.
- [ ] The broker ports are open only to the corvid host (or the forward's far end):
      `<SITE: firewall rule reference>`.
- [ ] VPN or tunnel details, where the site requires one: `<SITE: VPN or tunnel details>`.

### Mode 3

- [ ] The connector host is on a LAN segment shared only with the broker.
- [ ] Outbound 443 from the connector host to corvid is allowed: `<SITE: egress rule
      reference>`. No inbound rule is needed.
- [ ] Broker address and port as in Mode 1, as seen from the connector host.
- The connector's enrollment and mTLS certificate steps are in the connector's own guide.

## Check that the broker is reachable

`bin/corvid_check_rpms` checks, in order, that the broker host name resolves, that a TCP
connection opens, and that the broker answers its connect handshake. It is read-only: it
sends the connect frame and, only after the broker accepts it, the protocol's disconnect
frame (CIA action `D`, the XWB `#BYE#` command), so the broker frees the connection at once instead of
holding a dead session that delays the next one. The CIA disconnect names session 0, which
the broker's logout skips, so it cannot end anyone else's session. The tool never signs on,
never calls an RPC and changes no patient or session data; the broker logs the connection as
it logs any other. It takes no credentials and
reads no environment variables.

```sh
bin/corvid_check_rpms --host <SITE: broker host> --port <SITE: port> --protocol cia
bin/corvid_check_rpms --host <SITE: broker host> --port <SITE: port> --protocol xwb --timeout 10
bin/corvid_check_rpms --help
```

`--protocol` is `cia` (the IHS CIA broker) or `xwb` (the VistA RPC broker). The tool does
not check a BMX broker yet; for a site that serves only BMX, the first sign-on test below
(with `BROKER=bmx`) is the reachability check until it does. `--timeout` is the limit in
seconds for each stage, and for each address in the `tcp` stage when the host resolves to
more than one (default 5, at most 60). It prints one line per stage with its time, then a
last line that starts `OK` or `FAIL`. Against a CIA broker forwarded to the local host:

```
dns ok 1ms
tcp ok 3ms
handshake ok 12ms
OK 127.0.0.1:9100 accepted the cia connect handshake
```

| Exit | Meaning | What to check |
|---|---|---|
| 0 | the broker accepted the handshake | go on to the sign-on test |
| 1 | the broker answered and refused the handshake | the broker's own log |
| 2 | the reply was not one the protocol defines, or the connection closed without one | `--protocol`: a broker sent another protocol usually just hangs up; or the port is not an RPMS broker |
| 3 | a stage timed out | a firewall dropping packets, or a port forward that is not up |
| 4 | the TCP connection was refused or the host unreachable | the port, the firewall rule, whether the broker's listener is running |
| 5 | the host name did not resolve | DNS on the host running the check |
| 64 | bad options | `--help` |

Only exit 0 means the broker is reachable. A timeout or an unknown reply is never reported
as reachable.

## First sign-on test

Reachability is not sign-on. Sign on once, by hand, before pointing corvid at the broker.

1. Get the service account for this (tenant, facility) from the site (ADR 0006, decision 6:
   one service account per tenant and facility, not a person's own codes).
2. Keep its access and verify codes in the secret manager, never in a file in a repository,
   a ticket or a chat: `<SITE: secret reference>`. In Mode 3 they stay in the connector's
   local configuration inside the customer network (ADR 0006, decision 3).
3. From the host that passed the reachability check, sign on with the rpms-rpc console
   (`bin/console` in rpms-rpc; it reads `BROKER`, `BROKER_HOST`, `BROKER_PORT`,
   `RPMS_ACCESS` and `RPMS_VERIFY` from the environment). Load the codes from the secret
   manager into the environment of that one command, so they never reach shell history.
4. The console does not print who signed on: its banner shows only the broker, host and
   port. Before the test, get from the site the service account's DUZ (its NEW PERSON
   number) and the division it should act in (the INSTITUTION number and station number):
   `<SITE: expected DUZ and division>`. At the prompt, print what the broker bound:

   ```
   client.authenticated?   # => true
   client.duz              # the signed-on DUZ, as a string, e.g. "<SITE: DUZ>"
   client.division         # => { ien: <SITE: institution>, name: "...", station: "<SITE: station>", ... }
   client.signon_user      # CIA only: the NEW PERSON name; BROKER=bmx has no such method
   ```

   These are rpms-rpc's own records of the sign-on: `duz` is the DUZ the broker
   answered (XUS AV CODE over BMX, CIAVCXUS VIMINFO over CIA), `division` the DUZ(2) it
   bound, and `signon_user` the name VIMINFO answered. The test passes only when
   `authenticated?` is `true`, `duz` equals the expected DUZ, and `division[:ien]` and
   `division[:station]` equal the expected division. Over CIA, `signon_user` must also
   be the service account's name; skip that line with `BROKER=bmx`, where it raises
   `NoMethodError`. Any other result fails the test, including a `nil`, an error from
   `authenticated?`, `duz` or `division`, a name that matches but a DUZ that does not, or no
   expected value from the site to compare with: a value that cannot be compared is not
   a match. Do not call RPCs that read patient data during this test.
5. If sign-on is refused, the console stops with an error before the prompt and says why
   (bad codes, a disabled account, codes accepted but the account may not use the broker's
   sign-on option; over CIA, a user with no division; over BMX, a user with several
   divisions and none marked default). Fix it with the site; do not retry in a loop,
   which can lock the account.
6. Record the date, who ran it and the result (not the codes): `<SITE: onboarding record>`.

## Not yet written

These parts of #392 follow in later slices:

- credential rotation for the service account;
- a log-review checklist for PHI patterns;
- private CA installation;
- a BMX handshake in `bin/corvid_check_rpms`;
- a Mode 3 check run from the corvid side (`bin/corvid_check_connector`), which waits on
  the connector's envelope protocol.
