---
description: Agent utility to review code or update dependencies; read with cat.
disable-model-invocation: true
user-invocable: false
---
<!-- ref: review/SKILL.md — agent utility: cat it, do not invoke it. prereq: project identified. -->
**Review** (code quality) → `review`; **Update** (patch/minor bumps, roll back failures, report majors) → `update`
> `<skill-dir>` = the directory you catted this file from (no "Base directory" line is printed); substitute that absolute path, it is **not** a shell variable.

`cat "<skill-dir>/<review|update>/implementation.md"`

Follow the loaded guide exactly.
