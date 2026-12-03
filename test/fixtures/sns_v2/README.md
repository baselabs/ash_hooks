<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# SNS SignatureVersion 2 captures

Use these fixtures to check the verifier against captured SNS notification and
subscription control messages. This page records the capture provenance and
the signing certificates used by the tests.

Six notifications and controls captured on November 30, 2026 from one live
AWS commercial partition signing leaf. The `.body` files retain their original
bytes. Headers include only Content-Type and X-Amz-Sns fields. The capture
topic and subscriptions were deleted. The suite uses a controlled TLS
receiver for every key and confirmation request.

`SigningCertURL-01.pem` is the signing leaf returned by the URL in the captures.
Amazon Trust Services publishes the [Amazon RSA 2048 M04 intermediate](
https://www.amazontrust.com/repository/Amazon-RSA-2048-M04.pem) and the
[Amazon Root CA 1 anchor](https://www.amazontrust.com/repository/AmazonRootCA1.pem).

SHA-256 of the PEM files:

- Amazon-RSA-2048-M04.pem: `78da2e08db43786bc287a2596871dcf9d698d66064b559a51e30ae8ce5cdba96`
- AmazonRootCA1.pem: `2c43952ee9e000ff2acc4e2ed0897c0a72ad5fa72c3d934e81741cbd54f05bd1`
- SigningCertURL-01.pem: `031d9cf2c5f94b332e66d100f71d0f553b4026b07a41968baa074595ce9600cd`

The Amazon Trust Services certificates are included as published.
The captured leaf chains through the intermediate to Amazon Root CA 1.
The capture tests fix validation time to November 30, 2026 at 01:48 UTC.
