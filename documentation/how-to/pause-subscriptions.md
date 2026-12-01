<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Pause and resume subscriptions

Pause new fanout for a subscription while existing deliveries finish.
Start with a subscription resource and an authorized update action from the
[outbound tutorial](../tutorials/get-started.md#create-an-outbound-delivery).

Outbound subscription `pausable :on` adds a required boolean `paused`, default
`false`. The default `:off` adds no column. Migrate existing rows with that default and expose an authorized update
action accepting it. Updating to `true` suppresses new delivery rows; existing
pending or in-flight deliveries continue. Updating to `false` resumes fanout.
It is independent of inbound source pause and endpoint disable. The Livebook
executes pause, suppression, existing delivery completion, and resume.

## Next steps

Use [endpoint health](observe-deliveries.md) for endpoint-wide disablement or [replay retained events](outbound-recovery.md) to recover missed deliveries.
