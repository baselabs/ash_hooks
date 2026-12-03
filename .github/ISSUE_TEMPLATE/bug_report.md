---
name: Bug report
about: Something behaves wrong or unsafely
title: ""
labels: bug
assignees: ""
---

<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

**What happened?** Describe the observed behavior and include any error output.

**What did you expect?**

**Which side?** inbound (receive/verify/dedup) or outbound (sign/deliver/retry)?

**Environment**
- ash_hooks version:
- Ash version:
- Elixir / OTP:
- Data layer: ash_postgres / ash_sqlite / other:

**Reproduction** Provide the smallest resource declaration and payload that
reproduce the behavior. For a verification bug, name the provider and link
its signing documentation. Use synthetic payloads and newly generated
credentials.

[Report security vulnerabilities privately](https://github.com/baselabs/ash_hooks/blob/main/SECURITY.md#report-a-vulnerability-privately).
