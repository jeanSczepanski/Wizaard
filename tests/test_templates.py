"""Structural synthetic checks; these do not deploy CloudFormation."""
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]


class Loader(yaml.SafeLoader):
    pass


def intrinsic(loader, suffix, node):
    if isinstance(node, yaml.ScalarNode):
        value = loader.construct_scalar(node)
    elif isinstance(node, yaml.SequenceNode):
        value = loader.construct_sequence(node)
    else:
        value = loader.construct_mapping(node)
    return {suffix if suffix == "Ref" else f"Fn::{suffix}": value}


Loader.add_multi_constructor("!", intrinsic)


class TemplateTests(unittest.TestCase):
    def parse_script(self, command):
        with tempfile.TemporaryDirectory(prefix="syntax-", dir=ROOT / ".git") as folder:
            script = Path(folder) / "inline.ps1"
            script.write_text(command)
            checked = subprocess.run(
                ["pwsh", "-NoProfile", "-File", str(ROOT / "tests/Test-ScriptSyntax.ps1"), "-Path", str(script)],
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(checked.returncode, 0, checked.stdout + checked.stderr)

    def setUp(self):
        self.main = yaml.load((ROOT / "VeeamWizzard - Latest version.yaml").read_text(), Loader)
        self.addon = yaml.load((ROOT / "templates/maester-assessment.yaml").read_text(), Loader)

    def test_defaults(self):
        params = self.main["Parameters"]
        self.assertEqual(params["AssessmentEnabled"]["Default"], "true")
        self.assertEqual(params["AssessmentMode"]["Default"], "Recurring")
        self.assertEqual(params["AssessmentSchedule"]["Default"], "cron(0 2 * * ? *)")
        self.assertEqual(params["AssessmentRotationDays"]["Default"], 30)
        self.assertEqual(params["AssessmentRotationEnabled"]["Default"], "false")

    def test_nested_parameters_match(self):
        passed = self.main["Resources"]["MaesterAssessment"]["Properties"]["Parameters"]
        self.assertEqual(set(passed), set(self.addon["Parameters"]))
        self.assertEqual(self.main["Resources"]["MaesterAssessment"]["Condition"], "HasAssessment")

    def test_no_instance_ingress_or_internet(self):
        resources = self.main["Resources"]
        self.assertNotIn("SecurityGroupIngress", resources["InstanceSecurityGroup"]["Properties"])
        self.assertFalse(any(r["Type"] in {"AWS::EC2::NatGateway", "AWS::EC2::InternetGateway"} for r in resources.values()))
        endpoint = self.addon["Resources"]["SecretsEndpoint"]["Properties"]
        self.assertTrue(endpoint["PrivateDnsEnabled"])
        self.assertIn("PolicyDocument", endpoint)

    def test_rotation_permissions_conditional(self):
        resources = self.addon["Resources"]
        self.assertEqual(resources["RotationAccess"]["Condition"], "Rotate")
        self.assertEqual(resources["RotationAssociation"]["Condition"], "Rotate")
        read_policy = str(resources["AssessmentAccess"])
        self.assertNotIn("PutSecretValue", read_policy)
        self.assertNotIn("UpdateSecretVersionStage", read_policy)
        self.assertNotIn("AWS::SecretsManager::RotationSchedule", str(resources))

    def test_secret_retained_and_unseeded(self):
        secret = self.addon["Resources"]["CredentialSecret"]
        self.assertEqual(secret["DeletionPolicy"], "Retain")
        self.assertEqual(secret["UpdateReplacePolicy"], "Retain")
        self.assertIn('"authentication":"Unconfigured"', secret["Properties"]["SecretString"])

    def test_schedules_and_ps7(self):
        resources = self.addon["Resources"]
        association = resources["AssessmentAssociation"]["Properties"]
        self.assertIn("rate(30 minutes)", str(association["ScheduleExpression"]))
        self.assertEqual(association["MaxConcurrency"], "1")
        command = resources["AssessmentDocument"]["Properties"]["Content"]["mainSteps"][0]["inputs"]["runCommand"][0]["Fn::Sub"][0]
        self.assertIn("PowerShell\\7\\pwsh.exe", command)
        self.assertIn("Get-FileHash", command)
        self.assertIn("Get-AuthenticodeSignature", command)
        self.assertIn("taskkill.exe /PID $process.Id /T /F", command)
        # Extract/substitute the inline script for an independent PowerShell parse check.
        command = re.sub(r"\$\{[^}]+\}", "30", command)
        self.parse_script(command)

    def test_original_bootstrap_script_syntax(self):
        parts = self.main["Resources"]["VeeamServer"]["Properties"]["UserData"]["Fn::Base64"]["Fn::Join"][1]
        command = "".join(part if isinstance(part, str) else "synthetic" for part in parts)
        self.parse_script(command.replace("<powershell>", "").replace("</powershell>", ""))

    def test_report_upload_only(self):
        policy = str(self.addon["Resources"]["AssessmentAccess"])
        self.assertIn("s3:PutObject", policy)
        self.assertNotIn("s3:DeleteObject", policy)
        self.assertNotIn("sns:", str(self.addon))

    def test_recovery_and_tls_gates(self):
        source = (ROOT / "scripts/assessment/Invoke-Rotation.ps1").read_text()
        self.assertIn("rotation-approved.txt", source)
        self.assertIn("RequestingApplicationSecret", source)
        self.assertIn("Operator recovery required", source.replace("operator", "Operator"))
        self.assertLess(source.index("$journal.Phase = 'RequestingApplicationSecret'"), source.index("$response = Invoke-RotationPost '/api/v1/security/applications/self/secrets'"))
        self.assertIn("if (-not $recovering)", source)
        self.assertIn("$journal.Username -ne $credentialData.Secret.username", source)
        self.assertIn("$journal.RawResponse = $rawResponse", source)
        self.assertIn("Test-AssessmentTls $endpoint $false", source)
        self.assertIn("'LocalMachine'", source)


if __name__ == "__main__":
    unittest.main()
