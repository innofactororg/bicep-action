"""Offline regression tests: python3 -m unittest discover -s tests -v."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class ValidationTests(unittest.TestCase):
    def run_plan(self, fixture="no-diagnostics", policy="warn", action="what-if",
                 stack=False, level="", supported=True, ado=False, invalid=False,
                 prior_validate=None, payload=None, script=None, omit_inputs=False, cli_exit=0):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        folder = Path(temp.name)
        env = dict(os.environ, PATH=f"{ROOT / 'tests/stubs'}:{os.environ['PATH']}",
                   LOG_PATH=str(folder), LOG_ORDER="a1", LOG_NAME=action,
                   IN_TEMPLATE="main.json", IN_TEMPLATE_PARAMS="", IN_SCOPE="sub",
                   IN_LOCATION="westeurope", IN_SEVERITY="ERROR", IN_PROVIDERS="",
                   SOURCE_PATH=str(ROOT), RUN_ID="1", SUBSCRIPTION_ID="",
                   GITHUB_REPOSITORY="example/example", GITHUB_OUTPUT=str(folder / "output"),
                   GITHUB_STEP_SUMMARY=str(folder / "job-summary.md"),
                   SKIPPED_VALIDATION=policy, VALIDATION_LEVEL=level,
                   FIXTURE=str(ROOT / f"tests/fixtures/{fixture}.json"),
                   AZ_CALLS=str(folder / "az-calls"), CLI_LEVEL_SUPPORTED=str(supported).lower(),
                   MOCK_INVALID_JSON=str(invalid).lower(), MOCK_CLI_EXIT=str(cli_exit),
                   DEPLOYMENT_MODE="stack" if stack else "deployment")
        env.pop("TF_BUILD", None)
        if payload is not None:
            fixture_path = folder / "fixture.json"
            fixture_path.write_text(json.dumps(payload) if not isinstance(payload, str) else payload)
            env["FIXTURE"] = str(fixture_path)
        if omit_inputs:
            env.pop("SKIPPED_VALIDATION")
            env.pop("VALIDATION_LEVEL")
        if ado:
            env["TF_BUILD"] = "True"
            env.pop("GITHUB_STEP_SUMMARY")
            env["STACK_NAME"] = "example"
            # Stack scope normally resolves this from account show. Avoid any call.
            env["IN_SCOPE"] = "mg"
            env["IN_MANAGEMENT_GROUP"] = "example"
        if stack:
            env["SUBSCRIPTION_ID"] = ""
            env["IN_SCOPE"] = "mg"
            env["IN_MANAGEMENT_GROUP"] = "example"
        if prior_validate:
            validation_env = dict(env, FIXTURE=str(ROOT / f"tests/fixtures/{prior_validate}.json"),
                                  SKIPPED_VALIDATION="warn", LOG_NAME="validate")
            previous = subprocess.run(["bash", str(ROOT / "scripts/az-deploy.sh"), "validate"],
                                      env=validation_env, text=True, capture_output=True, timeout=15)
            self.assertEqual(previous.returncode, 0, previous.stderr)
        result = subprocess.run(["bash", str(script or ROOT / "scripts/az-deploy.sh"), action],
                                env=env, text=True, capture_output=True, timeout=60)
        summary = folder / "whatif-summary.json"
        return result, json.loads(summary.read_text()) if summary.exists() else None, folder

    def test_no_diagnostics(self):
        result, summary, folder = self.run_plan()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(summary["validationComplete"])
        self.assertEqual(summary["diagnostics"]["count"], 0)
        self.assertEqual(summary["counts"]["modify"], 1)
        self.assertEqual(summary["counts"]["unchanged"], 1)
        self.assertEqual(summary["validationLevel"], "default")
        self.assertEqual((folder / "az-calls").read_text().count(" what-if "), 2)
        self.assertIn("tags.environment", (folder / "step_a1_what-if.md").read_text())

    def test_default_contract_matches_main(self):
        # Execute the actual immutable main script, not a second implementation
        # of its counter. JSON-only templates avoid unrelated compiler helpers.
        baseline = subprocess.check_output([
            "git", "show", "4be642d17d730e1c63dba9cf55766387cdace5b0:scripts/az-deploy.sh"], cwd=ROOT, text=True)
        with tempfile.TemporaryDirectory() as temp:
            main_script = Path(temp) / "az-deploy.sh"
            main_script.write_text(baseline)
            fixtures = ["result-formats", "create-only", "no-diagnostics", "benign", "nested-only", "skipped", "nullable-id"]
            for fixture in fixtures:
                with self.subTest(fixture=fixture):
                    old, expected, old_folder = self.run_plan(fixture, script=main_script, omit_inputs=True)
                    new, actual, new_folder = self.run_plan(fixture, omit_inputs=True)
                    self.assertEqual(new.returncode, old.returncode, new.stderr)
                    self.assertEqual({key: actual[key] for key in expected}, expected)
                    gate = lambda summary: (not summary["blocked"] and summary["deterministic"]
                                            and summary["counts"]["deploy"] == 0
                                            and summary["counts"]["delete"] == 0
                                            and summary["counts"]["unsupported"] == 0)
                    self.assertEqual(gate(actual), gate(expected))
                    self.assertEqual((new_folder / "step_a1_what-if.md").read_text(),
                                     (old_folder / "step_a1_what-if.md").read_text())
                    self.assertEqual((new_folder / "step_a1_what-if.log").read_text(),
                                     (old_folder / "step_a1_what-if.log").read_text())
                    self.assertEqual((new_folder / "output").read_text().replace(str(new_folder), "LOGS"),
                                     (old_folder / "output").read_text().replace(str(old_folder), "LOGS"))
                    if fixture == "result-formats":
                        self.assertEqual(actual["counts"]["deploy"], 2)
                        self.assertEqual(actual["counts"]["modify"], 0)
                        self.assertFalse(gate(actual))
                    if fixture in ("create-only", "no-diagnostics"):
                        self.assertTrue(gate(actual))
                        self.assertFalse((new_folder / "step_00_validation.md").exists())
            for script in (main_script, None):
                result, summary, _ = self.run_plan(script=script, omit_inputs=True, cli_exit=7)
                self.assertEqual(result.returncode, 7)
                self.assertIsNone(summary)

    def test_multimegabyte_diagnostics(self):
        for stack in (False, True):
            for action in ("what-if", "validate") if not stack else ("what-if",):
                for code, policy in (("ResourceDeployedMultipleTimes", "warn"),
                                     ("ResourceDeployedMultipleTimes", "fail"),
                                     ("NestedDeploymentShortCircuited", "warn"),
                                     ("NestedDeploymentShortCircuited", "fail")):
                    with self.subTest(stack=stack, action=action, code=code, policy=policy):
                        blocked = policy == "fail" and code == "NestedDeploymentShortCircuited"
                        payload = {"status": "Succeeded", "changes": [], "diagnostics": [
                            {"code": code, "target": f"module-{i}-" + "x" * 2000}
                            for i in range(2000)]}
                        self.assertGreater(len(json.dumps(payload)), 4_000_000)
                        result, summary, folder = self.run_plan(payload=payload, policy=policy,
                                                                stack=stack, action=action)
                        self.assertEqual(result.returncode, int(blocked), result.stderr)
                        self.assertNotIn("Argument list too long", result.stderr)
                        self.assertLess((folder / "step_00_validation.md").stat().st_size, 60000)
                        if action == "what-if" or blocked:
                            self.assertEqual(summary["diagnostics"]["count"], 2000)
                            self.assertEqual(summary["blocked"], blocked)
                            self.assertGreater((folder / "whatif-summary.json").stat().st_size, 4_000_000)
                            if blocked:
                                self.assertEqual(summary["blockedReason"], "Validation coverage was skipped.")

    def test_unusable_results_retain_atomic_error_summary(self):
        invalid = ["", "not JSON", "null", "{}", '{"status":"Failed","changes":[]}',
                   '{"status":"Succeeded","changes":{}}',
                   '{"status":"Succeeded","changes":[{"changeType":3,"resourceId":"example"}]}',
                   '{"status":"Succeeded","changes":[],"diagnostics":"broken"}',
                   '{"status":"Succeeded","changes":[],"diagnostics":false}',
                   '{"status":"Succeeded","changes":[],"potentialChanges":false}',
                   '{"status":"Succeeded","changes":[],"diagnostics":[{"code":{},"target":7}]}']
        for payload in invalid:
            for policy in ("warn", "fail", "ignore"):
                with self.subTest(payload=payload, policy=policy):
                    result, summary, folder = self.run_plan(payload=payload, policy=policy)
                    self.assertEqual(result.returncode, int(policy == "fail"), result.stderr)
                    self.assertIn("error", summary)
                    self.assertNotIn("counts", summary)
                    self.assertIsNone(summary["validationComplete"])
                    self.assertFalse((folder / "whatif-summary.json.tmp").exists())

    def test_untrusted_diagnostic_markdown_and_resource_skip(self):
        dangerous = "example`\r\n# forged-heading\n<a href='bad'>[link](bad)</a>" + "x" * 1000
        payload = {"status": "Succeeded", "changes": [], "diagnostics": [
            {"code": "ShortCircuitedResourceId", "target": "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Example/resources/example"},
            {"code": dangerous, "target": dangerous}]}
        result, summary, folder = self.run_plan(payload=payload)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(summary["validationComplete"])
        self.assertEqual(summary["diagnostics"]["deployments"], [])
        self.assertEqual(summary["diagnostics"]["unresolvedSkippedCount"], 1)
        markdown = (folder / "step_00_validation.md").read_text()
        self.assertIn("plan incomplete: validation coverage was skipped", markdown)
        self.assertNotIn("nested deployments were not validated", markdown)
        for injection in ("\n# forged-heading", "<a", "[link]", "\r", "/ `example`"):
            self.assertNotIn(injection, markdown)
        self.assertIn("&#96;", markdown)
        self.assertLess(len(markdown), 2000)

    def test_benign_is_not_skipped(self):
        result, summary, _ = self.run_plan("benign", "fail")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(summary["diagnostics"]["codes"], ["ResourceDeployedMultipleTimes"])
        self.assertTrue(summary["validationComplete"])
        self.assertFalse(summary["blocked"])

    def test_policies_both_platforms_and_engines(self):
        for stack in (False, True):
            for ado in (False, True):
                for policy in ("warn", "fail", "ignore"):
                    with self.subTest(stack=stack, ado=ado, policy=policy):
                        result, summary, folder = self.run_plan("skipped", policy, stack=stack, ado=ado)
                        self.assertEqual(result.returncode, int(policy == "fail"), result.stdout + result.stderr)
                        self.assertFalse(summary["validationComplete"])
                        self.assertFalse(summary["deterministic"])
                        self.assertEqual(summary["blocked"], policy == "fail")
                        self.assertEqual(summary["diagnostics"]["skippedCount"], 3)
                        self.assertEqual(summary["diagnostics"]["deployments"], ["module-one", "module-two"])
                        self.assertIn("2 nested deployments were not validated",
                                      (folder / "step_00_validation.md").read_text())
                        self.assertEqual("warning]" in result.stdout or "::warning::" in result.stdout,
                                         policy != "ignore")

    def test_validate_diagnostics_survive_clean_whatif(self):
        result, summary, _ = self.run_plan(policy="fail", prior_validate="skipped")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(summary["diagnostics"]["skippedCount"], 3)
        self.assertTrue(all(item["source"] == "validate" for item in summary["diagnostics"]["items"]))
        self.assertFalse(summary["validationComplete"])

    def test_comment_keeps_banner_when_diff_is_too_large(self):
        for ado in (False, True):
            with self.subTest(ado=ado):
                _, _, folder = self.run_plan("skipped", ado=ado)
                (folder / "step_a1_what-if.md").write_text("x" * 70000)
                env = dict(os.environ, PATH=f"{ROOT / 'tests/stubs'}:{os.environ['PATH']}",
                           LOG_PATH=str(folder), LOG_NAME="plan_comment", JOB_STATUS="",
                           EVENT_NO="1", COMMIT_SHA="0000000", EVENT_ACTION="opened",
                           EVENT_ACTOR="example", JOB_NAME="example", JOB_URL="https://example.invalid/job",
                           RUN_NUMBER="1", TOKEN="test-only", COMMENTS_URL="https://example.invalid/comments",
                           GITHUB_STEP_SUMMARY=str(folder / "comment-summary.md"),
                           COMMENT_REQUEST=str(folder / "request.json"))
                env.pop("TF_BUILD", None)
                if ado:
                    env["TF_BUILD"] = "True"
                result = subprocess.run(["bash", str(ROOT / "scripts/pr-comment.sh")],
                                        env=env, text=True, capture_output=True, timeout=15)
                self.assertEqual(result.returncode, 0, result.stderr)
                payload = json.loads((folder / "request.json").read_text())
                body = payload["comments"][0]["content"] if ado else payload["body"]
                self.assertIn("plan incomplete: validation coverage was skipped", body)
                self.assertIn("NestedDeploymentShortCircuited", body)
                self.assertIn("output is too long", body)

    def test_validate_result(self):
        for policy in ("warn", "fail", "ignore"):
            with self.subTest(policy=policy):
                result, summary, folder = self.run_plan("skipped", policy, action="validate")
                self.assertEqual(result.returncode, int(policy == "fail"), result.stdout + result.stderr)
                self.assertTrue((folder / "validate-diagnostics.json").exists())
                self.assertIn("plan incomplete", (folder / "job-summary.md").read_text())
                if policy == "fail":
                    self.assertTrue(summary["blocked"])
                    self.assertNotIn("counts", summary)

    def test_levels_and_cli_support(self):
        for level, canonical in (("provider", "Provider"), ("providerNoRbac", "ProviderNoRbac"), ("template", "Template")):
            with self.subTest(level=level):
                result, summary, folder = self.run_plan(level=level)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(summary["validationLevel"], canonical)
                self.assertIn(f"--validation-level {canonical}", (folder / "az-calls").read_text())
        result, _, _ = self.run_plan(level="Provider", supported=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not support", result.stderr)
        result, _, _ = self.run_plan(level="", supported=False)
        self.assertEqual(result.returncode, 0)

    def test_invalid_inputs_and_json(self):
        for options in (dict(policy="typo"), dict(level="typo"), dict(invalid=True, policy="fail")):
            result, _, _ = self.run_plan(**options)
            self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
