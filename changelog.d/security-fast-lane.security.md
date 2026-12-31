- Security fast lane for the 7-day release-age wait: a `minimumReleaseAgeExclude` entry for one exact version passes
  `supplychain` when `.claude/security-fast-lane.txt` names it with an advisory id, an expiry at most 14 days ahead and
  a reason. CI needs the `allow-gate-change` label for each new line; routine updates still wait 7 days.
