<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Integration and operations guides

Choose a task below. Start with the [tutorial](../tutorials/get-started.md)
if your application needs its first inbound ledger or outbound declaration.

## Receive

- [Mount the HTTP plug](receive-http.md)
- [Configure a provider signature](verify-any-sender.md)
- [Enroll remote verification keys](verify-remote-keys.md)
- [Protect against replay](protect-against-replay.md)
- [Handle verified events and return responses](handle-inbound-events.md)
- [Configure inbound source records](configure-inbound-sources.md)

## Send

- [Publish in a producer transaction](publish-transactionally.md)
- [Version payloads and filter subscriptions](outbound-contracts.md)
- [Pause subscriptions](pause-subscriptions.md)
- [Use a host signer](sign-with-a-host.md)
- [Configure destinations and transport](configure-outbound-transport.md)

## Operate

- [Inspect deliveries and endpoint health](observe-deliveries.md)
- [Retain events and recover deliveries](outbound-recovery.md)
- [Manage keys with custody](key-custody.md)
- [Declare a vendor key format](declare-a-vendor-key-format.md)
- [Keep outbound payloads in host custody](payload-custody.md)
- [Adopt attribute multitenancy](tenancy-adoption-checklist.md)
- [Bind work to physical databases](bind-databases.md)
- [Bind PostgreSQL row security](../tutorials/row-security.md)
- [Send a pinned HTTP request](../tutorials/pinned-egress.md)

## Next steps

Look up individual options in the [generated DSL reference](../dsls/DSL-AshHooks.md)
or read the [delivery lifecycle](../topics/delivery/delivery-lifecycle.md).
