# GitBug-Actions (CI-failure taxonomy fork)

This fork of [GitBug-Actions](https://github.com/gitbugactions/gitbugactions) mines GitHub repositories, replays their **native GitHub Actions test workflows** locally with [`act`](https://github.com/gitbugactions/act), and labels commits with a 5-type CI-failure taxonomy plus `PASS`:

| Label | Meaning | Step 2 strategy |
|---|---|---|
| `TYPE_A` | Logic bug (source fix makes failing tests pass) | `FAIL_PASS` |
| `TYPE_B` | Dependency conflict (build fails, dependency-only fix) | `DEPENDENCY_CONFLICT` |
| `TYPE_C` | CI pipeline / workflow misconfiguration | `PIPELINE_CONFIG` |
| `TYPE_D` | Flaky test (non-deterministic pass/fail across runs) | `FLAKY_CANDIDATE` (+ any test strategy found flaky in Step 4) |
| `TYPE_E` | Pre-existing failure left untouched by the commit | `PRE_EXISTING` |
| `PASS` | Both commits pass cleanly | `NORMAL_PASS` |

Each record also stores `incoming_diff` (`prev_commit~1 → prev_commit`) for leak-free Stage-1 prediction.

## AWS Infrastructure for Data Collection

### The Problem

Running this pipeline locally (8 cores, 8 GB RAM) does not scale: even **8 repos × 10 commits** takes nearly a full day due to the ~53 GB multi-language `act` runner image, memory caps (`7g` per container), and I/O bottlenecks—making **100+ repos × 100 commits** impractical on a single machine.

### The Cloud-Native Batch Data Pipeline Solution

* **Horizontal Compute:** AWS Batch array jobs fan out repos in parallel across `2xlarge` EC2 Spot instances (up to 64 vCPUs, outbound-only SG, free S3 Gateway Endpoint, SSM Parameter Store for secrets, scale-to-zero), compressing days of local runtime into hours at low cost.
* **Multi-Phase Pipeline:** Step Functions orchestrates **Phase A** (repo discovery into **S3 Silver**), **Phase B** (isolated per-repo mining and 5× CI verification into **S3 Bronze** raw outputs and **S3 Gold** per-repo results), and **Phase C** (a lightweight local Python merge into a unified `benchmark_manifest.json`), backed by **CloudWatch Logs/Alarms + SNS** for failure, OOM/disk, and completion alerts.

![AWS Data Architecture Diagram](assets/aws_data_architecture.png)

POCs:
1. **Gate 1 (DinD & Telemetry):** Run 5-step execution against a valid repo (`ezylang/EvalEx`) with `max_commits=3` to verify if Docker-in-Docker parses `num_tests > 0`, uploads to S3 Bronze, and measure cold-start time (pulling ~53GB `gitbugactions:latest` in step 1 before real CI executions), Peak RAM, and disk usage.

| Metric                                         | Observed Value                                               |
| ---------------------------------------------- | ------------------------------------------------------------ |
| Cold-start (`gitbugactions:latest` pull/build) | `534.8s` (~8.9 min)                                          |
| Step 1 (`collect_repos.py` + `act`)            | `134.2s` (`1,316` tests parsed, `SUCCESS`)                   |
| Step 2 (`collect_bugs.py`, 2 workers)          | `257.1s` (`3/3` commits accepted, `NORMAL_PASS`)             |
| S3 Bronze upload                               | `3.7 MiB` (`bronze/repo=ezylang-EvalEx/ezylang-EvalEx.json`) |
| Peak Host RAM Used                             | `6,388 MB` (~6.2 GiB / 32 GiB)                               |
| Disk Usage (`/var/tmp` EBS)                    | `57G / 150G` (`38%`)                                         |

2. **Gate 2 (Spot Chaos & Scale):** Verify that Spot instances recover cleanly when reclaimed mid-run (Batch retries + idempotent S3 overwrite), plus checks parallel GitHub/Docker Hub rate limits across 8 languages, scale-to-zero, and `$/repo` cost.

| Metric | Observed Value |
| --- | --- |
| Array execution (`poc-gate2-8lang`, 8 repos, `max_commits=3`) | `7/8` `SUCCEEDED`, `1/8` `FAILED` (`AutoMapper/AutoMapper`: GitHub Search API `422`) |
| Step Functions & SNS alerting | Verified (`States.TaskFailed` routed to `NotifyFailure` SNS topic) |
| S3 Bronze uploads | `ezylang-EvalEx.json` (`3.7 MiB`), `tidwall-gjson.json` (`233.6 KiB`); 5 repos had 0 detected native test workflows |
| Spot pricing (`ap-southeast-1`, Linux/UNIX) | `$0.1835–$0.2419/hr` (`m5.2xlarge` 1b: `$0.1835`, `m6a.2xlarge` 1a: `$0.1926`, `m6a.2xlarge` 1c: `$0.2228`, `m5a.2xlarge` 1c: `$0.2419`) |
| Spot chaos note | Reclaim simulation skipped (EC2 tag filter didn't match managed Spot instances; switch to `instance-lifecycle=spot`) |

## Infrastructure

| Component                                                                              | Purpose                                                                                        |
| -------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| **Docker** or **rootless Podman** (with Docker-compatible socket)                      | Runs CI jobs in containers; exported container diffs make bugs reproducible                    |
| **[`act`](https://github.com/gitbugactions/act)** (gitbugactions fork of `nektos/act`) | Executes `.github/workflows` locally; must be on `$PATH`                                       |
| **Runner image** `gitbugactions:latest`                                                | Auto-built on first run from `nunosaavedra/gitbug-actions:setup` (adds Node 20 + host UID/GID) |
| **Python ≥ 3.12** + `uv` (or Poetry)                                                   | Pipeline scripts (`pygit2`, `PyGithub`, `docker`, `junitparser`, `unidiff`, ...)               |
| **GitHub token** (`GITHUB_ACCESS_TOKEN`, e.g. via `gh auth token`)                     | GitHub search/API and passed to `act` as `GITHUB_TOKEN`                                        |

Supported frameworks (11): Maven, Gradle, pytest, unittest, Go test, Jest, Mocha, Vitest, Cargo, .NET test, CMake/CTest across Python, Java, JavaScript, TypeScript, Go, Rust, C#, C++.

### Install

```bash
# act (gitbugactions fork)
git clone https://github.com/gitbugactions/act && cd act && make build
export PATH="$PWD/dist/local:$PATH" && cd -

# Python deps (scripts expect a local .venv)
poetry config virtualenvs.in-project true && poetry install
source .venv/bin/activate

export GITHUB_ACCESS_TOKEN="$(gh auth token)"
ulimit -n 65536    # recommended: many concurrent file handles during builds
```

## Pipeline (5 steps)

1. **`collect_repos.py`**: searches GitHub, clones each repo, detects native test workflows, and runs up to 3 of them once with `act`. Repos where at least one workflow passes with >0 parsed tests are kept.
2. **`collect_bugs.py`**: walks the most recent `max_commits` commits and resolves `curr`, `prev = curr~1`, `prev~1`. It splits the diff into `bug` / `test` / `dependency` / `workflow` / `non_code` patches, runs CI on `prev` (`act[0]`) and `curr` (`act[1]`), and assigns the first matching strategy.
3. **`export_bugs.py`**: freezes the `curr_commit` container filesystem as a diff layer (reproducible environment).
4. **`filter_bugs.py`**: re-executes `act[0]` and `act[1]` N times (default 5) inside the exported image. It records true non-determinism (`prev_flaky`), infra evidence, clean `act[1]` passes, and reproduced build failures, then outputs `non-flaky.json` / `flaky.json` / `fail.json`.
5. **`organize_bugs.py`**: maps strategy + Step 4 verdict to `TYPE_A..E` / `PASS`, drops unsound records, and writes per-repo `.json` files plus `bugs/benchmark_manifest.json`.

## How to run

Full 8-language benchmark (20 repos/lang, 100 commits/repo, 5 verification runs):

```bash
N_WORKERS=4 MAX_REPOS_PER_LANG=20 MAX_COMMITS=100 N_EXECUTIONS=5 ./run_comprehensive_100.sh
# output: data/experiments/benchmark_100/bugs/benchmark_manifest.json
```

Small batch for a single query:

```bash
./run_batch.sh b1 "language:python stars:100..2000 pushed:>2024-01-01" 30
```

Individual steps (use `--help` on any script for all options):

```bash
python collect_repos.py --query="language:go stars:100..2000" --out_path=out/repos --max_repos=5
python collect_bugs.py  --data_path=out/repos --results_path=out/out_bugs --collect_passing_commits=True --max_commits=100
python export_bugs.py   --dataset_path=out/out_bugs --output_folder_path=out/export
python filter_bugs.py   --bugs_path=out/out_bugs --export_path=out/export --res_path=out/filter --n_executions=5 --offline=False
python organize_bugs.py --collect_bugs_dir=out/out_bugs --export_bugs_dir=out/export --filter_bugs_dir=out/filter --output_dir=out
```

## Tests

```bash
PYTHONPATH=. pytest test/unit_tests test/filter_bugs test/utils     # fast unit tests
PYTHONPATH=. pytest test -s                                         # incl. integration tests (needs act + Docker)
```

## Practical notes

- **Disk:** dangling `act-*` volumes/containers are pruned automatically (`--enable_cleanup=True`). To clean up manually: `docker volume ls -q | grep '^act-' | xargs docker volume rm`.
- **Cache:** act action caches live under `$ACT_CACHE_BASE` (default `/var/tmp/act-cache`).
- **Memory:** each container is limited by `--memory_limit` (default `7g`). OOM kills (`exitcode '137'`) and timeouts (`124`) are filtered out as infra noise rather than labeled `TYPE_D`.
- 
## Citation

```
@inproceedings{gitbugactions,
 title = {GitBug-Actions: Building Reproducible Bug-Fix Benchmarks with GitHub Actions},
 year = {2024},
 doi = {10.1145/3639478.3640023},
 author = {Saavedra, Nuno and Silva, Andr{\'e} and Monperrus, Martin},
 booktitle = {Proceedings of the ACM/IEEE 46th International Conference on Software Engineering: Companion Proceedings},
}
```

## License

[MIT](LICENSE)
