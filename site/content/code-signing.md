---
path: /code-signing/
title: "Code signing policy of GhostWin"
description: "How GhostWin releases are built and signed, who approves a signature, and how to check a download. Signing through the SignPath Foundation is being set up."
---

# Code signing policy

> **Releases are not signed yet.** The
> [SignPath Foundation](https://signpath.org/), which signs open-source
> software free of charge, has accepted {{name}}, and signing is being set
> up. This page is the policy for the signatures it will provide. Until the
> first signed release, [check a download](/download/#check-a-download) with
> its build attestation.

Free code signing provided by [SignPath.io](https://about.signpath.io/),
certificate by [SignPath Foundation](https://signpath.org/). Windows will name
SignPath Foundation as the publisher of {{name}}.

## What is signed

- Stable releases: `{{exe}}`, the console launcher `ghostwin.com` and the
  installer. All three are built from the [source]({{repo_url}}) by this
  repository's GitHub Actions workflows, never on a personal computer.
- Not tip builds. They are published without a person's approval.
- Not `conpty.dll` and `OpenConsole.exe`. They are
  [Microsoft's](https://github.com/microsoft/terminal) open-source console
  host, included as Microsoft built them.

## Who is responsible

- Committers and reviewers: [shiweis](https://github.com/shiweis)
- Approvers: [shiweis](https://github.com/shiweis)

Changes from anyone else come in as pull requests, and a committer reviews them
before they are merged. An approver confirms each signature by hand. These
accounts use multi-factor authentication.

{{name}} is a fork of [Ghostty]({{upstream_url}}) and regularly merges its
changes. The merged result passes this repository's tests before a release.

## Privacy

{{name}} collects no data about you. The [privacy policy](/privacy/) lists when
it uses the network.

## Report a problem

If a signed file does something this page rules out, please
[open an issue]({{repo_url}}/issues) or write to SignPath at
support@signpath.io.
