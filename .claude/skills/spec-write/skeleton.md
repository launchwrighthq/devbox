# Report each pool grant's wait time in `devbox verify`

Date: 2026-11-12
Status: draft
Subject: show a developer how long the gate queued before it ran

A developer sees the gate's wall clock and nothing of the queue in front of it. A gate that
waited four minutes for tokens reads as a slow gate, and the developer tunes the wrong thing.

## 1. The decision

`devbox verify` prints one line after the grant: `queued <seconds>s for <tokens> tokens`.

- **D1. The host measures the wait.** The pool already records when a request entered the
  queue and when it was granted, so the client asks for the difference and computes nothing.
- **D2. No protocol change.** The line reuses a field the pool answer already carries, so
  `lib/devbox-lib.sh` and `DEVBOX_PROTOCOL_VERSION` stay as they are, and no consumer must bump.

### 1.1 Rollout

1. Print the line in `client/libexec/devbox-verify`.
2. Add a test that fakes a pool answer with a known wait.
3. Release a patch version. No redeploy is needed.

```
devbox: queued 212s for 10 tokens
```

## 2. Done means

| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| D1 | verify prints the wait the pool measured, in whole seconds | a test fakes a 212 s wait and finds `queued 212s` | merged |
| D2 | the release changes neither the library nor the protocol | `lib/devbox-lib.sh` is byte-identical to the last tag | released |
| R1 | the public README shows the new line | `packaging/client/README.md` names `queued` | released |
