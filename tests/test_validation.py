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
                 prior_validate=None):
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
                   MOCK_INVALID_JSON=str(invalid).lower(),
                   DEPLOYMENT_MODE="stack" if stack else "deployment")
        env.pop("TF_BUILD", None)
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
        result = subprocess.run(["bash", str(ROOT / "scripts/az-deploy.sh"), action],
                                env=env, text=True, capture_output=True, timeout=15)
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
        self.assertEqual((folder / "az-calls").read_text().count(" what-if "), 1)
        self.assertIn("tags.environment", (folder / "step_a1_what-if.md").read_text())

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
                        self.assertIn("plan incomplete: 2 nested deployments were not validated",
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
                self.assertIn("plan incomplete: 2 nested deployments were not validated", body)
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
