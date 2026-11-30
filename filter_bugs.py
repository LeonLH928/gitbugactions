import json
import logging
import os
import shutil
import sys
import tempfile
import time
import traceback
import uuid
from concurrent.futures import Future, ThreadPoolExecutor, as_completed
from typing import Callable, Dict, List, Optional, Tuple

import fire
import pygit2
import tqdm
from junitparser import TestCase
from pathlib import Path

from collect_bugs import BugPatch
from gitbugactions.actions.actions import Act, ActCacheDirManager, ActTestsRun
from gitbugactions.docker.client import DockerClient
from gitbugactions.docker.export import create_diff_image
from gitbugactions.test_executor import TestExecutor
from gitbugactions.utils.repo_utils import delete_repo_clone
from gitbugactions.utils.repo_state_manager import RepoStateManager
from run_bug import get_default_actions, get_diff_path


def run_commit(
    bug: BugPatch,
    repo_clone: pygit2.Repository,
    diff_folder_path: str,
    image_name: str,
    test_fn: Callable[[], Optional[List[ActTestsRun]]],
    offline: bool,
    use_default_actions: bool = False,
) -> Optional[List[ActTestsRun]]:
    act_cache_dir = ActCacheDirManager.acquire_act_cache_dir()
    try:
        # FIXME: we shouldn't need to call this here, but we have to do it because the get_default_actions script will inspect the repo state
        RepoStateManager.reset_to_commit(repo_clone, bug.commit)

        default_actions = None
        if use_default_actions:
            default_actions = get_default_actions(
                diff_folder_path, repo_clone, bug.language
            )

        executor = TestExecutor(
            repo_clone,
            bug.language,
            act_cache_dir,
            default_actions,
            runner_image=image_name,
        )

        return test_fn(executor, offline)
    except Exception as e:
        traceback.print_exc()
    finally:
        ActCacheDirManager.return_act_cache_dir(act_cache_dir)


def equal_test_results(old_test_results: List[Dict], new_test_results: List[TestCase]):
    def check_test(old_test: Dict, new_test: TestCase):
        # Different test
        if not (
            old_test["name"] == new_test.name
            and old_test["classname"] == new_test.classname
        ):
            return False
        # Test is passed
        if new_test.is_passed and old_test["results"][0]["result"] == "Passed":
            return True
        if len(old_test["results"]) != len(new_test.result):
            return False
        aux_new_test_result = list(new_test.result)
        for old_result in old_test["results"]:
            for i, new_result in enumerate(aux_new_test_result):
                if old_result["result"] == new_result.__class__.__name__:
                    aux_new_test_result.pop(i)
                    break
            else:
                return False
        return True

    if len(old_test_results) != len(new_test_results):
        return False

    aux_new_test_results = list(new_test_results)
    for old_test in old_test_results:
        for i, new_test in enumerate(aux_new_test_results):
            if check_test(old_test, new_test):
                aux_new_test_results.pop(i)
                break
        else:
            return False
    return True


def _flatten_tests(run_list: Optional[List[ActTestsRun]]) -> List[TestCase]:
    tests: List[TestCase] = []
    for act_run in run_list or []:
        if act_run and act_run.tests:
            tests.extend(act_run.tests)
    return tests


def _flatten_baseline_tests(baseline_runs: Optional[List[Dict]]) -> List[Dict]:
    tests: List[Dict] = []
    for act_run in baseline_runs or []:
        if act_run and act_run.get("tests"):
            tests.extend(act_run["tests"])
    return tests


def _testcases_to_dicts(tests: List[TestCase]) -> List[Dict]:
    serialized: List[Dict] = []
    for test in tests:
        results = [
            {"result": res.__class__.__name__} for res in (test.result or [])
        ]
        if not results:
            results.append({"result": "Passed"})
        serialized.append(
            {
                "classname": test.classname,
                "name": test.name,
                "results": results,
            }
        )
    return serialized


def _is_nondeterministic(runs_group: List[Optional[List[ActTestsRun]]]) -> bool:
    """True if at least two executions in runs_group disagree on parsed test outcomes."""
    if len(runs_group) < 2:
        return False
    flattened = [_flatten_tests(r) for r in runs_group]
    non_empty = [bool(t) for t in flattened]
    if any(non_empty) and not all(non_empty):
        return True
    if not any(non_empty):
        return False
    first_dicts = _testcases_to_dicts(flattened[0])
    return any(
        not equal_test_results(first_dicts, tests) for tests in flattened[1:]
    )


def _run_failed(run_list: Optional[List[ActTestsRun]]) -> bool:
    if not run_list:
        return True
    for run in run_list:
        if (
            run.failed
            or run.return_code != 0
            or len(run.failed_tests) > 0
            or len(run.erroring_tests) > 0
        ):
            return True
    return False


def _has_infra_evidence(runs_group: List[Optional[List[ActTestsRun]]]) -> bool:
    for run_list in runs_group:
        for act_run in run_list or []:
            if act_run.return_code == 124 or "exitcode '137'" in (
                (act_run.stdout or "") + (act_run.stderr or "")
            ):
                return True
    return False


def _is_clean_pass_run(run_list: Optional[List[ActTestsRun]]) -> bool:
    if not run_list:
        return False
    total_tests = 0
    for run in run_list:
        if run.failed or run.return_code != 0:
            return False
        tests = run.tests or []
        total_tests += len(tests)
        for t in tests:
            if any(
                res.__class__.__name__ in ("Failure", "Error")
                for res in (t.result or [])
            ):
                return False
    return total_tests > 0


def filter_bug(
    bug: Dict,
    repo_clone: pygit2.Repository,
    export_path: str,
    offline: bool,
    n_executions: int,
    base_image: str | None = None,
    use_default_actions: bool = False,
) -> str:
    owns_image = False
    try:
        repo_name = bug["repository"].replace("/", "-")
        bug_patch: BugPatch = BugPatch.from_dict(bug, repo_clone)
        diff_folder_path = os.path.join(export_path, repo_name, bug_patch.commit)
        logging.info(
            f"   ↳ [Filter Run] Đang kiểm tra tính lặp lại {n_executions} lần cho "
            f"{bug['repository']}@{bug['commit_hash'][:8]} (strategy: {bug.get('strategy', 'N/A')})..."
        )
        t_filter0 = time.time()

        Act(base_image=base_image)  # Pass base_image to Act initialization
        image_name = f"gitbugactions-run-bug:{str(uuid.uuid4())}"
        docker_client = DockerClient.getInstance()
        # Export is skipped for failing current commits (Type E): fall back to base image
        diff_path = (
            get_diff_path(diff_folder_path) if os.path.isdir(diff_folder_path) else None
        )
        owns_image = diff_path is not None
        if owns_image:
            create_diff_image("gitbugactions:latest", image_name, diff_path)
        else:
            image_name = "gitbugactions:latest"

        previous_commit_runs = []
        current_commit_runs = []

        for _ in range(n_executions):
            run = run_commit(
                bug_patch,
                repo_clone,
                diff_folder_path,
                image_name,
                bug_patch.test_previous_commit,
                offline=offline,
                use_default_actions=use_default_actions,
            )
            previous_commit_runs.append(run)

            run = run_commit(
                bug_patch,
                repo_clone,
                diff_folder_path,
                image_name,
                bug_patch.test_current_commit,
                offline=offline,
                use_default_actions=use_default_actions,
            )
            current_commit_runs.append(run)

        strategy = bug.get("strategy", "")
        is_build_strategy = strategy in (
            "DEPENDENCY_CONFLICT",
            "PIPELINE_CONFIG",
        )
        is_infra_strategy = strategy == "INFRA_FAILURE"

        prev_infra_failure = _has_infra_evidence(previous_commit_runs)
        curr_infra_failure = _has_infra_evidence(current_commit_runs)

        curr_empty = all(
            len(_flatten_tests(run)) == 0 for run in current_commit_runs
        )
        prev_empty = all(
            len(_flatten_tests(run)) == 0 for run in previous_commit_runs
        )

        # True flakiness: non-determinism across the N container executions
        prev_flaky = (
            False
            if is_build_strategy
            else _is_nondeterministic(previous_commit_runs)
        )
        curr_flaky = _is_nondeterministic(current_commit_runs)

        # Reproducibility drift: deterministic in Step 4, but differs from Step 2 baseline
        actions_runs = bug.get("actions_runs") or []
        prev_baseline_tests = (
            _flatten_baseline_tests(actions_runs[0])
            if len(actions_runs) > 0 and actions_runs[0]
            else []
        )
        prev_baseline_mismatch = False
        if (
            not is_build_strategy
            and not is_infra_strategy
            and prev_baseline_tests
        ):
            prev_baseline_mismatch = any(
                not equal_test_results(prev_baseline_tests, _flatten_tests(run))
                for run in previous_commit_runs
            )

        curr_baseline_tests = (
            _flatten_baseline_tests(actions_runs[1])
            if len(actions_runs) > 1 and actions_runs[1]
            else []
        )
        curr_baseline_mismatch = False
        if curr_baseline_tests:
            curr_baseline_mismatch = any(
                not equal_test_results(curr_baseline_tests, _flatten_tests(run))
                for run in current_commit_runs
            )

        prev_build_reproduced = (not is_build_strategy) or (
            bool(previous_commit_runs)
            and all(_run_failed(run) for run in previous_commit_runs)
        )

        curr_clean_pass = (
            not curr_flaky
            and not curr_infra_failure
            and bool(current_commit_runs)
            and all(_is_clean_pass_run(run) for run in current_commit_runs)
        )

        bug["prev_flaky"] = prev_flaky
        bug["prev_infra_failure"] = prev_infra_failure
        bug["curr_clean_pass"] = curr_clean_pass
        bug["prev_build_reproduced"] = prev_build_reproduced

        # It is a fail if current commit runs had no tests, or (for test-based strategies) if previous had no tests
        if curr_empty or (
            not is_build_strategy and not is_infra_strategy and prev_empty
        ):
            return "FAIL"

        if prev_infra_failure or curr_infra_failure:
            return "FAIL"

        if prev_flaky or curr_flaky:
            return "FLAKY"

        if is_build_strategy and (not prev_build_reproduced or not curr_clean_pass):
            return "FAIL"

        if prev_baseline_mismatch or curr_baseline_mismatch:
            return "FAIL"

        # It is non-flaky if reproducible and all runs are deterministic
        return "NON-FLAKY"
    finally:
        # delete_repo_clone(repo_clone)
        if owns_image:
            docker_client.images.remove(image_name, force=True)


def filter_bugs(
    bugs_path: str,
    export_path: str,
    res_path: str,
    n_workers: int = 1,
    offline: bool = True,
    n_executions: int = 5,
    base_image: str | None = None,
    use_default_actions: bool = False,
):
    """Creates the list of non-flaky bug-fixes that are able to be reproduced.

    Args:
        bugs_path (str): Folder where the result of collect_bugs is.
        export_path (str): Folder where the result of export_bugs is.
        res_path (str): Folder on which the results will be saved.
        n_workers (int, optional): Number of parallel workers. Defaults to 1.
        offline (bool, optional): If the containers must be isolated from the internet. Defaults to True.
        n_executions (int, optional): Number of times to execute each test. Defaults to 5.
        base_image (str, optional): Base image to use for building the runner image. If None, uses default.
        use_default_actions (bool, optional): Whether to use and collect default GitHub actions from repositories. Defaults to False.
    """
    ActCacheDirManager.init_act_cache_dirs(n_dirs=n_workers)

    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s [%(levelname)s] %(message)s",
        datefmt="%H:%M:%S",
        force=True,
    )

    logging.info("=" * 60)
    logging.info("🚀 Bước 4: Lọc Flaky & Kiểm định Reproducibility")
    logging.info(f"🚀 N_Executions: {n_executions} lần | Offline: {offline} | Workers: {n_workers}")
    logging.info(f"🚀 Nguồn bugs: {bugs_path} -> Kết quả lọc: {res_path}")
    logging.info("=" * 60)
    t_step4_start = time.time()

    if not os.path.exists(bugs_path):
        logging.warning(f"Bugs path '{bugs_path}' does not exist. No bugs to filter.")
        return

    # Load existing verified commits from res_path if available
    existing_filtered: Dict[Tuple[str, str], str] = {}
    status_stats = {"NON-FLAKY": 0, "FLAKY": 0, "FAIL": 0}
    if os.path.exists(res_path):
        for fname, default_stat in [("non-flaky.json", "NON-FLAKY"), ("flaky.json", "FLAKY"), ("fail.json", "FAIL")]:
            fpath = os.path.join(res_path, fname)
            if os.path.exists(fpath):
                with open(fpath, "r") as f:
                    for line in f:
                        if line.strip():
                            rec = json.loads(line)
                            st = rec.get("status", default_stat)
                            existing_filtered[(rec["repository"], rec["commit"])] = st
                            status_stats[st] = status_stats.get(st, 0) + 1

    with ThreadPoolExecutor(max_workers=n_workers) as executor:
        future_to_bug: Dict[Future, Dict] = {}

        for bugs_file in os.listdir(bugs_path):
            if bugs_file == "data.json" or not bugs_file.endswith(".json"):
                continue

            with open(os.path.join(bugs_path, bugs_file), "r") as f:
                bugs = list(filter(lambda line: len(line.strip()) != 0, f.readlines()))
                if len(bugs) == 0:
                    continue
            clone_url = json.loads(bugs[0])["clone_url"]
            repo_clone = pygit2.clone_repository(
                clone_url, os.path.join(tempfile.gettempdir(), str(uuid.uuid4()))
            )

            try:
                for bug in bugs:
                    bug = json.loads(bug)
                    repo_key = (bug["repository"], bug["commit_hash"])
                    if repo_key in existing_filtered:
                        logging.info(
                            f"   ↳ [Filter Run] ⚡ Bỏ qua vì đã kiểm định: {bug['repository']}@{bug['commit_hash'][:8]} ({existing_filtered[repo_key]})"
                        )
                        continue

                    new_repo_path = os.path.join(
                        tempfile.gettempdir(), str(uuid.uuid4())
                    )
                    shutil.copytree(repo_clone.workdir, new_repo_path, symlinks=True)
                    repo_clone_copy = pygit2.Repository(
                        os.path.join(new_repo_path, ".git")
                    )
                    future = executor.submit(
                        filter_bug,
                        bug,
                        repo_clone_copy,
                        export_path,
                        offline,
                        n_executions,
                        base_image,
                        use_default_actions,
                    )
                    future_to_bug[future] = bug
            finally:
                # delete_repo_clone(repo_clone)
                pass

        total_filter = len(future_to_bug)
        logging.info(f"🔬 Tìm thấy {total_filter} commits cần kiểm định flakiness ({n_executions} executions mỗi commit, {len(existing_filtered)} đã cached)...")
        filter_idx = 0

        for future in tqdm.tqdm(as_completed(future_to_bug), total=total_filter, desc="Filtering flakiness"):
            filter_idx += 1
            try:
                bug = future_to_bug[future]
                repository = bug["repository"]
                commit = bug["commit_hash"]
                status = future.result()
            except Exception:
                logging.error(
                    f"   ↳ [{filter_idx}/{total_filter}] ❌ Lỗi kiểm tra flakiness trên {repository}@{commit}: {traceback.format_exc()}"
                )
            else:
                status_stats[status] = status_stats.get(status, 0) + 1
                logging.info(
                    f"   ↳ [{filter_idx}/{total_filter}] {repository}@{commit[:8]} "
                    f"({bug.get('strategy', 'N/A')}) -> KẾT QUẢ: {status} | "
                    f"(Non-Flaky: {status_stats.get('NON-FLAKY', 0)}, Flaky: {status_stats.get('FLAKY', 0)}, Fail: {status_stats.get('FAIL', 0)})"
                )
                if not Path(res_path).exists():
                    Path(res_path).mkdir(parents=True, exist_ok=True)
                record = {
                    "repository": repository,
                    "commit": commit,
                    "strategy": bug.get("strategy", "UNKNOWN"),
                    "status": status,
                    "prev_flaky": bool(bug.get("prev_flaky", False)),
                    "prev_infra_failure": bool(bug.get("prev_infra_failure", False)),
                    "curr_clean_pass": bool(bug.get("curr_clean_pass", False)),
                    "prev_build_reproduced": bool(bug.get("prev_build_reproduced", True)),
                }
                if status == "NON-FLAKY":
                    with open(os.path.join(res_path, "non-flaky.json"), "a") as f:
                        f.write(json.dumps(record) + "\n")
                elif status == "FAIL":
                    with open(os.path.join(res_path, "fail.json"), "a") as f:
                        f.write(json.dumps(record) + "\n")
                elif status == "FLAKY":
                    with open(os.path.join(res_path, "flaky.json"), "a") as f:
                        f.write(json.dumps(record) + "\n")

    t_step4_dur = time.time() - t_step4_start
    logging.info("=" * 60)
    logging.info(f"🎉 Bước 4 hoàn thành sau {t_step4_dur:.1f}s!")
    logging.info(
        f"🎉 Kết quả kiểm định: NON-FLAKY: {status_stats.get('NON-FLAKY', 0)} | "
        f"FLAKY (Type D1): {status_stats.get('FLAKY', 0)} | "
        f"FAIL (Type D2 / Unsound): {status_stats.get('FAIL', 0)}"
    )
    logging.info(f"🎉 Kết quả lưu tại: {res_path}")
    logging.info("=" * 60)


def main():
    fire.Fire(filter_bugs)


if __name__ == "__main__":
    sys.exit(main())
