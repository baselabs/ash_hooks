<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# 0018: Optional HTTP ingress and exact body bytes

Status: Accepted November 15, 2026.

Provide optional synchronous HTTP ingress through Plug. Preserve the
original request body for verification and resolve any tenant and source
through trusted application configuration.

## Context

HTTP ingress needs exact bytes, source resolution, challenges, and acknowledgments.
The core pipeline must also work without an HTTP framework.

## Decision

[AshHooks.Plug](../../lib/ash_hooks/plug.ex) is an optional synchronous HTTP
adapter. It and [AshHooks.BodyReader](../../lib/ash_hooks/body_reader.ex) exist
only when the optional HTTP dependency is installed.

The adapter resolves a
fixed single-tenant declaration or uses a host resolver for source, tenant,
scope, connection context, and signature-header selection. Resolved source
snapshots follow ADR-0014. Request-controlled strings never select modules or
establish trusted tenants by themselves.

The endpoint reader caches exact pre-parser bytes across chunks. Hosts with
their own reader use `put_raw_body/2` and `raw_body/1` to exchange the complete
body through a public contract. Cached bytes take priority; otherwise the
adapter reads bounded chunks itself. Parsed parameters are never re-encoded.

A body consumed by an earlier parser without a cache is a configuration failure,
not a verified empty payload. Reader caching can be restricted by path prefix;
parser limits govern preceding reads, while adapter limits govern its own reads.

On legacy routes the adapter obtains raw bytes, consults optional provider
`handshake/1` before method and signature checks, and calls `Ingress.ingest/4`
once for delivery. A handshake response writes no receipt. Durable routes
check the method first and use the source ingress resolves under the request's
tenant and scope. The DSL rejects selectable providers with `handshake/1`
on those routes because the callback can respond before authentication.

A configured public URI supplies any signed request URI. The adapter trusts
that URI for signature verification. A missing or repeated configured
signature-header line is unsigned.

After ingest, response precedence is provider `response/1`, host `:respond`,
then public `default_response/2`. The default maps processed, permanently
failed, and superseded receipts to 200; other successful ledger outcomes to
500; signature, timestamp, and malformed-payload errors to 400; `UnknownSource`
to 404; key kind and unknown-key errors to 500; and unavailable or unrecognized
failures to 503 with a retry hint.

Durable source lookup errors follow this precedence using the pinned
provider if one is configured. Durable replay
storage failures always use the default 503 with `Retry-After` and
`Webhook-Error-Code: dependency_unavailable`. These acknowledgments do not
promise business success for permanently failed work.

Pre-ingest refusals have separate fixed statuses for absence, unavailability,
method, size, and consumed-body errors. A host refusal policy can shape headers
and bodies but cannot change required status or headers. Custom ingest response
policies own their headers. Every response is sent and the connection halted.

Lower-level controller integration remains available, but repeating it repeats body
capture and acknowledgment rules. Keep the HTTP dependency optional for non-HTTP
consumers. Verify captured body bytes rather than reconstructed parsed parameters.
Automatic 202 acknowledgment requires host-owned asynchronous orchestration; the
provided adapter returns the synchronous ingress result.

An X.509 route verifies signed control messages through the same direct
ingress and Plug paths as notifications. Admission checks freshness and
enrollment and commits a confirmation receipt and protected token reference
before acknowledgment. The host's recovery schedule drives the control with
a fenced claim. An unsubscribe notice only records verified metadata.

## Consequences

Hosts mount the adapter outside browser-session pipelines, configure the
pre-parser reader or supply complete bytes, establish trusted resolution and
public URI policy, and choose any protocol-specific responses. Custom pipelines
retain direct ingress composition. The HTTP adapter supplies no separate queue
or async processing runtime.

## Signed timestamp admission

The HTTP adapter checks the method before resolving a signed-timestamp
declaration's source. It uses the same signature and age verification path
as direct ingress. The receiver returns a freshness verdict only after the
signature has authenticated the timestamp. Spark refuses a provider with a
pre-verification handshake on these declarations.
