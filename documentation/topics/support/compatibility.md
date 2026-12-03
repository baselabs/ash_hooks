<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Compatibility

Use this page to choose a supported runtime and dependency graph for an
AshHooks integration. Optional dependencies are required only for the
features listed below.

| Dependency | Supported range | Floor | Reason |
| --- | --- | --- | --- |
| Elixir | `~> 1.20` | 1.20.0 | Minimum runtime accepted by the package. |
| Erlang/OTP | 28 or 29 | 28 | Supported BEAM releases for the Elixir toolchain. |
| Ash | `>= 3.39.0 and < 4.0.0-0` | 3.39.0 | Excludes versions affected by [EEF-CVE-2026-126333](https://osv.dev/vulnerability/EEF-CVE-2026-126333), [EEF-CVE-2026-135701](https://osv.dev/vulnerability/EEF-CVE-2026-135701), and [EEF-CVE-2026-137159](https://osv.dev/vulnerability/EEF-CVE-2026-137159). |
| Spark | `>= 2.7.6 and < 3.0.0-0` | 2.7.6 | Minimum compatible with the Ash floor. |
| Splode | `~> 0.3` | 0.3.0 | Defines and classifies webhook errors. |
| Jason | `~> 1.3` | 1.3.0 | Ordered object decoding preserves duplicate members for strict outbound admission. |
| Telemetry | `~> 1.3` | 1.3.0 | Emits webhook lifecycle events. |
| PostgreSQL (optional) | 16 or later | 16 | CI tests 16 and 17 for compatibility and 18 as the platform engine. PostgreSQL supplies row-level security. |
| Oban (optional) | `~> 2.24` | 2.24.0 | Runs generated delivery workers. |
| Plug (optional) | `>= 1.20.4 and < 2.0.0-0` | 1.20.4 | Provides HTTP ingress and raw-body reading. Excludes versions affected by [EEF-CVE-2026-120287](https://osv.dev/vulnerability/EEF-CVE-2026-120287). |
| Req (optional) | `~> 0.7.5` | 0.7.5 | Provides the Req adapter for pinned egress. |

## Storage

Use PostgreSQL for forced row-level security on webhook tables and the
[separate Oban insertion and engine roles](../../tutorials/row-security.md).
The project tests transactional publication on PostgreSQL and transactional
SQLite. SQLite coverage also includes inbound receipt deduplication,
outbound delivery and retry state, key custody, and the tenancy backfill.

## AshHooks releases

Security fixes ship as patches for the latest released minor. Use the newest
patch on that line. See the [security policy](../../../SECURITY.md) to report
a vulnerability and [Upgrading](upgrading.md) for migration steps.

| Release line | Support |
| --- | --- |
| 4.0.x | Supported |
| Earlier than 4.0.0 | Ended |
