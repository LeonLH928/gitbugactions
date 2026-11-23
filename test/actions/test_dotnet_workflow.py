import unittest
from unittest.mock import MagicMock, patch
import yaml

from gitbugactions.actions.csharp.dotnet_workflow import DotNetWorkflow
from gitbugactions.actions.csharp.helpers import DotNetProjectAnalyzer


class TestDotNetWorkflow(unittest.TestCase):
    def setUp(self):
        # Sample workflow YAML
        workflow_yaml = """
        name: .NET Build and Test
        
        on:
          push:
            branches: [ main ]
          pull_request:
            branches: [ main ]
            
        jobs:
          build:
            runs-on: ubuntu-latest
            steps:
            - uses: actions/checkout@v2
            - name: Setup .NET
              uses: actions/setup-dotnet@v1
              with:
                dotnet-version: 6.0.x
            - name: Restore dependencies
              run: dotnet restore
            - name: Build
              run: dotnet build --no-restore
            - name: Test
              run: dotnet test --no-build
        """

        # Parse YAML to dict
        workflow_dict = yaml.safe_load(workflow_yaml)

        # Create DotNetWorkflow instance
        self.workflow = DotNetWorkflow("owner/repo")
        self.workflow.doc = workflow_dict  # Set the workflow document directly

    def test_is_test_command(self):
        # Test various commands to check if they are recognized as test commands
        self.assertTrue(self.workflow._is_test_command("dotnet test"))
        self.assertTrue(self.workflow._is_test_command("dotnet test --no-build"))
        self.assertTrue(
            self.workflow._is_test_command("dotnet test ./tests/MyProject.Tests")
        )
        self.assertFalse(self.workflow._is_test_command("dotnet build"))
        self.assertFalse(self.workflow._is_test_command("dotnet restore"))

    @patch.object(DotNetProjectAnalyzer, "analyze_repository")
    def test_instrument_test_steps(self, mock_analyze_repo):
        # Mock the project analysis
        mock_analyze_repo.return_value = ({"src"}, {"test"})

        # Instrument the test steps
        self.workflow.instrument_test_steps(repo_clone="mock_repo_path")

        # Check if test command was properly instrumented
        build_step = self.workflow.doc["jobs"]["build"]["steps"][4]
        self.assertIn("JUnitXml.TestLogger", build_step["run"])
        test_step = self.workflow.doc["jobs"]["build"]["steps"][5]
        self.assertIn(
            '--logger:"junit;LogFilePath=TestResults/test-results.xml"',
            test_step["run"],
        )

    @patch.object(DotNetProjectAnalyzer, "analyze_repository")
    def test_set_project_structure(self, mock_analyze_repo):
        # Mock the project analysis
        mock_analyze_repo.return_value = ({"src/App", "src/Core"}, {"tests/UnitTests"})

        # Mock GitHub API
        github_api = MagicMock()

        # Get project structure
        self.workflow.set_project_structure(github_api)

        # Verify results
        self.assertEqual(self.workflow.source_dirs, {"src/App", "src/Core"})
        self.assertEqual(self.workflow.test_dirs, {"tests/UnitTests"})

        # Verify analyzer was created and used
        self.assertIsNotNone(self.workflow.analyzer)
        mock_analyze_repo.assert_called_once()

    @patch.object(DotNetProjectAnalyzer, "analyze_repository")
    def test_set_project_structure_cached(self, mock_analyze_repo):
        # Set cached values
        self.workflow.source_dirs = {"src/App"}
        self.workflow.test_dirs = {"tests/UnitTests"}

        # Mock GitHub API
        github_api = MagicMock()

        # Get project structure
        self.workflow.set_project_structure(github_api)

        # Verify cached results are returned
        self.assertEqual(self.workflow.source_dirs, {"src/App"})
        self.assertEqual(self.workflow.test_dirs, {"tests/UnitTests"})

        # Verify analyzer was not called
        mock_analyze_repo.assert_not_called()

    @patch.object(DotNetProjectAnalyzer, "analyze_repository")
    def test_set_project_structure_error(self, mock_analyze_repo):
        # Mock the project analysis to raise an exception
        mock_analyze_repo.side_effect = Exception("API error")

        # Mock GitHub API
        github_api = MagicMock()

        # Get project structure
        self.workflow.set_project_structure(github_api)

        # Verify default values are returned on error
        self.assertEqual(self.workflow.source_dirs, {"src", "."})
        self.assertEqual(self.workflow.test_dirs, {"test", "tests"})

    @patch.object(DotNetProjectAnalyzer, "analyze_repository")
    def test_instrument_test_steps_multi_job(self, mock_analyze_repo):
        mock_analyze_repo.return_value = ({"src"}, {"tests/A", "tests/B"})
        multi_job_yaml = """
        name: Multi-Job .NET CI
        on: [push]
        jobs:
          unit:
            runs-on: ubuntu-latest
            steps:
              - uses: actions/checkout@v2
              - run: dotnet test tests/A
          integration:
            runs-on: ubuntu-latest
            steps:
              - uses: actions/checkout@v2
              - run: dotnet test tests/B
        """
        wf = DotNetWorkflow("owner/repo")
        wf.doc = yaml.safe_load(multi_job_yaml)
        wf.instrument_test_steps(repo_clone="mock_repo_path")

        for job_name in ("unit", "integration"):
            runs = [s["run"] for s in wf.doc["jobs"][job_name]["steps"] if "run" in s]
            self.assertEqual(len(runs), 3)
            self.assertIn("JUnitXml.TestLogger", runs[0])
            self.assertIn("JUnitXml.TestLogger", runs[1])
            self.assertIn('--logger:"junit;LogFilePath=TestResults/test-results.xml"', runs[2])

    @patch.object(DotNetProjectAnalyzer, "analyze_repository")
    def test_instrument_test_steps_multiline_and_semicolon(self, mock_analyze_repo):
        mock_analyze_repo.return_value = ({"src"}, {"tests/A"})
        wf_yaml = """
        name: .NET CI
        on: [push]
        jobs:
          test:
            runs-on: ubuntu-latest
            steps:
              - uses: actions/checkout@v4
              - name: Multiline
                run: |
                  dotnet test --project ./tests/A/A.csproj
                  dotnet test --configuration Release --logger trx;LogFileName=out.trx
        """
        wf = DotNetWorkflow("owner/repo")
        wf.doc = yaml.safe_load(wf_yaml)
        wf.instrument_test_steps(repo_clone="mock_repo_path")

        logger_step = wf.doc["jobs"]["test"]["steps"][1]["run"]
        self.assertIn("|| true", logger_step)
        self.assertIn("dotnet add package JUnitXml.TestLogger)", logger_step)

        test_lines = wf.doc["jobs"]["test"]["steps"][2]["run"].splitlines()
        self.assertEqual(len(test_lines), 2)
        self.assertEqual(
            test_lines[0],
            'dotnet test --logger:"junit;LogFilePath=TestResults/test-results.xml" --project ./tests/A/A.csproj',
        )
        self.assertEqual(
            test_lines[1],
            'dotnet test --logger:"junit;LogFilePath=TestResults/test-results.xml" --configuration Release --logger trx;LogFileName=out.trx',
        )


if __name__ == "__main__":
    unittest.main()
