# Offline regression tests

Run from the repository root:

```sh
python3 -m unittest discover -s tests -v
shellcheck -x -P scripts -S warning scripts/*.sh tests/stubs/*
go run github.com/rhysd/actionlint/cmd/actionlint@v1.7.11
```

Dependencies: Python 3 (standard library only), Bash, jq and the same Unix tools used by the scripts. ShellCheck and actionlint are separate lint checks. No previous test harness or lint CI existed in this repository; tests exercise the shared script directly rather than adding a cloud integration dependency.

`tests/stubs/az` accepts only the operations needed by these tests and fails every unknown operation. It never forwards to the installed Azure CLI. JSON fixtures are authored synthetic examples, not exported customer plans; every subscription ID is all-zero and resource/deployment names are illustrative.

Coverage includes classic/stack paths and GitHub/Azure DevOps output styles, all three policies, all known skip codes, a benign diagnostic, no diagnostics, validate-result parsing and carry-forward, input validation, unsupported explicit CLI levels, one canonical classic what-if observation with property deltas and unchanged counts, and PR-comment banner retention when the diff exceeds the comment limit. These tests do not establish service-side behavior, actual Azure permissions, hosted-runner integration or snapshot compatibility.
