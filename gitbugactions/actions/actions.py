import grp
import io
import logging
import os
import re
import shutil
import subprocess
import tarfile
import tempfile
import threading
import time
import traceback
import uuid
from abc import ABC, abstractmethod
from dataclasses import dataclass
from typing import Dict, List, Set

from junitparser import Error, TestCase

from gitbugactions.actions.action import Action
from gitbugactions.actions.workflow import GitHubWorkflow
from gitbugactions.actions.workflow_factory import GitHubWorkflowFactory
from gitbugactions.docker.client import DockerClient, remove_container_and_volumes
from gitbugactions.github_api import GithubToken
from gitbugactions.utils.repo_state_manager import RepoStateManager


class ActCacheDirManager:
    # We need to set a different cache dir for each worker to avoid conflicts
    # See https://github.com/nektos/act/issues/1885 -> "act's git actions download cache isn't process / thread safe"
    # Use /var/tmp instead of /tmp because /tmp is tmpfs (RAM-limited to ~3.8G), while /var/tmp resides on the root SSD with ~85G.
    __BASE_DIR: str = os.environ.get("ACT_CACHE_BASE", "/var/tmp/act-cache")
    __ACT_CACHE_DIR_LOCK: threading.Lock = threading.Lock()
    __ACT_CACHE_DIRS: Dict[str, bool] = dict()
    __DEFAULT_CACHE_DIR: str = os.path.join(
        os.environ.get("ACT_CACHE_BASE", "/var/tmp/act-cache"), "default"
    )

    @classmethod
    def init_act_cache_dirs(cls, n_dirs: int):
        with cls.__ACT_CACHE_DIR_LOCK:
            os.makedirs(cls.__BASE_DIR, exist_ok=True)
            # Clean up stale uuid directories from previous dead runs to conserve disk space
            for entry in os.scandir(cls.__BASE_DIR):
                if entry.is_dir() and entry.name != "default":
                    shutil.rmtree(entry.path, ignore_errors=True)

            # Generate the directories
            cls.__ACT_CACHE_DIRS = {
                os.path.join(
                    cls.__BASE_DIR, str(uuid.uuid4())
                ): True
                for _ in range(n_dirs)
            }

            # Create the directories
            for cache_dir in cls.__ACT_CACHE_DIRS:
                if not os.path.exists(cache_dir):
                    os.makedirs(os.path.join(cache_dir, "act"))
            if not os.path.exists(cls.__DEFAULT_CACHE_DIR):
                os.makedirs(cls.__DEFAULT_CACHE_DIR)

    @classmethod
    def acquire_act_cache_dir(cls) -> str:
        """
        A thread calls this method to acquire a free act cache dir from the queue
        """
        cls.__ACT_CACHE_DIR_LOCK.acquire()

        try:
            if len(cls.__ACT_CACHE_DIRS) == 0:
                logging.warning(
                    f"Using a default act cache dir. If running multiple threads you must use different act caches for each thread."
                )
                return cls.__DEFAULT_CACHE_DIR

            for cache_dir in cls.__ACT_CACHE_DIRS:
                if cls.__ACT_CACHE_DIRS[cache_dir]:
                    cls.__ACT_CACHE_DIRS[cache_dir] = False
                    return cache_dir

            logging.warning(f"No act cache dir is available. Using a random one...")

            return os.path.join(tempfile.gettempdir(), "act-cache", str(uuid.uuid4()))
        finally:
            cls.__ACT_CACHE_DIR_LOCK.release()

    @classmethod
    def return_act_cache_dir(cls, act_cache_dir: str):
        """
        A thread calls this method to return and free up the acquired act cache dir
        """
        cls.__ACT_CACHE_DIR_LOCK.acquire()

        try:
            # If the default cache dir, do nothing
            if act_cache_dir == cls.__DEFAULT_CACHE_DIR:
                return
            # If a managed one, make it free
            elif act_cache_dir in cls.__ACT_CACHE_DIRS:
                cls.__ACT_CACHE_DIRS[act_cache_dir] = True
                return
            # If a random one delete it
            elif os.path.exists(act_cache_dir):
                shutil.rmtree(act_cache_dir, ignore_errors=True)
                return
        finally:
            cls.__ACT_CACHE_DIR_LOCK.release()

    @classmethod
    def cache_action(cls, action: Action):
        """
        Downloads an action to the base cache dir and creates a symlink to it in every act cache dir
        Note: because every action is unique, we do not need locks here
        """
        try:
            # Download the action to the base cache dir
            # The name of the diretory is in the format <org>-<repo>@<ref>
            action_dir_name = f"{action.org}-{action.repo}@{action.ref}"
            action_dir = os.path.join(cls.__DEFAULT_CACHE_DIR, action_dir_name)
            action.download(action_dir)

            # Create a symlink to the action in every act cache dir
            for cache_dir in cls.__ACT_CACHE_DIRS:
                symlink_path = os.path.join(cache_dir, "act", action_dir_name)
                os.makedirs(os.path.dirname(symlink_path), exist_ok=True)
                if not os.path.exists(symlink_path):
                    try:
                        os.symlink(action_dir, symlink_path)
                    except FileExistsError:
                        pass
        except Exception:
            logging.error(
                f"Error while caching action {action.declaration}: {traceback.format_exc()}"
            )


@dataclass
class ActTestsRun:
    failed: bool
    tests: List[TestCase]
    stdout: str
    stderr: str
    workflow: GitHubWorkflow
    workflow_name: str
    build_tool: str
    elapsed_time: int
    default_actions: bool
    return_code: int

    @property
    def failed_tests(self) -> List[TestCase]:
        failed_tests = []
        for test in self.tests:
            # Check if it is failed (not passed, not skipped and without errors)
            if (
                not test.is_passed
                and not test.is_skipped
                and not any(map(lambda r: isinstance(r, Error), test.result))
            ):
                failed_tests.append(test)
        return failed_tests

    @property
    def erroring_tests(self) -> List[TestCase]:
        erroring_tests = []
        for test in self.tests:
            # Check if it is erroring (not passed, not skipped, and with erorrs)
            if any(map(lambda r: isinstance(r, Error), test.result)):
                erroring_tests.append(test)
        return erroring_tests

    def asdict(self) -> Dict:
        res = {}

        for k, v in self.__dict__.items():
            if k == "tests":
                res[k] = []
                for test in self.tests:
                    results = []
                    for result in test.result:
                        results.append(
                            {
                                "result": result.__class__.__name__,
                                "message": result.message,
                                "type": result.type,
                            }
                        )
                    if len(results) == 0:
                        results.append({"result": "Passed", "message": "", "type": ""})

                    res[k].append(
                        {
                            "classname": test.classname,
                            "name": test.name,
                            "time": test.time,
                            "results": results,
                            "stdout": test.system_out,
                            "stderr": test.system_err,
                        }
                    )
            elif k == "workflow":
                res[k] = {
                    "path": self.workflow.path,
                    "type": self.workflow.get_build_tool(),
                }
            else:
                res[k] = v

        return res


class ActFailureStrategy(ABC):
    @abstractmethod
    def failed(self, tests_run: ActTestsRun) -> bool:
        pass


class ActTestsFailureStrategy(ActFailureStrategy):
    def failed(self, run: ActTestsRun) -> bool:
        return (
            # Failed run with failed tests but with memory limit exceed should not
            # be considered. We do not check the return code because act does not
            # pass the code from the container.
            run.return_code == 1  # Increase performance by avoiding
            and len(run.failed_tests) != 0  # to check the output in every run
            and (
                "exitcode '137'" in run.stderr
                or "exitcode '137': failure" in run.stdout
            )
        ) or (
            # 124 is the return code for the timeout
            (run.return_code == 124)
            or (len(run.failed_tests) == 0 and run.return_code != 0)
            or len(run.erroring_tests) > 0
        )


class ActCheckCodeFailureStrategy(ActFailureStrategy):
    def failed(self, run: ActTestsRun) -> bool:
        return run.return_code != 0


class Act:
    __ACT_PATH = "act"
    __ACT_CHECK = False
    __IMAGE_SETUP = False
    __FLAGS = f"--pull=false --no-cache-server"
    __SETUP_LOCK = threading.Lock()
    __MEMORY_LIMIT = "7g"
    # Default base image to build the runner image from if none specified
    __DEFAULT_BASE_IMAGE = "nunosaavedra/gitbug-actions:setup"
    # Image that is built locally with correct permissions set
    __DEFAULT_IMAGE = "gitbugactions:latest"

    def __init__(
        self,
        reuse: bool = False,
        timeout=5,
        runner_image: str = __DEFAULT_IMAGE,
        offline: bool = False,
        fail_strategy: ActFailureStrategy = ActTestsFailureStrategy(),
        base_image: str | None = None,
    ):
        """
        Args:
            timeout (int): Timeout in minutes
            runner_image (str): Name of the runner image to use
            offline (bool): Whether to run in offline mode
            fail_strategy (ActFailureStrategy): Strategy to determine test failures
            base_image (str): Base image to use for building the runner image. If None, uses default.
        """
        Act.__check_act()
        Act.__setup_image(runner_image, base_image)
        self.reuse = reuse
        self.offline = offline
        # Run act with -b (bind working directory) and --reuse (keep container for export/extraction)
        self.flags = "-b --reuse"

        self.__DEFAULT_RUNNERS = (
            f"-P ubuntu-latest={runner_image} "
            f"-P ubuntu-24.04={runner_image} "
            f"-P ubuntu-22.04={runner_image} "
            f"-P ubuntu-20.04={runner_image}"
        )
        self.timeout = timeout
        self.fail_strategy = fail_strategy

    @staticmethod
    def __check_act():
        if Act.__ACT_CHECK:
            return

        run = subprocess.run(
            f"{Act.__ACT_PATH} --help", shell=True, capture_output=True
        )
        if run.returncode != 0:
            logging.error("Act is not correctly installed")
            exit(-1)
        Act.__ACT_CHECK = True

    @staticmethod
    def __setup_image(runner_image: str, base_image: str | None = None):
        with Act.__SETUP_LOCK:
            client = DockerClient.getInstance()
            if Act.__IMAGE_SETUP:
                return
            elif any(
                tag in (runner_image, f"localhost/{runner_image}", f"docker.io/library/{runner_image}")
                for img in client.images.list()
                for tag in img.tags
            ):
                Act.__IMAGE_SETUP = True
                return
            elif runner_image != Act.__DEFAULT_IMAGE:
                logging.error(f"Base image {runner_image} does not exist")
                exit(-1)

            # Creates crawler image
            base = base_image if base_image else Act.__DEFAULT_BASE_IMAGE
            logging.info(f"🐳 [Docker Setup] Runner image '{runner_image}' not found locally.")
            logging.info(f"🐳 [Docker Setup] Building '{runner_image}' from base '{base}'...")
            logging.info("🐳 [Docker Setup] Note: Pulling base image on first run may take several minutes...")
            t_setup_start = time.time()

            if len(client.images.list(name="gitbugactions")) > 0:
                client.images.remove(image="gitbugactions")

            with open("Dockerfile", "w") as f:
                client = DockerClient.getInstance()
                dockerfile = f"FROM {base}\n"
                dockerfile += f"USER root\n"
                dockerfile += f"RUN usermod -u 4000000 runneradmin && \\\n"
                dockerfile += f"    (groupadd -o -g {os.getgid()} {grp.getgrgid(os.getgid()).gr_name} || true) && \\\n"
                dockerfile += f"    usermod -G {os.getgid()} runner && \\\n"
                dockerfile += f"    usermod -o -u {os.getuid()} runner && \\\n"
                dockerfile += f"    curl -sL https://nodejs.org/dist/v20.18.0/node-v20.18.0-linux-x64.tar.gz -o /tmp/node.tar.gz && \\\n"
                dockerfile += f"    tar -xzf /tmp/node.tar.gz -C /tmp && \\\n"
                dockerfile += f"    cp -rf /tmp/node-v20.18.0-linux-x64/* /usr/local/ && \\\n"
                dockerfile += f"    rm -rf /tmp/node.tar.gz /tmp/node-v20.18.0-linux-x64\n"
                # Avoids problems with Rust projects in certain hosts
                dockerfile += f'ENV RUSTUP_HOME="/usr/share/rust/.rustup"\n'
                dockerfile += f"USER runner\n"
                f.write(dockerfile)

            client.images.build(path="./", tag="gitbugactions:latest", forcerm=True)
            os.remove("Dockerfile")
            Act.__IMAGE_SETUP = True
            logging.info(f"✅ [Docker Setup] Runner image '{runner_image}' ready in {time.time() - t_setup_start:.1f}s!")

    @staticmethod
    def set_memory_limit(limit: str):
        Act.__MEMORY_LIMIT = limit

    def run_act(
        self, repo_path, workflow: GitHubWorkflow, act_cache_dir: str
    ) -> ActTestsRun:
        # Clean up before running
        RepoStateManager.clean_act_result_dir(repo_path)

        run_uuid = str(uuid.uuid4())
        container_opts = f"-u {os.getuid()}:{os.getgid()} --memory={Act.__MEMORY_LIMIT}"
        if self.offline:
            container_opts += " --network none"
        container_opts += f" --label gitbugactions_run={run_uuid}"

        command = f"cd {repo_path}; "
        command += f"ACT_DISABLE_VERSION_CHECK=1 XDG_CACHE_HOME='{act_cache_dir}' timeout {self.timeout * 60} {Act.__ACT_PATH} {self.__DEFAULT_RUNNERS} {Act.__FLAGS} {self.flags} --container-options '{container_opts}'"
        if GithubToken.has_tokens():
            token: GithubToken = GithubToken.get_token()
            command += f" -s GITHUB_TOKEN={token.token}"
        command += f" -W {workflow.path}"

        wf_display = workflow.path if hasattr(workflow, "path") else "workflow"
        logging.info(f"      [Act Engine] Executing '{wf_display}' via act (timeout: {self.timeout}m)...")

        client = DockerClient.getInstance()
        pre_existing_container_ids = set()
        try:
            pre_existing_container_ids = {c.id for c in client.containers.list(all=True)}
        except Exception as e:
            logging.debug(f"Could not list pre-existing containers: {e}")

        start_time = time.time()
        run = subprocess.run(command, shell=True, capture_output=True)
        end_time = time.time()
        dur = end_time - start_time
        logging.info(f"      [Act Engine] Finished in {dur:.1f}s (exit code: {run.returncode})")

        # Under rootless podman, act chowns repo_path to container user (mapped to subuids on host).
        # Restore host user ownership so host python can read test reports and delete temp files cleanly.
        # Line ~388 in run_act():
        if shutil.which("podman"):
            subprocess.run(
                ["podman", "unshare", "chown", "-R", "0:0", repo_path],
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )

        stdout = run.stdout.decode("utf-8")
        stderr = run.stderr.decode("utf-8")

        new_containers = []
        try:
            new_containers = client.containers.list(
                all=True, filters={"label": f"gitbugactions_run={run_uuid}"}
            )
        except Exception as e:
            logging.debug(f"Could not list containers by label: {e}")

        if not new_containers:
            try:
                wf_name = str(workflow.doc.get("name", ""))
                clean_wf = re.sub(r"[^a-zA-Z0-9_.-]", "-", wf_name) if wf_name else ""
                wf_file = os.path.splitext(os.path.basename(workflow.path))[0]
                clean_file = re.sub(r"[^a-zA-Z0-9_.-]", "-", wf_file)

                for c in client.containers.list(all=True):
                    if c.id not in pre_existing_container_ids:
                        if clean_wf and clean_wf[:25] in c.name:
                            new_containers.append(c)
                        elif clean_file and clean_file[:25] in c.name:
                            new_containers.append(c)
            except Exception as e:
                logging.debug(f"Could not list new containers fallback: {e}")

        try:
            tests = workflow.get_test_results(repo_path)
        except Exception as e:
            logging.warning(
                f"Failed to parse test results from host path '{repo_path}': {e}"
            )
            tests = []
        if not tests:
            for container in new_containers:
                try:
                    with tempfile.TemporaryDirectory() as extract_dir:
                        stream, _ = container.get_archive(repo_path)
                        file_bytes = b"".join(stream)
                        with tarfile.open(fileobj=io.BytesIO(file_bytes)) as tar:
                            tar.extractall(path=extract_dir)
                        extracted_repo = os.path.join(
                            extract_dir, os.path.basename(os.path.normpath(repo_path))
                        )
                        extracted_tests = workflow.get_test_results(extracted_repo)
                        if not extracted_tests:
                            extracted_tests = workflow.get_test_results(extract_dir)
                        if extracted_tests:
                            tests = extracted_tests
                            break
                except Exception as e:
                    logging.debug(
                        f"Could not extract test results from container {container.name}: {e}"
                    )

        if not self.reuse:
            for container in new_containers:
                remove_container_and_volumes(client, container)

        if not tests:
            tests = workflow.get_test_results(
                os.path.join(
                    repo_path,
                    ".act-result",
                    os.path.basename(os.path.normpath(repo_path)),
                )
            )

        tests_run = ActTestsRun(
            failed=False,
            tests=tests,
            stdout=stdout,
            stderr=stderr,
            workflow=workflow,
            workflow_name=workflow.doc["name"],
            build_tool=workflow.get_build_tool(),
            elapsed_time=end_time - start_time,
            default_actions=False,
            return_code=run.returncode,
        )

        if self.fail_strategy.failed(tests_run):
            tests_run.failed = True
            logging.error(f"ACT RETURN CODE: {run.returncode}")
            logging.error(f"ACT STDOUT: {stdout[-2000:]}")
            logging.error(f"ACT STDERR: {stderr[-2000:]}")

        updated_tokens = set()
        if GithubToken.has_tokens():
            token.update_rate_limit()
            updated_tokens.add(token.token)
            for token in workflow.tokens:
                if token.token not in updated_tokens:
                    token.update_rate_limit()

        return tests_run


class GitHubActions:
    """
    Class to handle GitHub Actions
    """

    def __init__(
        self,
        repo_path,
        language: str | None,
        keep_containers: bool = False,
        runner_image: str = "gitbugactions:latest",
        offline: bool = False,
        base_image: str | None = None,
        instrument_workflows: bool = True,
    ):
        self.repo_path = repo_path
        self.keep_containers = keep_containers
        self.language: str = language.strip().lower() if language else ""
        self.workflows: List[GitHubWorkflow] = []
        self.test_workflows: List[GitHubWorkflow] = []
        self.runner_image = runner_image
        self.offline = offline
        self.base_image = base_image
        self.instrument_workflows = instrument_workflows
        workflows_path = os.path.join(repo_path, ".github", "workflows")
        for dirpath, dirnames, filenames in os.walk(workflows_path):
            yaml_files = list(
                filter(
                    lambda file: file.endswith(".yml") or file.endswith(".yaml"),
                    filenames,
                )
            )
            for file in yaml_files:
                # Skip the workflow if it is already instrumented
                if "gitbugactions-crawler" in file:
                    continue

                # Create workflow object according to the language and build system
                workflow: GitHubWorkflow = GitHubWorkflowFactory.create_workflow(
                    os.path.join(dirpath, file), self.language
                )

                self.workflows.append(workflow)
                if not workflow.has_tests():
                    continue

                if not self.instrument_workflows:
                    self.test_workflows.append(workflow)
                    continue

                workflow.instrument_jobs()
                if not workflow.doc.get("jobs"):
                    continue
                if workflow.has_matrix_include_exclude():
                    continue

                workflow.instrument_os()
                workflow.instrument_on_events()
                workflow.instrument_strategy()
                workflow.instrument_cache_steps()
                workflow.instrument_setup_steps()
                workflow.instrument_test_steps(repo_clone=self.repo_path)
                if offline:
                    workflow.instrument_offline_execution()
                else:
                    workflow.instrument_online_execution()

                filename = os.path.basename(workflow.path)
                dirpath = os.path.dirname(workflow.path)
                new_filename = (
                    filename.split(".")[0]
                    + "-gitbugactions-crawler."
                    + filename.split(".")[1]
                )
                new_path = os.path.join(dirpath, new_filename)
                workflow.path = new_path

                self.test_workflows.append(workflow)

        def _wf_sort_key(wf: GitHubWorkflow):
            bname = os.path.basename(wf.path).lower()
            is_dep_rel = any(
                k in bname
                for k in (
                    "release",
                    "deploy",
                    "publish",
                    "e2e",
                    "windows",
                    "macos",
                    "osx",
                    "emscripten",
                    "android",
                    "ios",
                    "docker",
                    "coverage",
                    "tutorial",
                    "bench",
                    "fuzz",
                )
            )
            is_primary = any(
                k in bname
                for k in ("test", "ci", "unit", "check", "build", "main", "linux")
            )
            return (1 if is_dep_rel else 0, 0 if is_primary else 1, bname)

        self.test_workflows.sort(key=_wf_sort_key)

    def get_actions(self) -> Set[Action]:
        actions: Set[Action] = set()
        for workflow in self.test_workflows:
            actions.update(workflow.get_actions())
        return actions

    def save_workflows(self):
        for workflow in self.test_workflows:
            if not os.path.exists(os.path.dirname(workflow.path)):
                os.makedirs(os.path.dirname(workflow.path))
            workflow.save_yaml(workflow.path)

    def delete_workflow(self, workflow):
        if os.path.exists(workflow.path):
            try:
                os.remove(workflow.path)
            except PermissionError:
                if shutil.which("podman"):
                    subprocess.run(
                        ["podman", "unshare", "rm", "-f", workflow.path],
                        check=False,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )

    def remove_workflow(self, rem_workflow):
        for i, workflow in enumerate(self.test_workflows):
            if rem_workflow.path == workflow.path:
                self.test_workflows.pop(i)
                self.delete_workflow(workflow)
                break

    def delete_workflows(self):
        for workflow in self.test_workflows:
            self.delete_workflow(workflow)

    def run_workflow(
        self,
        workflow: GitHubWorkflow,
        act_cache_dir: str,
        act_fail_strategy: ActFailureStrategy = ActTestsFailureStrategy(),
        timeout: int = 10,
    ) -> ActTestsRun:
        # Clean up before running
        RepoStateManager.clean_act_result_dir(self.repo_path)

        act = Act(
            self.keep_containers,
            timeout=timeout,
            runner_image=self.runner_image,
            offline=self.offline,
            fail_strategy=act_fail_strategy,
            base_image=self.base_image,
        )
        return act.run_act(self.repo_path, workflow, act_cache_dir=act_cache_dir)

    def remove_containers(self):
        client = DockerClient.getInstance()
        ancestors = [
            "gitbugactions:latest",
        ]

        for container in client.containers.list(filters={"ancestor": ancestors}):
            container.stop()
            container.remove(v=True, force=True)
