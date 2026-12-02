# Offline regression tests

Run from the repository root:

```sh
python3 -m unittest discover -s tests -v
shellcheck -x -P scripts -S warning scripts/*.sh tests/stubs/*
go run github.com/rhysd/actionlint/cmd/actionlint@v1.7.11
```

Dependencies: Python 3 (standard library only), Bash, jq and the same Unix tools used by the scripts. ShellCheck and actionlint are separate lint checks. No previous test harness or lint CI existed in this repository; tests exercise the shared script directly rather than adding a cloud integration dependency.

`tests/stubs/az` accepts only the operations needed by these tests and fails every unknown operation. It never forwards to the installed Azure CLI. JSON fixtures are authored synthetic examples, not exported customer plans; every subscription ID is all-zero and resource/deployment names are illustrative.

Coverage includes classic/stack paths and GitHub/Azure DevOps output styles, all three policies, all known skip codes, benign/no diagnostics, validate carry-forward, explicit CLI levels, retained classic text/ResourceIdOnly observations, PR truncation, escaped adversarial Markdown, resource-level skips, corrupt response shapes, and multi-megabyte diagnostic arrays in classic/stack/validate paths under warn/fail.

The compatibility test executes the actual main deployment script from immutable commit `4be642d17d730e1c63dba9cf55766387cdace5b0` through the same stub and fixtures, comparing every pre-existing summary field, gate result, exit status, output values, text log and review section. That object must be present in Git history (fetch that reviewed base in a shallow test checkout). `result-formats.json` explicitly models ResourceIdOnly Deploy versus full-resource Modify/NoChange; it is synthetic documentation-based data, not an ARM service emulator. These tests do not establish service-side behavior, actual Azure permissions, hosted-runner integration or snapshot compatibility.
