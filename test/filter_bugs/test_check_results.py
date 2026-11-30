from types import SimpleNamespace
from junitparser import TestCase
from junitparser.junitparser import Error, Failure

from filter_bugs import (
    _is_clean_pass_run,
    _is_nondeterministic,
    _run_failed,
    equal_test_results,
)


def test_check_same_results():
    old_results = [
        {"classname": "test", "name": "test", "results": [{"result": "Passed"}]}
    ]
    new_results = [TestCase("test", classname="test")]
    assert equal_test_results(old_results, new_results)

    old_results.append(
        {"classname": "test", "name": "test2", "results": [{"result": "Failure"}]}
    )
    test_case = TestCase("test2", classname="test")
    test_case.result = [Failure()]
    new_results.append(test_case)
    assert equal_test_results(old_results, new_results)

    old_results.append(
        {
            "classname": "test",
            "name": "test3",
            "results": [{"result": "Failure"}, {"result": "Error"}],
        }
    )
    test_case = TestCase("test3", classname="test")
    test_case.result = [Error(), Failure()]
    new_results.append(test_case)
    assert equal_test_results(old_results, new_results)


def test_check_different_results():
    old_results = [
        {"classname": "test", "name": "test", "results": [{"result": "Passed"}]}
    ]
    test_case = TestCase("test", classname="test")
    test_case.result = [Failure()]
    new_results = [test_case]
    assert not equal_test_results(old_results, new_results)

    old_results = [
        {"classname": "test", "name": "test", "results": [{"result": "Failure"}]}
    ]
    new_results = [TestCase("test", classname="test")]
    assert not equal_test_results(old_results, new_results)

    old_results = [
        {"classname": "test", "name": "test", "results": [{"result": "Failure"}]}
    ]
    test_case = TestCase("test", classname="test")
    test_case.result = [Failure(), Failure()]
    new_results = [test_case]
    assert not equal_test_results(old_results, new_results)

    old_results = [
        {"classname": "test", "name": "test2", "results": [{"result": "Failure"}]}
    ]
    test_case = TestCase("test", classname="test")
    test_case.result = [Failure()]
    new_results = [test_case]
    assert not equal_test_results(old_results, new_results)

    old_results = [
        {"classname": "test", "name": "test", "results": [{"result": "Failure"}]}
    ]
    test_case = TestCase("test", classname="test2")
    test_case.result = [Failure()]
    new_results = [test_case]
    assert not equal_test_results(old_results, new_results)


def _make_run(tests, failed=False, return_code=0, failed_tests=None, erroring_tests=None):
    return SimpleNamespace(
        tests=tests,
        failed=failed,
        return_code=return_code,
        failed_tests=failed_tests or [],
        erroring_tests=erroring_tests or [],
    )


def test_is_nondeterministic_detects_flaky_not_deterministic_drift():
    t_pass = TestCase("t1", classname="C")
    t_fail = TestCase("t1", classname="C")
    t_fail.result = [Failure()]

    # Deterministic across 5 runs -> NOT flaky (even if different from Step 2)
    assert not _is_nondeterministic([[_make_run([t_pass])] for _ in range(5)])
    assert not _is_nondeterministic([[_make_run([t_fail])] for _ in range(5)])

    # Disagreement across runs -> flaky
    runs = [[_make_run([t_pass])], [_make_run([t_fail])], [_make_run([t_pass])]]
    assert _is_nondeterministic(runs)


def test_multi_workflow_clean_pass_and_run_failed():
    t_pass = TestCase("t1", classname="C")
    t_fail = TestCase("t2", classname="C")
    t_fail.result = [Failure()]

    # Second workflow failing must invalidate clean pass
    multi = [_make_run([t_pass]), _make_run([t_fail], failed=False, failed_tests=[t_fail])]
    assert not _is_clean_pass_run(multi)
    assert _run_failed(multi)

    # Both workflows clean -> clean pass
    multi_ok = [_make_run([t_pass]), _make_run([TestCase("t2", classname="C")])]
    assert _is_clean_pass_run(multi_ok)
    assert not _run_failed(multi_ok)
