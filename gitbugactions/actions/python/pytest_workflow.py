import re
from pathlib import Path
from typing import List

from junitparser import TestCase

from gitbugactions.actions.multi.junitxmlparser import JUnitXMLParser
from gitbugactions.actions.workflow import GitHubWorkflow


class PytestWorkflow(GitHubWorkflow):
    BUILD_TOOL_KEYWORDS = {"pytest", "py.test"}
    __PYTEST_INVOCATION = re.compile(
        r"(?m)(^|[;&|]+\s*)"
        r"(\s*(?:[\w]+=\S+\s+)*"
        r"(?:(?:poetry|pipenv|pdm|uv|hatch)\s+run\s+|"
        r"coverage\s+run\s+(?:-\S+\s+)*-m\s+|"
        r"python(?:[23](?:\.\d+)?)?\s+(?:-\S+\s+)*-m\s+)?)"
        r"(pytest|py\.test)(?=\s|$)"
    )

    def _is_test_command(self, command) -> bool:
        if not isinstance(command, str):
            return False
        return bool(PytestWorkflow.__PYTEST_INVOCATION.search(command))

    def instrument_test_steps(self, **kwargs):
        if "jobs" in self.doc:
            for _, job in self.doc["jobs"].items():
                if "steps" in job:
                    for step in job["steps"]:
                        if "run" in step and self._is_test_command(step["run"]):
                            if "--junitxml" in step["run"]:
                                step["run"] = re.sub(
                                    r"--junitxml(?:=|\s+)[^\s]+",
                                    "--junitxml=report.xml",
                                    step["run"],
                                )
                            else:
                                step["run"] = PytestWorkflow.__PYTEST_INVOCATION.sub(
                                    r"\1\2\3 --junitxml=report.xml",
                                    step["run"],
                                    count=1,
                                )

    def get_test_results(self, repo_path) -> List[TestCase]:
        parser = JUnitXMLParser()
        return parser.get_test_results(str(Path(repo_path, "report.xml")))

    def get_build_tool(self) -> str:
        return "pytest"
