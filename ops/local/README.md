<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Local operations

Use this runbook to set up the WebHook Tester receiver for local development
or inspect a signed webhook over a real HTTP connection. The inspection
script signs a payload, sends it to the receiver, and verifies the captured
bytes and headers.

## Receiver

These checks require a WebHook Tester receiver. First probe an existing service
at `127.0.0.1:52871`; CI runs one beside PostgreSQL:

```sh
curl -fsS http://127.0.0.1:52871/api/version
```

For first-time setup, install Docker with Compose and run from the repository
root using the tracked [Compose definition](webhook-tester.compose.yaml):

```sh
docker compose -f ops/local/webhook-tester.compose.yaml up -d
curl -fsS http://127.0.0.1:52871/api/version
```

The default loopback port is 52871. To choose a free port before the first start:

```sh
LOCAL_WEBHOOK_TESTER_PORT=37524 docker compose -f ops/local/webhook-tester.compose.yaml up -d
curl -fsS http://127.0.0.1:37524/api/version
```

Set that same `LOCAL_WEBHOOK_TESTER_PORT` for the inspection script or notebook,
and `ASH_HOOKS_REAL_RECEIVER_PORT` for tests. Reuse an existing service.

If a receiver you own stops answering, inspect its Compose logs before
restarting it. Leave other users' receivers and capture volumes intact.

## Send and verify

From the repository root, on the pinned Elixir/OTP toolchain (`MIX_ENV=dev` is
the default for `elixir` runs; set it explicitly when your shell exports another):

```sh
MIX_ENV=dev elixir ops/local/send-webhook.exs
# Or send the exact bytes of a local file:
MIX_ENV=dev elixir ops/local/send-webhook.exs /path/to/payload.json
```

To use a receiver on a custom loopback port, set `LOCAL_WEBHOOK_TESTER_PORT`
for the command:

```sh
LOCAL_WEBHOOK_TESTER_PORT=37524 MIX_ENV=dev elixir ops/local/send-webhook.exs
```

Each run opens a new receiver session on its first POST and signs with an
ephemeral key. A passing run prints
`PASS: captured payload and signature verified (msg_...)` and the session's
inbox URL.

Use development payloads. The receiver retains requests according to its
configured storage and session TTL.
