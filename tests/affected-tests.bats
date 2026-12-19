#!/usr/bin/env bats

@test "affected tests: local selection and restricted execution on synthetic trees" {
  python3 -I "${BATS_TEST_DIRNAME}/affected_tests_test.py"
}
