# Operator report

An end-of-task report opens with three lines: 60 words at most, no path, no identifier.

```
Done: <one plain sentence>
Not done: <one plain sentence, or "nothing">
Needs you: <one plain sentence, or "nothing">
```

- **Then the spec-audit table**, when a spec is involved, then the detail.
- **An offer such as "say go" goes into `Needs you`.**
- **Every "done" names its rung.** `built` is green on a branch, `merged` is on local main,
  `pushed` is on `origin`, `released` is a tag on `origin` and on the client repository,
  `deployed` is installed on a devbox host, and `proven` is a `devbox doctor` or a real gate
  from a consumer.
- **A one-line answer to a question is exempt.**

## How an explanation reads

An agent brief, a commit message, a spec, a code comment and a test name stay technical,
with every identifier spelled in full. To the operator, an explanation opens in plain words
and lands in identifiers. The detail is never cut. It moves below the plain part.

- **Ten backticked identifiers at most** in a turn-ending reply. Past that, the detail
  belongs in a table or a spec the reply names.
- **A number carries its unit and what it compares to.** "90 s, the 10-token remote gate",
  never "90".
